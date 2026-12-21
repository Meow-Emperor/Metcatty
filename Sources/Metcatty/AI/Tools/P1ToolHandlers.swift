// Metcatty — GPL-3.0-or-later.
// Catty Agent P1 tools (stage 5, docs/ai/netcatty-catty-spec.md §7.1):
// background terminal jobs, SFTP, snippets, port forwarding, sessions,
// workspace info and read-only vault hosts. Every write tool goes through
// `evaluateTool` (observer / blocklist / grants / approval / timeout).
import Foundation
import MetcattyCore
import SwiftUI

// MARK: - Background terminal job

/// One long-running command typed into the visible terminal (`terminal_start`).
/// Reuses the stage-3 wrapper + marker protocol; output is kept in a 256 KiB
/// sliding window and polled incrementally by `terminal_poll`.
@MainActor
final class PTYBackgroundJob {
    enum Status: String { case running, stopping, completed, failed, cancelled }

    let id: String
    let chatId: String
    let session: TerminalSession
    let command: String
    let marker = PTYExecProtocol.makeMarker()
    let startedAt = Date()
    private(set) var updatedAt = Date()
    private(set) var status: Status = .running
    private(set) var errorText: String?
    private(set) var finishedAt: Date?

    private var parser: PTYExecParser
    private var tap: UUID?
    private var monitor: Task<Void, Never>?
    private var feeder: Task<Void, Never>?
    private var baseOffset = 0
    /// Absolute character offset of `cachedClean[0]`; monotonically non-decreasing.
    private var windowBase = 0
    private var cachedClean = ""
    private var stoppingSince: Date?
    private var lastInterruptAt: Date?
    private var interruptCount = 0
    private var didCleanup = false

    static let maxOutputChars = 256 * 1024
    static let keepFinishedSeconds: TimeInterval = 10 * 60

    init(chatId: String, session: TerminalSession, command: String) {
        self.chatId = chatId
        self.session = session
        self.command = command
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let rand = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        self.id = "job_\(String(ms, radix: 36))_\(rand)"
        self.parser = PTYExecParser(marker: marker)
    }

    var isFinished: Bool { status == .completed || status == .failed || status == .cancelled }
    var exitCode: Int? { parser.exitCode }

