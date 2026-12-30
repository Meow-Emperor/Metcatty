// Metcatty — GPL-3.0-or-later.
import AppKit
import Foundation
import MetcattyCore
import Observation
import SwiftTerm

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

    /// `currentDirectory` as a path: OSC 7 reports `file://host/path`; plain
    /// paths are accepted too.
    var workingDirectory: String? {
        guard let raw = currentDirectory, !raw.isEmpty else { return nil }
        if raw.hasPrefix("/") { return raw }
        guard let path = URL(string: raw)?.path, !path.isEmpty else { return nil }
        return path
    }

    var isLocal: Bool { true }
    func start() {}
    /// Ends the session; the log is flushed synchronously so nothing is lost.
    func close() { stopSessionLogSynchronously() }

    /// Invisible fallback execution, used only when the PTY cannot take the
    /// command (docs/ai/netcatty-catty-spec.md §7.3). Subclasses override.
    func executeFallback(_ command: String, timeout: TimeInterval) async -> TerminalExecResult {
        .failure("No terminal stream or SSH client available for this session")
    }

    // MARK: Data path

    /// Raw bytes for the transport (already converted to the session charset).
    func transmit(_ bytes: ArraySlice<UInt8>) {}

    /// Called by subclasses with bytes from the transport.
    ///
    /// Order: charset → UTF-8, AI display filter (hides the wrapper echo and
    /// marker lines, docs/ai/netcatty-catty-spec.md §7.3), output taps (the AI
    /// command runner reads the unfiltered text), session log, keyword
    /// highlighter, emulator.
    func receive(_ bytes: ArraySlice<UInt8>) {
        guard let view = terminalView else { return }
        var data: [UInt8]
        if let decoder { data = decoder.convert(bytes) } else { data = Array(bytes) }
        let osc133 = Osc133Scanner.markers(in: data)
        if !outputTaps.isEmpty || displayFilter != nil {
            inReceive = true
            defer { inReceive = false }
            let text = interceptChunker.consume(data)
            if var filter = displayFilter {
                let shown = filter.process(text)
                displayFilter = filter
                data = Array(shown.utf8)
            } else {
                data = Array(text.utf8)
            }
            for tap in outputTaps.values { tap(text) }
            // A tap that finished may have removed the last intercept: release
            // the incomplete trailing character after this chunk, in order.
            if outputTaps.isEmpty && displayFilter == nil { data += interceptChunker.flushBytes() }
        }
        // Session log: UTF-8 decoded text, before the keyword highlighter adds
        // its own escape sequences.
        appendToSessionLog(data)
        if let highlighter { data = highlighter.process(data[...]) }
        view.feed(byteArray: data[...])
        if !osc133.isEmpty { trackOsc133(osc133) }
    }

    // MARK: AI command execution support

    /// Observers of decoded output text (before the display filter).
    @ObservationIgnored private var outputTaps: [UUID: (String) -> Void] = [:]
    /// Hides the AI wrapper echo and marker lines from the screen and the log.
    @ObservationIgnored private(set) var displayFilter: MarkerDisplayFilter?
    @ObservationIgnored private var interceptChunker = InterceptChunker()
    @ObservationIgnored private var filterRemoval: Task<Void, Never>?
    @ObservationIgnored private var inReceive = false
    /// True while the AI runs a command here (one at a time per terminal).
    @ObservationIgnored var aiExecActive = false
    /// True when the AI opened this session (host_open); only such sessions
    /// may be closed by `session_close`.
    @ObservationIgnored var openedByAI = false
    /// OSC 133 state: a command is running (C after the last A/B).
    @ObservationIgnored private(set) var osc133Running = false
    /// Cursor position recorded at OSC 133;B (end of prompt), if any.
    @ObservationIgnored private(set) var osc133PromptCursor: (row: Int, column: Int)?

    func addOutputTap(_ tap: @escaping (String) -> Void) -> UUID {
        let id = UUID()
        outputTaps[id] = tap
        return id
    }

    func removeOutputTap(_ id: UUID) {
        outputTaps[id] = nil
        releaseInterceptIfIdle()
    }

    func installDisplayFilter(_ filter: MarkerDisplayFilter) {
        filterRemoval?.cancel()
        if let old = displayFilter {
            var o = old
            let held = o.flush()
            if !held.isEmpty { terminalView?.feed(text: held) }
        }
        displayFilter = filter
    }

    /// Ends hiding; keeps dropping this run's marker lines for `linger`
    /// (late echo after a cancelled start), then removes the filter.
    func retireDisplayFilter(marker: String, linger: Duration) {
        guard var filter = displayFilter, filter.marker == marker else { return }
        filter.reveal()
        displayFilter = filter
        filterRemoval?.cancel()
        filterRemoval = Task { @MainActor [weak self] in
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled, let self, var f = self.displayFilter, f.marker == marker else { return }
            let held = f.flush()
            self.displayFilter = nil
            if !held.isEmpty { self.terminalView?.feed(text: held) }
            self.releaseInterceptIfIdle()
        }
    }

    private func releaseInterceptIfIdle() {
        guard !inReceive, outputTaps.isEmpty, displayFilter == nil else { return }
        let tail = interceptChunker.flushBytes()
        if !tail.isEmpty { terminalView?.feed(byteArray: tail[...]) }
    }

    private func trackOsc133(_ markers: [UInt8]) {
        for m in markers {
            switch m {
            case UInt8(ascii: "A"): osc133Running = false; osc133PromptCursor = nil
            case UInt8(ascii: "B"):
                osc133Running = false
                if let snap = terminalView?.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1)) {
                    osc133PromptCursor = (snap.cursorRow, snap.cursorColumn)
                }
            case UInt8(ascii: "C"): osc133Running = true; osc133PromptCursor = nil
            case UInt8(ascii: "D"): osc133Running = false; osc133PromptCursor = nil
            default: break
            }
        }
    }

    /// What the readiness check needs, read from the buffer without touching
    /// the selection (docs/ai/spec-appendix-tools.md §5.4 step 3).
    func readinessInput() -> ShellReadinessInput {
        let connected = status == .connected
        guard let snap = terminalView?.terminalContentSnapshot(region: .history(maximumScrollbackRows: 4)) else {
            return ShellReadinessInput(connected: connected, alternateScreen: false, lines: [], textAfterCursor: false)
        }
        let upToCursor = snap.rows.filter { $0.absoluteRow <= snap.cursorRow }.suffix(6)
        var lines: [String] = []
        var after = false
        for row in upToCursor {
            if row.absoluteRow == snap.cursorRow {
                let column = min(max(0, snap.cursorColumn), row.cells.count)
                lines.append(TerminalContentRowSnapshot(absoluteRow: row.absoluteRow, cells: Array(row.cells.prefix(column))).text)
                after = row.cells.dropFirst(column).contains { !$0.isBlank && $0.text != " " }
            } else {
                lines.append(row.text)
            }
        }
        let emptyPrompt = osc133PromptCursor.map { $0.row == snap.cursorRow && $0.column == snap.cursorColumn } ?? false
        return ShellReadinessInput(connected: connected, alternateScreen: snap.bufferKind == .alt,
                                   osc133Running: osc133Running, osc133EmptyPrompt: emptyPrompt && !after,
                                   lines: lines, textAfterCursor: after)
    }

    struct ContextRead {
        var content: String
        var startLine: Int
        var endLine: Int
        var returnedLines: Int
        var hasMoreBefore: Bool
        var hasMoreAfter: Bool
        var alternateScreen: Bool
        var cursorLine: Int
        var cursorAtLineEnd: Bool
    }

    /// `terminal_read_context` (docs/ai/spec-appendix-tools.md §2.7): reads the
    /// buffer through a snapshot, so the user's selection is untouched (D-17).
    /// Line numbers are SwiftTerm's scroll-invariant row numbers.
    func readContext(range: String, startLine: Int?, maxLines: Int) -> ContextRead? {
        guard let view = terminalView else { return nil }
        let region: TerminalContentRegion
        switch range {
        case "viewport": region = .viewport
        case "lines": region = .rows(max(0, startLine ?? 0)..<(max(0, startLine ?? 0) + maxLines + 1))
        case "head": region = .all
        default: region = .history(maximumScrollbackRows: maxLines + 1)
        }
        guard let snap = view.terminalContentSnapshot(region: region) else { return nil }
        var rows = snap.rows
        // Drop blank rows below the cursor (unused screen area).
        while let last = rows.last, last.absoluteRow > snap.cursorRow, last.text.trimmingCharacters(in: .whitespaces).isEmpty {
            rows.removeLast()
        }
        var hasBefore = false, hasAfter = false
        switch range {
        case "head", "lines":
            hasAfter = rows.count > maxLines
            rows = Array(rows.prefix(maxLines))
            hasBefore = range == "lines" && (startLine ?? 0) > 0
        case "viewport":
            hasBefore = (rows.first?.absoluteRow ?? 0) > 0
            if rows.count > maxLines { rows = Array(rows.suffix(maxLines)) }
        default:
            hasBefore = rows.count > maxLines
            rows = Array(rows.suffix(maxLines))
        }
        let cursorRow = rows.first { $0.absoluteRow == snap.cursorRow }
        return ContextRead(
            content: rows.map(\.text).joined(separator: "\n"),
            startLine: rows.first?.absoluteRow ?? 0,
            endLine: rows.last?.absoluteRow ?? 0,
            returnedLines: rows.count,
            hasMoreBefore: hasBefore,
            hasMoreAfter: hasAfter,
            alternateScreen: snap.bufferKind == .alt,
            cursorLine: snap.cursorRow,
            cursorAtLineEnd: cursorRow.map { snap.cursorColumn >= $0.text.count } ?? false
        )
    }

    /// The shell flavour used to wrap AI commands.
    var aiShellKind: ShellKind { .posix }

    /// The PTY can take AI commands (false: only the invisible fallback works).
    var canExecuteInPTY: Bool { status == .connected }

    /// Input for this session's transport only (no broadcast).
    func deliverInput(_ bytes: ArraySlice<UInt8>) {
        if let encoder { transmit(encoder.convert(bytes)[...]) } else { transmit(bytes) }
    }

    /// Types text into the terminal as if the user had typed it.
    func send(_ text: String) {
        terminalView?.send(data: ArraySlice(Array(text.utf8)))
    }

    /// Types text for the user to review WITHOUT running it. Line breaks are
    /// never sent directly as Return: when the shell uses bracketed paste
    /// mode the whole text is pasted literally; otherwise newlines are folded
    /// into spaces so a pasted multi-line snippet cannot execute by itself.
    func typeWithoutRunning(_ text: String) {
        let bracketed = terminalView?.terminalInputStateSnapshot()?.bracketedPasteMode ?? false
        if bracketed, text.contains(where: { $0 == "\n" || $0 == "\r" }) {
            let wrapped = "\u{1B}[200~" + text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") + "\u{1B}[201~"
            deliverInput(ArraySlice(Array(wrapped.utf8)))
            return
        }
        let flat = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        deliverInput(ArraySlice(Array(flat.utf8)))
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

    override var aiShellKind: ShellKind { ShellKind(shellPath: shell) }

    override var canExecuteInPTY: Bool { status == .connected && process.running }

    /// Invisible fallback (fixes D-06): own process group, `-c` not `-lc`,
    /// bounded asynchronous reads, kill the whole group on timeout / cancel,
    /// a background child (`sleep 60 &`) cannot keep the call waiting.
    override func executeFallback(_ command: String, timeout: TimeInterval) async -> TerminalExecResult {
        let shell = self.shell
        var cwd = currentDirectory.flatMap { raw -> String? in
            guard raw.hasPrefix("file://"), let url = URL(string: raw), !url.path.isEmpty else { return raw }
            return url.path
        } ?? NSHomeDirectory()
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) || !isDir.boolValue { cwd = NSHomeDirectory() }
        let directory = cwd
        let flag = CancelFlag()
        let outcome = await withTaskCancellationHandler {
            await Task.detached {
                LocalFallbackExec.run(shell: shell, command: command, cwd: directory, timeout: timeout,
                                      limit: LocalFallbackExec.outputLimit, cancel: flag)
            }.value
        } onCancel: {
            flag.set()
        }
        return outcome.result(charset: charset)
    }
}
