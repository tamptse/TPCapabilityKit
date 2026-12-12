import Foundation

/// One registration for a slot, keeping the admission outcome until the holder
/// awaits it, so an eviction or cancel that lands first is not lost.
final class SlotTicket: @unchecked Sendable {
    private enum State {
        case pending
        case awaiting(CheckedContinuation<Bool, Never>)
        case resolved(Bool)
    }

    let lease: Lease
    private let lock = NSLock()
    private var state = State.pending

    fileprivate init(lease: Lease) {
        self.lease = lease
    }

    /// First outcome wins. Resumes outside the ticket lock.
    fileprivate func resolve(_ admitted: Bool) {
        let continuation: CheckedContinuation<Bool, Never>? = lock.withLock {
            switch state {
            case .resolved:
                return nil
            case .pending:
                state = .resolved(admitted)
                return nil
            case .awaiting(let waiting):
                state = .resolved(admitted)
                return waiting
            }
        }
        continuation?.resume(returning: admitted)
    }

    /// At most one caller may await a ticket: a second one would drop the first
    /// continuation and hang it.
    fileprivate func admission() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let outcome: Bool? = lock.withLock {
                if case .resolved(let admitted) = state { return admitted }
                state = .awaiting(continuation)
                return nil
            }
            if let outcome {
                continuation.resume(returning: outcome)
            }
        }
    }
}

/// Concurrency limiter keyed by Capability sets, holders owned by Lease identity.
/// Admission is register-then-hold: `reserve(for:)` plus `withHold(_:_:)` for the
/// drain and retry paths, `withHold(for:_:)` refusing a duplicate Lease. Owns
/// first-fit FIFO wake order with skip, cancellable wait, and scope-exit release
/// with the identity guard inside derived from the Lease so a displaced-active
/// row's stale scope-exit cannot release the new holder's slot.
/// Displaced-active then self-heals: old scope-exit no-ops, new holder keeps its slot.
final class ConcurrencyController: @unchecked Sendable {
    /// What registration does for a Lease that already holds a slot.
    private enum HeldOwnerPolicy {
        case waitBehindSelf
        case refuse
    }

    private var maxPerCapability: Int?
    private var maxGlobal: Int?
    private let lock = NSLock()
    private var capabilitySlots: [Capability: Int] = [:]
    private var globalSlots: Int = 0
    /// Owner-keyed hold; taskId rides along as waiter-side eviction index only,
    /// never as a held-release lookup.
    private var heldKeys: [ObjectIdentifier: (taskId: String, keys: Set<Capability>)] = [:]
    private struct Waiter: Sendable {
        let keys: Set<Capability>
        /// Waiter-side eviction index only; held release never looks up by taskId.
        let taskId: String
        let owner: ObjectIdentifier
        let resume: @Sendable (Bool) -> Void
    }
    /// FIFO arrival queue; release and limit change share one scan from the
    /// head admitting every waiter fitting current capacity in arrival order
    /// (first-fit FIFO with skip). A skipped head keeps its place and is
    /// re-evaluated on every later consideration, so skipping delays but
    /// never strands it. Admitted waiters resume outside the lock as an
    /// arrival-ordered batch. Fairness is proven with distinct task
    /// identities; same-id repeats are an eviction concern, not admission.
    private var waiters: [Waiter] = []

    init(maxPerCapability: Int? = 5, maxGlobal: Int? = 20) {
        self.maxPerCapability = maxPerCapability
        self.maxGlobal = maxGlobal
    }

    /// Limit entry with a wake obligation: a limit change reconsiders the
    /// queue through the same first-fit FIFO-with-skip consideration as
    /// release. Raises admit, lowers naturally admit none; the atomic install
    /// gates every admission against the new caps, so no call-site
    /// raise-vs-lower branch exists. Installs holds only, never releases.
    internal func updateLimits(maxPerCapability: Int?, maxGlobal: Int?) {
        var toResume: [@Sendable (Bool) -> Void] = []
        lock.withLock {
            self.maxPerCapability = maxPerCapability
            self.maxGlobal = maxGlobal
            toResume = admitFittingWaiters()
        }
        for resume in toResume {
            resume(true)
        }
    }

