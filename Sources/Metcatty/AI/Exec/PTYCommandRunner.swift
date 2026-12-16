// Metcatty — GPL-3.0-or-later.
// Runs AI commands in the user's visible terminal (docs/ai/netcatty-catty-spec.md
// §7.3–§7.5; docs/ai/spec-appendix-tools.md §3, §5.4). Local shells and SSH
// shells use the same code: the wrapped command is typed with `deliverInput`
// (this session only, never broadcast — D-08), its output is read through an
// output tap, and the wrapper echo / marker lines are hidden from the screen.
//
// Steps: lock → state check → wait (≤30 s) for an idle prompt → clear pending
// input → type wrapper → wait for `_S` → collect output (no-output timeout
// 60 s) → `_E:<rc>` → clean → release. Cancellation sends ^C (again after
// 150 ms, then every 5 s) and gives up after 30 s; while still waiting for
// the prompt nothing is typed at all.
import Foundation
import MetcattyCore

struct TerminalExecResult: Sendable {
    /// Cleaned output (PTY: stdout and stderr merged).
    var stdout: String = ""
    var stderr: String = ""
    var exitCode: Int?
    var error: String?
    /// `SHELL_READINESS_UNKNOWN` / `SHELL_NOT_READY` / `SESSION_BUSY`.
    var code: String?
    var timedOut = false
    var cancelled = false
    /// The capture buffer dropped its oldest part.
    var outputTruncated = false
    /// Ran through the invisible fallback (not shown in the terminal).
    var invisible = false
    /// Nothing was typed into the terminal.
    var notSent = false

    static func failure(_ message: String, code: String? = nil, notSent: Bool = true) -> TerminalExecResult {
        TerminalExecResult(error: message, code: code, notSent: notSent)
    }
}

/// Thread-safe cancellation flag shared with detached work.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

@MainActor
final class PTYCommandRunner {
    /// No-output timeout (Netcatty `commandTimeoutMs`, default 60 s).
    var inactivityTimeout: TimeInterval = 60
    /// Budget for the shell to show an idle prompt before typing.
    var promptWait: TimeInterval = 30
    /// Poll interval of the readiness check.
    var pollInterval: Duration = .milliseconds(50)

    private var jobs: [UUID: PTYExecJob] = [:]

    /// Cancels every running command (stop button): sends ^C, does not wait.
    func cancelAll() {
        for job in jobs.values { job.requestCancel() }
    }

    /// Runs `command` in `session`. `beforeSend` is checked right before the
    /// first byte is typed (turn still current); `onSent` fires once it is.
    func execute(_ command: String, in session: TerminalSession,
                 beforeSend: @escaping @MainActor () -> Bool,
                 onSent: @escaping @MainActor () -> Void) async -> TerminalExecResult {
        guard !session.aiExecActive else {
            return .failure("Session already has another command in progress. Wait for it to finish before starting another command.",
                            code: "SESSION_BUSY")
        }
        session.aiExecActive = true
        defer { session.aiExecActive = false }

        guard session.status == .connected else { return .failure("Session is not connected") }
        if let ssh = session as? SSHSession { await ssh.ensureShellKind() }
        if !session.canExecuteInPTY || session.aiShellKind == .unsupported {
            guard !Task.isCancelled, beforeSend() else { return cancelledBeforeStart() }
            onSent()
            var result = await session.executeFallback(command, timeout: inactivityTimeout)
            result.invisible = true
            return result
        }

        // 1. Wait for an idle prompt (nothing is typed while waiting).
        let deadline = Date().addingTimeInterval(promptWait)
        var ready = false
        while !ready {
            if Task.isCancelled { return cancelledBeforeStart() }
            switch ShellReadiness.observe(session.readinessInput()) {
            case .ready: ready = true
            case .busy(let reason) where reason == "Session is not connected":
                return .failure("Session is not connected")
            default:
                if Date() >= deadline {
                    switch ShellReadiness.classifyTimeout(session.readinessInput()) {
                    case .ready: ready = true
                    case .busy(let reason):
                        return .failure("Shell prompt is not ready (startup, busy program, pending input, or unrecognized prompt); no command was sent. \(reason).",
                                        code: "SHELL_NOT_READY")
                    case .unknown:
                        return .failure(PTYExecProtocol.readinessUnknownMessage, code: "SHELL_READINESS_UNKNOWN")
                    }
                } else {
                    try? await Task.sleep(for: pollInterval)
                }
            }
        }
        // 2. Last check before typing (stop may have happened while waiting).
        guard !Task.isCancelled, beforeSend() else { return cancelledBeforeStart() }

        // 3. Type and wait. The job runs outside this task's cancellation so its
        //    ^C / prompt handling completes; cancellation is forwarded to it.
        let job = PTYExecJob(session: session, command: command, kind: session.aiShellKind,
                             inactivityTimeout: inactivityTimeout)
        jobs[session.id] = job
        defer { jobs[session.id] = nil }
        job.start()
        onSent()
        return await withTaskCancellationHandler {
            await job.result()
        } onCancel: {
            Task { @MainActor in job.requestCancel() }
        }
    }

    private func cancelledBeforeStart() -> TerminalExecResult {
        var r = TerminalExecResult.failure("Cancelled")
        r.cancelled = true
        r.exitCode = 130
        return r
    }
}

/// One command typed into one terminal.
@MainActor
final class PTYExecJob {
    let session: TerminalSession
    let command: String
    let kind: ShellKind
    let marker = PTYExecProtocol.makeMarker()
    let inactivityTimeout: TimeInterval

