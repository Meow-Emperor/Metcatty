// Metcatty — GPL-3.0-or-later.
// Catty Agent P0 tools and system prompt (docs/ai/netcatty-catty-spec.md §6.1,
// §7, §8): get_environment, terminal_execute, terminal_read_context,
// tool_output_read. Every result is redacted, compressed and truncated before
// it enters the history (§7.6); what the approval card shows is not redacted.
// Tools act on the chat's own terminal tab (fixed per chat, appendix E §5.4
// point 5), never on whatever tab happens to be active.
import Foundation
import MetcattyCore
import SwiftUI

/// Everything one tool call needs: the chat, its run state and the turn.
@MainActor
struct AIToolContext {
    let session: AIChatSessionState
    let run: AIAgentRuntime.Run
    let turn: AIAgentEngine.Turn
    var chatId: String { session.id }
}

extension AIAgentRuntime {
    // MARK: Scope

    /// Sessions the chat may address (stable order: split-tree order).
    func scopeSessions(_ chat: AIChatSessionState) -> [TerminalSession] { tab(for: chat)?.sessions ?? [] }

    func session(withId raw: String, in chat: AIChatSessionState) -> TerminalSession? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return scopeSessions(chat).first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }
    }

    func targetName(_ session: TerminalSession) -> String {
        (session as? SSHSession)?.host.displayName ?? session.title
    }

    func host(of session: TerminalSession) -> Host? {
        if let ssh = session as? SSHSession { return ssh.host }
        return session.hostId.flatMap { appModel.vault.host(id: $0) }
    }

    /// Serial sessions skip the shell-only blocklist rules (Cisco `shutdown`).
    func isSerial(_ session: TerminalSession) -> Bool { host(of: session)?.effectiveProtocol == .serial }

    func promptHost(_ session: TerminalSession) -> CattyPromptHost {
        let host = host(of: session)
        let chain = (host?.hostChain?.hostIds ?? []).map { appModel.vault.host(id: $0)?.displayName ?? $0 }
        if let ssh = session as? SSHSession {
            return CattyPromptHost(
                sessionId: session.id.uuidString, hostId: ssh.host.id, hostname: ssh.host.hostname,
                label: ssh.host.displayName, os: ssh.host.os.isEmpty ? nil : ssh.host.os,
                username: ssh.host.username.isEmpty ? nil : ssh.host.username, protocolName: "ssh",
                shellType: ssh.remoteShellKind.map { $0 == .fish ? "fish" : "posix" },
                connected: session.status == .connected, hostChain: chain)
        }
        let shell = (session as? LocalSession).map { ($0.shell as NSString).lastPathComponent }
        return CattyPromptHost(
            sessionId: session.id.uuidString, hostId: host?.id, hostname: "localhost", label: session.title,
            os: "macos", username: NSUserName(), protocolName: host.map { $0.effectiveProtocol == .serial ? "serial" : "local" } ?? "local",
            shellType: shell, connected: session.status == .connected, hostChain: chain)
    }

    // MARK: System prompt (rebuilt for every request, never stored — D-13)

    func systemPrompt(for chat: AIChatSessionState) -> String {
        CattySystemPrompt.build(CattyPromptContext(
            scopeType: .terminal,
            scopeLabel: tab(for: chat)?.title,
            hosts: scopeSessions(chat).map(promptHost),
            permissionMode: settings.permissionMode
        ))
    }

    // MARK: Dispatch

    func handle(_ call: AIToolCall, turn: AIAgentEngine.Turn, session chat: AIChatSessionState, run: Run) async -> String {
        let ctx = AIToolContext(session: chat, run: run, turn: turn)
        let args = ToolArguments(json: call.function.arguments)
        if let problem = args.parseError { return Self.error(problem).jsonString }
        let result: JSONValue
        switch call.function.name {
        case CattyTools.getEnvironment.name: result = getEnvironment(ctx)
        case CattyTools.terminalReadContext.name: result = readContext(args, ctx)
        case CattyTools.toolOutputRead.name: result = readStoredOutput(args, ctx)
        case CattyTools.terminalExecute.name: result = await terminalExecute(args, call: call, ctx)
        default:
            if let p1 = await handleP1(call, args: args, ctx: ctx) { return p1.jsonString }
            result = Self.error("Unknown tool \"\(call.function.name)\".")
        }
        return result.jsonString
    }

    static func error(_ message: String) -> JSONValue { .object(["error": .string(message)]) }

    func fit(_ value: JSONValue, _ spec: AgentToolSpec, _ ctx: AIToolContext, compress: Bool = false) -> JSONValue {
        ToolResultFitter.fit(value, capabilityId: spec.capabilityId, maxStringChars: toolOutputMaxChars,
                             compress: compress, store: outputStore, chatSessionId: ctx.chatId)
    }

    // MARK: get_environment

    func getEnvironment(_ ctx: AIToolContext) -> JSONValue {
        let sessions = scopeSessions(ctx.session)
        let fingerprint = ctx.chatId + "|" + sessions.map { "\($0.id.uuidString):\($0.status == .connected)" }.joined(separator: ",")
        if let cached = ctx.run.dedup.check(tool: CattyTools.getEnvironment.name, fingerprint: fingerprint) { return .string(cached) }
        let tools: JSONValue = .object(["terminal": .object([
            "execute": .string(CattyTools.terminalExecute.name),
            "readContext": .string(CattyTools.terminalReadContext.name),
        ])])
        guard !sessions.isEmpty else {
            return .object(["environment": .string("metcatty-terminal"),
                            "description": .string("No hosts are available in the current scope."),
                            "hosts": .array([]), "hostCount": .number(0), "tools": tools])
        }
        let hosts: [JSONValue] = sessions.map { s in
            let h = promptHost(s)
            var o: [String: JSONValue] = [
                "sessionId": .string(h.sessionId), "hostname": .string(h.hostname), "label": .string(h.label),
                "protocol": .string(h.protocolName ?? "local"), "connected": .bool(h.connected),
                "deviceType": .string(""), "hostChain": .array(h.hostChain.map(JSONValue.string)),
                "activePortForwards": .array([]),
            ]
            if let v = h.os { o["os"] = .string(v) }
            if let v = h.username { o["username"] = .string(v) }
            if let v = h.shellType { o["shellType"] = .string(v) }
            if let v = h.hostId { o["hostId"] = .string(v) }
            if s.isLocal, let dir = s.currentDirectory {
                o["currentDirectory"] = .string(dir.hasPrefix("file://") ? (URL(string: dir)?.path ?? dir) : dir)
            }
            return .object(o)
        }
        let description = "You are operating inside Metcatty, a multi-session terminal manager. "
            + "The available sessions may be remote hosts (SSH) or local terminals. "
            + "Use the provided tools to execute commands through the sessions exposed by Metcatty. "
            + "For terminal commands, use the terminal tools listed in tools.terminal. "
            + "A session listed with connected false is still in the scope. SSH auto-reconnect keeps the same sessionId: wait and retry that session while it reconnects. Inactive disconnected tabs may require user action. "
            + "Always prefer these tools over suggesting the user to do things manually."
        return fit(.object([
            "environment": .string("metcatty-terminal"), "description": .string(description),
            "hosts": .array(hosts), "hostCount": .number(Double(hosts.count)),
            "activePortForwardTunnels": .array(activePortForwardTunnelJSON(hostIds: Set(sessions.compactMap { self.hostId(of: $0) }))),
            "tools": tools,
        ]), CattyTools.getEnvironment, ctx)
    }

    // MARK: terminal_read_context

    func readContext(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        let sessions = scopeSessions(ctx.session)
        let target: TerminalSession
        if let raw = args.string("sessionId"), !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let s = session(withId: raw, in: ctx.session) else { return Self.error("Terminal session \"\(raw)\" is not in the current AI scope.") }
            target = s
        } else if sessions.count == 1 {
            target = sessions[0]
        } else if sessions.isEmpty {
            return Self.error("Terminal context reader is unavailable for this AI scope.")
        } else {
            return Self.error("sessionId is required because the current AI scope contains multiple terminal sessions.")
        }
        var range = (args.string("range") ?? "viewport").lowercased()
        if !["viewport", "tail", "head", "lines"].contains(range) { range = "viewport" }
        let maxLines = min(max(args.int("maxLines") ?? 80, 1), 300)
        guard let read = target.readContext(range: range, startLine: args.int("startLine"), maxLines: maxLines) else {
            return Self.error("Failed to read terminal context.")
        }
        let fingerprint = "\(target.id)|\(read.startLine)|\(read.endLine)|\(range)|\(TextCompression.fnv1a(read.content))"
        if let cached = ctx.run.dedup.check(tool: CattyTools.terminalReadContext.name, fingerprint: fingerprint) { return .string(cached) }
        return fit(.object([
            "ok": .bool(true), "sessionId": .string(target.id.uuidString), "label": .string(targetName(target)),
            "range": .string(range), "content": .string(read.content),
            "startLine": .number(Double(read.startLine)), "endLine": .number(Double(read.endLine)),
            "returnedLines": .number(Double(read.returnedLines)), "hasMoreBefore": .bool(read.hasMoreBefore),
            "hasMoreAfter": .bool(read.hasMoreAfter), "source": .string("live"),
            "alternateScreen": .bool(read.alternateScreen), "cursorLine": .number(Double(read.cursorLine)),
            "cursorAtLineEnd": .bool(read.cursorAtLineEnd),
        ]), CattyTools.terminalReadContext, ctx, compress: true)
    }

    // MARK: tool_output_read

    func readStoredOutput(_ args: ToolArguments, _ ctx: AIToolContext) -> JSONValue {
        guard let handle = args.string("handleId")?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty else {
            return Self.error("handleId is required.")
        }
        return outputStore.read(handleId: handle, chatSessionId: ctx.chatId, mode: args.string("mode"),
                                maxChars: args.int("maxChars"), offset: args.int("offset"), query: args.string("query"))
    }

    // MARK: terminal_execute

    func terminalExecute(_ args: ToolArguments, call: AIToolCall, _ ctx: AIToolContext) async -> JSONValue {
        let requestedId = args.rawString("sessionId")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let command = args.rawString("command") ?? ""
        guard !requestedId.isEmpty, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.error("Missing sessionId or command")
        }
        guard let session = session(withId: requestedId, in: ctx.session) else {
            let available = scopeSessions(ctx.session).map(\.id.uuidString).joined(separator: ", ")
            return Self.error("Session \"\(requestedId)\" is not in the current scope. Available sessions: \(available)")
        }
        let engine = ctx.run.engine
        let turn = ctx.turn
        // The card of this call (created when the reply was mirrored).
        let card = ctx.session.toolCall(call.id) ?? {
            let c = AIToolCallState(call: AIChatToolCall(call), run: nil)
            ctx.session.messages.last { $0.role == .assistant }?.toolCalls.append(c)
            return c
        }()
        card.target = targetName(session)
        card.command = command   // frozen: what the user reviews is what runs
        let serial = isSerial(session)
        let hostIdForSession = (session as? SSHSession)?.host.id ?? session.hostId
        let spec = CattyTools.terminalExecute
        let mode = settings.permissionMode

        // Observer: no write operations at all, before any card (spec §8.2).
        if mode == .observer {
            card.status = .blocked
            card.detail = String(localized: "Observer mode blocks write operations.")
            return Self.error("Observer mode blocks write operations.")
        }

        // Blocklist BEFORE the card (spec §8.2): hard-deny never gets an approval card.
        let hit = CommandBlocklist.check(command, skipShellRules: serial,
                                         disabled: settings.disabledBlockBuiltIns, userRules: settings.userBlockRules)
        if let hit, hit.tier == .hardDeny {
            card.status = .blocked
            card.detail = hit.summary
            return Self.blocked(hit)
        }
        let confirmHit = hit?.tier == .confirm
        card.warning = confirmHit ? hit?.summary : nil
        card.approvalHostId = hostIdForSession
        card.approvalSessionId = session.id.uuidString
        card.hasApprovalHost = hostIdForSession != nil

        // A remembered grant or auto mode skips the card (never for a confirm-tier rule).
        let granted = !confirmHit && PermissionGrants.isGranted(
            capabilityId: spec.capabilityId, command: command, hostId: hostIdForSession,
            grants: settings.permissionGrants)
        let autoAllowed = granted || (mode == .auto && !confirmHit)
        var outcome: Approval = .run
        if !autoAllowed {
            // "Always allow" is offered only for grantable commands (not confirm-tier,
            // not high-risk prefixes, no command substitution, wrappable commands).
            card.canAlwaysAllow = PermissionGrants.canAlwaysAllow(
                command: command, skipShellRules: serial,
                disabled: settings.disabledBlockBuiltIns, userRules: settings.userBlockRules)
            let approvalId = UUID()
            card.approvalId = approvalId
            card.status = .awaitingApproval
            ctx.session.pendingApprovals += 1
            AccessibilityNotification.Announcement(
                String(localized: "Waiting for approval: \(String(command.prefix(60)))")).post()
            let approval = await ctx.run.approvals.wait(for: approvalId, cancelled: .cancelled, timedOut: .timedOut)
            ctx.session.pendingApprovals = max(0, ctx.session.pendingApprovals - 1)
            card.approvalId = nil
            card.canAlwaysAllow = false
            // A stop / delete may have happened while the card was waiting: never act for a stale turn.
            guard engine.isCurrent(turn) else {
                if !card.status.isFinished { card.status = .cancelled }
                return .string(AIToolHistory.cancelledBeforeApproval)
            }
            switch approval {
            case .cancelled:
                card.status = .cancelled
                return .string(AIToolHistory.cancelledBeforeApproval)
            case .timedOut:
                card.status = .rejected
                card.detail = String(localized: "Approval timed out")
                return Self.error("The approval request timed out. The command was not run.")
            case .reject:
                card.status = .rejected
                return .string("The user rejected this command. Do not retry it; ask how to proceed.")
            case .always(let hostOnly):
                if !confirmHit { saveGrants(for: card, hostOnly: hostOnly, skipShellRules: serial) }
            case .run, .typeIntoTerminal:
                outcome = approval
            }
        }
        // Check again right before acting (rules may have changed while waiting).
        let recheck = CommandBlocklist.check(command, skipShellRules: serial,
                                             disabled: settings.disabledBlockBuiltIns, userRules: settings.userBlockRules)
        if let again = recheck, again.tier == .hardDeny || (!confirmHit && again.tier == .confirm) {
            card.status = .blocked
            card.detail = again.summary
            return Self.blocked(again)
        }
        guard scopeSessions(ctx.session).contains(where: { $0 === session }), session.status == .connected else {
            card.status = .failed
            card.detail = String(localized: "Session is not connected")
            return Self.error("Session is not connected")
        }

        if outcome == .typeIntoTerminal {
            // Only this session (no broadcast), and no Return: the user reviews and runs it (D-08).
            session.typeWithoutRunning(command)
            card.status = .typed
            return .object([
                "typedIntoTerminal": .bool(true), "sessionId": .string(session.id.uuidString),
                "note": .string("The command was typed into the user's interactive terminal without pressing Return, so the user can review and run it. Its output was not captured; call terminal_read_context later to see the result."),
            ])
        }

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

    static func blocked(_ rule: BlockRule) -> JSONValue {
        error("Command blocked by safety policy. Rule: \(rule.id) (\(rule.summary)). Do not try to bypass it with wrappers or alternate shells.")
    }

    // MARK: Shared gate for P1 tools

    /// The card of a tool call (created when the reply was mirrored).
    func card(for call: AIToolCall, _ ctx: AIToolContext) -> AIToolCallState {
        ctx.session.toolCall(call.id) ?? {
            let c = AIToolCallState(call: AIChatToolCall(call), run: nil)
            ctx.session.messages.last { $0.role == .assistant }?.toolCalls.append(c)
            return c
        }()
    }

    /// Policy check → blocklist pre-check (for command tools) → grants → auto →
    /// approval card (with timeout / always-allow). Returns nil when the tool
    /// may proceed, or the tool-result text when it must stop here.
    func evaluateTool(_ call: AIToolCall, spec: AgentToolSpec, ctx: AIToolContext,
                      card: AIToolCallState, targetLabel: String?,
                      command: String? = nil, hostId: String? = nil,
                      sessionId: String? = nil, skipShellRules: Bool = false,
                      forceApproval: Bool = false, summary: String? = nil) async -> String? {
        let policy = spec.policy
        let mode = settings.permissionMode
        card.target = targetLabel
        card.approvalHostId = hostId
        card.approvalSessionId = sessionId
        card.hasApprovalHost = hostId != nil
        if let command { card.command = command }
        if let summary { card.summary = summary }

        let needsApproval = (policy.write && !policy.bypassesApproval) || forceApproval
        if !needsApproval {
            if policy.write && mode == .observer && !policy.bypassesObserverBlock {
                card.status = .blocked
                card.detail = String(localized: "Observer mode blocks write operations.")
                return Self.error("Observer mode blocks write operations.").jsonString
            }
            if policy.write { card.status = .running }
            return nil
        }
        if mode == .observer {
            card.status = .blocked
            card.detail = String(localized: "Observer mode blocks write operations.")
            return Self.error("Observer mode blocks write operations.").jsonString
        }
        var confirmHit = false
        if let command {
            let hit = CommandBlocklist.check(command, skipShellRules: skipShellRules,
                                             disabled: settings.disabledBlockBuiltIns, userRules: settings.userBlockRules)
            if let hit, hit.tier == .hardDeny {
                card.status = .blocked
                card.detail = hit.summary
                return Self.blocked(hit).jsonString
            }
            confirmHit = hit?.tier == .confirm
            card.warning = confirmHit ? hit?.summary : nil
        }
        let granted = !forceApproval && !confirmHit && PermissionGrants.isGranted(
            capabilityId: spec.capabilityId, command: command, hostId: hostId, grants: settings.permissionGrants)
        if granted || (mode == .auto && !confirmHit && !forceApproval) {
            card.status = .running
            return nil
        }
        card.canAlwaysAllow = forceApproval ? false : (command != nil
            ? PermissionGrants.canAlwaysAllow(command: command!, skipShellRules: skipShellRules,
                                              disabled: settings.disabledBlockBuiltIns, userRules: settings.userBlockRules)
            : (policy.grantable && !confirmHit))
        let approvalId = UUID()
        card.approvalId = approvalId
        card.status = .awaitingApproval
        ctx.session.pendingApprovals += 1
        AccessibilityNotification.Announcement(
            String(localized: "Waiting for approval: \(spec.name)")).post()
        let approval = await ctx.run.approvals.wait(for: approvalId, cancelled: .cancelled, timedOut: .timedOut)
        ctx.session.pendingApprovals = max(0, ctx.session.pendingApprovals - 1)
        card.approvalId = nil
        card.canAlwaysAllow = false
        guard ctx.run.engine.isCurrent(ctx.turn) else {
            if !card.status.isFinished { card.status = .cancelled }
            return JSONValue.string(AIToolHistory.cancelledBeforeApproval).jsonString
        }
        switch approval {
        case .cancelled:
            card.status = .cancelled
            return JSONValue.string(AIToolHistory.cancelledBeforeApproval).jsonString
        case .timedOut:
            card.status = .rejected
            card.detail = String(localized: "Approval timed out")
            return Self.error("The approval request timed out. The command was not run.").jsonString
        case .reject:
            card.status = .rejected
            return JSONValue.string("The user rejected this command. Do not retry it; ask how to proceed.").jsonString
        case .typeIntoTerminal:
            // Only terminal_execute has a "Type into Terminal" action (it types
            // the command instead of running it). For every other tool this
            // outcome is impossible from the UI, so treat it as a rejection
            // rather than silently running the tool (T2).
            card.status = .rejected
            return JSONValue.string("The user rejected this command. Do not retry it; ask how to proceed.").jsonString
        case .always(let hostOnly):
            if !confirmHit { saveGrants(for: card, hostOnly: hostOnly, command: command, skipShellRules: skipShellRules) }
        case .run:
            break
        }
        if let command {
            let again = CommandBlocklist.check(command, skipShellRules: skipShellRules,
                                               disabled: settings.disabledBlockBuiltIns, userRules: settings.userBlockRules)
            if let again, again.tier == .hardDeny || (!confirmHit && again.tier == .confirm) {
                card.status = .blocked
                card.detail = again.summary
                return Self.blocked(again).jsonString
            }
        }
        card.status = .running
        return nil
    }

    /// Result shapes of spec-appendix-tools.md §2.2 / §4.4.
    func executeResultJSON(_ result: TerminalExecResult, command: String, sessionId: String, _ ctx: AIToolContext) -> JSONValue {
        if result.code == "SHELL_READINESS_UNKNOWN" {
            // Deliberately not an error: recoverable, nothing was typed.
            return .object([
                "content": .array([.object(["type": .string("text"), "text": .string(PTYExecProtocol.readinessUnknownMessage)])]),
                "code": .string("SHELL_READINESS_UNKNOWN"),
            ])
        }
        let fitted = ToolResultFitter.fitTerminalOutput(
            stdout: result.stdout, stderr: result.stderr, command: command, sessionId: sessionId,
            maxChars: toolOutputMaxChars, store: outputStore, chatSessionId: ctx.chatId)
        if let error = result.error {
            let message = SecretRedactor.redact(error)
            if result.stdout.isEmpty && result.stderr.isEmpty { return Self.error(message) }
            return .object([
                "error": .string(message), "stdout": .string(fitted.stdout), "stderr": .string(fitted.stderr),
                "exitCode": result.exitCode.map { .number(Double($0)) } ?? .number(-1),
                "command": .string(fitted.command), "sessionId": .string(sessionId),
            ])
        }
        var out: [String: JSONValue] = [
            "stdout": .string(fitted.stdout), "stderr": .string(fitted.stderr),
            "exitCode": result.exitCode.map { .number(Double($0)) } ?? (result.invisible ? .null : .number(0)),
            "command": .string(fitted.command), "sessionId": .string(sessionId),
        ]
        if result.invisible { out["note"] = .string("Executed through a separate channel; the output was not shown in the user's terminal.") }
        if result.outputTruncated { out["outputTruncated"] = .bool(true) }
        return .object(out)
    }
}
