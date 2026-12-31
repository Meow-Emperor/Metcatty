// Metcatty — GPL-3.0-or-later.
// Debug-only self test of "Copy to Session/Host" against a real sshd:
//
//   METCATTY_SFTP_SELFTEST=<new output dir> METCATTY_SFTP_SELFTEST_SSH=<port>:<user>:<key path> Metcatty
//
// (scripts/sftp-send-selftest.sh starts a throw-away sshd and runs this.) Two
// vault hosts point at the same server; "machines" are folders under the
// output dir. No window is opened and the user's vault is not touched.
#if DEBUG
import AppKit
import Foundation
import MetcattyCore

@MainActor
final class SFTPSendSelfTest {
    let outDir: URL
    let spec: String
    var failures = 0
    let app: AppModel

    init(outDir: URL, spec: String) {
        // The server reports resolved paths (/tmp → /private/tmp).
        self.outDir = URL(fileURLWithPath: outDir.path.hasPrefix("/tmp/") ? "/private" + outDir.path : outDir.path)
        self.spec = spec
        let vault = VaultStore(fileURL: outDir.appendingPathComponent("selftest-vault.json"), secrets: InMemorySecretStore())
        let defaults = UserDefaults(suiteName: "app.metcatty.selftest.\(UUID().uuidString)") ?? .standard
        app = AppModel(vault: vault, aiStorage: .init(defaults: defaults, persistSettings: false,
                                                      chatDirectory: outDir.appendingPathComponent("chats")))
    }

    func expect(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if !ok { failures += 1 }
        print("\(ok ? "✔" : "✘") \(name)\(ok ? "" : " — \(detail())")")
        fflush(stdout)
    }

    func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func path(_ rel: String) -> String { outDir.appendingPathComponent(rel).path }

    func write(_ rel: String, _ data: Data, mode: Int = 0o644) {
        let url = outDir.appendingPathComponent(rel)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        chmod(rel, mode)
    }

