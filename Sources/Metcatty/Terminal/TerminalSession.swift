// Metcatty — GPL-3.0-or-later.
import AppKit
import Foundation
import MetcattyCore
import Observation
import SwiftTerm

struct CommandResult: Sendable {
    var output: String
    var exitCode: Int?
}

enum SessionStatus: Equatable {
    case connecting(String)
    case connected
    case closed(String?)
    case failed(String)

    var isLive: Bool {
        switch self {
        case .connecting, .connected: true
        default: false
        }
    }
}

/// One terminal pane: a SwiftTerm view plus the transport behind it.
///
/// Data path: transport → `receive` (charset → UTF-8, keyword highlight) →
/// emulator; keyboard → `send(source:data:)` (broadcast fan-out) →
/// `deliverInput` (UTF-8 → charset) → `transmit` (subclass transport).
@MainActor
@Observable
class TerminalSession: Identifiable, TerminalViewDelegate {
    let id = UUID()
    var title: String
    var status: SessionStatus = .connecting(String(localized: "Starting…"))
    var currentDirectory: String?
    let hostId: String?
    /// Terminal charset (iconv name); nil / UTF-8 = no conversion.
    var charset: String? { didSet { rebuildCodecs() } }
    /// Font size override set with ⌘+ / ⌘− (nil = appearance default).
    var zoomedFontSize: CGFloat?
    /// Active session-log writer; nil while not recording. Observable so the
    /// toolbar / REC badge follow the state.
    var sessionLog: SessionLogWriter?
    /// File of the current (or most recent) session log — the target of
    /// Open / Show in Finder and the “has a log” gate in the menus.
    var lastSessionLogURL: URL?
    /// Last write error reported by the writer (or why starting failed).
    var sessionLogError: String?
    /// Keeps a character split across two transport chunks out of the log.
    @ObservationIgnored var sessionLogChunker = SessionLogTextChunker()
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored var terminalView: MetTerminalView!
    @ObservationIgnored private(set) var appearance: TerminalAppearance
    @ObservationIgnored var highlighter: KeywordHighlighter?
    @ObservationIgnored private var decoder: IconvStream?
    @ObservationIgnored private var encoder: IconvStream?
    /// Sessions that receive keyboard input when broadcast is on (includes self).
    @ObservationIgnored var broadcastTargets: (() -> [TerminalSession])?
    @ObservationIgnored var menuProvider: ((TerminalSession) -> NSMenu?)?
    /// Called when the shell ends on its own (`exit`, remote logout) — not
    /// on errors or user-initiated closes. Split panes close themselves.
    @ObservationIgnored var onShellExit: ((TerminalSession) -> Void)?
    @ObservationIgnored private(set) var cols = 80
    @ObservationIgnored private(set) var rows = 24

    init(title: String, hostId: String?, settings: AppSettings, appearance: TerminalAppearance) {
        self.title = title
        self.hostId = hostId
        self.settings = settings
        self.appearance = appearance
        let view = MetTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        terminalView = view
        view.session = self
        view.terminalDelegate = self
        apply(appearance: appearance)
        highlighter = settings.makeHighlighter()
    }

    var isLocal: Bool { true }
    func start() {}
    /// Ends the session; the log is flushed synchronously so nothing is lost.
    func close() { stopSessionLogSynchronously() }