    private var parser: PTYExecParser
    private var tap: UUID?
    private var sentAt = Date()
    private var lastOutputAt = Date()
    private var cancelRequestedAt: Date?
    private var lastInterruptAt: Date?
    private var interruptCount = 0
    private var timedOutAt: Date?
    private var finalResult: TerminalExecResult?
    private var waiters: [CheckedContinuation<TerminalExecResult, Never>] = []
    private var monitor: Task<Void, Never>?
    private var feeder: Task<Void, Never>?

    init(session: TerminalSession, command: String, kind: ShellKind, inactivityTimeout: TimeInterval) {
        self.session = session
        self.command = command
        self.kind = kind
        self.inactivityTimeout = inactivityTimeout
        parser = PTYExecParser(marker: marker)
    }

    func start() {
        session.installDisplayFilter(MarkerDisplayFilter(marker: marker))
        tap = session.addOutputTap { [weak self] text in self?.received(text) }
        // The user sees the plain command instead of the hidden wrapper.
        session.terminalView?.feed(text: PTYExecProtocol.syntheticEcho(command))
        let typed = PTYExecProtocol.clearPendingInput + PTYExecProtocol.wrap(command, kind: kind, marker: marker)
        let chunks = PTYExecProtocol.inputChunks(typed)
        session.deliverInput(ArraySlice(Array(chunks[0].utf8)))
        if chunks.count > 1 {
            // Large input is paced: the tty input queue (~1 KiB) drops what the
            // line editor has not read yet (Netcatty paces probe input the same way).
            feeder = Task { @MainActor [weak self] in
                for chunk in chunks.dropFirst() {
                    try? await Task.sleep(for: .milliseconds(PTYExecProtocol.inputChunkDelayMs))
                    guard let self, self.finalResult == nil, self.cancelRequestedAt == nil else { return }
                    self.session.deliverInput(ArraySlice(Array(chunk.utf8)))
                }
            }
        }
        sentAt = Date()
        lastOutputAt = sentAt
        monitor = Task { @MainActor [weak self] in
            while let self, self.finalResult == nil {
                self.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func result() async -> TerminalExecResult {
        if let finalResult { return finalResult }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func requestCancel() {
        guard finalResult == nil, cancelRequestedAt == nil else { return }
        cancelRequestedAt = Date()
        if parser.finished { return }
        interrupt()
    }

    private func interrupt() {
        lastInterruptAt = Date()
        interruptCount += 1
        // Ctrl+C as terminal data (not an SSH signal request).
        session.deliverInput([0x03][...])
    }

    private func received(_ text: String) {
        guard finalResult == nil else { return }
        lastOutputAt = Date()
        if parser.feed(text) { finishFromMarker() }
    }

    private func tick() {
        guard finalResult == nil else { return }
        let now = Date()
        if !session.status.isLive {
            finish(error: "Stream closed unexpectedly")
            return
        }
        if let t0 = cancelRequestedAt {
            let elapsed = now.timeIntervalSince(t0)
            if elapsed >= 30 {
                finish(error: "Cancelled (forced — process may still be running)", cancelled: true)
            } else if !parser.started && elapsed >= 2 && interruptCount >= 2 {
                // Cancelled before the command started and nothing came back: give up quietly.
                finish(error: "Cancelled", cancelled: true)
            } else if let last = lastInterruptAt,
                      (interruptCount == 1 && now.timeIntervalSince(last) >= 0.15) || now.timeIntervalSince(last) >= 5 {
                interrupt()
            }
            return
        }
        if let t = timedOutAt {
            // After the timeout ^C, give the wrapper a moment to print `_E`.
            if now.timeIntervalSince(t) >= 3 { finish(error: timeoutMessage(), timedOut: true) }
            return
        }
        if !parser.started, now.timeIntervalSince(sentAt) >= inactivityTimeout {
            timedOutAt = now
            interrupt()
            finish(error: "Command startup timed out — start marker never arrived", timedOut: true)
            return
        }
        if parser.started, now.timeIntervalSince(lastOutputAt) >= inactivityTimeout {
            timedOutAt = now
            interrupt()
        }
    }

    private func timeoutMessage() -> String { "Command timed out after \(Int(inactivityTimeout))s without output" }

    private func finishFromMarker() {
        if cancelRequestedAt != nil {
            finish(error: "Cancelled", cancelled: true)
        } else if timedOutAt != nil {
            finish(error: timeoutMessage(), timedOut: true)
        } else {
            finish(error: nil)
        }
    }

    private func finish(error: String?, cancelled: Bool = false, timedOut: Bool = false) {
        guard finalResult == nil else { return }
        if let tap { session.removeOutputTap(tap) }
        tap = nil
        session.retireDisplayFilter(marker: marker, linger: parser.finished ? .seconds(1) : .seconds(5))
        monitor?.cancel()
        feeder?.cancel()
        var r = TerminalExecResult()
        r.stdout = PTYExecProtocol.cleanOutput(parser.output, marker: marker)
        r.exitCode = parser.exitCode ?? (cancelled ? 130 : (error == nil ? 0 : -1))
        r.error = error
        r.cancelled = cancelled
        r.timedOut = timedOut
        r.outputTruncated = parser.droppedBytes > 0
        finalResult = r
        let pending = waiters
        waiters = []
        for w in pending { w.resume(returning: r) }
    }
}
