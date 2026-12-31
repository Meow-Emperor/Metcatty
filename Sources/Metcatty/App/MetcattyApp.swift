// Metcatty — GPL-3.0-or-later.
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (swift run) instead of a .app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Catty Agent chats are saved with a short debounce; write pending ones before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let chats = MetcattyApp.sharedModel.aiChats
            guard chats.hasUnsavedChanges else { return .terminateNow }
            Task { @MainActor in
                await chats.flush()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            // Running session logs are flushed before the process goes away.
            MetcattyApp.sharedModel.stopAllSessionLogs()
            MetcattyApp.sharedModel.saveSessionLayout()
            MetcattyApp.sharedModel.connectionLogs.save()
            // Last: may start the script that replaces the app once it has quit.
            MetcattyApp.sharedModel.updates.willTerminate()
        }
    }
}

/// Entry point. Debug builds can run the AI execution self test instead of
/// the UI (`METCATTY_AI_SELFTEST=<dir>`, see AIExecSelfTest.swift).
@main
enum MetcattyMain {
    static func main() {
        #if DEBUG
        if MainActor.assumeIsolated({ AIExecSelfTestLauncher.runIfRequested() }) { return }
        #endif
        MetcattyApp.main()
    }
}

struct MetcattyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// Single app-wide model. (`@State` with an @Observable class needs the
    /// SwiftUIMacros plugin, which Command Line Tools builds don't ship.)
    @MainActor static let sharedModel = AppModel()
    private var model: AppModel { Self.sharedModel }

    var body: some Scene {
        WindowGroup("Metcatty", id: "main") {
            ContentView()
                .environment(model)
                .environment(\.locale, model.settings.locale ?? .current)
                .metcattyMainFrame()
        }
        .windowToolbarStyle(.unified)
        .commands { MetcattyCommands(model: model) }

        WindowGroup("Terminal", id: "tab", for: UUID.self) { $tabId in
            DetachedTabWindow(tabId: tabId)
                .environment(model)
                .environment(\.locale, model.settings.locale ?? .current)
        }
        .windowToolbarStyle(.unified)

        Window("Software Update", id: UpdateWindow.id) {
            UpdateWindow()
                .environment(model)
                .environment(\.locale, model.settings.locale ?? .current)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(model)
                .environment(\.locale, model.settings.locale ?? .current)
        }
    }
}

extension View {
    /// Smallest size of the main window: sidebar (200), content (320) and AI
    /// panel (300) side by side.
    func metcattyMainFrame() -> some View { frame(minWidth: 830, minHeight: 480) }
}

struct MetcattyCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { model.updates.check() }
                .disabled(model.isLocked)
        }
        CommandGroup(replacing: .newItem) {
            Button("New Local Terminal") { model.openLocalTerminal() }
                .keyboardShortcut("t", modifiers: .command)
            Button("New Host…") { model.editingHost = .init(label: "", hostname: "") }
                .keyboardShortcut("n", modifiers: .command)
            Button("Quick Connect…") { model.showQuickSwitcher = true }
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("Import from Netcatty…") { model.importSheetShown = true }
        }
        CommandGroup(after: .newItem) {
            Button("Close Pane") { model.closeFocusedPane() }
                .keyboardShortcut("w", modifiers: .command)
            Button("Save Current Screen…") { if let s = model.activeTab?.focusedSession { model.saveScreen(of: s) } }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model.activeTab?.focusedSession == nil)
        }
        CommandGroup(replacing: .textEditing) {
            Button("Find…") { model.performFind(.showFindInterface) }
                .keyboardShortcut("f", modifiers: .command)
            Button("Find Next") { model.performFind(.nextMatch) }
                .keyboardShortcut("g", modifiers: .command)
            Button("Find Previous") { model.performFind(.previousMatch) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
        }
        CommandGroup(after: .toolbar) {
            Button("Bigger") { model.adjustActiveFontSize(1) }
                .keyboardShortcut("+", modifiers: .command)
            Button("Smaller") { model.adjustActiveFontSize(-1) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { model.resetActiveFontSize() }
                .keyboardShortcut("0", modifiers: .command)
            Divider()
        }
        CommandMenu("Terminal") {
            Button("Split Right") { model.splitActive(.horizontal) }
                .keyboardShortcut("d", modifiers: .command)
            Button("Split Down") { model.splitActive(.vertical) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Divider()
            Toggle("Broadcast Input to All Sessions", isOn: Binding(get: { model.broadcastEnabled }, set: { model.broadcastEnabled = $0 }))
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(!model.broadcastEnabled && !model.canBroadcast)
            Button("Compose Bar") { model.activeTab?.showComposeBar.toggle() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model.activeTab?.root == nil)
            Button("Clear Screen") { model.activeTab?.focusedSession?.clearScreen() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(model.activeTab?.focusedSession == nil)
            Divider()
            Button(model.activeTab?.focusedSession?.isSessionLogging == true
                   ? LocalizedStringKey("Stop Session Log")
                   : LocalizedStringKey("Start Session Log…")) {
                if let session = model.activeTab?.focusedSession { model.toggleSessionLog(for: session) }
            }
            .keyboardShortcut("l", modifiers: [.command, .option])
            .disabled(model.activeTab?.focusedSession == nil)
            Button("Session Log in Finder") {
                if let session = model.activeTab?.focusedSession { model.revealSessionLog(for: session) }
            }
            .disabled(model.activeTab?.focusedSession?.hasSessionLog != true)
            Divider()
            Button("Next Tab") { model.selectTab(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { model.selectTab(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Move Tab to New Window") { if let t = model.mainTab, t.root != nil { model.detach(t) } }
                .disabled(model.mainTab?.root == nil)
            Divider()
            Button("Reconnect") { (model.activeTab?.focusedSession as? SSHSession)?.reconnect() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button(model.showAIPanel ? LocalizedStringKey("Hide Catty Agent") : LocalizedStringKey("Show Catty Agent")) { model.showAIPanel.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
        }
    }
}