    /// Executes a non-interactive command on the session's machine (used by
    /// the AI agent); output is captured instead of shown in the terminal.
    func execute(_ command: String) async throws -> CommandResult {
        throw NSError(domain: "Metcatty", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not supported"])
    }

    // MARK: Data path

    /// Raw bytes for the transport (already converted to the session charset).
    func transmit(_ bytes: ArraySlice<UInt8>) {}

    /// Called by subclasses with bytes from the transport.
    func receive(_ bytes: ArraySlice<UInt8>) {
        guard let view = terminalView else { return }
        var data: [UInt8]
        if let decoder { data = decoder.convert(bytes) } else { data = Array(bytes) }
        // Session log: UTF-8 decoded text, before the keyword highlighter adds
        // its own escape sequences.
        appendToSessionLog(data)
        if let highlighter { data = highlighter.process(data[...]) }
        view.feed(byteArray: data[...])
    }

    /// Input for this session's transport only (no broadcast).
    func deliverInput(_ bytes: ArraySlice<UInt8>) {
        if let encoder { transmit(encoder.convert(bytes)[...]) } else { transmit(bytes) }
    }

    /// Types text into the terminal as if the user had typed it.
    func send(_ text: String) {
        terminalView?.send(data: ArraySlice(Array(text.utf8)))
    }

    private func rebuildCodecs() {
        if TerminalCharset.isUTF8(charset) {
            decoder = nil; encoder = nil
        } else if let cs = charset {
            decoder = IconvStream(from: cs, to: "UTF-8")
            encoder = IconvStream(from: "UTF-8", to: cs)
        }
    }

    // MARK: Appearance

    func apply(appearance: TerminalAppearance) {
        self.appearance = appearance
        guard let view = terminalView else { return }
        var font = appearance.font
        if let zoomedFontSize { font = NSFontManager.shared.convert(font, toSize: zoomedFontSize) }
        if view.font != font { view.font = font }
        view.optionAsMetaKey = appearance.optionAsMeta
        view.nativeBackgroundColor = appearance.theme.background
        view.nativeForegroundColor = appearance.theme.foreground
        view.caretColor = appearance.theme.cursor
        view.selectedTextBackgroundColor = appearance.theme.selection
        view.installColors(appearance.theme.ansi)
        view.setCursorStyle(appearance.cursor.style(blink: appearance.cursorBlink))
        view.changeScrollback(appearance.scrollback)
    }

    func refreshHighlighter() { highlighter = settings.makeHighlighter() }

    func adjustFontSize(by delta: CGFloat) {
        let current = zoomedFontSize ?? appearance.fontSize
        zoomedFontSize = min(48, max(7, current + delta))
        apply(appearance: appearance)
    }

    func resetFontSize() {
        zoomedFontSize = nil
        apply(appearance: appearance)
    }

    // MARK: Screen helpers

    /// Plain text of the scrollback + screen, trailing `lines` lines.
    func snapshotText(lines: Int = 80) -> String {
        let all = allLines()
        var tail = all.suffix(lines).map(String.init)
        while tail.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { tail.removeLast() }
        return tail.joined(separator: "\n")
    }

    /// The rows currently visible in the viewport (follows scrollback position).
    func visibleScreenText() -> String {
        let all = allLines()
        var end = all.count
        while end > 0, all[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
        let total = max(all.count, rows)
        let maxStart = max(0, total - rows)
        let position = terminalView?.canScroll == true ? (terminalView?.scrollPosition ?? 1) : 1
        let start = min(maxStart, max(0, Int((Double(maxStart) * position).rounded())))
        let slice = all[min(start, all.count)..<min(all.count, start + rows)]
        var lines = slice.map(String.init)
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private func allLines() -> [Substring] {
        guard let view = terminalView else { return [] }
        let hadSelection = view.selectionActive
        view.selectAll()
        let text = view.getSelection() ?? ""
        if !hadSelection { view.selectNone() }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
    }

    func clearScreen() {
        terminalView?.clearScrollback()
        terminalView?.feed(text: "\u{1b}[H\u{1b}[2J")
        deliverInput([0x0C][...]) // Ctrl-L: let the shell redraw its prompt
    }

    // MARK: Session log

    var isSessionLogging: Bool { sessionLog != nil }

    /// A log file exists for this session (recording now, or recorded earlier).
    var hasSessionLog: Bool { isSessionLogging || lastSessionLogURL != nil }

    /// True while a full-screen program (vim, less, htop) owns the screen.
    var isAlternateScreenActive: Bool {
        terminalView?.terminalInputStateSnapshot()?.isAlternateBuffer ?? false
    }

    /// The prompt already on screen when recording starts; seeded into the log
    /// because it was printed before the stream was attached.
    func sessionLogInitialLine() -> String {
        guard let view = terminalView,
              let snapshot = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: 200)),
              let baseRow = snapshot.rows.first?.absoluteRow else { return "" }
        var texts = snapshot.rows.map(\.text)
        let cursorY = min(max(snapshot.cursorRow - baseRow, 0), texts.count - 1)
        // `text` is right-trimmed; put the cursor's trailing spaces back so the
        // prompt detector still sees the whitespace after `$` / `#`.
        if texts[cursorY].count < snapshot.cursorColumn {
            texts[cursorY] += String(repeating: " ", count: snapshot.cursorColumn - texts[cursorY].count)
        }
        let rows = zip(texts, snapshot.rows).map { SessionLogInitialLine.Row(text: $0.0, isWrapped: $0.1.isWrapped) }
        return SessionLogInitialLine.detect(.init(
            rows: rows,
            cursorX: snapshot.cursorColumn,
            cursorY: cursorY,
            isAlternate: snapshot.bufferKind == .alt
        ))
    }

    /// Starts recording to `url`. The prompt and alternate-screen state are
    /// sampled here, so this must run *after* the save panel has closed.
    /// Returns without touching anything when a log is already running.
    func startSessionLog(
        at url: URL,
        format: SessionLogFormat? = nil,
        timestamps: Bool? = nil
    ) throws {
        guard sessionLog == nil else { return }
        let writer = try SessionLogWriter(
            fileURL: url,
            format: format ?? settings.sessionLogFormat,
            hostLabel: title,
            startTime: Date(),
            timestampsEnabled: timestamps ?? settings.sessionLogTimestamps,
            initialLine: sessionLogInitialLine(),
            alternateScreenActive: isAlternateScreenActive
        )
        sessionLogChunker = SessionLogTextChunker()
        sessionLogError = nil
        lastSessionLogURL = url
        sessionLog = writer
    }

    /// Stops recording; the final snapshot is written on the writer's queue and
    /// `completion` runs back on the main actor.
    func stopSessionLog(completion: (@MainActor @Sendable (Result<URL, Error>) -> Void)? = nil) {
        guard let writer = sessionLog else {
            if let url = lastSessionLogURL { completion?(.success(url)) }
            return
        }
        sessionLog = nil
        let tail = sessionLogChunker.flush()
        if !tail.isEmpty { writer.append(tail) }
        let url = writer.fileURL
        writer.stop { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.lastSessionLogURL = url
                case .failure(let error):
                    self.sessionLogError = error.localizedDescription
                }
                completion?(result)
            }
        }
    }

    /// Writes everything received so far to disk before the log is opened
    /// (Netcatty `prepareSessionLog`); `completion` runs on the main actor.
    /// Without a running writer the file is already complete.
    func prepareSessionLog(completion: @escaping @MainActor @Sendable (Result<URL, Error>) -> Void) {
        guard let writer = sessionLog else {
            if let url = lastSessionLogURL { completion(.success(url)) }
            return
        }
        writer.flush { result in
            Task { @MainActor in completion(result) }
        }
    }

    /// Blocks (bounded) until the final snapshot is on disk — used when the
    /// pane, the tab or the app is going away and nothing may be lost.
    func stopSessionLogSynchronously(timeout: TimeInterval = 2) {
        guard let writer = sessionLog else { return }
        sessionLog = nil
        let tail = sessionLogChunker.flush()
        if !tail.isEmpty { writer.append(tail) }
        lastSessionLogURL = writer.fileURL
        let semaphore = DispatchSemaphore(value: 0)
        writer.stop { [weak self] result in
            if case .failure(let error) = result {
                let message = error.localizedDescription
                Task { @MainActor in self?.sessionLogError = message }
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeout)
    }

    /// Hands the decoded bytes to the writer as text. A chunk that ends inside a
    /// multi-byte character keeps its tail for the next call, so no replacement
    /// characters ever reach the log.
    private func appendToSessionLog(_ data: [UInt8]) {
        guard let writer = sessionLog, !data.isEmpty else { return }
        let text = sessionLogChunker.consume(data)
        if !text.isEmpty { writer.append(text) }
    }

    func focus() {
        guard let view = terminalView else { return }
        view.window?.makeFirstResponder(view)
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let targets = broadcastTargets?(), targets.count > 1 {
            for t in targets { t.deliverInput(data) }
        } else {
            deliverInput(data)
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        cols = newCols
        rows = newRows
        terminalResized(cols: newCols, rows: newRows)
    }

    /// Subclass hook (PTY window size).
    func terminalResized(cols: Int, rows: Int) {}

    func setTerminalTitle(source: TerminalView, title: String) {
        if !title.isEmpty { self.title = title }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        currentDirectory = directory
    }

    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        if let str = String(data: content, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
        }
    }
}

