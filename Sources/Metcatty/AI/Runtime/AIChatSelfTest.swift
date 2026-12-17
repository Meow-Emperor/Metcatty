// Metcatty — GPL-3.0-or-later.
// Debug-only self test of the stage-4 chat runtime (AIAgentRuntime +
// AIChatStore + persistence) against scripts/ai-fake-endpoint.py:
//
//   METCATTY_AI_CHAT_SELFTEST=<new output dir> METCATTY_AI_CHAT_ENDPOINT=http://127.0.0.1:<port> Metcatty
//
// (scripts/ai-chat-selftest.sh starts the endpoint and runs this.) No window
// is opened; settings are read from an empty defaults suite and never
// written, keys live in memory and chats are saved under the output dir.
#if DEBUG
import AppKit
import Foundation
import MetcattyCore

@MainActor
final class AIChatSelfTest {
    let outDir: URL
    let endpoint: String
    var lines: [String] = []
    var failures = 0
    let app: AppModel

    init(outDir: URL, endpoint: String) {
        self.outDir = outDir
        self.endpoint = endpoint
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let vault = VaultStore(fileURL: outDir.appendingPathComponent("selftest-vault.json"), secrets: InMemorySecretStore())
        let defaults = UserDefaults(suiteName: "app.metcatty.selftest.\(UUID().uuidString)") ?? .standard
        app = AppModel(vault: vault, aiStorage: .init(defaults: defaults, persistSettings: false,
                                                      chatDirectory: outDir.appendingPathComponent("chats")))
    }

    func log(_ s: String) {
        lines.append(s)
        print(s)
        fflush(stdout)
    }

    func expect(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if !ok { failures += 1 }
        log("\(ok ? "✔" : "✘") \(name)\(ok ? "" : " — \(detail())")")
    }

    func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Points the single test provider at a fake-endpoint scenario.
    func use(_ scenario: String) {
        let s = app.aiSettings
        if s.providers.isEmpty {
            let p = s.addProvider(.custom)
            try? s.saveKey("sk-test", for: p.id)
            s.autoLLMTitle = false
        }
        guard var p = s.providers.first else { return }
        p.style = .openai
        p.openaiApi = .chat
        p.baseURL = "\(endpoint)/\(scenario)/v1"
        p.defaultModel = "fake-model"
        s.updateProvider(p)
        s.activate(p.id)
    }

    func scope(_ name: String) -> AISessionScope { AISessionScope(type: .terminal, targetId: "selftest-\(name)") }

    func session(_ scope: AISessionScope) -> AIChatSessionState? { app.aiChats.currentSession(for: scope.key) }