    func start() {
        session.aiExecActive = true
        session.installDisplayFilter(MarkerDisplayFilter(marker: marker))
        tap = session.addOutputTap { [weak self] text in self?.received(text) }
        session.terminalView?.feed(text: PTYExecProtocol.syntheticEcho(command))
        let typed = PTYExecProtocol.clearPendingInput + PTYExecProtocol.wrap(command, kind: session.aiShellKind, marker: marker)
        let chunks = PTYExecProtocol.inputChunks(typed)
        session.deliverInput(ArraySlice(Array(chunks[0].utf8)))
        if chunks.count > 1 {
            feeder = Task { @MainActor [weak self] in
                for chunk in chunks.dropFirst() {
                    try? await Task.sleep(for: .milliseconds(PTYExecProtocol.inputChunkDelayMs))
                    guard let self, !self.isFinished, self.stoppingSince == nil else { return }
                    self.session.deliverInput(ArraySlice(Array(chunk.utf8)))
                }
            }
        }
        monitor = Task { @MainActor [weak self] in
            while let self, !self.isFinished {
                self.tick()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func received(_ text: String) {
        guard !isFinished else { return }
        updatedAt = Date()
        if parser.feed(text) { finishFromMarker() }
    }

    private func finishFromMarker() {
        if status == .stopping {
            finish(.cancelled, error: String(localized: "Cancellation requested"))
        } else if parser.exitCode == 0 {
            finish(.completed, error: nil)
        } else {
            let code = parser.exitCode ?? -1
            finish(.failed, error: "Command exited with code \(code)")
        }
    }

    private func finish(_ newStatus: Status, error: String?) {
        guard !isFinished else { return }
        status = newStatus
        errorText = error
        updatedAt = Date()
        finishedAt = Date()
        refreshClean()
        cleanup()
    }

    private func cleanup() {
        guard !didCleanup else { return }
        didCleanup = true
        if let tap { session.removeOutputTap(tap) }
        tap = nil
        if !parser.finished {
            session.retireDisplayFilter(marker: marker, linger: .seconds(2))
        } else {
            session.retireDisplayFilter(marker: marker, linger: .seconds(2))
        }
        monitor?.cancel()
        feeder?.cancel()
        if session.aiExecActive { session.aiExecActive = false }
    }

    deinit {
        // A completed / forgotten job may still be alive only through its
        // monitor task; cancel it so it cannot keep the job or its session
        // alive. The session lock itself is released by cleanup()/abandon().
        monitor?.cancel()
        feeder?.cancel()
    }

    private func interrupt() {
        lastInterruptAt = Date()
        interruptCount += 1
        session.deliverInput([0x03][...])
    }

    func requestStop() {
        guard !isFinished else { return }
        if status == .running {
            status = .stopping
            errorText = String(localized: "Cancellation requested")
            updatedAt = Date()
            stoppingSince = Date()
            interrupt()
        }
    }

    private func tick() {
        guard !isFinished else { return }
        let now = Date()
        if !session.status.isLive {
            finish(.failed, error: "Stream closed unexpectedly")
            return
        }
        if let since = stoppingSince {
            if now.timeIntervalSince(since) >= 30 {
                finish(.cancelled, error: "Cancelled (forced — process may still be running)")
            } else if let last = lastInterruptAt, now.timeIntervalSince(last) >= 5 {
                interrupt()
            }
            return
        }
        if now.timeIntervalSince(startedAt) >= 3600 {
            requestStop()
        }
        if !parser.started, now.timeIntervalSince(startedAt) >= 30 {
            finish(.failed, error: "Command startup timed out — start marker never arrived")
            return
        }
    }

    private func refreshClean() {
        let clean = PTYExecProtocol.cleanOutput(parser.output, marker: marker)
        var text = clean
        // Resolve where the new clean text starts in absolute offsets. The
        // parser keeps a 2 MiB tail, so once it drops bytes the clean text
        // shrinks from the front; anchor on an overlap with what we already
        // returned instead of recomputing a relative offset (which used to
        // freeze `nextOffset` forever after 2 MiB).
        var startAbs: Int
        if clean == cachedClean || clean.hasPrefix(cachedClean) {
            startAbs = windowBase
        } else if cachedClean.isEmpty {
            startAbs = windowBase
        } else {
            let old = Array(cachedClean)
            var shift: Int?
            // Anchor a slice from the middle of the old text (constant size,
            // linear search) to find how far the window slid forward.
            let anchorLen = min(48, old.count)
            let anchorStart = max(0, old.count / 3)
            let anchor = String(old[anchorStart..<min(old.count, anchorStart + anchorLen)])
            if !anchor.isEmpty, let r = clean.range(of: anchor) {
                let p = clean.distance(from: clean.startIndex, to: r.lowerBound)
                shift = p - anchorStart
            }
            if shift == nil {
                let headLen = min(32, old.count)
                let head = String(old[..<headLen])
                if !head.isEmpty, let r = clean.range(of: head) {
                    shift = clean.distance(from: clean.startIndex, to: r.lowerBound)
                }
            }
            if let s = shift {
                startAbs = windowBase + max(0, s)
            } else {
                // Everything we held was dropped from the raw capture: the new
                // text begins after the old end (monotonic, gap acknowledged).
                startAbs = windowBase + cachedClean.count
            }
        }
        if text.count > Self.maxOutputChars {
            let drop = text.count - Self.maxOutputChars
            startAbs += drop
            text = String(text.suffix(Self.maxOutputChars))
        }
        startAbs = max(startAbs, windowBase)
        windowBase = startAbs
        baseOffset = startAbs
        cachedClean = text
    }

    /// Releases the terminal immediately (chat stop / delete / eviction).
    func abandon() {
        if !isFinished {
            status = .cancelled
            errorText = String(localized: "Cancellation requested")
            updatedAt = Date()
            finishedAt = Date()
        }
        cleanup()
    }

    /// Snapshot for terminal_poll / terminal_stop.
    func snapshot(offset: Int, fit: (JSONValue) -> JSONValue) -> JSONValue {
        if !isFinished { refreshClean() }
        let total = cachedClean.count
        let endOffset = windowBase + total
        let requested = max(0, offset)
        let start = max(0, min(requested - windowBase, total))
        let output = start < total ? String(cachedClean.dropFirst(start)) : ""
        // nextOffset never moves backwards, even if the caller passed an offset
        // beyond what has been produced so far.
        let nextOffset = max(endOffset, requested)
        var o: [String: JSONValue] = [
            "ok": .bool(true), "jobId": .string(id), "sessionId": .string(session.id.uuidString),
            "command": .string(command), "status": .string(status.rawValue), "completed": .bool(isFinished),
            "startedAt": .number(startedAt.timeIntervalSince1970 * 1000),
            "updatedAt": .number(updatedAt.timeIntervalSince1970 * 1000),
            "output": .string(output), "nextOffset": .number(Double(nextOffset)),
            "totalOutputChars": .number(Double(endOffset)),
            "outputBaseOffset": .number(Double(windowBase)), "outputTruncated": .bool(windowBase > 0 && requested < windowBase),
            "recommendedPollIntervalMs": .number(30000),
        ]
        if let exitCode = parser.exitCode { o["exitCode"] = .number(Double(exitCode)) } else { o["exitCode"] = .null }
        if let errorText { o["error"] = .string(errorText) } else { o["error"] = .null }
        return fit(.object(o))
    }
}

// MARK: - P1 handlers

extension AIAgentRuntime {
    /// Dispatch for the 25 P1 tools. Returns nil for unknown tool names.
    func handleP1(_ call: AIToolCall, args: ToolArguments, ctx: AIToolContext) async -> JSONValue? {
        switch call.function.name {
        case CattyTools.terminalStart.name: return await terminalStart(args, call: call, ctx: ctx)
        case CattyTools.terminalPoll.name: return terminalPoll(args, ctx)
        case CattyTools.terminalStop.name: return terminalStop(args, ctx)
        case CattyTools.sftpList.name: return await sftpList(args, call: call, ctx: ctx)
        case CattyTools.sftpStat.name: return await sftpStat(args, call: call, ctx: ctx)
        case CattyTools.sftpHome.name: return await sftpHome(args, call: call, ctx: ctx)
        case CattyTools.sftpReadFile.name: return await sftpReadFile(args, call: call, ctx: ctx)
        case CattyTools.sftpWriteFile.name: return await sftpWriteFile(args, call: call, ctx: ctx)
        case CattyTools.sftpMkdir.name: return await sftpMkdir(args, call: call, ctx: ctx)
        case CattyTools.sftpDelete.name: return await sftpDelete(args, call: call, ctx: ctx)
        case CattyTools.sftpRename.name: return await sftpRename(args, call: call, ctx: ctx)
        case CattyTools.sftpChmod.name: return await sftpChmod(args, call: call, ctx: ctx)
        case CattyTools.snippetsList.name: return snippetsList(ctx)
        case CattyTools.snippetsGet.name: return snippetsGet(args, ctx)
        case CattyTools.snippetsRun.name: return await snippetsRun(args, call: call, ctx: ctx)
        case CattyTools.portforwardRulesList.name: return portforwardRulesList(ctx)
        case CattyTools.portforwardTunnelsList.name: return portforwardTunnelsList(ctx)
        case CattyTools.portforwardStart.name: return await portforwardStart(args, call: call, ctx: ctx)
        case CattyTools.portforwardStop.name: return await portforwardStop(args, call: call, ctx: ctx)
        case CattyTools.sessionReconnect.name: return await sessionReconnect(args, call: call, ctx: ctx)
        case CattyTools.sessionClose.name: return await sessionClose(args, call: call, ctx: ctx)
        case CattyTools.workspaceGetInfo.name: return workspaceGetInfo(ctx)
        case CattyTools.workspaceGetSessionInfo.name: return workspaceGetSessionInfo(args, ctx)
        case CattyTools.vaultHostsList.name: return vaultHostsList(args, ctx)
        case CattyTools.hostGet.name: return hostGet(args, ctx)
        default: return nil
        }
    }

    private func hostIdOf(_ session: TerminalSession) -> String? {
        (session as? SSHSession)?.host.id ?? session.hostId
    }

    private func sessionError(_ raw: String, in ctx: AIToolContext) -> JSONValue {
        let available = scopeSessions(ctx.session).map(\.id.uuidString).joined(separator: ", ")
        return Self.error("Session \"\(raw)\" is not in the current scope. Available sessions: \(available)")
    }

    private func errorJSON(_ error: Error) -> JSONValue {
        Self.error(error.localizedDescription)
    }

    /// Converts a gate string (already JSON for errors, plain text for denials) back into a JSONValue.
    private func gateResult(_ denied: String) -> JSONValue {
        if let data = denied.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
            return value
        }
        return .string(denied)
    }

    // MARK: Background jobs

    private func terminalStart(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        let task = args.rawString("sessionId")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let command = args.rawString("command") ?? ""
        guard !task.isEmpty, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.error("sessionId and command are required")
        }
        guard let session = session(withId: task, in: ctx.session) else { return sessionError(task, in: ctx) }
        if session.aiExecActive {
            return Self.error("Session already has a long-running command in progress. Wait for it to finish or stop it before starting another command.")
        }
        guard session.status == .connected else { return Self.error("Session is not connected") }
        if let ssh = session as? SSHSession { await ssh.ensureShellKind() }
        guard session.canExecuteInPTY, session.aiShellKind != .unsupported else {
            return Self.error("Background execution currently supports shell-backed PTY sessions only.")
        }
        if ctx.run.backgroundJobs.values.contains(where: { $0.session === session && !$0.isFinished }) {
            return Self.error("Session already has a long-running command in progress. Wait for it to finish or stop it before starting another command.")
        }
        let card = self.card(for: call, ctx)
        let spec = CattyTools.terminalStart
        if let denied = await evaluateTool(call, spec: spec, ctx: ctx, card: card, targetLabel: targetName(session),
                                           command: command, hostId: hostIdOf(session), sessionId: session.id.uuidString,
                                           skipShellRules: isSerial(session)) {
            return gateResult(denied)
        }
        // The session may have been taken by another job while the card waited.
        if session.aiExecActive || ctx.run.backgroundJobs.values.contains(where: { $0.session === session && !$0.isFinished }) {
            card.status = .notSent
            card.detail = String(localized: "Session already has a long-running command in progress")
            return Self.error("Session already has a long-running command in progress. Wait for it to finish or stop it before starting another command.")
        }
        // Hold the session while waiting for the prompt so a concurrent
        // terminal_execute cannot type into the same terminal in between.
        session.aiExecActive = true
        var handedToJob = false
        defer { if !handedToJob { session.aiExecActive = false } }
        // Wait for an idle prompt (same rule as terminal_execute).
        var ready = false
        let deadline = Date().addingTimeInterval(30)
        while !ready {
            if Task.isCancelled || !ctx.run.engine.isCurrent(ctx.turn) {
                card.status = .cancelled
                return Self.error("Cancelled")
            }
            switch ShellReadiness.observe(session.readinessInput()) {
            case .ready: ready = true
            case .busy(let reason) where reason == "Session is not connected":
                card.status = .failed
                card.detail = String(localized: "Session is not connected")
                return Self.error("Session is not connected")
            default:
                if Date() >= deadline {
                    switch ShellReadiness.classifyTimeout(session.readinessInput()) {
                    case .ready: ready = true
                    case .busy(let reason):
                        card.status = .notSent
                        card.detail = reason
                        return Self.error("Shell prompt is not ready; the job was not started. \(reason)")
                    case .unknown:
                        card.status = .notSent
                        card.detail = String(localized: "Prompt not recognized; nothing was typed")
                        return .object([
                            "content": .array([.object(["type": .string("text"), "text": .string(PTYExecProtocol.readinessUnknownMessage)])]),
                            "code": .string("SHELL_READINESS_UNKNOWN"),
                        ])
                    }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        let job = PTYBackgroundJob(chatId: ctx.chatId, session: session, command: command)
        ctx.run.backgroundJobs[job.id] = job
        pruneBackgroundJobs(ctx.run)
        // Remove old finished jobs of the same session before starting.
        for (key, old) in ctx.run.backgroundJobs where old.session === session && old.isFinished { ctx.run.backgroundJobs[key] = nil }
        handedToJob = true
        job.start()
        ctx.run.engine.noteToolExecuting(call.id, turn: ctx.turn)
        card.output = nil
        card.status = .completed
        card.detail = String(localized: "Background job started: \(job.id)")
        return fit(.object([
            "ok": .bool(true), "jobId": .string(job.id), "sessionId": .string(session.id.uuidString),
            "command": .string(command), "status": .string("running"),
            "startedAt": .number(job.startedAt.timeIntervalSince1970 * 1000),
            "outputMode": .string("foreground-mirrored"), "recommendedPollIntervalMs": .number(30000),
        ]), spec, ctx)
    }

    private func pruneBackgroundJobs(_ run: Run) {
        let now = Date()
        for (key, job) in run.backgroundJobs {
            if let finishedAt = job.finishedAt, now.timeIntervalSince(finishedAt) > PTYBackgroundJob.keepFinishedSeconds {
                run.backgroundJobs[key] = nil
            }
        }
    }

    private func terminalPoll(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        guard let jobId = args.string("jobId")?.trimmingCharacters(in: .whitespacesAndNewlines), !jobId.isEmpty else {
            return Self.error("jobId is required")
        }
        pruneBackgroundJobs(ctx.run)
        guard let job = ctx.run.backgroundJobs[jobId], job.chatId == ctx.chatId else {
            return Self.error("Background job not found")
        }
        let offset = args.int("offset") ?? 0
        let spec = CattyTools.terminalPoll
        return job.snapshot(offset: offset) { fit($0, spec, ctx) }
    }

    private func terminalStop(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        guard let jobId = args.string("jobId")?.trimmingCharacters(in: .whitespacesAndNewlines), !jobId.isEmpty else {
            return Self.error("jobId is required")
        }
        guard let job = ctx.run.backgroundJobs[jobId], job.chatId == ctx.chatId else {
            return Self.error("Background job not found")
        }
        job.requestStop()
        let spec = CattyTools.terminalStop
        return job.snapshot(offset: 0) { fit($0, spec, ctx) }
    }

    // MARK: SFTP

    /// Opens a file backend for the session (SFTP for SSH, local disk for local shells).
    private func sftpBackend(for session: TerminalSession) async throws -> (any FileBackend, Bool) {
        if let ssh = session as? SSHSession {
            guard session.status == .connected, let conn = ssh.connection else {
                throw NSError(domain: "MetcattyAI", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: String(localized: "Session is not connected")])
            }
            let sftp = try await conn.client.openSFTP()
            return (SFTPFileBackend(sftp: sftp, ownedConnection: nil, execClient: conn.client), true)
        }
        return (LocalFileBackend.shared, false)
    }

    private func withSFTP(_ args: ToolArguments, _ ctx: AIToolContext,
                          _ body: (any FileBackend, TerminalSession) async throws -> JSONValue) async -> JSONValue {
        guard let raw = args.string("sessionId")?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return Self.error("sessionId is required")
        }
        guard let session = session(withId: raw, in: ctx.session) else { return sessionError(raw, in: ctx) }
        do {
            let (backend, owned) = try await sftpBackend(for: session)
            defer { if owned { Task { await backend.close() } } }
            return try await body(backend, session)
        } catch {
            return errorJSON(error)
        }
    }

    private func resolveSFTPPath(_ raw: String, _ backend: any FileBackend) async throws -> String {
        if raw == "~" { return try await backend.home() }
        if raw.hasPrefix("~/") {
            let home = try await backend.home()
            return (home as NSString).appendingPathComponent(String(raw.dropFirst(2)))
        }
        return raw
    }

    private func approveSFTPWrite(_ spec: AgentToolSpec, _ call: AIToolCall, _ session: TerminalSession,
                                  _ ctx: AIToolContext, summary: String,
                                  forceApproval: Bool = false) async -> String? {
        let card = self.card(for: call, ctx)
        return await evaluateTool(call, spec: spec, ctx: ctx, card: card, targetLabel: targetName(session),
                                  command: nil, hostId: hostIdOf(session), sessionId: session.id.uuidString,
                                  forceApproval: forceApproval, summary: summary)
    }

    /// Human-readable action text for approval cards of non-command tools.
    private func sftpPreview(_ content: String, limit: Int = 240) -> String {
        let head = String(content.prefix(limit))
        return content.count > limit ? head + "…" : head
    }

    private func localFileApprovalSummary(_ action: String, path: String, session: TerminalSession,
                                          extra: String? = nil) -> String {
        var parts = [action, path]
        if let extra, !extra.isEmpty { parts.append(extra) }
        if session.isLocal { parts.append(String(localized: "local files")) }
        return parts.joined(separator: " — ")
    }

    private func entryJSON(_ e: FileEntry) -> JSONValue {
        var o: [String: JSONValue] = [
            "name": .string(e.name), "path": .string(e.path), "isDirectory": .bool(e.isDirectory),
            "isSymlink": .bool(e.isSymlink),
        ]
        if let size = e.size { o["size"] = .number(Double(size)) }
        if let modified = e.modified { o["modified"] = .number(modified.timeIntervalSince1970 * 1000) }
        if let p = e.permissions { o["permissions"] = .string(String(p & 0o7777, radix: 8)) }
        if let owner = e.owner { o["owner"] = .string(owner) }
        return .object(o)
    }

    private func sftpList(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let rawPath = args.string("path"), !rawPath.isEmpty else { return Self.error("path is required") }
        let spec = CattyTools.sftpList
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session), session.isLocal,
           let denied = await approveSFTPWrite(spec, call, session, ctx,
                                               summary: localFileApprovalSummary(String(localized: "List local directory"), path: rawPath, session: session),
                                               forceApproval: true) {
            return gateResult(denied)
        }
        return await withSFTP(args, ctx) { backend, session in
            let path = try await resolveSFTPPath(rawPath, backend)
            let entries = try await backend.list(path)
            let card = self.card(for: call, ctx)
            card.target = targetName(session)
            let value = JSONValue.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                "entries": .array(entries.map { self.entryJSON($0) }),
            ])
            return self.fit(value, spec, ctx)
        }
    }

    private func sftpStat(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let rawPath = args.string("path"), !rawPath.isEmpty else { return Self.error("path is required") }
        let spec = CattyTools.sftpStat
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session), session.isLocal,
           let denied = await approveSFTPWrite(spec, call, session, ctx,
                                               summary: localFileApprovalSummary(String(localized: "Inspect local file"), path: rawPath, session: session),
                                               forceApproval: true) {
            return gateResult(denied)
        }
        return await withSFTP(args, ctx) { backend, session in
            let path = try await resolveSFTPPath(rawPath, backend)
            let card = self.card(for: call, ctx)
            card.target = targetName(session)
            if let entry = try await backend.stat(path) {
                return self.fit(.object([
                    "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                    "exists": .bool(true), "entry": self.entryJSON(entry),
                ]), spec, ctx)
            }
            return self.fit(.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                "exists": .bool(false),
            ]), spec, ctx)
        }
    }

    private func sftpHome(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        let spec = CattyTools.sftpHome
        return await withSFTP(args, ctx) { backend, session in
            let home = try await backend.home()
            let card = self.card(for: call, ctx)
            card.target = targetName(session)
            return self.fit(.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "home": .string(home),
            ]), spec, ctx)
        }
    }

    private func sftpReadFile(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let rawPath = args.string("path"), !rawPath.isEmpty else { return Self.error("path is required") }
        let spec = CattyTools.sftpReadFile
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session), session.isLocal,
           let denied = await approveSFTPWrite(spec, call, session, ctx,
                                               summary: localFileApprovalSummary(String(localized: "Read local file"), path: rawPath, session: session),
                                               forceApproval: true) {
            return gateResult(denied)
        }
        return await withSFTP(args, ctx) { backend, session in
            let path = try await resolveSFTPPath(rawPath, backend)
            let fingerprint = "\(session.id.uuidString)|\(path)"
            if ctx.run.dedup.isSeen(tool: spec.name, fingerprint: fingerprint) {
                return .string("[cached] same as turn 1 for \(spec.name)")
            }
            let card = self.card(for: call, ctx)
            card.target = targetName(session)
            let data = try await backend.readAll(path, limit: 4_000_000)
            // Binary files (NUL bytes, or invalid UTF-8) are reported as
            // metadata instead of being flattened into replacement characters.
            if data.contains(0) || String(data: data, encoding: .utf8) == nil {
                ctx.run.dedup.record(tool: spec.name, fingerprint: fingerprint)
                return self.fit(.object([
                    "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                    "binary": .bool(true), "bytes": .number(Double(data.count)),
                    "note": .string("This file appears to be binary; its contents were not returned."),
                ]), spec, ctx)
            }
            let content = String(decoding: data, as: UTF8.self)
            let maxChars = self.toolOutputMaxChars
            if content.count > maxChars {
                let handle = self.outputStore.store(chatSessionId: ctx.chatId, capabilityId: spec.capabilityId, content: content)
                ctx.run.dedup.record(tool: spec.name, fingerprint: fingerprint)
                return self.fit(.object([
                    "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                    "preview": .string(TextCompression.truncateHeadTail(content, maxChars: min(maxChars, 4_000))),
                    "totalChars": .number(Double(content.count)), "handleId": .string(handle),
                    "note": .string("Full file content is kept for 30 minutes while the app is open. Use tool_output_read soon."),
                ]), spec, ctx)
            }
            ctx.run.dedup.record(tool: spec.name, fingerprint: fingerprint)
            return self.fit(.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                "content": .string(content), "totalChars": .number(Double(content.count)),
            ]), spec, ctx)
        }
    }

    private func sftpWriteFile(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let rawPath = args.string("path"), !rawPath.isEmpty,
              let content = args.string("content") else { return Self.error("path and content are required") }
        let spec = CattyTools.sftpWriteFile
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session) {
            if let blocked = sensitiveSFTPBlock(rawPath: rawPath, tool: "write", session: session) {
                return Self.error(blocked)
            }
            if let denied = await approveSFTPWrite(spec, call, session, ctx,
                                                   summary: String(localized: "Write file \(rawPath) — \(content.count) characters, preview: \(sftpPreview(content))"),
                                                   forceApproval: session.isLocal) {
                return gateResult(denied)
            }
        }
        return await withSFTP(args, ctx) { backend, session in
            let path = try await resolveSFTPPath(rawPath, backend)
            let data = Data(content.utf8)
            try await backend.writeAll(path, data: data)
            let card = self.card(for: call, ctx)
            card.status = .completed
            card.detail = String(localized: "Wrote \(data.count) bytes to \(path)")
            return self.fit(.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                "bytes": .number(Double(data.count)),
            ]), spec, ctx)
        }
    }

    private func sftpMkdir(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let rawPath = args.string("path"), !rawPath.isEmpty else { return Self.error("path is required") }
        let spec = CattyTools.sftpMkdir
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session) {
            if let blocked = sensitiveSFTPBlock(rawPath: rawPath, tool: "create directory", session: session) {
                return Self.error(blocked)
            }
            if let denied = await approveSFTPWrite(spec, call, session, ctx,
                                                   summary: String(localized: "Create directory \(rawPath)"),
                                                   forceApproval: session.isLocal) {
                return gateResult(denied)
            }
        }
        return await withSFTP(args, ctx) { backend, session in
            let path = try await resolveSFTPPath(rawPath, backend)
            try await backend.makeDirectory(path)
            let card = self.card(for: call, ctx)
            card.status = .completed
            return self.fit(.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
            ]), spec, ctx)
        }
    }

    private func sftpDelete(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let rawPath = args.string("path"), !rawPath.isEmpty else { return Self.error("path is required") }
        let spec = CattyTools.sftpDelete
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session),
           let blocked = sensitiveSFTPBlock(rawPath: rawPath, tool: "delete", session: session) {
            return Self.error(blocked)
        }
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session),
           let denied = await approveSFTPWrite(spec, call, session, ctx,
                                               summary: String(localized: "Delete \(rawPath)"),
                                               forceApproval: session.isLocal) {
            return gateResult(denied)
        }
        return await withSFTP(args, ctx) { backend, session in
            let path = try await resolveSFTPPath(rawPath, backend)
            // LSTAT, not STAT: a symlink to a directory must be unlinked as a
            // link and never walked into (T4).
            let entry = try await backend.lstat(path)
            let isSymlink = entry?.isSymlink ?? false
            let isDirectory = (entry?.isDirectory ?? false) && !isSymlink
            try await backend.remove(path, isDirectory: isDirectory)
            let card = self.card(for: call, ctx)
            card.status = .completed
            var o: [String: JSONValue] = [
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                "wasDirectory": .bool(isDirectory),
            ]
            if isSymlink { o["wasSymlink"] = .bool(true) }
            if isDirectory { o["note"] = .string("Directories are removed recursively.") }
            return self.fit(.object(o), spec, ctx)
        }
    }

    /// Paths the agent must not write or delete over SFTP (credential stores
    /// and shell init files). `nil` when the path is safe.
    private func sensitiveSFTPBlock(rawPath: String, tool: String, session: TerminalSession) -> String? {
        let home = session.isLocal ? NSHomeDirectory() : (appModel.vault.host(id: (session as? SSHSession)?.host.id ?? session.hostId ?? "")?.username.isEmpty == false ? "/home/\((session as? SSHSession)?.host.username ?? "")" : "")
        var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "~" { path = home.isEmpty ? "~" : home }
        if path.hasPrefix("~/") { path = home + String(path.dropFirst(1)) }
        let lowered = path.lowercased()
        let forbidden: [(String, String)] = [
            ("/.ssh/authorized_keys", "SSH authorized_keys"),
            ("/.ssh/authorized_keys2", "SSH authorized_keys"),
            ("/etc/passwd", "/etc/passwd"),
            ("/etc/shadow", "/etc/shadow"),
            ("/etc/sudoers", "/etc/sudoers"),
            ("/etc/ssh/sshd_config", "sshd_config"),
        ]
        for (needle, label) in forbidden {
            if lowered.hasSuffix(needle) || lowered.contains(needle + "/") {
                return "Refusing to \(tool) \(label) over SFTP. Ask the user to do it manually."
            }
        }
        if lowered.contains("/.ssh/"), ["/id_rsa", "/id_ed25519", "/id_ecdsa", "/id_dsa", "/config"].contains(where: { lowered.hasSuffix($0) }) {
            return "Refusing to \(tool) SSH keys or config over SFTP. Ask the user to do it manually."
        }
        return nil
    }

    private func sftpRename(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let oldRaw = args.string("oldPath"), !oldRaw.isEmpty,
              let newRaw = args.string("newPath"), !newRaw.isEmpty else { return Self.error("oldPath and newPath are required") }
        let spec = CattyTools.sftpRename
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session) {
            if let blocked = sensitiveSFTPBlock(rawPath: oldRaw, tool: "rename", session: session)
                ?? sensitiveSFTPBlock(rawPath: newRaw, tool: "rename", session: session) {
                return Self.error(blocked)
            }
            if let denied = await approveSFTPWrite(spec, call, session, ctx,
                                                   summary: String(localized: "Rename \(oldRaw) to \(newRaw)"),
                                                   forceApproval: session.isLocal) {
                return gateResult(denied)
            }
        }
        return await withSFTP(args, ctx) { backend, session in
            let oldPath = try await resolveSFTPPath(oldRaw, backend)
            let newPath = try await resolveSFTPPath(newRaw, backend)
            try await backend.rename(oldPath, to: newPath)
            let card = self.card(for: call, ctx)
            card.status = .completed
            return self.fit(.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString),
                "oldPath": .string(oldPath), "newPath": .string(newPath),
            ]), spec, ctx)
        }
    }

    private func sftpChmod(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let rawPath = args.string("path"), !rawPath.isEmpty,
              let modeText = args.string("mode")?.trimmingCharacters(in: .whitespacesAndNewlines), !modeText.isEmpty else {
            return Self.error("path and mode are required")
        }
        var cleaned = modeText
        if cleaned.hasPrefix("0o") || cleaned.hasPrefix("0O") { cleaned = String(cleaned.dropFirst(2)) }
        while cleaned.count > 1 && cleaned.hasPrefix("0") { cleaned.removeFirst() }
        guard let mode = UInt32(cleaned, radix: 8) else { return Self.error("Invalid octal permission mode: \(modeText)") }
        let spec = CattyTools.sftpChmod
        if let raw = args.string("sessionId"), let session = session(withId: raw, in: ctx.session) {
            if let blocked = sensitiveSFTPBlock(rawPath: rawPath, tool: "change permissions of", session: session) {
                return Self.error(blocked)
            }
            if let denied = await approveSFTPWrite(spec, call, session, ctx,
                                                   summary: String(localized: "Change permissions of \(rawPath) to \(modeText)"),
                                                   forceApproval: session.isLocal) {
                return gateResult(denied)
            }
        }
        return await withSFTP(args, ctx) { backend, session in
            let path = try await resolveSFTPPath(rawPath, backend)
            try await backend.setPermissions(path, mode: mode)
            let card = self.card(for: call, ctx)
            card.status = .completed
            return self.fit(.object([
                "ok": .bool(true), "sessionId": .string(session.id.uuidString), "path": .string(path),
                "mode": .string(String(mode, radix: 8)),
            ]), spec, ctx)
        }
    }

    // MARK: Snippets

    private func snippetJSON(_ s: Snippet) -> JSONValue {
        var o: [String: JSONValue] = ["id": .string(s.id), "label": .string(s.label), "command": .string(s.command)]
        if let tags = s.tags { o["tags"] = .array(tags.map(JSONValue.string)) }
        if let package = s.package { o["package"] = .string(package) }
        if let desc = s.description { o["description"] = .string(desc) }
        if let noAutoRun = s.noAutoRun { o["noAutoRun"] = .bool(noAutoRun) }
        return .object(o)
    }

    private func snippetsList(_ ctx: AIToolContext) -> JSONValue {
        let spec = CattyTools.snippetsList
        let items = appModel.vault.snippets.map { snippetJSON($0) }
        return fit(.object(["ok": .bool(true), "count": .number(Double(items.count)), "snippets": .array(items)]), spec, ctx)
    }

    private func snippetsGet(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        guard let id = args.string("snippetId"), !id.isEmpty else { return Self.error("snippetId is required") }
        guard let snippet = appModel.vault.snippets.first(where: { $0.id == id }) else {
            return Self.error("Snippet not found: \(id)")
        }
        return fit(.object(["ok": .bool(true), "snippet": snippetJSON(snippet)]), CattyTools.snippetsGet, ctx)
    }

    private func snippetsRun(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let snippetId = args.string("snippetId"), !snippetId.isEmpty,
              let rawSession = args.string("sessionId"), !rawSession.isEmpty else {
            return Self.error("snippetId and sessionId are required")
        }
        guard let snippet = appModel.vault.snippets.first(where: { $0.id == snippetId }) else {
            return Self.error("Snippet not found: \(snippetId)")
        }
        guard let session = session(withId: rawSession, in: ctx.session) else { return sessionError(rawSession, in: ctx) }
        var command = snippet.command
        if let varsRaw = args.rawString("variables"), !varsRaw.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let data = varsRaw.data(using: .utf8),
                  let value = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let obj = value.objectValue else {
                return Self.error("variables must be a JSON object of string values")
            }
            var values: [String: String] = [:]
            for (k, v) in obj {
                switch v {
                case .string(let s): values[k] = s
                case .number(let n): values[k] = n.rounded() == n ? String(Int(n)) : String(n)
                case .bool(let b): values[k] = String(b)
                case .null: values[k] = ""
                default: return Self.error("variables[\(k)] must be a string")
                }
            }
            for def in SnippetVariables.parse(command) where values[def.name] == nil {
                if let fallback = def.defaultValue { values[def.name] = fallback }
            }
            let applied = SnippetVariables.apply(command, values: values)
            guard let resolved = applied.command else {
                return Self.error("Missing snippet variable(s): \(applied.missing.joined(separator: ", "))")
            }
            command = resolved
        } else if !SnippetVariables.parse(command).isEmpty {
            // No variables object: a snippet with {{name}} placeholders cannot
            // run with its placeholders left literal.
            let defs = SnippetVariables.parse(command)
            let defaults = Dictionary(uniqueKeysWithValues: defs.compactMap { d in d.defaultValue.map { (d.name, $0) } })
            let applied = SnippetVariables.apply(command, values: defaults)
            guard let resolved = applied.command else {
                return Self.error("Missing snippet variable(s): \(applied.missing.joined(separator: ", "))")
            }
            command = resolved
        }
        let spec = CattyTools.snippetsRun
        let card = self.card(for: call, ctx)
        if let denied = await evaluateTool(call, spec: spec, ctx: ctx, card: card, targetLabel: targetName(session),
                                           command: command, hostId: hostIdOf(session), sessionId: session.id.uuidString,
                                           skipShellRules: isSerial(session)) {
            return gateResult(denied)
        }
        if snippet.noAutoRun == true {
            // noAutoRun: paste without pressing Return so the user can review first.
            guard scopeSessions(ctx.session).contains(where: { $0 === session }), session.status == .connected else {
                card.status = .failed
                card.detail = String(localized: "Session is not connected")
                return Self.error("Session is not connected")
            }
            session.typeWithoutRunning(command)
            card.status = .typed
            return .object([
                "ok": .bool(true), "typedIntoTerminal": .bool(true), "sessionId": .string(session.id.uuidString),
                "command": .string(command),
                "note": .string("The snippet was typed into the user's interactive terminal without pressing Return, because it is marked noAutoRun. Its output was not captured; call terminal_read_context later to see the result."),
            ])
        }
        guard scopeSessions(ctx.session).contains(where: { $0 === session }), session.status == .connected else {
            card.status = .failed
            card.detail = String(localized: "Session is not connected")
            return Self.error("Session is not connected")
        }
        let engine = ctx.run.engine
        let turn = ctx.turn
        card.status = .running
        ctx.run.runner.inactivityTimeout = TimeInterval(settings.commandTimeout)
        let result = await ctx.run.runner.execute(command, in: session, beforeSend: {
            engine.isCurrent(turn)
        }, onSent: {
            engine.noteToolExecuting(call.id, turn: turn)
        })
        card.invisible = result.invisible
        card.output = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        card.exitCode = result.exitCode
        if card.status == .running {
            if result.code == "SHELL_READINESS_UNKNOWN" || result.code == "SHELL_NOT_READY" || result.code == "SESSION_BUSY" {
                card.status = .notSent
                card.detail = result.code == "SHELL_READINESS_UNKNOWN"
                    ? String(localized: "Prompt not recognized; nothing was typed")
                    : (result.error ?? "")
            } else if result.cancelled {
                card.status = .cancelled
            } else if let error = result.error {
                card.status = .failed
                card.detail = error
            } else {
                card.status = .completed
            }
        }
        return executeResultJSON(result, command: command, sessionId: session.id.uuidString, ctx)
    }

    // MARK: Port forwarding

    private func ruleJSON(_ rule: PortForwardingRule) -> JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(rule.id), "label": .string(rule.label), "type": .string(rule.type.rawValue),
            "localPort": .number(Double(rule.localPort)), "bindAddress": .string(rule.bindAddress),
            "autoStart": .bool(rule.autoStart == true), "autoReconnect": .bool(rule.effectiveAutoReconnect),
        ]
        if let v = rule.remoteHost { o["remoteHost"] = .string(v) }
        if let v = rule.remotePort { o["remotePort"] = .number(Double(v)) }
        if let v = rule.hostId { o["hostId"] = .string(v) }
        return .object(o)
    }

    private func portforwardRulesList(_ ctx: AIToolContext) -> JSONValue {
        let rules = appModel.vault.portForwardingRules.map(ruleJSON)
        return fit(.object(["ok": .bool(true), "count": .number(Double(rules.count)), "rules": .array(rules)]),
                   CattyTools.portforwardRulesList, ctx)
    }

    private func portforwardTunnelsList(_ ctx: AIToolContext) -> JSONValue {
        var tunnels: [JSONValue] = []
        for rule in appModel.vault.portForwardingRules {
            let st = appModel.portForwards.state(rule.id)
            guard st.status != .inactive else { continue }
            var o: [String: JSONValue] = [
                "ruleId": .string(rule.id), "label": .string(rule.label),
                "type": .string(rule.type.rawValue), "localPort": .number(Double(rule.localPort)),
                "status": .string(statusName(st.status)),
            ]
            if let m = st.message { o["message"] = .string(m) }
            if let h = rule.hostId { o["hostId"] = .string(h) }
            tunnels.append(.object(o))
        }
        return fit(.object(["ok": .bool(true), "count": .number(Double(tunnels.count)), "tunnels": .array(tunnels)]),
                   CattyTools.portforwardTunnelsList, ctx)
    }

    private func statusName(_ status: PortForwardManager.Status) -> String {
        switch status {
        case .inactive: "inactive"
        case .connecting: "connecting"
        case .active: "active"
        case .error: "error"
        }
    }

    private func portforwardStart(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let ruleId = args.string("ruleId"), !ruleId.isEmpty else { return Self.error("ruleId is required") }
        guard let rule = appModel.vault.rule(id: ruleId) else { return Self.error("Port forwarding rule not found: \(ruleId)") }
        let spec = CattyTools.portforwardStart
        let card = self.card(for: call, ctx)
        let hostLabel = rule.hostId.flatMap { appModel.vault.host(id: $0)?.displayName } ?? rule.displayLabel
        if let denied = await evaluateTool(call, spec: spec, ctx: ctx, card: card, targetLabel: hostLabel,
                                           hostId: rule.hostId,
                                           summary: String(localized: "Start port forwarding \"\(rule.displayLabel)\" (\(rule.type.rawValue), local port \(rule.localPort))")) {
            return gateResult(denied)
        }
        card.status = .running
        let problems = rule.validate()
        if !problems.isEmpty {
            card.status = .failed
            card.detail = problems.joined(separator: "\n")
            return Self.error(problems.joined(separator: "\n"))
        }
        // Never rebuild a tunnel that is already running (would drop active
        // connections and race with the existing listener).
        if appModel.portForwards.isRunning(ruleId) {
            let st = appModel.portForwards.state(ruleId)
            card.status = .completed
            return fit(.object(["ok": .bool(true), "ruleId": .string(ruleId), "status": .string(statusName(st.status)),
                                "alreadyRunning": .bool(true)]), spec, ctx)
        }
        appModel.portForwards.start(ruleId)
        let deadline = Date().addingTimeInterval(15)
        var state = appModel.portForwards.state(ruleId)
        while state.status == .connecting, Date() < deadline, ctx.run.engine.isCurrent(ctx.turn) {
            try? await Task.sleep(for: .milliseconds(100))
            state = appModel.portForwards.state(ruleId)
        }
        if state.status == .active {
            card.status = .completed
            return fit(.object(["ok": .bool(true), "ruleId": .string(ruleId), "status": .string("active")]), spec, ctx)
        }
        if state.status == .connecting {
            card.status = .completed
            return fit(.object(["ok": .bool(true), "ruleId": .string(ruleId), "status": .string("connecting"),
                                "message": .string("The tunnel is still connecting.")]), spec, ctx)
        }
        let msg = state.message ?? String(localized: "The tunnel could not be started.")
        card.status = .failed
        card.detail = msg
        return fit(.object(["ok": .bool(false), "ruleId": .string(ruleId), "status": .string(statusName(state.status)),
                            "error": .string(msg)]), spec, ctx)
    }

    private func portforwardStop(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let ruleId = args.string("ruleId"), !ruleId.isEmpty else { return Self.error("ruleId is required") }
        guard let rule = appModel.vault.rule(id: ruleId) else { return Self.error("Port forwarding rule not found: \(ruleId)") }
        let spec = CattyTools.portforwardStop
        let card = self.card(for: call, ctx)
        let hostLabel = rule.hostId.flatMap { appModel.vault.host(id: $0)?.displayName } ?? rule.displayLabel
        if let denied = await evaluateTool(call, spec: spec, ctx: ctx, card: card, targetLabel: hostLabel,
                                           hostId: rule.hostId,
                                           summary: String(localized: "Stop port forwarding \"\(rule.displayLabel)\" (\(rule.type.rawValue), local port \(rule.localPort))")) {
            return gateResult(denied)
        }
        appModel.portForwards.stop(ruleId)
        card.status = .completed
        return fit(.object(["ok": .bool(true), "ruleId": .string(ruleId), "status": .string("inactive")]), spec, ctx)
    }

    // MARK: Sessions

    private func sessionReconnect(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let raw = args.string("sessionId"), !raw.isEmpty else { return Self.error("sessionId is required") }
        guard let session = session(withId: raw, in: ctx.session) else { return sessionError(raw, in: ctx) }
        guard let ssh = session as? SSHSession else { return Self.error("Local sessions cannot reconnect.") }
        if ssh.status == .connected { return Self.error("Session is already connected.") }
        let spec = CattyTools.sessionReconnect
        let card = self.card(for: call, ctx)
        if let denied = await evaluateTool(call, spec: spec, ctx: ctx, card: card, targetLabel: targetName(session),
                                           hostId: hostIdOf(session), sessionId: session.id.uuidString,
                                           summary: String(localized: "Reconnect session \(targetName(session))")) {
            return gateResult(denied)
        }
        // The state may have changed while the approval card was open.
        if ssh.status == .connected {
            card.status = .completed
            return fit(.object(["ok": .bool(true), "sessionId": .string(session.id.uuidString),
                                "status": .string("connected"), "alreadyConnected": .bool(true)]), spec, ctx)
        }
        ssh.reconnect()
        card.status = .completed
        return fit(.object([
            "ok": .bool(true), "sessionId": .string(session.id.uuidString), "status": .string("reconnecting"),
            "note": .string("Reconnect requested. Check get_environment or terminal_read_context for the connection state."),
        ]), spec, ctx)
    }

    private func sessionClose(_ args: ToolArguments, call: AIToolCall, ctx: AIToolContext) async -> JSONValue {
        guard let raw = args.string("sessionId"), !raw.isEmpty else { return Self.error("sessionId is required") }
        guard let session = session(withId: raw, in: ctx.session) else { return sessionError(raw, in: ctx) }
        // Netcatty only lets the agent close sessions it opened via host_open;
        // Metcatty's scope is the user's own tab, so enforce the same rule with
        // an explicit ownership flag. Never close the user's own sessions (and
        // especially not the chat's own pane).
        guard session.openedByAI else {
            return Self.error("Only sessions opened by the agent (host_open) can be closed with session_close. Ask the user to close their session.")
        }
        let spec = CattyTools.sessionClose
        let card = self.card(for: call, ctx)
        if let denied = await evaluateTool(call, spec: spec, ctx: ctx, card: card, targetLabel: targetName(session),
                                           hostId: hostIdOf(session), sessionId: session.id.uuidString,
                                           summary: String(localized: "Close session \(targetName(session))")) {
            return gateResult(denied)
        }
        if let tab = appModel.tab(of: session) {
            appModel.closePane(session, in: tab)
        } else {
            session.close()
        }
        card.status = .completed
        return fit(.object(["ok": .bool(true), "sessionId": .string(session.id.uuidString), "closed": .bool(true)]), spec, ctx)
    }

    // MARK: Workspace

    private func sessionInfoJSON(_ s: TerminalSession) -> JSONValue {
        let h = promptHost(s)
        var o: [String: JSONValue] = [
            "sessionId": .string(h.sessionId), "hostname": .string(h.hostname), "label": .string(h.label),
            "protocol": .string(h.protocolName ?? "local"), "connected": .bool(h.connected),
            "deviceType": .string(""), "hostChain": .array(h.hostChain.map(JSONValue.string)),
        ]
        if let v = h.os { o["os"] = .string(v) }
        if let v = h.username { o["username"] = .string(v) }
        if let v = h.shellType { o["shellType"] = .string(v) }
        if let v = h.hostId { o["hostId"] = .string(v) }
        if s.isLocal, let dir = s.currentDirectory {
            o["currentDirectory"] = .string(dir.hasPrefix("file://") ? (URL(string: dir)?.path ?? dir) : dir)
        }
        let statusText: String = switch s.status {
        case .connected: "connected"
        case .connecting: "connecting"
        case .closed: "disconnected"
        case .failed: "failed"
        }
        o["status"] = .string(statusText)
        o["alternateScreen"] = .bool(s.isAlternateScreenActive)
        return .object(o)
    }

    private func workspaceGetInfo(_ ctx: AIToolContext) -> JSONValue {
        let sessions = scopeSessions(ctx.session)
        let fingerprint = ctx.chatId + "|ws|" + sessions.map { "\($0.id.uuidString):\($0.status == .connected)" }.joined(separator: ",")
        if let cached = ctx.run.dedup.check(tool: CattyTools.workspaceGetInfo.name, fingerprint: fingerprint) {
            return .string(cached)
        }
        let tab = tab(for: ctx.session)
        let value = JSONValue.object([
            "workspaceId": .string(tab?.id.uuidString ?? ""),
            "workspaceName": .string(tab?.title ?? String(localized: "No workspace")),
            "sessions": .array(sessions.map { sessionInfoJSON($0) }),
            "activePortForwardTunnels": .array(activePortForwardTunnelJSON(hostIds: Set(sessions.compactMap(hostIdOf)))),
        ])
        return fit(value, CattyTools.workspaceGetInfo, ctx)
    }

    /// Tunnels that are currently active or connecting, optionally restricted
    /// to the given host ids.
    func activePortForwardTunnelJSON(hostIds: Set<String>? = nil) -> [JSONValue] {
        var out: [JSONValue] = []
        for rule in appModel.vault.portForwardingRules {
            let st = appModel.portForwards.state(rule.id)
            guard st.status == .active || st.status == .connecting else { continue }
            if let hostIds, let hid = rule.hostId, !hostIds.contains(hid) { continue }
            var o: [String: JSONValue] = [
                "ruleId": .string(rule.id), "label": .string(rule.displayLabel),
                "type": .string(rule.type.rawValue), "localPort": .number(Double(rule.localPort)),
                "status": .string(st.status == .active ? "active" : "connecting"),
            ]
            if let h = rule.hostId { o["hostId"] = .string(h) }
            out.append(.object(o))
        }
        return out
    }

    private func workspaceGetSessionInfo(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        guard let raw = args.string("sessionId"), !raw.isEmpty else { return Self.error("sessionId is required") }
        guard let session = session(withId: raw, in: ctx.session) else {
            return Self.error("Session not found: \(raw)")
        }
        return fit(sessionInfoJSON(session), CattyTools.workspaceGetSessionInfo, ctx)
    }

    // MARK: Vault (read-only)

    /// Metadata only: never includes passwords, keys or passphrases (Host has no secrets anyway).
    private func sanitizedHostJSON(_ h: Host) -> JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(h.id), "label": .string(h.label), "hostname": .string(h.hostname),
            "port": .number(Double(h.effectivePort)), "username": .string(h.username),
            "tags": .array(h.tags.map(JSONValue.string)), "os": .string(h.os),
            "protocol": .string(h.effectiveProtocol.rawValue),
        ]
        if let g = h.group { o["group"] = .string(g) }
        if let v = h.identityId { o["identityId"] = .string(v) }
        if let v = h.identityFileId { o["identityFileId"] = .string(v) }
        if let v = h.identityFilePaths { o["identityFilePaths"] = .array(v.map(JSONValue.string)) }
        if let v = h.proxyConfig {
            var p: [String: JSONValue] = ["type": .string(v.type.rawValue), "host": .string(v.host)]
            p["port"] = .number(Double(v.port))
            o["proxyConfig"] = .object(p)
        }
        if let v = h.notes, !v.isEmpty { o["notes"] = .string(SecretRedactor.redact(v)) }
        if let v = h.createdAt { o["createdAt"] = .number(v) }
        if let v = h.lastConnectedAt { o["lastConnectedAt"] = .number(v) }
        return .object(o)
    }

    private func vaultHostsList(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        var hosts = appModel.vault.hosts
        if let group = args.string("group")?.trimmingCharacters(in: .whitespacesAndNewlines), !group.isEmpty {
            let g = group.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            hosts = hosts.filter { h in
                guard let hg = h.group else { return false }
                return hg == g || hg.hasPrefix(g + "/")
            }
        }
        if let query = args.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
            hosts = hosts.filter { h in
                let haystack = ([h.label, h.hostname, h.username] + h.tags).joined(separator: "\n").lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }
        }
        let list = hosts.map(sanitizedHostJSON)
        return fit(.object(["ok": .bool(true), "count": .number(Double(list.count)), "hosts": .array(list)]),
                   CattyTools.vaultHostsList, ctx)
    }

    private func hostGet(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        guard let id = args.string("hostId"), !id.isEmpty else { return Self.error("hostId is required") }
        guard let host = appModel.vault.host(id: id) else { return Self.error("Host not found: \(id)") }
        return fit(.object(["ok": .bool(true), "host": sanitizedHostJSON(host)]), CattyTools.hostGet, ctx)
    }
}
