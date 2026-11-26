// Metcatty — derived from Netcatty (components/Terminal.tsx handleToggleSessionLog,
// application/state/sessionLogActions.ts, electron/bridges/sessionLogsBridge.cjs),
// GPL-3.0-or-later.
//
// App-level plumbing for manual session logs: the save panel (with the
// overwrite confirmation for an appended extension), start/stop, and the
// Open / Show in Finder / Open With… / System Default actions.
import AppKit
import MetcattyCore
import UniformTypeIdentifiers

extension AppModel {
    // MARK: Start / stop

    /// Context-menu and toolbar entry point: stop when recording, otherwise ask
    /// for a destination and start.
    func toggleSessionLog(for session: TerminalSession) {
        if session.isSessionLogging {
            stopSessionLog(for: session)
        } else {
            promptSessionLogDestination(for: session)
        }
    }

    /// Stops recording and reports a failed final flush.
    func stopSessionLog(for session: TerminalSession) {
        session.stopSessionLog { [weak self] result in
            if case .failure(let error) = result {
                self?.errorMessage = String(
                    localized: "Couldn't finish the session log: \(error.localizedDescription)"
                )
            }
        }
    }

    /// Save panel → overwrite confirm → start. The prompt / alternate-screen
    /// snapshot is taken by `TerminalSession.startSessionLog` *after* the panel
    /// closes, exactly like Netcatty.
    func promptSessionLogDestination(for session: TerminalSession) {
        guard !session.isSessionLogging else { return }
        let format = settings.sessionLogFormat
        let panel = NSSavePanel()
        panel.title = String(localized: "Start Session Log")
        panel.message = String(localized: "Choose where to save this session's log.")
        panel.prompt = String(localized: "Start Logging")
        panel.directoryURL = settings.sessionLogDirectoryURL
        panel.nameFieldStringValue = SessionLogNaming.defaultFileName(
            sessionName: session.title, format: format
        )
        if let contentType = Self.sessionLogContentType(format) { panel.allowedContentTypes = [contentType] }
        panel.allowsOtherFileTypes = true
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let picked = panel.url else { return }
            let target = SessionLogNaming.normalizedURL(picked, format: format)
            // The panel already asked about replacing `picked`; the extension we
            // appended afterwards can hit a different file, so confirm that too.
            if target != picked, FileManager.default.fileExists(atPath: target.path) {
                self.confirmSessionLogOverwrite(target) { self.beginSessionLog(for: session, at: target) }
            } else {
                self.beginSessionLog(for: session, at: target)
            }
        }
        if let window = session.terminalView?.window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(panel.runModal())
        }
    }

    /// Creates the writer and records from now on.
    func beginSessionLog(for session: TerminalSession, at url: URL) {
        // The pane may have been closed while the save panel was open; a writer
        // started now would never be stopped (its timer and file would leak).
        guard tabs.contains(where: { tab in tab.sessions.contains { $0 === session } }) else { return }
        do {
            try session.startSessionLog(at: url)
        } catch {
            errorMessage = String(
                localized: "Couldn't start the session log: \(error.localizedDescription)"
            )
        }
    }

    private func confirmSessionLogOverwrite(_ url: URL, onConfirm: @escaping () -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Overwrite session log?")
        alert.informativeText = String(
            localized: "“\(url.lastPathComponent)” already exists. Choose Overwrite to replace it, or Cancel to keep the existing file."
        )
        alert.addButton(withTitle: String(localized: "Overwrite"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { onConfirm() }
        }
        if let window = NSApp.keyWindow ?? sessionLogKeyWindow() {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    private func sessionLogKeyWindow() -> NSWindow? {
        activeTab?.focusedSession?.terminalView?.window
    }

    // MARK: Log actions

    /// Opens the session's log with the remembered application, else the system default.
    /// A running txt/html log is flushed first so the file shows the latest output.
    func openSessionLog(for session: TerminalSession) {
        guard session.hasSessionLog else { return }
        session.prepareSessionLog { [weak self] result in
            guard let self else { return }
            guard case .success(let url) = result else {
                self.errorMessage = String(localized: "Couldn't open the session log.")
                return
            }
            if let appURL = self.rememberedSessionLogApplication {
                self.openSessionLog(url, withApplicationAt: appURL) { [weak self] opened in
                    guard let self, !opened else { return }
                    self.errorMessage = String(localized: "Couldn't open the session log.")
                }
            } else if !NSWorkspace.shared.open(url) {
                self.errorMessage = String(localized: "Couldn't open the session log.")
            }
        }
    }

    /// The “Open With…” application, if it is still installed. A remembered app
    /// that has been deleted is forgotten, so Open falls back to the default.
    private var rememberedSessionLogApplication: URL? {
        guard let path = settings.sessionLogApplicationPath, !path.isEmpty else { return nil }
        guard FileManager.default.fileExists(atPath: path) else {
            settings.sessionLogApplicationPath = nil
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    /// Reveals the log in Finder.
    func revealSessionLog(for session: TerminalSession) {
        guard let url = session.lastSessionLogURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// “Open With…”: picks an application; the choice is remembered only after it
    /// opened the log successfully.
    func chooseSessionLogApplication(for session: TerminalSession) {
        guard let url = session.lastSessionLogURL else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open With…")
        panel.prompt = String(localized: "Open")
        panel.message = String(localized: "Choose an application to open session logs with.")
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let appURL = panel.url else { return }
            session.prepareSessionLog { [weak self] _ in
                guard let self else { return }
                self.openSessionLog(url, withApplicationAt: appURL) { opened in
                    guard opened else {
                        self.errorMessage = String(localized: "Couldn't open the session log.")
                        return
                    }
                    self.settings.sessionLogApplicationPath = appURL.path
                }
            }
        }
        if let window = session.terminalView?.window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(panel.runModal())
        }
    }

    /// Opens with the system default application and forgets a remembered one.
    func openSessionLogWithSystemDefault(for session: TerminalSession) {
        guard session.hasSessionLog else { return }
        session.prepareSessionLog { [weak self] result in
            guard let self else { return }
            if case .success(let url) = result, NSWorkspace.shared.open(url) {
                self.settings.sessionLogApplicationPath = nil
            } else {
                self.errorMessage = String(localized: "Couldn't open the session log.")
            }
        }
    }

    /// Name of the remembered “Open With…” application, for menu labels.
    var sessionLogApplicationName: String? {
        guard let path = settings.sessionLogApplicationPath, !path.isEmpty else { return nil }
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        return name.isEmpty ? nil : name
    }

    // MARK: Lifecycle

    /// Flushes every running log (app termination).
    func stopAllSessionLogs() {
        for tab in tabs {
            for session in tab.sessions { session.stopSessionLogSynchronously() }
        }
    }

    // MARK: Helpers

    private func openSessionLog(
        _ url: URL,
        withApplicationAt appURL: URL,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, error in
            let opened = error == nil
            Task { @MainActor in completion(opened) }
        }
    }

    /// Uniform type used to filter the save panel for `format`.
    private static func sessionLogContentType(_ format: SessionLogFormat) -> UTType? {
        UTType(filenameExtension: format.fileExtension)
    }
}
