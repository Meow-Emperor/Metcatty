// Metcatty — GPL-3.0-or-later.
// Debug-only end-to-end self test of AI command execution through the real
// terminal pipeline (TerminalSession + SwiftTerm + LocalProcess / Citadel PTY,
// display filter, readiness snapshot, charset decoder). No model is involved.
//
//   METCATTY_AI_SELFTEST=<new output dir> [METCATTY_AI_SELFTEST_SSH=<port>:<user>:<key path>] Metcatty
//
// Runs without any window and without touching the user's vault, sessions or
// connection log (separate in-memory stores); exits with 0 when every check passed.
#if DEBUG
import AppKit
import Foundation
import MetcattyCore

@MainActor
final class AIExecSelfTest: SSHInteraction {
    let outDir: URL
    var lines: [String] = []
    var failures = 0
    let settings = AppSettings()
    let vault: VaultStore

    init(outDir: URL) {
        self.outDir = outDir
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        vault = VaultStore(fileURL: outDir.appendingPathComponent("selftest-vault.json"), secrets: InMemorySecretStore())
    }

    // SSHInteraction: trust the throw-away test server, never ask for secrets.
    func confirmHostKey(_ check: HostKeyCheck) async -> Bool { true }
    func askPassword(host: String, username: String) async -> String? { nil }
    func answerKeyboardInteractive(_ challenge: KeyboardInteractiveChallenge) async -> [String]? { nil }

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
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    func screen(_ s: TerminalSession) -> String { s.readContext(range: "tail", startLine: nil, maxLines: 200)?.content ?? "" }

