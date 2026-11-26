// Metcatty — derived from Netcatty (electron/bridges/sessionLogStreamManager.cjs),
// GPL-3.0-or-later.
//
// One writer per recording session. `raw` appends the decoded stream as it
// arrives; `txt`/`html` keep a ``TerminalTextRenderer`` in memory and atomically
// rewrite the rendered snapshot on every flush, so the file on disk is always a
// complete, valid document.
import Foundation

/// Writes a session's terminal output to a log file.
///
/// Thread-safe (`@unchecked Sendable`): every mutation of the file handle, the
/// renderer and the buffers happens on one serial `DispatchQueue`, so ``append(_:)``
/// may be called from any thread. Failures disable further writes and are
/// reported through ``lastError`` instead of crashing the caller.
public final class SessionLogWriter: @unchecked Sendable {
    /// Flush interval for buffered data.
    public static let flushInterval: TimeInterval = 0.5
    /// Upper bound of the adaptive txt/html snapshot interval.
    public static let maxSnapshotInterval: TimeInterval = 5
    /// Buffered bytes that force an immediate flush.
    public static let maxBufferSize = 64 * 1024

    public let fileURL: URL
    public let format: SessionLogFormat
    public let hostLabel: String
    public let startTime: Date
    /// Per-line `[yyyy-MM-dd HH:mm:ss.SSS] ` prefixes (txt/html only; raw never).
    public let timestampsEnabled: Bool

    private let queue = DispatchQueue(label: "com.metcatty.session-log-writer")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let now: @Sendable () -> Date

    // Only touched on `queue`.
    private var fileHandle: FileHandle?
    private var renderer: TerminalTextRenderer?
    /// raw only: bytes waiting for the next write.
    private var textBuffer = ""
    private var bufferedBytes = 0
    /// txt/html only: chunks not yet fed to the renderer.
    private var pendingChunks: [(text: String, timestamp: Date)] = []
    /// txt/html: the renderer holds output the file on disk does not show yet.
    private var snapshotDirty = false
    /// Monotonic time (ns) of the last snapshot attempt.
    private var lastSnapshotUptime: UInt64?
    /// Minimum gap between two snapshot rewrites. Starts at ``flushInterval``
    /// and grows with the cost of a rewrite (and after failed writes), so a huge
    /// log does not spend its whole time re-rendering itself.
    private var snapshotInterval: TimeInterval = SessionLogWriter.flushInterval
    /// Last failed (non-final) snapshot write; retried on a later tick.
    private var snapshotError: Error?
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var stopCallbacks: [@Sendable (Result<URL, Error>) -> Void] = []
    /// Set while the first chunk after a bare `\r` is still expected, so the
    /// seeded prompt line is not overwritten by a carriage return.
    private var pendingInitialLineCarriageReturn = false
    private var separateInitialLine = false

    /// Serialises `_lastError`, which is readable from any thread.
    private let errorLock = NSLock()
    private var _lastError: Error?

    /// Last write error; once set, further output is dropped.
    public var lastError: Error? {
        errorLock.lock()
        defer { errorLock.unlock() }
        return _lastError
    }

    /// Queue-confined fast path used while flushing.
    private var hasFailed: Bool {
        errorLock.lock()
        defer { errorLock.unlock() }
        return _lastError != nil
    }

    // MARK: Lifecycle

    /// Creates (truncating) the log file and starts recording.
    ///
    /// - Parameters:
    ///   - fileURL: Target file; parent directories are created as needed.
    ///   - format: `raw`, `txt` or `html`.
    ///   - hostLabel: Shown in the HTML header.
    ///   - startTime: Timestamp shown in the HTML header and used for the default name.
    ///   - timestampsEnabled: Prefix each txt/html line with its arrival time.
    ///   - initialLine: Prompt already on screen when recording starts.
    ///   - alternateScreenActive: Seed the alternate-screen state (log started
    ///     inside vim/less).
    ///   - now: Clock override, for tests.
    public init(
        fileURL: URL,
        format: SessionLogFormat,
        hostLabel: String,
        startTime: Date = Date(),
        timestampsEnabled: Bool = false,
        initialLine: String = "",
        alternateScreenActive: Bool = false,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.fileURL = fileURL
        self.format = format
        self.hostLabel = hostLabel
        self.startTime = startTime
        self.timestampsEnabled = timestampsEnabled
        self.now = now

        queue.setSpecific(key: queueKey, value: 1)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )

