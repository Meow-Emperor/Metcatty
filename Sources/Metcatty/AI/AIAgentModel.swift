// Metcatty — GPL-3.0-or-later.
// AI agent ("Catty Agent" port): chats with an OpenAI-compatible model that
// can read the active terminal and run commands on its host. Every command
// requires explicit user approval.
import Foundation
import MetcattyCore
import Observation

@MainActor
@Observable
final class AIAgentModel {
    enum Approval { case run, typeIntoTerminal, reject }

    @MainActor
    @Observable
    final class CommandRequest: Identifiable {
        enum State: Equatable { case pending, running, done(exitCode: Int?), sentToTerminal, rejected, failed(String) }
        let id = UUID()
        let command: String
        let reason: String?
        let target: String
        var state: State = .pending
        var output: String = ""
        @ObservationIgnored var continuation: CheckedContinuation<Approval, Never>?

        init(command: String, reason: String?, target: String) {
            self.command = command; self.reason = reason; self.target = target
        }
    }

    enum Item: Identifiable {
        case user(UUID, String)
        case assistant(UUID, String)
        case command(CommandRequest)
        case note(UUID, String)

        var id: UUID {
            switch self {
            case .user(let id, _), .assistant(let id, _), .note(let id, _): id
            case .command(let r): r.id
            }
        }
    }

    private unowned let app: AppModel
    var items: [Item] = []
    var isRunning = false
    var draft = ""
    private var history: [AIMessage] = []
    private var runTask: Task<Void, Never>?

    init(app: AppModel) { self.app = app }

    var apiKey: String {
        get { app.vault.secrets.get(.aiApiKey) ?? "" }
        set { try? app.vault.secrets.set(newValue, for: .aiApiKey) }
    }

    var isConfigured: Bool { !app.settings.aiBaseURL.isEmpty && !app.settings.aiModel.isEmpty }

    func reset() {
        runTask?.cancel()
        for case .command(let r) in items where r.state == .pending { r.continuation?.resume(returning: .reject) }
        items = []
        history = []
        isRunning = false
    }

    func stop() {
        runTask?.cancel()
        for case .command(let r) in items where r.state == .pending {
            r.continuation?.resume(returning: .reject)
            r.continuation = nil
            r.state = .rejected
        }
        isRunning = false
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        draft = ""
        items.append(.user(UUID(), text))
        if history.isEmpty { history.append(AIMessage(role: .system, content: systemPrompt())) }
        history.append(AIMessage(role: .user, content: text))
        runTask = Task { await runLoop() }
    }

    func decide(_ request: CommandRequest, _ approval: Approval) {
        request.continuation?.resume(returning: approval)
        request.continuation = nil
    }

    private func systemPrompt() -> String {
        var context = "No terminal is open."
        if let s = app.activeSession {
            if let ssh = s as? SSHSession {
                let h = ssh.host
                context = "Active terminal: SSH session to \(h.displayName) (\(h.addressSummary)), remote OS hint: \(h.os)\(h.distro.map { ", distro: \($0)" } ?? "")."
            } else {
                context = "Active terminal: local macOS shell."
            }
            if let dir = s.currentDirectory { context += " Current directory: \(dir)." }
        }
        return """
        You are Catty Agent inside Metcatty, a native macOS SSH client and terminal. You help with server operations, \
        diagnostics and shell usage. \(context)
        Use the run_command tool to inspect or change the machine of the active terminal; the user approves each command. \
        Prefer short, safe, non-interactive commands; explain destructive commands before running them. \
        Use read_terminal to see what the user is looking at. Answer in the user's language, concisely, using Markdown.
        """
    }

    private func runLoop() async {
        isRunning = true
        defer { isRunning = false }
        let client = AIClient(config: AIConfig(baseURL: app.settings.aiBaseURL, model: app.settings.aiModel, apiKey: apiKey))
        do {
            for _ in 0..<16 {
                try Task.checkCancellation()
                let reply = try await client.complete(messages: history)
                history.append(reply)
                if let text = reply.content, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    items.append(.assistant(UUID(), text))
                }
                guard let calls = reply.toolCalls, !calls.isEmpty else { return }
                for call in calls {
                    let result = await handle(call)
                    history.append(AIMessage(role: .tool, content: result, toolCallId: call.id))
                }
            }
            items.append(.note(UUID(), String(localized: "Stopped after too many tool steps.")))
        } catch is CancellationError {
        } catch {
            items.append(.note(UUID(), "⚠︎ \(error.localizedDescription)"))
        }
    }

    private func handle(_ call: AIToolCall) async -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(call.function.arguments.utf8)) as? [String: Any]) ?? [:]
        switch call.function.name {
        case "read_terminal":
            guard let s = app.activeSession else { return "No terminal is open." }
            let lines = (args["lines"] as? Int) ?? 80
            let text = s.snapshotText(lines: min(max(lines, 5), 400))
            return text.isEmpty ? "(terminal is empty)" : text
        case "run_command":
            guard let command = args["command"] as? String, !command.isEmpty else { return "Error: missing command." }
            guard let session = app.activeSession else { return "Error: no terminal is open; ask the user to open one." }
            let target = (session as? SSHSession)?.host.displayName ?? String(localized: "Local Mac")
            let request = CommandRequest(command: command, reason: args["reason"] as? String, target: target)
            items.append(.command(request))
            let approval = await withCheckedContinuation { request.continuation = $0 }
            switch approval {
            case .reject:
                request.state = .rejected
                return "The user rejected this command. Do not retry it; ask how to proceed."
            case .typeIntoTerminal:
                session.send(command + "\r")
                request.state = .sentToTerminal
                return "The command was typed into the user's interactive terminal. Its output was not captured; call read_terminal to see the result."
            case .run:
                request.state = .running
                do {
                    let result = try await session.execute(command)
                    request.output = result.output
                    request.state = .done(exitCode: result.exitCode)
                    let out = result.output.count > 12_000 ? String(result.output.suffix(12_000)) : result.output
                    return "exit code: \(result.exitCode.map(String.init) ?? "unknown")\n\(out)"
                } catch {
                    request.state = .failed(error.localizedDescription)
                    return "Error: \(error.localizedDescription)"
                }
            }
        default:
            return "Unknown tool \(call.function.name)."
        }
    }
}