    /// Takes the Lease's place in the queue synchronously, so call order is
    /// arrival order. A Lease still holding a slot (retry) waits behind itself.
    /// Every ticket must reach `withHold(_:_:)`: otherwise its slot leaks and
    /// the scheduler stalls once capacity runs out.
    internal func reserve(for lease: Lease) -> SlotTicket {
        register(lease, whenHeld: .waitBehindSelf)
    }

    /// Runs `body` with whether the ticket was admitted, releasing on scope exit
    /// when admitted. Cancelling an already admitted wait releases nothing early.
    internal func withHold<R: Sendable>(
        _ ticket: SlotTicket,
        _ body: (Bool) async -> R
    ) async -> R {
        let admitted = await withTaskCancellationHandler {
            await ticket.admission()
        } onCancel: {
            self.cancel(ticket.lease)
        }
        guard admitted else { return await body(false) }
        defer { release(ticket.lease) }
        return await body(true)
    }

    /// Register and hold in one step, refusing a Lease already held or queued.
    internal func withHold<R: Sendable>(for lease: Lease, _ body: (Bool) async -> R) async -> R {
        await withHold(register(lease, whenHeld: .refuse), body)
    }

    private func register(_ lease: Lease, whenHeld policy: HeldOwnerPolicy) -> SlotTicket {
        let ticket = SlotTicket(lease: lease)
        if let admitted = enqueue(ticket, whenHeld: policy) {
            ticket.resolve(admitted)
        }
        return ticket
    }

    /// Returns the immediate outcome, or nil when the ticket joined the queue.
    /// Newcomers never overtake queued waiters: the waiters.isEmpty gate forces
    /// parking behind any queued waiter even when capacity is free.
    private func enqueue(_ ticket: SlotTicket, whenHeld policy: HeldOwnerPolicy) -> Bool? {
        let keys = ticket.lease.task.requiredCapabilities
        let taskId = ticket.lease.task.id
        let owner = ObjectIdentifier(ticket.lease)
        return lock.withLock {
            if waiters.contains(where: { $0.owner == owner }) { return false }
            if policy == .refuse, heldKeys[owner] != nil { return false }
            if waiters.isEmpty, tryInstall(keys: keys, taskId: taskId, owner: owner) {
                return true
            }
            waiters.append(Waiter(keys: keys, taskId: taskId, owner: owner) {
                ticket.resolve($0)
            })
            return nil
        }
    }

    private enum WaiterEviction: Sendable {
        case stale
        case `self`
    }

    private func removeWaiter(taskId: String, owner: ObjectIdentifier, match: WaiterEviction) {
        var resume: (@Sendable (Bool) -> Void)?
        lock.withLock {
            guard let index = waiters.firstIndex(where: {
                guard $0.taskId == taskId else { return false }
                switch match {
                case .stale: return $0.owner != owner
                case .self: return $0.owner == owner
                }
            }) else { return }
            resume = waiters.remove(at: index).resume
        }
        resume?(false)
    }

    internal func evictStale(for lease: Lease) {
        removeWaiter(taskId: lease.task.id, owner: ObjectIdentifier(lease), match: .stale)
    }

    private func cancel(_ lease: Lease) {
        removeWaiter(taskId: lease.task.id, owner: ObjectIdentifier(lease), match: .self)
    }

    private func release(_ lease: Lease) {
        let taskId = lease.task.id
        let owner = ObjectIdentifier(lease)
        var toResume: [@Sendable (Bool) -> Void] = []
        lock.withLock {
            guard removeHolding(taskId: taskId, owner: owner) != nil else { return }
            // Shared consideration with the limit entry: scan from the head and
            // admit every waiter fitting the freed capacity, in arrival order.
            // The head keeps priority as the first candidate; a skipped waiter
            // loses no place and is reconsidered on the next consideration.
            // Each admission consumes capacity under the same lock, so one
            // consideration admits at most what the headroom allows and limits
            // are never overshot. Woken means admitted: slots are installed
            // here, so no resumed waiter ever re-parks.
            toResume = admitFittingWaiters()
        }
        for resume in toResume {
            resume(true)
        }
    }