// MARK: - Local shell

/// Bridges `LocalProcess` callbacks (delivered on the main queue) to the session.
private final class LocalProcessBridge: LocalProcessDelegate, @unchecked Sendable {
    weak var session: LocalSession?
    private let lock = NSLock()
    private var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)

    func setSize(cols: Int, rows: Int) {
        lock.lock(); size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0); lock.unlock()
    }

    func getWindowSize() -> winsize {
        lock.lock(); defer { lock.unlock() }
        return size
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        let bytes = Array(slice)
        onMain { $0.receive(bytes[...]) }
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        onMain { $0.processExited(exitCode) }
    }

    private func onMain(_ body: @escaping @MainActor (LocalSession) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { if let s = session { body(s) } }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { if let s = self?.session { body(s) } }
            }
        }
    }
}

final class LocalSession: TerminalSession {
    let shell: String
    let startDirectory: String?
    let startupCommand: String?
    private let bridge: LocalProcessBridge
    /// Created before `super.init`: the base initializer applies the appearance,
    /// and the font change makes SwiftTerm call `terminalResized` right away.
    private let process: LocalProcess
    private var userClosed = false

    init(host: Host?, settings: AppSettings, appearance: TerminalAppearance, startDirectory: String? = nil) {
        shell = host?.localShell ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        self.startDirectory = startDirectory ?? host?.localStartDir
        startupCommand = host?.startupCommand
        let bridge = LocalProcessBridge()
        self.bridge = bridge
        process = LocalProcess(delegate: bridge, dispatchQueue: .main)
        super.init(title: host?.displayName ?? String(localized: "Local"), hostId: host?.id, settings: settings, appearance: appearance)
        terminalView.resolvesLinksAgainstShellDirectory = true
        bridge.session = self
    }

