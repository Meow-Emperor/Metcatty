// Metcatty — GPL-3.0-or-later.
// Debug-only layout check: shows the real ContentView in windows of several
// sizes with the side panels open and verifies that every column stays inside
// the window.
//
//   METCATTY_LAYOUT_SELFTEST=<new output dir> Metcatty
//
// Screenshots are written to the output dir. Vault, connection log and chats
// are temporary ones; the user's sessions are not restored.
#if DEBUG
import AppKit
import MetcattyCore
import SwiftUI

@MainActor
final class LayoutSelfTest {
    let outDir: URL
    var failures = 0
    let app: AppModel
    var window: NSWindow!

    init(outDir: URL) {
        self.outDir = outDir
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let vault = VaultStore(fileURL: outDir.appendingPathComponent("selftest-vault.json"), secrets: InMemorySecretStore())
        let defaults = UserDefaults(suiteName: "app.metcatty.selftest.\(UUID().uuidString)") ?? .standard
        app = AppModel(vault: vault, aiStorage: .init(defaults: defaults, persistSettings: false,
                                                      chatDirectory: outDir.appendingPathComponent("chats")),
                       connectionLogs: ConnectionLogStore(fileURL: nil))
        app.didRestoreSessions = true // never restore the user's sessions
        app.isLocked = false
    }

    func expect(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if !ok { failures += 1 }
        print("\(ok ? "✔" : "✘") \(name)\(ok ? "" : " — \(detail())")")
        fflush(stdout)
    }

    func settle(_ ms: Int = 900) async { try? await Task.sleep(for: .milliseconds(ms)) }

    func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    func allSplits(in view: NSView) -> [NSSplitView] { descendants(of: view).compactMap { $0 as? NSSplitView } }

    /// Columns of all vertical split views that stick out of the window.
    func columns() -> (text: String, overflow: Bool) {
        guard let content = window.contentView else { return ("", true) }
        var overflow = false
        var text: [String] = []
        for s in allSplits(in: content) where s.isVertical {
            let cols = s.arrangedSubviews.filter { !s.isSubviewCollapsed($0) && !$0.isHidden && $0.frame.width > 1 }
            text.append(cols.map { v in
                let f = v.convert(v.bounds, to: nil)
                if f.minX < -1 || f.maxX > window.frame.width + 1 { overflow = true }
                return "\(Int(f.minX))…\(Int(f.maxX))"
            }.joined(separator: " | "))
        }
        // Terminals and file lists, wherever they are.
        for v in descendants(of: content) where (v is MetTerminalView || v is FileNSTableView) && !v.isHiddenOrHasHiddenAncestor {
            let box = (v as? FileNSTableView)?.enclosingScrollView ?? v
            let f = box.convert(box.bounds, to: nil)
            text.append("\(v is MetTerminalView ? "term" : "files") \(Int(f.minX))…\(Int(f.maxX)) h\(Int(f.height))")
            if f.minX < -1 || f.maxX > window.frame.width + 1 || f.width < 60 || f.height < 30 { overflow = true }
            // Nothing may slide under the toolbar (it hides the pane's close button).
            if f.maxY > window.contentLayoutRect.maxY + 1 {
                overflow = true
                text.append("UNDER TOOLBAR by \(Int(f.maxY - window.contentLayoutRect.maxY))")
            }
        }
        return (text.joined(separator: "  /  "), overflow)
    }