    func run() async {
        log("AI chat self test — \(Date()) — \(endpoint)")
        let ai = app.ai
        let store = app.aiChats
        await store.loadIndex()

        // 1. No provider → local notice, nothing sent.
        let s0 = scope("noprovider")
        expect(ai.send("hello", scope: s0), "send without provider is accepted")
        expect(session(s0)?.messages.last?.notices == [.noProvider], "no-provider notice",
               "\(String(describing: session(s0)?.messages.map(\.role)))")

        // 2. Normal turn with a tool call (unknown tool → failed card) and a final answer.
        use("ok")
        let s1 = scope("ok")
        expect(ai.send("check uptime please", scope: s1), "send ok")
        guard let c1 = session(s1) else { return finish() }
        expect(c1.isRunning, "turn is running right after send")
        _ = await waitFor(10) { !c1.isRunning }
        let roles1 = c1.messages.map(\.role.rawValue).joined(separator: ",")
        expect(roles1 == "user,assistant,tool,assistant", "ok: message roles", roles1)
        expect(c1.messages.last?.text == "All good.", "ok: final text", c1.messages.last?.text ?? "nil")
        let card = c1.messages[1].toolCalls.first
        expect(card?.status == .failed, "ok: unknown tool card failed", "\(String(describing: card?.status))")
        expect(c1.title == "check uptime please", "ok: fallback title", c1.title)
        expect(c1.messages.last?.usage != nil, "ok: usage attached")
        expect(AIToolHistory.problem(in: AIChatReplay.wireHistory(c1.messages.map(\.snapshot))) == nil, "ok: replay valid")

        // 3. Persistence: saved, reloadable, same content.
        await store.flush()
        let reread = await AIChatPersistence(directory: outDir.appendingPathComponent("chats")).load(c1.id)
        expect(reread?.messages.count == c1.messages.count, "saved chat reloads",
               "\(reread?.messages.count ?? -1) vs \(c1.messages.count)")
        expect(reread?.messages[1].toolRuns?.first?.value.status == .failed, "saved tool card state")

        // 4. Second turn in the same chat replays history (fake endpoint 400s on a broken history).
        expect(ai.send("again", scope: s1), "send second turn")
        _ = await waitFor(10) { !c1.isRunning }
        expect(c1.messages.last?.text == "All good." && c1.messages.last?.errorInfo == nil, "second turn ok",
               c1.messages.last?.errorInfo?.message ?? "")

        // 5. Long streamed answer: throttled writes (≈ duration / 60 ms, not one per token).
        use("long")
        let s2 = scope("long")
        let start = Date()
        ai.send("write a lot", scope: s2)
        guard let c2 = session(s2) else { return finish() }
        _ = await waitFor(60) { !c2.isRunning }
        let elapsed = Date().timeIntervalSince(start)
        let reply = c2.messages.last
        let writes = reply?.revision ?? 0
        expect((reply?.text.count ?? 0) == 25_000, "long: full text", "\(reply?.text.count ?? 0)")
        let budget = Int(elapsed / 0.06) + 10
        expect(writes > 1 && writes <= budget, "long: \(writes) writes in \(String(format: "%.1f", elapsed)) s (budget \(budget))")

        // 6. Stop while the request is in flight, then send at once: no error, valid history.
        use("slow")
        let s3 = scope("stop")
        ai.send("slow one", scope: s3)
        guard let c3 = session(s3) else { return finish() }
        try? await Task.sleep(for: .milliseconds(400))
        let t0 = Date()
        await ai.stop(c3)
        expect(!c3.isRunning, "stop: not running")
        expect(Date().timeIntervalSince(t0) < 1, "stop: returns within 1 s")
        expect(c3.messages.allSatisfy { $0.errorInfo == nil }, "stop: no error row")
        use("ok")
        expect(ai.send("after stop", scope: s3), "stop: immediate send accepted")
        _ = await waitFor(10) { !c3.isRunning }
        expect(c3.messages.last?.text == "All good.", "stop: next turn ok", c3.messages.last?.errorInfo?.message ?? "")

        // 7. Two chats at once: stopping one never touches the other.
        use("slow")
        let sa = scope("A"), sb = scope("B")
        ai.send("A", scope: sa)
        ai.send("B", scope: sb)
        guard let ca = session(sa), let cb = session(sb) else { return finish() }
        try? await Task.sleep(for: .milliseconds(300))
        await ai.stop(ca)
        expect(!ca.isRunning && cb.isRunning, "parallel: stop A leaves B running")
        _ = await waitFor(10) { !cb.isRunning }
        expect(cb.messages.last?.text == "Finally.", "parallel: B finished", cb.messages.last?.text ?? "nil")

        // 8. Delete a chat while its turn runs: gone everywhere, nothing written afterwards.
        ai.send("doomed", scope: scope("del"))
        guard let cd = session(scope("del")) else { return finish() }
        let doomedId = cd.id
        try? await Task.sleep(for: .milliseconds(300))
        await ai.delete(doomedId)
        expect(store.sessions[doomedId] == nil && !store.rows.contains { $0.id == doomedId }, "delete: removed")
        try? await Task.sleep(for: .seconds(6))   // the slow reply would have arrived by now
        await store.flush()
        let ghost = await AIChatPersistence(directory: outDir.appendingPathComponent("chats")).load(doomedId)
        expect(ghost == nil, "delete: no file written after delete")

        // 9. Edge replies.
        await check(scenario: "empty", name: "empty reply notice") { $0.messages.last?.notices.contains(.emptyReply) == true }
        await check(scenario: "html", name: "html error classified") { $0.messages.last?.errorInfo?.kind == .html }
        await check(scenario: "midstream", name: "error after output keeps text") { c in
            c.messages.contains { $0.text == "Partial answer" } && c.messages.last?.errorInfo != nil
        }
        await check(scenario: "notools", name: "tools disabled notice") { c in
            c.messages.contains { $0.notices.contains(.toolsDisabled) } && c.messages.last?.text == "Plain answer without tools."
        }
        await check(scenario: "deepseek", name: "deepseek two tool rounds") { c in
            c.messages.last?.text == "Disk is fine." && c.messages.allSatisfy { $0.errorInfo == nil }
        }
        // 10. Everything with content is on disk after a flush (what quitting does).
        await store.flush()
        let rows = await AIChatPersistence(directory: outDir.appendingPathComponent("chats")).loadIndex()
        let expected = store.sessions.values.filter(\.hasContent).count
        expect(rows.count == expected && !store.hasUnsavedChanges, "flush saves every chat", "\(rows.count) vs \(expected)")
        finish()
    }

    func check(scenario: String, name: String, _ ok: (AIChatSessionState) -> Bool) async {
        use(scenario)
        let sc = scope(scenario)
        app.ai.send("test \(scenario)", scope: sc)
        guard let c = session(sc) else { return expect(false, name, "no session") }
        _ = await waitFor(15) { !c.isRunning }
        let summary = c.messages.map { "\($0.role.rawValue):\($0.text.prefix(30))\($0.errorInfo.map { " ERR " + $0.message.prefix(60) } ?? "")" }
        expect(ok(c), name, summary.joined(separator: " | "))
    }

    func finish() {
        log(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        try? lines.joined(separator: "\n").write(to: outDir.appendingPathComponent("chat-selftest.txt"), atomically: true, encoding: .utf8)
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