    func run() async {
        log("AI exec self test — \(Date())")
        await local()
        if let spec = ProcessInfo.processInfo.environment["METCATTY_AI_SELFTEST_SSH"] {
            await ssh(spec: spec)
        } else {
            log("(SSH part skipped: METCATTY_AI_SELFTEST_SSH not set)")
        }
        fallbackLocal()
        log(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        try? lines.joined(separator: "\n").write(to: outDir.appendingPathComponent("selftest.txt"), atomically: true, encoding: .utf8)
        exit(failures == 0 ? 0 : 1)
    }

    /// The shared battery, run on a connected terminal session.
    func battery(_ s: TerminalSession, label: String) async {
        let runner = PTYCommandRunner()
        func exec(_ cmd: String) async -> TerminalExecResult {
            await runner.execute(cmd, in: s, beforeSend: { true }, onSent: {})
        }
        var r = await exec("echo hello; printf 'x\\ny\\n'")
        expect(r.error == nil && r.exitCode == 0 && r.stdout == "hello\nx\ny", "\(label): basic output and exit code",
               "\(r.exitCode ?? -1) \(r.error ?? "") \(r.stdout.debugDescription)")
        _ = await waitFor(2) { ShellReadiness.observe(s.readinessInput()) != .unknown }
        let shown = screen(s)
        expect(!shown.contains("__MCAT_") && !shown.contains("PAGER=cat"), "\(label): wrapper and markers hidden on screen", shown)
        expect(shown.contains("echo hello; printf 'x\\ny\\n'") && shown.contains("hello"), "\(label): screen shows the command and its output", shown)

        r = await exec("echo out; exit 7")
        expect(r.exitCode == 7 && r.stdout == "out" && r.error == nil, "\(label): non-zero exit code; exit only ends the subshell",
               "\(r.exitCode ?? -1) \(r.stdout.debugDescription)")
        r = await exec("echo still-alive")
        expect(r.stdout == "still-alive", "\(label): shell alive after exit", r.stdout)

        r = await exec("echo " + String(repeating: "q", count: 1500))
        expect(r.stdout == String(repeating: "q", count: 1500), "\(label): long command (paced input)", "\(r.stdout.count) chars \(r.error ?? "")")

        r = await exec("for i in 1 2 3; do\n  echo \"n=$i\"\ndone")
        expect(r.stdout == "n=1\nn=2\nn=3", "\(label): multi-line command", r.stdout.debugDescription)

        let bgStart = Date()
        r = await exec("sleep 60 >/dev/null 2>&1 & echo started")
        expect(r.stdout == "started" && r.exitCode == 0 && Date().timeIntervalSince(bgStart) < 5,
               "\(label): background job does not block", "\(r.stdout.debugDescription) \(Date().timeIntervalSince(bgStart))s")

        // Cancellation: ^C reaches the command, result within 1 s of the cancel.
        let task = Task { @MainActor in await exec("sleep 30") }
        try? await Task.sleep(for: .milliseconds(800))
        let cancelAt = Date()
        task.cancel()
        r = await task.value
        let cancelDelay = Date().timeIntervalSince(cancelAt)
        expect(r.cancelled && r.exitCode == 130 && cancelDelay < 1, "\(label): cancel within 1 s (^C)",
               "cancelled=\(r.cancelled) rc=\(r.exitCode ?? -1) \(String(format: "%.2f", cancelDelay))s \(r.error ?? "")")
        r = await exec("echo after-cancel")
        expect(r.stdout == "after-cancel", "\(label): usable after cancel", "\(r.stdout.debugDescription) \(r.error ?? "")")

        // No-output timeout.
        runner.inactivityTimeout = 1.5
        r = await exec("sleep 5")
        runner.inactivityTimeout = 60
        expect(r.timedOut && r.error?.hasPrefix("Command timed out after 1s without output") == true, "\(label): no-output timeout sends ^C",
               "\(r.timedOut) \(r.error ?? "")")
        r = await exec("echo after-timeout")
        expect(r.stdout == "after-timeout", "\(label): usable after timeout", "\(r.stdout.debugDescription) \(r.error ?? "")")

        // One command at a time per terminal.
        let first = Task { @MainActor in await exec("sleep 1; echo first") }
        try? await Task.sleep(for: .milliseconds(300))
        let second = await exec("echo second")
        let firstResult = await first.value
        expect(second.code == "SESSION_BUSY" && firstResult.stdout == "first", "\(label): second command refused while busy",
               "\(second.code ?? "nil") \(firstResult.stdout.debugDescription)")

        // Half-typed input: the prompt is not idle, nothing is typed.
        s.deliverInput(ArraySlice(Array("partial".utf8)))
        try? await Task.sleep(for: .milliseconds(300))
        runner.promptWait = 1
        r = await exec("echo should-not-run")
        runner.promptWait = 30
        expect(r.code == "SHELL_READINESS_UNKNOWN" && r.notSent, "\(label): half-typed input → SHELL_READINESS_UNKNOWN",
               "\(r.code ?? "nil") \(r.stdout.debugDescription)")
        s.deliverInput([0x15][...])  // ^U
        _ = await waitFor(2) { if case .ready = ShellReadiness.observe(s.readinessInput()) { return true }; return false }
        r = await exec("echo cleared")
        expect(r.stdout == "cleared", "\(label): ready again after ^U", "\(r.stdout.debugDescription) \(r.error ?? "")")

        // terminal_read_context does not touch the selection (D-17).
        let ctx = s.readContext(range: "tail", startLine: nil, maxLines: 5)
        expect(ctx != nil && ctx!.returnedLines <= 5 && s.terminalView.selectionActive == false, "\(label): read context without selecting")
        try? screen(s).write(to: outDir.appendingPathComponent("screen-\(label).txt"), atomically: true, encoding: .utf8)
    }

    func local() async {
        // Own ZDOTDIR so the test never writes to the user's zsh history.
        let zdot = outDir.appendingPathComponent("zdotdir")
        try? FileManager.default.createDirectory(at: zdot, withIntermediateDirectories: true)
        try? "HISTFILE=\(zdot.path)/zsh_history\n".write(to: zdot.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        setenv("ZDOTDIR", zdot.path, 1)
        var host = Host(label: "selftest-local", hostname: "localhost", protocol: .local)
        host.localShell = "/bin/zsh"
        let s = LocalSession(host: host, settings: settings, appearance: settings.appearance(for: nil))
        s.start()
        let ready = await waitFor(15) { if case .ready = ShellReadiness.observe(s.readinessInput()) { return true }; return false }
        expect(ready, "local: zsh prompt recognised", s.readinessInput().lines.last ?? "")
        if ready { await battery(s, label: "local") }
        s.close()
    }

    func ssh(spec: String) async {
        let parts = spec.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, let port = Int(parts[0]) else { log("✘ bad METCATTY_AI_SELFTEST_SSH"); failures += 1; return }
        let connector = SSHConnector(vault: vault, interaction: self)
        for charset in [nil, "GBK"] as [String?] {
            var host = Host(label: "selftest-ssh\(charset.map { "-" + $0 } ?? "")", hostname: "127.0.0.1", port: port, username: parts[1])
            host.identityFilePaths = [parts[2]]
            host.useSshAgent = false
            host.charset = charset
            let s = SSHSession(host: host, connector: connector, settings: settings, appearance: settings.appearance(for: host), logs: nil)
            s.start()
            let label = charset == nil ? "ssh" : "ssh-gbk"
            let ready = await waitFor(20) { if case .ready = ShellReadiness.observe(s.readinessInput()) { return true }; return false }
            expect(ready, "\(label): connected and prompt recognised", "\(s.status) \(s.readinessInput().lines.last ?? "")")
            guard ready else { s.close(); continue }
            if charset == nil {
                await battery(s, label: label)
                await sshFallback(s)
            } else {
                let runner = PTYCommandRunner()
                let r = await runner.execute("printf '\\304\\343\\272\\303 \\312\\300\\275\\347\\n'", in: s, beforeSend: { true }, onSent: {})
                expect(r.stdout == "你好 世界" && r.exitCode == 0, "ssh-gbk: GBK output decoded before parsing", r.stdout.debugDescription)
                _ = await waitFor(1) { false }
                expect(screen(s).contains("你好 世界") && !screen(s).contains("__MCAT_"), "ssh-gbk: screen shows decoded text", screen(s))
            }
            s.close()
        }
    }

    func sshFallback(_ s: SSHSession) async {
        var r = await s.executeFallback("echo fb; echo err >&2; exit 3", timeout: 10)
        expect(r.stdout == "fb" && r.stderr == "err" && r.exitCode == 3 && r.error == nil, "ssh fallback: stdout/stderr apart, exit 3",
               "\(r.stdout.debugDescription) \(r.stderr.debugDescription) \(r.exitCode ?? -1) \(r.error ?? "")")
        let t0 = Date()
        r = await s.executeFallback("sleep 5", timeout: 1)
        expect(r.timedOut && Date().timeIntervalSince(t0) < 3, "ssh fallback: no-output timeout closes the channel",
               "\(r.timedOut) \(Date().timeIntervalSince(t0))s")
        let task = Task { @MainActor in await s.executeFallback("sleep 20", timeout: 30) }
        try? await Task.sleep(for: .milliseconds(500))
        let c0 = Date()
        task.cancel()
        r = await task.value
        expect(r.cancelled && Date().timeIntervalSince(c0) < 1.5, "ssh fallback: cancel closes the channel",
               "\(r.cancelled) \(Date().timeIntervalSince(c0))s \(r.error ?? "")")
        r = await s.executeFallback("echo ok", timeout: 10)
        expect(r.stdout == "ok" && r.exitCode == 0, "ssh fallback: connection still usable", r.stdout.debugDescription)
    }

    func fallbackLocal() {
        let flag = CancelFlag()
        var t0 = Date()
        var o = LocalFallbackExec.run(shell: "/bin/zsh", command: "sleep 60 >/dev/null 2>&1 & echo bg", cwd: NSHomeDirectory(),
                                      timeout: 10, limit: LocalFallbackExec.outputLimit, cancel: flag)
        var r = o.result(charset: nil)
        expect(r.stdout == "bg" && r.exitCode == 0 && Date().timeIntervalSince(t0) < 2, "local fallback: background child does not block",
               "\(r.stdout.debugDescription) \(Date().timeIntervalSince(t0))s")
        t0 = Date()
        o = LocalFallbackExec.run(shell: "/bin/zsh", command: "echo e >&2; exit 4", cwd: "/definitely/missing", timeout: 10,
                                  limit: LocalFallbackExec.outputLimit, cancel: flag)
        r = o.result(charset: nil)
        expect(r.stderr == "e" && r.exitCode == 4, "local fallback: stderr apart, exit code", "\(r.stderr.debugDescription) \(r.exitCode ?? -1)")
        t0 = Date()
        o = LocalFallbackExec.run(shell: "/bin/zsh", command: "sleep 10", cwd: NSHomeDirectory(), timeout: 1,
                                  limit: LocalFallbackExec.outputLimit, cancel: flag)
        r = o.result(charset: nil)
        expect(r.timedOut && Date().timeIntervalSince(t0) < 4, "local fallback: timeout kills the process group",
               "\(r.timedOut) \(Date().timeIntervalSince(t0))s")
        o = LocalFallbackExec.run(shell: "/bin/zsh", command: "kill -TERM $$", cwd: NSHomeDirectory(), timeout: 5,
                                  limit: LocalFallbackExec.outputLimit, cancel: flag)
        r = o.result(charset: nil)
        expect(r.exitCode == nil && r.error?.contains("signal 15") == true, "local fallback: signal is not an exit code",
               "\(r.exitCode ?? -1) \(r.error ?? "")")
    }
}

enum AIExecSelfTestLauncher {
    /// Starts the self test when the environment asks for it; returns false otherwise.
    @MainActor
    static func runIfRequested() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["METCATTY_AI_CHAT_SELFTEST"], !dir.isEmpty, let endpoint = env["METCATTY_AI_CHAT_ENDPOINT"] {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let test = AIChatSelfTest(outDir: URL(fileURLWithPath: dir), endpoint: endpoint)
            Task { @MainActor in await test.run() }
            app.run()
            return true
        }
        if let dir = env["METCATTY_LAYOUT_SELFTEST"], !dir.isEmpty {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let test = LayoutSelfTest(outDir: URL(fileURLWithPath: dir))
            Task { @MainActor in await test.run() }
            app.run()
            return true
        }
        if let dir = env["METCATTY_SFTP_SELFTEST"], !dir.isEmpty, let ssh = env["METCATTY_SFTP_SELFTEST_SSH"] {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let test = SFTPSendSelfTest(outDir: URL(fileURLWithPath: dir), spec: ssh)
            Task { @MainActor in await test.run() }
            app.run()
            return true
        }
        if let dir = env["METCATTY_UPDATE_SELFTEST"], !dir.isEmpty {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let test = UpdateSelfTest(outDir: URL(fileURLWithPath: dir), server: env["METCATTY_UPDATE_SELFTEST_SERVER"].flatMap(URL.init(string:)))
            Task { @MainActor in await test.run() }
            app.run()
            return true
        }
        guard let dir = env["METCATTY_AI_SELFTEST"], !dir.isEmpty else { return false }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let test = AIExecSelfTest(outDir: URL(fileURLWithPath: dir))
        Task { @MainActor in await test.run() }
        app.run()
        return true
    }
}
#endif
