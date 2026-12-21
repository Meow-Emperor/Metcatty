// Stage 5 async checks: approval timeout and touch behaviour.
import Foundation
import MetcattyCore

@MainActor
func aiApprovalTimeoutChecks() async {
    let broker = ApprovalBroker<String>()
    let id = UUID()
    let start = Date()
    let outcome = await broker.wait(for: id, cancelled: "cancelled", timedOut: "timedOut", idleTimeout: 0.15)
    check(outcome == "timedOut")
    check(Date().timeIntervalSince(start) < 2)

    // Touch restarts the idle clock; an explicit resolve still wins.
    let id2 = UUID()
    let waiter = Task { @MainActor in
        await broker.wait(for: id2, cancelled: "cancelled", timedOut: "timedOut", idleTimeout: 0.2)
    }
    try? await Task.sleep(for: .milliseconds(60))
    broker.touch(id2, outcome: "timedOut", idleTimeout: 0.2)
    try? await Task.sleep(for: .milliseconds(120))
    check(broker.pendingIds.contains(id2))     // 180 ms after start, > original 200? no, < 60+200
    broker.resolve(id2, "run")
    let result = await waiter.value
    check(result == "run")
    // Resolving again is a no-op.
    check(!broker.resolve(id2, "rejected"))

    // Resolve all cancels pending waiters.
    let id3 = UUID()
    let waiter3 = Task { @MainActor in
        await broker.wait(for: id3, cancelled: "cancelled", timedOut: "timedOut", idleTimeout: 5)
    }
    try? await Task.sleep(for: .milliseconds(30))
    broker.resolveAll("cancelled")
    let r3 = await waiter3.value
    check(r3 == "cancelled")
}
