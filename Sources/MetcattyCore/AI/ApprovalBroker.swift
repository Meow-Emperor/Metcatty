// Metcatty — GPL-3.0-or-later.
// Single owner of approval continuations (docs/ai/netcatty-catty-spec.md §6.4
// rule 7; docs/ai/spec-appendix-safety.md §6.3). Every resume goes through
// `resolve`, which removes the entry first, so a continuation is resumed
// exactly once no matter how clicks, stop, reset and task cancellation race.
import Foundation

@MainActor
public final class ApprovalBroker<Outcome: Sendable> {
    private var pending: [UUID: CheckedContinuation<Outcome, Never>] = [:]

    public init() {}

    public var pendingIds: Set<UUID> { Set(pending.keys) }
    public var hasPending: Bool { !pending.isEmpty }

    /// Suspends until `resolve(id, …)` is called, or returns `cancelled` when
    /// the calling task is cancelled (before or while waiting). A cancel that
    /// lands before registration is caught by the `Task.isCancelled` check; the
    /// handler's later `resolve` then finds nothing and is a no-op.
    public func wait(for id: UUID, cancelled: Outcome) async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
                if Task.isCancelled { cont.resume(returning: cancelled); return }
                pending[id] = cont
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(id, cancelled) }
        }
    }

    /// Resumes the waiter for `id`. Returns false when nothing was waiting
    /// (late click, double resolve) — that is always safe.
    @discardableResult
    public func resolve(_ id: UUID, _ outcome: Outcome) -> Bool {
        guard let cont = pending.removeValue(forKey: id) else { return false }
        cont.resume(returning: outcome)
        return true
    }

    /// Resolves every pending approval with `outcome`.
    public func resolveAll(_ outcome: Outcome) {
        for id in Array(pending.keys) { resolve(id, outcome) }
    }
}
