// Metcatty — GPL-3.0-or-later.
// Debug-only end-to-end test of the updater (scripts/update-selftest.sh): the
// real controller, downloads, disk images and helper script, with small
// stand-in apps in a temporary folder and a local release server.
//
//   METCATTY_UPDATE_SELFTEST=<dir> METCATTY_UPDATE_SELFTEST_SERVER=http://127.0.0.1:<port> Metcatty
//   METCATTY_UPDATE_SELFTEST=<dir> Metcatty        # only reads the releases on GitHub
//
// No window is shown, no app is started, and neither the installed Metcatty
// nor its settings are touched. Pictures of the update window go to <dir>.
#if DEBUG
import AppKit
import Foundation
import MetcattyCore
import SwiftUI

@MainActor
final class UpdateSelfTest {
    let outDir: URL
    let server: URL?
    let defaults = UserDefaults(suiteName: "app.metcatty.selftest.update")!
    let fm = FileManager.default
    var failures = 0
    let architecture = AppBuild.architecture

    init(outDir: URL, server: URL?) {
        self.outDir = outDir
        self.server = server
    }

    func expect(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if !ok { failures += 1 }
        print("\(ok ? "✔" : "✘") \(name)\(ok ? "" : " — \(detail())")")
        fflush(stdout)
    }

