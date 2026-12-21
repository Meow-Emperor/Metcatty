// Metcatty — GPL-3.0-or-later.
// Single owner of approval continuations (docs/ai/netcatty-catty-spec.md §6.4
// rule 7; docs/ai/spec-appendix-safety.md §2.1, §6.3). Every resume goes
// through `resolve`, which removes the entry first, so a continuation is
// resumed exactly once no matter how clicks, stop, reset, cancellation and
// timeouts race.
//
// Timeouts (stage 5): idle 5 minutes, hard deadline 15 minutes. A timeout
// resolves as `timedOut` and NEVER approves. `touch(id)` restarts the idle
// clock (the user is looking at the card) without moving the hard deadline.
import Foundation

@MainActor
public final class ApprovalBroker<Outcome: Sendable> {
    private var pending: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var hardDeadlines: [UUID: Date] = [:]

    public init() {}

    public var pendingIds: Set<UUID> { Set(pending.keys) }
    public var hasPending: Bool { !pending.isEmpty }

    /// Suspends until `resolve(id, …)` is called, the optional timeout
    /// expires, or returns `cancelled` when the calling task is cancelled
    /// (before or while waiting).
    /// - Parameters:
    ///   - timedOut: when non-nil and `idleTimeout > 0`, the waiter resolves
    ///     with this value after `idleTimeout` seconds without a `touch`.
    ///   - idleTimeout: idle time before timing out (default 300 s).
    public func wait(for id: UUID, cancelled: Outcome, timedOut: Outcome? = nil,
                     idleTimeout: TimeInterval = AIApprovalTimeouts.idle) async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
                if Task.isCancelled { cont.resume(returning: cancelled); return }
                pending[id] = cont
                if let timedOut, idleTimeout > 0 {
                    hardDeadlines[id] = Date().addingTimeInterval(AIApprovalTimeouts.hard)
                    armTimer(id, idle: idleTimeout, outcome: timedOut)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(id, cancelled) }
        }
    }

    /// The user looked at / interacted with the pending card: restart the idle
    /// clock (never past the hard deadline).
    public func touch(_ id: UUID, outcome: Outcome, idleTimeout: TimeInterval = AIApprovalTimeouts.idle) {
        guard pending[id] != nil, hardDeadlines[id] != nil else { return }
        armTimer(id, idle: idleTimeout, outcome: outcome)
    }

    private func armTimer(_ id: UUID, idle: TimeInterval, outcome: Outcome) {
        timers[id]?.cancel()
        let now = Date()
        let hard = hardDeadlines[id] ?? now.addingTimeInterval(AIApprovalTimeouts.hard)
        let delay = min(idle, max(0, hard.timeIntervalSince(now)))
        timers[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.resolve(id, outcome)
        }
    }

    /// Resumes the waiter for `id`. Returns false when nothing was waiting
    /// (late click, double resolve, timeout) — that is always safe.
    @discardableResult
    public func resolve(_ id: UUID, _ outcome: Outcome) -> Bool {
        guard let cont = pending.removeValue(forKey: id) else { return false }
        timers.removeValue(forKey: id)?.cancel()
        hardDeadlines[id] = nil
        cont.resume(returning: outcome)
        return true
    }

    /// Resolves every pending approval with `outcome`.
    public func resolveAll(_ outcome: Outcome) {
        for id in Array(pending.keys) { resolve(id, outcome) }
    }
}