    override func start() {
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Metcatty"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        let shellName = (shell as NSString).lastPathComponent
        bridge.setSize(cols: cols, rows: rows)
        process.startProcess(
            executable: shell,
            args: ["-l"],
            environment: env.map { "\($0.key)=\($0.value)" },
            execName: "-" + shellName,
            currentDirectory: startDirectory.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        )
        status = .connected
        if let startupCommand, !startupCommand.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.deliverInput(Array((startupCommand + "\r").utf8)[...])
            }
        }
    }

    override func close() {
        userClosed = true
        super.close() // flushes the session log before the shell goes away
        if process.running { process.terminate() }
        status = .closed(nil)
    }

    override func transmit(_ bytes: ArraySlice<UInt8>) {
        guard process.running else { return }
        process.send(data: bytes)
    }

    override func terminalResized(cols: Int, rows: Int) {
        bridge.setSize(cols: cols, rows: rows)
        guard process.running else { return }
        var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = process.updateWindowSize(&size)
    }

    fileprivate func processExited(_ exitCode: Int32?) {
        guard !userClosed else { return }
        stopSessionLog()
        status = .closed(exitCode.map { String(localized: "Process exited with code \(Int($0))") })
        onShellExit?(self)
    }

    override func execute(_ command: String) async throws -> CommandResult {
        let shell = self.shell
        let cwd = currentDirectory.flatMap { URL(string: $0)?.path } ?? NSHomeDirectory()
        return try await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = ["-lc", command]
            p.currentDirectoryURL = URL(fileURLWithPath: cwd)
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            p.standardInput = FileHandle.nullDevice
            try p.run()
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            return CommandResult(output: String(decoding: data, as: UTF8.self), exitCode: Int(p.terminationStatus))
        }.value
    }
}
