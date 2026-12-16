// Metcatty — GPL-3.0-or-later.
// Catty Agent P0 tools and system prompt (docs/ai/netcatty-catty-spec.md §6.1,
// §7, §8): get_environment, terminal_execute, terminal_read_context,
// tool_output_read. Every result is redacted, compressed and truncated before
// it enters the history (§7.6); what the approval card shows is not redacted.
import Foundation
import MetcattyCore

extension AIAgentModel {
    // MARK: Scope

    /// The terminal tab the agent works on: the key window's tab, else the
    /// most recent tab with terminals.
    var scopeTab: WorkspaceTab? {
        appModel.activeTab.flatMap { $0.root != nil ? $0 : nil } ?? appModel.tabs.last { $0.root != nil }
    }

    /// Sessions the model may address (stable order: split-tree order).
    var scopeSessions: [TerminalSession] { scopeTab?.sessions ?? [] }

    func session(withId raw: String) -> TerminalSession? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return scopeSessions.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }
    }

    func targetName(_ session: TerminalSession) -> String {
        (session as? SSHSession)?.host.displayName ?? session.title
    }

    private func host(of session: TerminalSession) -> Host? {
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

    func systemPrompt() -> String {
        CattySystemPrompt.build(CattyPromptContext(
            scopeType: .terminal,
            scopeLabel: scopeTab?.title,
            hosts: scopeSessions.map(promptHost),
            permissionMode: .confirm
        ))
    }

    // MARK: Dispatch

    func handle(_ call: AIToolCall, turn: AIAgentEngine.Turn) async -> String {
        let args = ToolArguments(json: call.function.arguments)
        if let problem = args.parseError { return Self.error(problem).jsonString }
        let result: JSONValue
        switch call.function.name {
        case CattyTools.getEnvironment.name: result = getEnvironment()
        case CattyTools.terminalReadContext.name: result = readContext(args)
        case CattyTools.toolOutputRead.name: result = readStoredOutput(args)
        case CattyTools.terminalExecute.name: result = await terminalExecute(args, call: call, turn: turn)
        default: result = Self.error("Unknown tool \"\(call.function.name)\".")
        }
        return result.jsonString
    }

    static func error(_ message: String) -> JSONValue { .object(["error": .string(message)]) }

    private func fit(_ value: JSONValue, _ spec: AgentToolSpec, compress: Bool = false) -> JSONValue {
        ToolResultFitter.fit(value, capabilityId: spec.capabilityId, maxStringChars: toolOutputMaxChars,
                             compress: compress, store: outputStore, chatSessionId: conversationId)
    }

    // MARK: get_environment

    func getEnvironment() -> JSONValue {
        let sessions = scopeSessions
        let fingerprint = conversationId + "|" + sessions.map { "\($0.id.uuidString):\($0.status == .connected)" }.joined(separator: ",")
        if let cached = dedup.check(tool: CattyTools.getEnvironment.name, fingerprint: fingerprint) { return .string(cached) }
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
            "activePortForwardTunnels": .array([]), "tools": tools,
        ]), CattyTools.getEnvironment)
    }

    // MARK: terminal_read_context

    func readContext(_ args: ToolArguments) -> JSONValue {
        let sessions = scopeSessions
        let target: TerminalSession
        if let raw = args.string("sessionId"), !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let s = session(withId: raw) else { return Self.error("Terminal session \"\(raw)\" is not in the current AI scope.") }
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
        if let cached = dedup.check(tool: CattyTools.terminalReadContext.name, fingerprint: fingerprint) { return .string(cached) }
        return fit(.object([
            "ok": .bool(true), "sessionId": .string(target.id.uuidString), "label": .string(targetName(target)),
            "range": .string(range), "content": .string(read.content),
            "startLine": .number(Double(read.startLine)), "endLine": .number(Double(read.endLine)),
            "returnedLines": .number(Double(read.returnedLines)), "hasMoreBefore": .bool(read.hasMoreBefore),
            "hasMoreAfter": .bool(read.hasMoreAfter), "source": .string("live"),
            "alternateScreen": .bool(read.alternateScreen), "cursorLine": .number(Double(read.cursorLine)),
            "cursorAtLineEnd": .bool(read.cursorAtLineEnd),
        ]), CattyTools.terminalReadContext, compress: true)
    }

    // MARK: tool_output_read

    func readStoredOutput(_ args: ToolArguments) -> JSONValue {
        guard let handle = args.string("handleId")?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty else {
            return Self.error("handleId is required.")
        }
        return outputStore.read(handleId: handle, chatSessionId: conversationId, mode: args.string("mode"),
                                maxChars: args.int("maxChars"), offset: args.int("offset"), query: args.string("query"))
    }

    // MARK: terminal_execute

    func terminalExecute(_ args: ToolArguments, call: AIToolCall, turn: AIAgentEngine.Turn) async -> JSONValue {
        guard let sessionId = args.string("sessionId")?.trimmingCharacters(in: .whitespacesAndNewlines), !sessionId.isEmpty,
              let command = args.string("command"), !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.error("Missing sessionId or command")
        }
        guard let session = session(withId: sessionId) else {
            let available = scopeSessions.map(\.id.uuidString).joined(separator: ", ")
            return Self.error("Session \"\(sessionId)\" is not in the current scope. Available sessions: \(available)")
        }
        let target = targetName(session)
        let serial = isSerial(session)

        // Blocklist BEFORE the card (spec §8.2): hard-deny never gets a card.
        let hit = CommandBlocklist.check(command, skipShellRules: serial)
        if let hit, hit.tier == .hardDeny {
            items.append(.command(CommandRequest(command: command, target: target, sessionId: session.id,
                                                 state: .blocked(hit.summary))))
            return Self.blocked(hit)
        }
        let request = CommandRequest(command: command, target: target, sessionId: session.id, warning: hit)
        items.append(.command(request))
        let approval = await approvals.wait(for: request.id, cancelled: .cancelled)
        // A stop/reset may have happened while the card was waiting: never act for a stale turn.
        guard engine.isCurrent(turn) else {
            if request.state == .pending { request.state = .cancelled }
            return .string(AIToolHistory.cancelledBeforeApproval)
        }
        switch approval {
        case .cancelled:
            request.state = .cancelled
            return .string(AIToolHistory.cancelledBeforeApproval)
        case .reject:
            request.state = .rejected
            return .string("The user rejected this command. Do not retry it; ask how to proceed.")
        case .typeIntoTerminal, .run:
            break
        }
        // Check again right before acting (rules or scope may have changed while waiting).
        if let again = CommandBlocklist.check(command, skipShellRules: serial), again.tier == .hardDeny {
            request.state = .blocked(again.summary)
            return Self.blocked(again)
        }
        guard scopeSessions.contains(where: { $0 === session }), session.status == .connected else {
            request.state = .failed(String(localized: "Session is not connected"))
            return Self.error("Session is not connected")
        }

        if approval == .typeIntoTerminal {
            // Only this session (no broadcast), and no Return: the user reviews and runs it (D-08).
            session.deliverInput(ArraySlice(Array(command.utf8)))
            request.state = .sentToTerminal
            return .object([
                "typedIntoTerminal": .bool(true), "sessionId": .string(session.id.uuidString),
                "note": .string("The command was typed into the user's interactive terminal without pressing Return, so the user can review and run it. Its output was not captured; call terminal_read_context later to see the result."),
            ])
        }

        request.state = .running
        let result = await runner.execute(command, in: session, beforeSend: { [weak self] in
            self?.engine.isCurrent(turn) ?? false
        }, onSent: { [weak self] in
            self?.engine.noteToolExecuting(call.id, turn: turn)
        })
        request.invisible = result.invisible
        request.output = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        if request.state == .running {
            if result.code == "SHELL_READINESS_UNKNOWN" || result.code == "SHELL_NOT_READY" || result.code == "SESSION_BUSY" {
                request.state = .notSent(result.code == "SHELL_READINESS_UNKNOWN"
                    ? String(localized: "Prompt not recognized; nothing was typed")
                    : (result.error ?? ""))
            } else if result.cancelled {
                request.state = .cancelled
            } else if let error = result.error {
                request.state = .failed(error)
            } else {
                request.state = .done(exitCode: result.exitCode)
            }
        }
        return executeResultJSON(result, command: command, sessionId: session.id.uuidString)
    }

    static func blocked(_ rule: BlockRule) -> JSONValue {
        error("Command blocked by safety policy. Rule: \(rule.id) (\(rule.summary)). Do not try to bypass it with wrappers or alternate shells.")
    }

    /// Result shapes of spec-appendix-tools.md §2.2 / §4.4.
    func executeResultJSON(_ result: TerminalExecResult, command: String, sessionId: String) -> JSONValue {
        if result.code == "SHELL_READINESS_UNKNOWN" {
            // Deliberately not an error: recoverable, nothing was typed.
            return .object([
                "content": .array([.object(["type": .string("text"), "text": .string(PTYExecProtocol.readinessUnknownMessage)])]),
                "code": .string("SHELL_READINESS_UNKNOWN"),
            ])
        }
        let fitted = ToolResultFitter.fitTerminalOutput(
            stdout: result.stdout, stderr: result.stderr, command: command, sessionId: sessionId,
            maxChars: toolOutputMaxChars, store: outputStore, chatSessionId: conversationId)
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