    func snapshot(_ name: String) {
        guard let v = window.contentView?.superview ?? window.contentView,
              let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: outDir.appendingPathComponent(name + ".png"))
    }

    func check(_ name: String, width: CGFloat, height: CGFloat = 640) async {
        let origin = NSScreen.main?.visibleFrame.origin ?? .zero
        window.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        await settle()
        let c = columns()
        let grown = window.frame.width > width + 1 || window.frame.height > height + 1
        let label = "\(name) @\(Int(width))"
        expect(!grown && !c.overflow, label, "window \(Int(window.frame.width))×\(Int(window.frame.height))\(c.overflow ? ", column cut off" : "")")
        print("    \(c.text)")
        snapshot(label.replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "+", with: "_"))
    }

    /// Mouse drag inside the test window (window coordinates, y up). SwiftUI
    /// gestures only react in the key window.
    func drag(from start: NSPoint, by delta: NSSize) async {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await settle(400)
        func send(_ type: NSEvent.EventType, _ p: NSPoint) {
            guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            window.sendEvent(e)
        }
        send(.leftMouseDown, start)
        for i in 1...10 {
            await settle(20)
            send(.leftMouseDragged, NSPoint(x: start.x + delta.width * CGFloat(i) / 10, y: start.y + delta.height * CGFloat(i) / 10))
        }
        await settle(20)
        send(.leftMouseUp, NSPoint(x: start.x + delta.width, y: start.y + delta.height))
        await settle(400)
    }

    func localTab() -> WorkspaceTab {
        var host = Host(label: "local", hostname: "localhost", protocol: .local)
        host.localShell = "/bin/sh"
        let s = LocalSession(host: host, settings: app.settings, appearance: app.settings.appearance(for: nil))
        s.start()
        return WorkspaceTab(session: s)
    }

    func run() async {
        for i in 1...3 { app.vault.upsert(Host(label: "Production web server \(i)", hostname: "web\(i).example.com", username: "deploy")) }
        let term = localTab()
        let sftp = SFTPBrowserModel(host: app.vault.hosts[0], connector: app.connector, transfers: app.transfers)
        sftp.left.showLocal()
        // Long host name in the pane header.
        sftp.right.attach(LocalFileBackend.shared, owned: false,
                          host: Host(label: "Production database replica (eu-central-1)", hostname: "db", username: "deploy"))
        let log = app.connectionLogs.begin(hostId: nil, hostLabel: "Production", address: "deploy@web1.example.com:22", protocolName: "SSH")
        app.connectionLogs.failed(log, message: "Timed out while connecting")
        // A model with thinking levels fills the composer's bottom row.
        var provider = app.aiSettings.addProvider(.openai)
        provider.defaultModel = "gpt-5.1-codex-max"
        app.aiSettings.updateProvider(provider)
        app.aiSettings.activate(provider.id)
        let files = WorkspaceTab(sftp: sftp)
        app.tabs = [term, files]
        app.selection = .tab(term.id)

        let controller = NSHostingController(rootView: ContentView().environment(app).metcattyMainFrame())
        window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        await settle(1500)
        print("screen \(NSScreen.main?.visibleFrame.size ?? .zero)")

        let widths: [CGFloat] = [830, 900, 1024, 1280, 1440]
        func each(_ name: String) async { for w in widths { await check(name, width: w) } }

        await each("terminal")
        app.showAIPanel = true
        await each("terminal+AI")
        term.showSFTPPanel = true
        await each("terminal+AI+SFTP")
        app.showAIPanel = false
        await each("terminal+SFTP")
        app.selection = .tab(files.id)
        await each("files")
        app.showAIPanel = true
        await each("files+AI")
        for (name, item) in [("hosts", SidebarItem.hosts(group: nil)), ("keys", .keys), ("snippets", .snippets),
                             ("forwarding", .portForwarding), ("logs", .connectionLogs), ("known", .knownHosts)] {
            app.selection = item
            await each(name + "+AI")
        }

        // AI panel dragged wide, then the window shrinks.
        app.selection = .tab(term.id)
        await check("wide-AI", width: 1440)
        if let content = window.contentView, let outer = allSplits(in: content).first(where: { $0.isVertical }) {
            outer.setPosition(1440 - 600, ofDividerAt: 0)
            await settle()
            print("    dragged: \(columns().text)")
        }
        await check("wide-AI", width: 900)
        await check("wide-AI-low", width: 830, height: 540)

        // The divider can be dragged, in both directions.
        await check("drag-side", width: 1440)
        app.showAIPanel = false
        await settle()
        let sideBefore = term.sessions[0].terminalView.frame.width
        if let t = term.sessions[0].terminalView {
            let f = t.convert(t.bounds, to: nil)
            await drag(from: NSPoint(x: f.maxX + 6 + 2.5, y: f.midY), by: NSSize(width: -150, height: 0))
            expect(abs(sideBefore - 150 - t.frame.width) < 6, "divider dragged sideways", "\(sideBefore) → \(t.frame.width)")
        }
        await check("drag-stacked", width: 830)
        if let t = term.sessions[0].terminalView {
            let before = t.frame.height
            let f = t.convert(t.bounds, to: nil)
            await drag(from: NSPoint(x: f.midX, y: f.minY - 6 - 2.5), by: NSSize(width: 0, height: 60))
            expect(abs(before - 60 - t.frame.height) < 6, "divider dragged up", "\(before) → \(t.frame.height)")
        }
        app.showAIPanel = true

        // Several split panes next to the SFTP sidebar.
        for _ in 0..<3 {
            let s = localTab().sessions[0]
            term.split(with: s, axis: .horizontal)
        }
        await check("4-splits", width: 900)
        // The same panes on their own, then with one of them split downwards.
        app.showAIPanel = false
        term.showSFTPPanel = false
        await check("4-splits-only", width: 1440)
        if let first = term.sessions[0].terminalView, let second = term.sessions[1].terminalView, let last = term.sessions[3].terminalView {
            let before = [first, second, last].map(\.frame.width)
            let f = first.convert(first.bounds, to: nil)
            await drag(from: NSPoint(x: f.maxX + 6 + 2.5, y: f.midY), by: NSSize(width: -100, height: 0))
            let after = [first, second, last].map(\.frame.width)
            expect(abs(before[0] - 100 - after[0]) < 6 && abs(before[1] + 100 - after[1]) < 6 && before[2] == after[2],
                   "pane divider dragged", "\(before) → \(after)")
            snapshot("pane-dragged")
        }
        term.split(with: localTab().sessions[0], axis: .vertical)
        await check("nested-splits", width: 1440)
        for s in term.sessions.dropFirst() { term.remove(sessionId: s.id) }
        term.split(with: localTab().sessions[0], axis: .vertical)
        await check("split-down", width: 1024)
        for s in term.sessions.dropFirst() { term.remove(sessionId: s.id) }
        app.showAIPanel = true
        term.showSFTPPanel = true
        await settle()

        // Changing direction keeps the terminal view where it is and leaves
        // the keyboard focus alone.
        await check("focus", width: 1440)
        let composer = descendants(of: window.contentView!).first { $0 is NSTextView && !($0 is MetTerminalView) }
        window.makeFirstResponder(composer)
        let container = term.sessions[0].terminalView.superview
        await check("focus", width: 900)
        expect(composer != nil && window.firstResponder === composer, "composer keeps the focus", "\(String(describing: window.firstResponder))")
        expect(container != nil && term.sessions[0].terminalView.superview === container, "terminal not re-created")

        // The user opens panels in a window that already has a given size.
        app.showAIPanel = false
        app.selection = .tab(term.id)
        term.showSFTPPanel = false
        await check("before-opening", width: 1000)
        app.showAIPanel = true
        await settle()
        term.showSFTPPanel = true
        await settle()
        let c = columns()
        expect(window.frame.width <= 1001 && !c.overflow, "panels opened in a 1000 pt window", "window \(Int(window.frame.width)) \(c.text)")
        print("    \(c.text)")
        snapshot("opened-in-1000")

        // Own window at its minimum size.
        let main = window!
        term.isDetached = true
        let detached = NSWindow(contentViewController: NSHostingController(rootView: DetachedTabWindow(tabId: term.id).environment(app)))
        detached.styleMask = [.titled, .closable, .resizable]
        detached.isReleasedWhenClosed = false
        window = detached
        detached.orderFront(nil)
        await check("detached", width: 420, height: 420)

        // Larger than the screen (external display unplugged).
        if let area = main.screen?.visibleFrame {
            window = main
            main.setFrame(NSRect(x: area.minX, y: area.minY, width: area.width + 500, height: area.height + 300), display: true)
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            await settle()
            expect(area.contains(main.frame), "window larger than the screen is brought back", "\(main.frame) \(area)")
        }

        for t in app.tabs { t.closeAll() }
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
