// Metcatty — GPL-3.0-or-later.
// Tabs moved out of the main window ("Move Tab to New Window") and the
// NSWindow plumbing (key-window tracking, opacity) shared by all windows.
import AppKit
import SwiftUI

struct DetachedTabWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let tabId: UUID?

    var body: some View {
        Group {
            if let tab = model.tabs.first(where: { $0.id == tabId && $0.isDetached }) {
                WorkspaceTabView(tab: tab)
                    .background(WindowObserver(identifier: "tab-\(tab.id.uuidString)") { _ in
                        model.keyTabId = tab.id
                    } onWindow: { _ in
                        model.applyWindowOpacity()
                    })
                    .onDisappear { model.detachedWindowClosed(tab.id) }
            } else {
                // Restored window of a previous launch, or a tab that went away.
                Color.clear.onAppear { dismiss() }
            }
        }
        .frame(minWidth: 420, minHeight: 360)
    }
}

/// Gives SwiftUI access to its hosting NSWindow: sets an identifier and
/// reports when the window becomes key.
struct WindowObserver: NSViewRepresentable {
    var identifier: String?
    var onBecomeKey: (NSWindow) -> Void
    var onWindow: (NSWindow) -> Void = { _ in }

    func makeNSView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.configure(self)
        return v
    }

    func updateNSView(_ nsView: ObserverView, context: Context) { nsView.configure(self) }

    final class ObserverView: NSView {
        private var config: WindowObserver?
        private var token: NSObjectProtocol?
        private var screenToken: NSObjectProtocol?

        func configure(_ c: WindowObserver) { config = c }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            if let screenToken { NotificationCenter.default.removeObserver(screenToken) }
            token = nil
            screenToken = nil
            guard let window, let config else { return }
            if let id = config.identifier { window.identifier = NSUserInterfaceItemIdentifier(id) }
            config.onWindow(window)
            // After SwiftUI restored the saved frame, and when displays change.
            DispatchQueue.main.async { [weak window] in window?.fitToScreen() }
            screenToken = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak window] _ in
                MainActor.assumeIsolated { window?.fitToScreen() }
            }
            token = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                guard let self, let w = self.window else { return }
                MainActor.assumeIsolated { self.config?.onBecomeKey(w) }
            }
            if window.isKeyWindow { config.onBecomeKey(window) }
        }

        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
            if let screenToken { NotificationCenter.default.removeObserver(screenToken) }
        }
    }
}