    func chmod(_ rel: String, _ mode: Int) {
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path(rel))
    }

    func mode(_ rel: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path(rel)))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func same(_ a: String, _ b: String) -> Bool {
        guard let x = FileManager.default.contents(atPath: path(a)) else { return false }
        return x == FileManager.default.contents(atPath: path(b))
    }

    /// This app's TCP connections to the test server (scp has its own).
    func connections(_ port: Int) -> Int {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-a", "-p", String(getpid()), "-iTCP:\(port)", "-sTCP:ESTABLISHED"]
        p.standardOutput = pipe
        try? p.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").dropFirst().count
    }

    /// Processes whose command line contains `text`.
    func processes(_ text: String) -> Int {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axww", "-o", "command"]
        p.standardOutput = pipe
        try? p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return out.split(separator: "\n").filter { $0.contains(text) }.count
    }

    /// Stands in for ssh on the source server: asks like OpenSSH, accepts one
    /// password, then hands over to the real ssh with a key.
    func fakeSSH(_ name: String, fingerprint: String, key: String) -> String {
        write(name, Data("""
        #!/bin/sh
        exec 3<>/dev/tty
        printf "The authenticity of host 'h' can't be established.\\nED25519 key fingerprint is SHA256:\(fingerprint).\\nAre you sure you want to continue connecting (yes/no/[fingerprint])? " >&3
        read a <&3
        [ "$a" = yes ] || exit 255
        stty -echo <&3
        printf "me@h's password: " >&3
        read p <&3
        stty echo <&3
        printf "\\n" >&3
        [ "$p" = 'pa ss$1' ] || { echo "me@h: Permission denied (password)." >&2; exit 255; }
        exec /usr/bin/ssh -i '\(key)' -o IdentitiesOnly=yes -o StrictHostKeyChecking=no "$@"

        """.utf8), mode: 0o755)
        return path(name)
    }

    func idle() async -> Bool { await waitFor(60) { !self.app.transfers.items.isEmpty && self.app.transfers.activeCount == 0 } }

    func titles(_ menu: [FileMenuItem]) -> [String] {
        menu.map { item in
            switch item {
            case .item(let t, _, _): t
            case .header(let t): "# " + t
            case .submenu(let t, _): t + " ▸"
            case .separator: "-"
            }
        }
    }

    func run() async {
        await scenarios()
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    func scenarios() async {
        let parts = spec.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, let port = Int(parts[0]) else { expect(false, "METCATTY_SFTP_SELFTEST_SSH"); return }
        func host(_ label: String) -> Host {
            var h = Host(label: label, hostname: "127.0.0.1", port: port, username: parts[1])
            h.identityFilePaths = [parts[2]]
            h.useSshAgent = false
            return h
        }
        let a = host("A"), b = host("B")
        app.vault.upsert(a)
        app.vault.upsert(b)
        // Trust the throw-away server.
        let trust = Task { while !Task.isCancelled { if app.hostKeyPrompt != nil { app.resolveHostKey(true) }; try? await Task.sleep(for: .milliseconds(20)) } }
        defer { trust.cancel() }

        var big = Data(count: 20_000_003)
        big.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        write("a/run.sh", Data("#!/bin/sh\necho hi\n".utf8), mode: 0o755)
        write("a/id_key", Data("secret".utf8), mode: 0o600)
        write("a/empty", Data())
        write("a/tree/sub dir/文件 'q'.bin", big, mode: 0o640)
        write("a/tree/private/x", Data("x".utf8), mode: 0o600)
        chmod("a/tree/private", 0o700)
        for d in ["b/one", "b/two", "b/ro"] { try? FileManager.default.createDirectory(atPath: path(d), withIntermediateDirectories: true) }

        let pane = FilePaneModel(transfers: app.transfers)
        pane.connect(a, connector: app.connector)
        guard await waitFor(20, { pane.isConnected && !pane.homePath.isEmpty && !pane.loading }) else { expect(false, "connect A", "\(pane.status)"); return }
        await pane.open(path("a"))
        let entry = { (n: String) in pane.entries.first { $0.name == n }! }
        expect(pane.entries.count == 4, "A listed", "\(pane.entries.map(\.name)) \(pane.error ?? "")")

        // Menu without sessions: hosts only, the source machine left out.
        var request: SendRequest?
        var menu = app.sendMenu(for: [entry("run.sh")], in: pane) { request = $0 }
        expect(menu.count == 2 && titles(menu)[1].hasPrefix("B "), "menu: hosts without the source", "\(titles(menu))")
        if case .item(_, _, let action) = menu[1] { action() }
        expect(request?.host.id == b.id && request?.folders == ["~", path("a")], "menu: home folder first, then the source folder", "\(request?.folders ?? [])")

        // Host without a session: own connection, closed afterwards.
        // The "source server" logs in to the target with this key.
        let withKey = ["-i", parts[2], "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none"]
        ScpSender.extraOptions = withKey
        let base = connections(port)
        var began = Date()
        app.send(pane.entries, from: pane, to: b, folder: path("b/one"))
        expect(pane.busy != nil, "pane shows that it is connecting")
        var done = await idle()
        expect(done && app.transfers.items.count == 4 && app.transfers.items.allSatisfy { $0.state == .done }, "files and folder copied",
               "\(app.transfers.items.map { "\($0.name) \($0.state)" }) \(pane.error ?? "")")
        print("  scp: \(Date().timeIntervalSince(began)) s")
        expect(app.transfers.items.allSatisfy { $0.route == "scp" }, "sent by scp on the source server", "\(app.transfers.items.map(\.route))")
        expect(["run.sh", "id_key", "empty", "tree/sub dir/文件 'q'.bin", "tree/private/x"].allSatisfy { same("a/" + $0, "b/one/" + $0) }, "contents identical")
        let modes = ["run.sh", "id_key", "empty", "tree/sub dir/文件 'q'.bin", "tree/private/x", "tree/private"].map { mode("b/one/" + $0) }
        expect(modes == [0o755, 0o600, 0o644, 0o640, 0o600, 0o700], "permission bits kept", "\(modes.map { String($0, radix: 8) })")
        expect(app.transfers.items.first?.targetDir == "B:" + path("b/one") && pane.busy == nil, "queue row names the host", app.transfers.items.first?.targetDir ?? "")
        expect(await waitFor(5) { self.connections(port) == base }, "temporary connection closed", "\(connections(port)) / \(base)")

        // Open session on B: listed with its folder, its connection is shared.
        let session = SSHSession(host: b, connector: app.connector, settings: app.settings, appearance: app.settings.appearance(for: b), logs: nil)
        app.tabs.append(WorkspaceTab(session: session))
        session.start()
        expect(await waitFor(20) { session.status == .connected }, "session B connected", "\(session.status)")
        session.currentDirectory = "file://b" + path("b/two")
        menu = app.sendMenu(for: [entry("run.sh")], in: pane) { request = $0 }
        expect(menu.count == 4 && titles(menu)[1].hasSuffix(path("b/two")), "menu: session with its folder", "\(titles(menu))")
        if case .item(_, _, let action) = menu[1] { action() }
        expect(request?.folders.first == path("b/two"), "menu: session folder pre-filled", "\(request?.folders ?? [])")
        app.transfers.clearFinished()
        let shared = connections(port)
        var peak = 0
        app.send([entry("tree")], from: pane, to: b, folder: path("b/two"))
        done = await waitFor(60) { peak = max(peak, self.connections(port)); return !self.app.transfers.items.isEmpty && self.app.transfers.activeCount == 0 }
        expect(done && same("a/tree/sub dir/文件 'q'.bin", "b/two/tree/sub dir/文件 'q'.bin") && peak == shared, "session connection reused", "\(peak) / \(shared)")
        try? await Task.sleep(for: .milliseconds(300))
        expect(session.status == .connected && session.connection?.client.isConnected == true, "session still connected afterwards")

        // Relative folder starts at the home folder.
        app.transfers.clearFinished()
        let up = NSHomeDirectory().split(separator: "/").map { _ in ".." }.joined(separator: "/")
        app.send([entry("run.sh")], from: pane, to: b, folder: up + path("b/two"))
        done = await idle()
        expect(done && same("a/run.sh", "b/two/run.sh"), "relative folder", pane.error ?? "")

        // Conflict: replace.
        app.transfers.clearFinished()
        write("b/two/run.sh", Data("old".utf8))
        app.send([entry("run.sh")], from: pane, to: b, folder: path("b/two"))
        let asked = await waitFor(10) { app.transfers.conflict != nil }
        app.transfers.conflict?.resume(.replace, false)
        done = await idle()
        expect(asked && done && same("a/run.sh", "b/two/run.sh"), "conflict dialog, replace")

        // Merge keeps the mode of existing files.
        app.transfers.clearFinished()
        chmod("b/two/tree/private/x", 0o644)
        app.send([entry("tree")], from: pane, to: b, folder: path("b/two"))
        _ = await waitFor(10) { app.transfers.conflict != nil }
        app.transfers.conflict?.resume(.merge, false)
        done = await idle()
        expect(done && app.transfers.items.first?.state == .done && mode("b/two/tree/private/x") == 0o644, "merge keeps existing modes",
               String(mode("b/two/tree/private/x"), radix: 8))

        // Missing folder: reported, nothing queued.
        app.transfers.clearFinished()
        app.send([entry("run.sh")], from: pane, to: b, folder: path("b/missing"))
        expect(await waitFor(10) { pane.error != nil } && app.transfers.items.isEmpty && pane.busy == nil
               && pane.error?.hasPrefix("B: The destination folder") == true, "missing folder reported", pane.error ?? "")

        // A and B are the same machine: copying onto itself must never reach
        // the conflict dialog ("Replace" would delete the source first).
        for name in ["run.sh", "tree"] {
            app.transfers.clearFinished()
            app.send([entry(name)], from: pane, to: b, folder: path("a"))
            _ = await waitFor(10) { app.transfers.conflict != nil || (!app.transfers.items.isEmpty && app.transfers.activeCount == 0) }
            var refused = false
            if app.transfers.conflict == nil, case .failed? = app.transfers.items.first?.state { refused = true }
            app.transfers.conflict?.resume(.stop, false)
            _ = await idle()
            expect(refused, "same item through another host entry refused: \(name)", "\(app.transfers.items.map(\.state))")
        }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: path("a")))?.sorted() ?? []
        expect(left == ["empty", "id_key", "run.sh", "tree"] && same("a/run.sh", "b/one/run.sh"), "source untouched, no probe file left", "\(left)")
        app.transfers.clearFinished()

        // Failure, then Retry on a new channel after the first one was closed.
        chmod("b/ro", 0o555)
        app.send([entry("run.sh")], from: pane, to: b, folder: path("b/ro"))
        done = await idle()
        var failed = false
        if case .failed(let m)? = app.transfers.items.first?.state { failed = true; print("  \(m)") }
        expect(done && failed, "unwritable folder fails")
        chmod("b/ro", 0o755)
        try? await Task.sleep(for: .milliseconds(300))
        app.transfers.items.first?.restart?()
        expect(await waitFor(20) { app.transfers.items.count == 1 && app.transfers.items[0].state == .done } && same("a/run.sh", "b/ro/run.sh"),
               "retry connects again", "\(app.transfers.items.map(\.state))")

        // Local pane → host.
        app.transfers.clearFinished()
        let local = FilePaneModel(transfers: app.transfers)
        local.showLocal()
        await local.open(path("a"))
        app.send(local.entries.filter { $0.name == "id_key" }, from: local, to: a, folder: path("b"))
        done = await idle()
        expect(done && same("a/id_key", "b/id_key") && mode("b/id_key") == 0o600, "local file to host", "\(app.transfers.items.map(\.state)) \(local.error ?? "")")

        // No accepted key, no password: streamed through this Mac, reason shown.
        app.transfers.clearFinished()
        ScpSender.extraOptions = ["-i", "/dev/null", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none"]
        try? FileManager.default.createDirectory(atPath: path("b/three"), withIntermediateDirectories: true)
        began = Date()
        app.send(pane.entries, from: pane, to: b, folder: path("b/three"))
        done = await idle()
        print("  through this Mac: \(Date().timeIntervalSince(began)) s — \(app.transfers.items.first?.route ?? "")")
        expect(done && app.transfers.items.allSatisfy { $0.state == .done && $0.route != "scp" && $0.route != nil }
               && same("a/tree/sub dir/文件 'q'.bin", "b/three/tree/sub dir/文件 'q'.bin"), "falls back when the source cannot log in",
               "\(app.transfers.items.map { "\($0.state) \($0.route ?? "")" })")

        // Host key and password questions.
        let known = app.vault.knownHost(hostname: b.hostname, port: port).first?.fingerprint ?? ""
        try? app.vault.secrets.set("pa ss$1", for: .hostPassword(hostId: b.id))
        for (name, print, direct) in [("ssh-ok", known, true), ("ssh-other", String(repeating: "x", count: 43), false)] {
            app.transfers.clearFinished()
            ScpSender.extraOptions = ["-S", fakeSSH(name, fingerprint: print, key: parts[2])]
            try? FileManager.default.createDirectory(atPath: path("b/" + name), withIntermediateDirectories: true)
            app.send([entry("run.sh")], from: pane, to: b, folder: path("b/" + name))
            done = await idle()
            let route = app.transfers.items.first?.route ?? ""
            expect(done && same("a/run.sh", "b/\(name)/run.sh") && (route == "scp") == direct,
                   direct ? "saved password given to a verified host" : "other host key: no password, no scp", "\(app.transfers.items.map(\.state)) \(route)")
        }

        // Characters a shell would change.
        app.transfers.clearFinished()
        ScpSender.extraOptions = withKey
        let odd = "b/it's $HOME; `x` *"
        try? FileManager.default.createDirectory(atPath: path(odd), withIntermediateDirectories: true)
        app.send([entry("tree")], from: pane, to: b, folder: path(odd))
        done = await idle()
        expect(done && app.transfers.items.first?.route == "scp" && same("a/tree/sub dir/文件 'q'.bin", odd + "/tree/sub dir/文件 'q'.bin"),
               "special characters in the folder", "\(app.transfers.items.map { "\($0.state) \($0.route ?? "")" })")

        // Progress, then Cancel ends scp on the server.
        app.transfers.clearFinished()
        ScpSender.extraOptions = withKey + ["-l", "16000"]
        try? FileManager.default.createDirectory(atPath: path("b/cancel"), withIntermediateDirectories: true)
        app.send([entry("tree")], from: pane, to: b, folder: path("b/cancel"))
        let moving = await waitFor(15) { (app.transfers.items.first?.transferred ?? 0) > 1_000_000 }
        let row = app.transfers.items.first
        expect(moving && row?.state == .running && row?.total == 20_000_004 && (row?.speed ?? 0) > 0, "progress shown",
               "\(row?.transferred ?? 0) / \(row?.total ?? 0) \(row?.speed ?? 0)")
        let before = processes(path("b/cancel"))
        row?.task?.cancel()
        let ended = await waitFor(10) { self.processes(self.path("b/cancel")) == 0 }
        expect(before > 0 && ended && row?.state == .cancelled, "cancel ends scp", "\(before) → \(processes(path("b/cancel"))) \(String(describing: row?.state))")
        ScpSender.extraOptions = withKey

        // Folder with a link to a folder: followed, as scp does.
        app.transfers.clearFinished()
        write("a/links/real/f", Data("f".utf8))
        try? FileManager.default.createSymbolicLink(atPath: path("a/links/current"), withDestinationPath: "real")
        await pane.open(path("a"))
        app.send([entry("links")], from: pane, to: b, folder: path("b/one"))
        _ = await idle()
        expect(same("a/links/real/f", "b/one/links/current/f"), "folder containing a link to a folder", "\(app.transfers.items.map(\.state))")

        session.close()
        pane.detach()
    }
}
#endif