        if format == .raw {
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: fileURL) else {
                throw SessionLogWriterError.cannotOpen(fileURL)
            }
            fileHandle = handle
        } else {
            renderer = TerminalTextRenderer(alternateScreenActive: alternateScreenActive)
            // An empty document exists before the first output arrives.
            if !FileManager.default.createFile(atPath: fileURL.path, contents: Data()) {
                throw SessionLogWriterError.cannotOpen(fileURL)
            }
        }

        if !initialLine.isEmpty {
            appendLocked(initialLine)
            // Netcatty separates the seeded prompt from data that begins with a
            // bare `\r`, which would otherwise redraw over it.
            separateInitialLine = !initialLine.hasSuffix("\n") && !initialLine.hasSuffix("\r")
            flushLocked(forceSnapshot: true)
        }

        startTimer()
    }

    deinit {
        timer?.cancel()
        timer = nil
        try? fileHandle?.close()
    }

    // MARK: Public API

    /// Whether the remote program currently owns the alternate screen
    /// (vim/less/htop). Those sessions produce no txt/html content.
    public var alternateScreenActive: Bool {
        // `stop` completions run on the queue; calling back in from there must not deadlock.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            feedPendingLocked()
            return renderer?.alternateScreenActive ?? false
        }
        return queue.sync {
            feedPendingLocked()
            return renderer?.alternateScreenActive ?? false
        }
    }

    /// Appends decoded terminal output. Safe to call from any thread; chunks are
    /// written in call order.
    public func append(_ text: String) {
        guard !text.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.stopped, !self.hasFailed else { return }
            self.appendLocked(text)
        }
    }

    /// Brings the file on disk up to date right now (txt/html rewrite the
    /// snapshot even inside the throttle window) — used before the log is
    /// opened while recording. A stopped writer just reports its file.
    public func flush(completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        let url = fileURL
        queue.async { [weak self] in
            guard let self else {
                completion(.success(url))
                return
            }
            if !self.stopped, !self.hasFailed {
                self.flushLocked(forceSnapshot: true)
            }
            if let error = self.lastError ?? self.snapshotError {
                completion(.failure(error))
            } else {
                completion(.success(self.fileURL))
            }
        }
    }

    /// Flushes buffered data, writes the final snapshot and closes the file.
    /// Safe to call repeatedly; later calls do not write again.
    public func stop(completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        let url = fileURL
        queue.async { [weak self] in
            guard let self else {
                completion(.success(url))
                return
            }
            if self.stopped {
                if let error = self.lastError {
                    completion(.failure(error))
                } else {
                    completion(.success(self.fileURL))
                }
                return
            }
            // A stop issued while another stop is finalizing joins that call.
            if !self.stopCallbacks.isEmpty {
                self.stopCallbacks.append(completion)
                return
            }
            self.stopCallbacks.append(completion)
            self.stopped = true
            let result = self.finishLocked()
            let callbacks = self.stopCallbacks
            self.stopCallbacks = []
            for callback in callbacks { callback(result) }
        }
    }

    /// Async variant of ``stop(completion:)`` that returns the final file URL.
    public func stop() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            stop { result in
                switch result {
                case .success(let url): continuation.resume(returning: url)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Queue-confined work

    private func appendLocked(_ text: String) {
        var chunk = text

        if pendingInitialLineCarriageReturn {
            pendingInitialLineCarriageReturn = false
            chunk = chunk.hasPrefix("\n") ? "\r" + chunk : "\n\r" + chunk
        } else if separateInitialLine {
            separateInitialLine = false
            if chunk == "\r" {
                pendingInitialLineCarriageReturn = true
                return
            }
            if chunk.hasPrefix("\r"), !chunk.hasPrefix("\r\n") {
                chunk = "\n" + chunk
            }
        }

        bufferLocked(chunk)
        if bufferedBytes >= Self.maxBufferSize { flushLocked() }
    }

    private func bufferLocked(_ chunk: String) {
        switch format {
        case .raw:
            textBuffer += chunk
        case .txt, .html:
            pendingChunks.append((chunk, timestampsEnabled ? now() : Date.distantPast))
        }
        bufferedBytes += chunk.utf8.count
    }

    /// raw: writes the buffer. txt/html: feeds the renderer (bounding memory)
    /// and rewrites the snapshot only when it changed and the throttle window
    /// has passed, or when `forceSnapshot` is set. A size-triggered flush
    /// therefore never re-renders the whole document for every 64 KB.
    private func flushLocked(forceSnapshot: Bool = false) {
        guard !hasFailed else { return }
        switch format {
        case .raw:
            defer {
                textBuffer = ""
                bufferedBytes = 0
            }
            guard !textBuffer.isEmpty, let handle = fileHandle else { return }
            do {
                try handle.write(contentsOf: Data(textBuffer.utf8))
            } catch {
                fail(error)
            }

        case .txt, .html:
            feedPendingLocked()
            guard let renderer, snapshotDirty || (forceSnapshot && snapshotError != nil) else { return }
            if !forceSnapshot, let last = lastSnapshotUptime {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- last) / 1_000_000_000
                if elapsed < snapshotInterval { return }
            }
            writeSnapshot(renderer: renderer, final: false)
        }
    }

    /// Feeds buffered txt/html chunks to the renderer.
    private func feedPendingLocked() {
        guard let renderer, !pendingChunks.isEmpty else { return }
        for chunk in pendingChunks {
            renderer.feed(chunk.text, timestamp: timestampsEnabled ? chunk.timestamp : nil)
        }
        pendingChunks = []
        bufferedBytes = 0
        snapshotDirty = true
    }

    /// Atomically rewrites the txt/html document. A failed intermediate write
    /// is retried later with a growing back-off (like Netcatty's snapshot
    /// retry); only a failed *final* write disables the writer.
    private func writeSnapshot(renderer: TerminalTextRenderer, final: Bool) {
        let started = DispatchTime.now().uptimeNanoseconds
        lastSnapshotUptime = started
        let content: String
        switch format {
        case .html:
            let body = renderer.htmlContent { line, timestamp in
                guard self.timestampsEnabled, let timestamp else { return line }
                return SessionLogNaming.timestampedLine(line, timestamp: timestamp)
            }
            content = SessionLogHTML.wrap(htmlContent: body, hostLabel: hostLabel, startTime: startTime)
        case .txt:
            content = renderer.plainText { line, timestamp in
                guard self.timestampsEnabled, let timestamp else { return line }
                return SessionLogNaming.timestampedLine(line, timestamp: timestamp)
            }
        case .raw:
            return
        }
        do {
            try Data(content.utf8).write(to: fileURL, options: .atomic)
            snapshotDirty = false
            snapshotError = nil
            // Keep rewrites to roughly a fifth of the queue's time.
            let cost = Double(DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000_000
            snapshotInterval = min(Self.maxSnapshotInterval, max(Self.flushInterval, cost * 4))
        } catch {
            if final {
                fail(error)
            } else {
                snapshotError = error
                snapshotInterval = min(Self.maxSnapshotInterval, max(Self.flushInterval, snapshotInterval * 2))
            }
        }
    }

    private func finishLocked() -> Result<URL, Error> {
        timer?.cancel()
        timer = nil

        if !hasFailed {
            // A lone trailing `\r` still means "redraw this line".
            if pendingInitialLineCarriageReturn {
                pendingInitialLineCarriageReturn = false
                bufferLocked("\n\r")
            }
            if format == .raw {
                flushLocked()
            } else if let renderer {
                feedPendingLocked()
                // Drop a half-received escape sequence so the final document is clean.
                renderer.finish()
                writeSnapshot(renderer: renderer, final: true)
            }
        }

        if let handle = fileHandle {
            do { try handle.close() } catch { fail(error) }
            fileHandle = nil
        }
        pendingChunks = []
        textBuffer = ""
        bufferedBytes = 0

        if let error = lastError { return .failure(error) }
        return .success(fileURL)
    }

    private func fail(_ error: Error) {
        errorLock.lock()
        if _lastError == nil { _lastError = error }
        errorLock.unlock()

        // Keep the handle valid for closing, but stop accepting output.
        pendingChunks = []
        textBuffer = ""
        bufferedBytes = 0
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.flushInterval,
            repeating: Self.flushInterval,
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped, !self.hasFailed else { return }
            self.flushLocked()
        }
        timer.resume()
        self.timer = timer
    }
}

/// Errors thrown by ``SessionLogWriter``.
public enum SessionLogWriterError: Error, LocalizedError {
    case cannotOpen(URL)

    public var errorDescription: String? {
        switch self {
        case .cannotOpen(let url): return "Cannot open session log at \(url.path)"
        }
    }
}