    // MARK: - Private Helpers

    /// Shared scan-plus-install consideration crossed by both wake sources
    /// (scope-exit release after freeing capacity, limit change after updating
    /// caps). Limit-wake policy: any change triggers and admission decides —
    /// raises admit, lowers naturally admit none, mixed changes admit only the
    /// new headroom on both axes with no old-vs-new comparison. The slot
    /// domain self-wakes under its own lock only, reachable solely via the
    /// explicit reconfigure entry, never a count read; reconfigure keeps its
    /// store-thread-append-reap shape. One locked pass never overshoots (the
    /// atomic install gates every admission against the live caps) and never
    /// strands (a skipped waiter keeps its place and is reconsidered on every
    /// later consideration). Call only with `lock` held; the admitted batch
    /// resumes outside the lock in arrival order at the call site.
    private func admitFittingWaiters() -> [@Sendable (Bool) -> Void] {
        var admitted: [@Sendable (Bool) -> Void] = []
        var index = waiters.startIndex
        while index < waiters.endIndex {
            let waiter = waiters[index]
            if tryInstall(keys: waiter.keys, taskId: waiter.taskId, owner: waiter.owner) {
                waiters.remove(at: index)
                admitted.append(waiter.resume)
            } else {
                index = waiters.index(after: index)
            }
        }
        return admitted
    }

    /// Single accounting install behind the admission seam: consumes capacity
    /// for all three occupancy structures at once. Call only with `lock` held,
    /// only after the capacity guards pass.
    private func installHolding(keys: Set<Capability>, taskId: String, owner: ObjectIdentifier) {
        globalSlots += 1
        for cap in keys {
            capabilitySlots[cap, default: 0] += 1
        }
        heldKeys[owner] = (taskId: taskId, keys: keys)
    }

    /// Single accounting remove behind the release seam: drops all three
    /// occupancy structures at once with the identity guard inside, so a
    /// displaced-active row's stale scope-exit cannot release the new holder.
    /// Returns the released keys when the owner matches, nil otherwise.
    /// Call only with `lock` held.
    private func removeHolding(taskId: String, owner: ObjectIdentifier) -> Set<Capability>? {
        guard let held = heldKeys[owner], held.taskId == taskId else { return nil }
        heldKeys.removeValue(forKey: owner)
        globalSlots = max(0, globalSlots - 1)
        for cap in held.keys {
            capabilitySlots[cap] = max(0, (capabilitySlots[cap] ?? 1) - 1)
        }
        return held.keys
    }

    /// Atomic check-and-install; call only with `lock` held. An owner holds at
    /// most one slot, so a retry queued behind itself waits for its release.
    private func tryInstall(keys: Set<Capability>, taskId: String, owner: ObjectIdentifier) -> Bool {
        guard heldKeys[owner] == nil else { return false }
        if let maxGlobal = maxGlobal {
            guard globalSlots < maxGlobal else { return false }
        }
        if let maxPerCap = maxPerCapability {
            for cap in keys {
                guard (capabilitySlots[cap] ?? 0) < maxPerCap else { return false }
            }
        }
        installHolding(keys: keys, taskId: taskId, owner: owner)
        return true
    }
}

// MARK: - Deterministic test facet (test-only rendezvous)

extension ConcurrencyController {
    private var parkedWaiterCount: Int {
        lock.withLock { waiters.count }
    }

    func waitingTaskIds() -> [String] {
        lock.withLock { waiters.map(\.taskId) }
    }

    func waitForParkedWaiters(count expected: Int) async {
        let giveUp = Date().addingTimeInterval(5)
        while parkedWaiterCount < expected {
            precondition(Date() < giveUp, "no waiter parked (expected \(expected))")
            await Task.yield()
        }
    }
}