    func waitFor(_ seconds: TimeInterval = 20, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func run() async {
        guard let server else {
            await github()
            print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
        await checks(server)
        await rejected(server)
        await cancelled(server)
        await obstacles(server)
        await helper(server)
        await pictures(server)
        await restart(server)
        print("\(failures) FAILED")
        exit(1)
    }

    // MARK: Fixtures

    func controller(_ server: URL, _ scenario: String, name: String? = nil, official: Bool = true) throws -> UpdateController {
        let folder = outDir.appendingPathComponent("installed-\(name ?? scenario)", isDirectory: true)
        let app = folder.appendingPathComponent("Metcatty.app", isDirectory: true)
        if !fm.fileExists(atPath: app.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.copyItem(at: outDir.appendingPathComponent("old/Metcatty.app"), to: app)
        }
        defaults.removePersistentDomain(forName: "app.metcatty.selftest.update")
        let base = server.appendingPathComponent(scenario)
        let c = UpdateController(
            settings: AppSettings(defaults: defaults), build: build(app, official: official),
            source: ReleaseSource(latestURL: base.appendingPathComponent("latest"), downloadBase: base.appendingPathComponent("download"),
                                  pageURL: base.appendingPathComponent("releases")),
            architecture: architecture, defaults: defaults)
        c.client.retryDelay = .milliseconds(50)
        c.activity = { .init(sessions: 1) }
        return c
    }

    func build(_ app: URL, official: Bool = true) -> AppBuild {
        var info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        info["MetcattyOfficialBuild"] = official
        return AppBuild(app: app, info: info)
    }

    func version(_ app: URL) -> String { build(app).version?.description ?? "none" }

    func siblings(_ c: UpdateController) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: c.build.app.deletingLastPathComponent().path)) ?? []).sorted()
    }

    func untouched(_ c: UpdateController) -> Bool { siblings(c) == ["Metcatty.app"] && version(c.build.app) == "0.1.0" }

    func settled(_ c: UpdateController) async -> UpdateController.Phase {
        _ = await waitFor(60) {
            switch c.phase {
            case .checking, .downloading, .preparing: false
            default: true
            }
        }
        return c.phase
    }

    /// Checks and downloads until the new version is ready or something failed.
    func prepared(_ server: URL, _ scenario: String, name: String? = nil) async -> UpdateController {
        let c = try! controller(server, scenario, name: name)
        c.check()
        guard await settled(c) == .available else { return c }
        c.downloadAndInstall()
        _ = await settled(c)
        return c
    }

    func failure(_ error: UpdateError) -> UpdateController.Phase { .failed(error.localizedDescription) }

    // MARK: Checking

    func checks(_ server: URL) async {
        var c = try! controller(server, "good", name: "checks")
        var shown = 0
        c.showWindow = { shown += 1 }
        let answered = await c.checkQuietly()
        expect(answered && c.phase == .available && c.release?.version.description == "0.2.0-beta.1" && shown == 0,
               "automatic check finds the update without a window", "\(c.phase)")
        c.skip()
        await c.checkQuietly()
        expect(c.phase == .idle && c.settings.skippedUpdate == "0.2.0-beta.1", "skipped version is not offered again", "\(c.phase)")
        c.check()
        expect(await settled(c) == .available && shown == 1, "manual check offers a skipped version", "\(c.phase)")

        // A failed or abandoned check doesn't forget the update found before.
        let working = c.client
        c.client = UpdateClient(source: ReleaseSource(latestURL: server.appendingPathComponent("missing/latest"), downloadBase: server, pageURL: server))
        c.check()
        _ = await settled(c)
        let failed = c.isFailed
        c.retry()
        expect(failed && c.phase == .checking, "retry after a failed check checks again", "\(c.phase)")
        c.windowClosed()
        expect(c.phase == .available && c.release != nil, "closing the window while checking keeps the update", "\(c.phase)")
        c.client = working

        c = try! controller(server, "good", name: "checks", official: false)
        expect(await c.checkQuietly() == false && c.phase == .idle, "local build: no automatic check")
        c = try! controller(server, "good", name: "checks")
        c.settings.autoCheckUpdates = false
        expect(await c.checkQuietly() == false && c.phase == .idle, "automatic check can be turned off")

        c = try! controller(server, "same", name: "checks")
        c.check()
        expect(await settled(c) == .upToDate && c.settings.lastUpdateCheck != nil, "same version: up to date", "\(c.phase)")
        c.windowClosed()
        expect(c.phase == .idle, "closing the window clears the result")

        for (scenario, error) in [("limited", UpdateError.rateLimited(nil)), ("missing", .http(404)), ("garbage", .badRelease),
                                  ("nochecksum", .noChecksum), ("otherarch", .noPackage), ("evil-address", .untrustedAddress)] {
            c = try! controller(server, scenario, name: "checks")
            c.check()
            let phase = await settled(c)
            expect(phase == failure(error), "check fails: \(scenario)", "\(phase)")
            c = try! controller(server, scenario, name: "checks")
            await c.checkQuietly()
            expect(c.phase == .idle, "automatic check stays silent: \(scenario)", "\(c.phase)")
        }
        c = try! controller(URL(string: "http://127.0.0.1:1")!, "good", name: "checks")
        c.check()
        let phase = await settled(c)
        if case .failed = phase { expect(true, "server unreachable: error shown") } else { expect(false, "server unreachable", "\(phase)") }
    }

    // MARK: Bad downloads

    func rejected(_ server: URL) async {
        var expected: [(String, UpdateError)] = [
            ("badsum", .checksumMismatch), ("toolong", .checksumMismatch), ("evil-redirect", .http(302)), ("notadmg", .badImage),
        ]
        for (scenario, reason) in [
            ("badsignature", "its code signature is broken."), ("otherid", "it is a different app."), ("otherversion", "it has a different version."),
            ("wrongarch", "it is not made for this Mac's processor."), ("newsystem", "it needs macOS 99.0 or later."),
            ("symlink", "it is incomplete."), ("empty", "it is incomplete."),
        ] { expected.append((scenario, .badPackage(reason))) }
        for (scenario, error) in expected {
            let c = await prepared(server, scenario)
            expect(c.phase == failure(error) && untouched(c) && c.staged == nil, "rejected, app untouched: \(scenario)", "\(c.phase) \(siblings(c))")
        }
        for (scenario, name) in [("sums", "checksum from SHA256SUMS.txt"), ("flaky", "dropped connections are retried"),
                                 ("resume", "broken download is continued"), ("expired", "download starts over when it can't be continued")] {
            let c = await prepared(server, scenario)
            expect(c.phase == .ready, name, "\(c.phase)")
            c.willTerminate()
            expect(untouched(c), "quitting without installing leaves nothing behind: \(scenario)", "\(siblings(c))")
        }
    }

    func cancelled(_ server: URL) async {
        let c = try! controller(server, "slow")
        c.check()
        _ = await settled(c)
        c.downloadAndInstall()
        let started = await waitFor { if case .downloading(let f) = c.phase { return f > 0 }; return false }
        c.cancel()
        expect(started && c.phase == .available, "download cancelled", "\(started) \(c.phase)")
        try? await Task.sleep(for: .milliseconds(300))
        expect(c.phase == .available && untouched(c), "nothing left after cancelling", "\(c.phase) \(siblings(c))")

        let p = try! controller(server, "good", name: "cancel-preparing")
        p.check()
        _ = await settled(p)
        p.downloadAndInstall()
        let preparing = await waitFor { p.phase == .preparing }
        p.cancel()
        try? await Task.sleep(for: .seconds(3))
        expect(preparing && p.phase == .available && untouched(p), "cancelled while preparing", "\(preparing) \(p.phase) \(siblings(p))")
    }

    // MARK: Places where the app can't be replaced

    func obstacles(_ server: URL) async {
        let c = try! controller(server, "good", name: "readonly")
        let folder = c.build.app.deletingLastPathComponent()
        chmod(folder.path, 0o555)
        c.check()
        _ = await settled(c)
        c.downloadAndInstall()
        expect(c.obstacle == .notWritable && c.phase == .available, "folder not writable: manual installation", "\(String(describing: c.obstacle)) \(c.phase)")
        chmod(folder.path, 0o755)
        expect(untouched(c), "folder not writable: app untouched")
        let late = await prepared(server, "badsum", name: "late-readonly")
        chmod(late.build.app.deletingLastPathComponent().path, 0o555)
        late.retry()
        expect(late.phase == .available, "retry in a folder that became read-only explains the obstacle", "\(late.phase)")
        chmod(late.build.app.deletingLastPathComponent().path, 0o755)
        expect(UpdateError(CocoaError(.fileWriteOutOfSpace)).localizedDescription.hasPrefix(UpdateError.file("").localizedDescription), "file errors don't blame GitHub")
        expect(UpdateInstaller.obstacle(replacing: outDir.appendingPathComponent("mounted/Metcatty.app")) == .readOnlyVolume, "running from the disk image")
        expect(UpdateInstaller.obstacle(replacing: URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/y/d/Metcatty.app")) == .translocated, "translocated")
        expect(UpdateInstaller.obstacle(replacing: outDir) == .notAnApp, "not an app bundle")
        let other = outDir.appendingPathComponent("installed-readonly/keep")
        try? fm.createDirectory(at: other, withIntermediateDirectories: false)
        UpdateInstaller.removeFolder(other, of: c.build.app)
        UpdateInstaller.removeFolder(outDir.appendingPathComponent(UpdateInstaller.folderPrefix + "x"), of: c.build.app)
        expect(fm.fileExists(atPath: other.path), "clean-up refuses other folders")
    }

    // MARK: Helper script

    /// Runs the script against a stand-in process; returns its log.
    func replace(_ c: UpdateController, opener: String, exchanging: Bool = false) async -> String {
        guard let staged = c.staged else { return "nothing staged" }
        let running = Process()
        running.executableURL = URL(fileURLWithPath: "/bin/sleep")
        running.arguments = ["1"]
        try! running.run()
        guard let pid = UpdateInstaller.launchHelper(for: staged, replacing: c.build.app, waitingFor: running.processIdentifier,
                                                     opener: opener, exchanging: exchanging) else { return "no helper" }
        let before = opened
        if exchanging { expect(version(c.build.app) == "0.2.0-beta.1", "apps exchanged at once") }
        try? await Task.sleep(for: .milliseconds(500))
        expect(opened == before && (exchanging || version(c.build.app) == "0.1.0"), "helper waits until the app has quit")
        var status: Int32 = 0
        _ = await waitFor(15) { waitpid(pid, &status, WNOHANG) == pid }
        return (try? String(contentsOf: staged.folder.appendingPathComponent("update.log"), encoding: .utf8)) ?? "no log"
    }

    var opened: String { (try? String(contentsOf: outDir.appendingPathComponent("opened"), encoding: .utf8)) ?? "" }

    func helper(_ server: URL) async {
        let opener = outDir.appendingPathComponent("opener").path

        // Success; the new version cleans up when it runs.
        var c = await prepared(server, "good", name: "replace me ' $HOME")
        expect(c.phase == .ready && version(c.build.app) == "0.1.0", "ready, app not touched yet", "\(c.phase)")
        var log = await replace(c, opener: opener)
        expect(log == "updated\n" && version(c.build.app) == "0.2.0-beta.1", "new version in place", log)
        expect(opened.hasSuffix("-n \(c.build.app.path)\n"), "new version opened", opened)
        let old = c.staged!.folder.appendingPathComponent("old/Metcatty.app")
        expect(version(old) == "0.1.0", "previous version kept until the new one runs")
        let next = UpdateController(settings: c.settings, build: build(c.build.app), defaults: defaults)
        next.finishPreviousUpdate()
        expect(siblings(c) == ["Metcatty.app"] && next.phase == .idle, "previous version removed after the start", "\(siblings(c)) \(next.phase)")

        // The new app can't be moved in: the old one comes back.
        c = await prepared(server, "good", name: "rollback")
        chmod(c.staged!.folder.appendingPathComponent("new").path, 0o555)
        log = await replace(c, opener: opener)
        chmod(c.staged!.folder.appendingPathComponent("new").path, 0o755)
        expect(log.contains("previous version restored") && version(c.build.app) == "0.1.0", "move fails: previous version restored", log)
        expect(opened.hasSuffix("-n \(c.build.app.path)\n"), "previous version opened again", opened)

        // The new app doesn't open: the old one comes back.
        c = await prepared(server, "good", name: "wontopen")
        log = await replace(c, opener: "/usr/bin/false")
        expect(log.contains("does not open") && version(c.build.app) == "0.1.0", "new version doesn't open: previous version restored", log)

        // The same two ends when the apps are exchanged in one step.
        c = await prepared(server, "good", name: "exchange")
        log = await replace(c, opener: opener, exchanging: true)
        expect(log == "updated\n" && version(c.build.app) == "0.2.0-beta.1"
               && version(c.staged!.folder.appendingPathComponent("new/Metcatty.app")) == "0.1.0", "exchanged: new version in place, old one kept", log)
        c = await prepared(server, "good", name: "exchange-wontopen")
        log = await replace(c, opener: "/usr/bin/false", exchanging: true)
        expect(log.contains("previous version restored") && version(c.build.app) == "0.1.0", "exchanged, doesn't open: previous version restored", log)

        // The staged app vanished.
        c = await prepared(server, "good", name: "vanished")
        try? fm.moveItem(at: c.staged!.folder.appendingPathComponent("new"), to: c.staged!.folder.appendingPathComponent("gone"))
        log = await replace(c, opener: opener)
        expect(log == "update failed\n" && version(c.build.app) == "0.1.0", "nothing to install: app untouched", log)

        // The old version reports the failure at its next start.
        let work = fm.temporaryDirectory.appendingPathComponent(UpdateInstaller.workPrefix + UUID().uuidString)
        try? fm.createDirectory(at: work.appendingPathComponent("mount"), withIntermediateDirectories: true)
        func pending(_ version: String) {
            defaults.set([c.build.app.path: ["folder": c.staged!.folder.path, "version": version, "installing": true, "work": work.path]], forKey: "update.pending")
        }
        pending("0.2.0-beta.1")
        let copy = UpdateController(settings: c.settings, build: build(outDir.appendingPathComponent("old/Metcatty.app")), defaults: defaults)
        copy.finishPreviousUpdate()
        expect(copy.phase == .idle && siblings(c).count == 2, "another copy leaves the update alone", "\(copy.phase) \(siblings(c))")
        let again = UpdateController(settings: c.settings, build: build(c.build.app), defaults: defaults)
        var shown = 0
        again.showWindow = { shown += 1 }
        again.finishPreviousUpdate()
        expect(again.isFailed && shown == 1 && siblings(c) == ["Metcatty.app"], "failed update is reported and cleaned up", "\(again.phase) \(siblings(c))")
        expect(await waitFor(10) { !self.fm.fileExists(atPath: work.path) }, "leftover download folder removed")
        pending("0.0.9")
        let newer = UpdateController(settings: c.settings, build: build(c.build.app), defaults: defaults)
        newer.finishPreviousUpdate()
        expect(newer.phase == .idle && defaults.object(forKey: "update.pending") == nil, "a newer version than expected is no failure", "\(newer.phase)")
    }

    // MARK: Window

    func pictures(_ server: URL) async {
        let app = AppModel(vault: VaultStore(fileURL: outDir.appendingPathComponent("vault.json"), secrets: InMemorySecretStore()),
                           aiStorage: .init(defaults: defaults, persistSettings: false, chatDirectory: outDir.appendingPathComponent("chats")),
                           connectionLogs: ConnectionLogStore(fileURL: nil))
        app.isLocked = false
        var windows: [NSWindow] = [] // a closing one would reset the controller
        func picture(_ name: String, _ c: UpdateController) async {
            app.updates = c
            let window = NSWindow(contentViewController: NSHostingController(rootView: UpdateWindow().environment(app)))
            window.isReleasedWhenClosed = false
            windows.append(window)
            try? await Task.sleep(for: .milliseconds(400))
            guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return expect(false, "picture \(name)") }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: outDir.appendingPathComponent("window-\(name).png"))
            expect(view.bounds.width == 480 && view.bounds.height > 100 && view.bounds.height < 480, "window: \(name)", "\(view.bounds.size)")
        }
        var c = try! controller(server, "good", name: "pictures")
        await picture("idle", c)
        c.check()
        _ = await settled(c)
        await picture("available", c)
        c = try! controller(server, "slow", name: "pictures")
        c.check()
        _ = await settled(c)
        c.downloadAndInstall()
        _ = await waitFor { if case .downloading(let f) = c.phase { return f > 0.2 }; return false }
        await picture("downloading", c)
        c.cancel()
        c = await prepared(server, "good", name: "pictures")
        await picture("ready", c)
        c.willTerminate()
        await picture("failed", await prepared(server, "badsum", name: "pictures"))
    }

    /// The real way out: quits this process. The script checks what happens next.
    func restart(_ server: URL) async {
        let c = await prepared(server, "good", name: "restart")
        c.opener = outDir.appendingPathComponent("opener").path
        expect(c.phase == .ready, "ready to restart", "\(c.phase)")

        let editor = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: .titled, backing: .buffered, defer: true)
        editor.isReleasedWhenClosed = false
        editor.isDocumentEdited = true
        c.restart()
        expect(c.phase == .ready && c.restartNotice != nil, "unsaved text blocks the restart", "\(c.phase)")
        editor.isDocumentEdited = false

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { c.willTerminate() }
        }
        // Quitting must not replace a version installed by other means meanwhile.
        let other = await prepared(server, "good", name: "changed-meanwhile")
        let plist = other.build.app.appendingPathComponent("Contents/Info.plist")
        let info = NSMutableDictionary(contentsOf: plist)!
        info["MetcattyVersion"] = "0.3.0"
        try? info.write(to: plist)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                other.installOnExit = true
                other.willTerminate()
            }
        }
        guard failures == 0 else { return }
        print("ALL PASSED — quitting to install")
        fflush(stdout)
        c.restart()
        try? await Task.sleep(for: .seconds(10))
        expect(false, "app quits")
    }

    // MARK: GitHub (read only)

    func github() async {
        do {
            let client = UpdateClient(source: .github)
            let release = try await client.latestRelease()
            print("latest: \(release.version), published \(release.publishedAt.map(String.init(describing:)) ?? "?"), page \(release.pageURL)")
            print("notes: \(release.notes)")
            for arch in MacArchitecture.allCases {
                let package = try release.package(for: arch)
                expect(package.sha256 != nil, "\(package.name): \(package.size) bytes, sha256 \(package.sha256 ?? "-")")
            }
            // Same steps as an update, but into the output folder.
            let package = try release.package(for: architecture)
            let image = outDir.appendingPathComponent("update.dmg")
            try await client.download(package, to: image) { _ in }
            let update = StagedUpdate(version: release.version, replacing: outDir.appendingPathComponent("Metcatty.app"))
            try UpdateInstaller.prepare(update, image: image, expected: .init(
                sha256: try await client.checksum(of: package), version: release.version, architecture: architecture), cancel: CancelFlag())
            expect(version(update.folder.appendingPathComponent("new/Metcatty.app")) == release.version.description, "downloaded, checked and unpacked")
        } catch {
            expect(false, "GitHub release", UpdateError(error).localizedDescription)
        }
    }
}
#endif
