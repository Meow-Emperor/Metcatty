// Metcatty — GPL-3.0-or-later.
// Catty Agent tool catalogue (docs/ai/netcatty-catty-spec.md §7.1–§7.2).
// Names, descriptions and input schemas are copied verbatim from Netcatty's
// generated `cattyToolSpecs.json` (docs/ai/spec-appendix-tools.md §2) so they
// can be diffed against upstream. Inputs are only strings and numbers.
import Foundation

public struct AgentToolSpec: Sendable, Hashable {
    public let name: String
    public let capabilityId: String
    public let description: String
    /// JSON Schema (`type/properties/required/additionalProperties:false`).
    public let inputSchema: JSONValue
    public let policy: ToolPolicy

    public var wireSpec: AIToolSpec { AIToolSpec(name: name, description: description, parameters: inputSchema) }
}

public enum CattyTools {
    static func schema(_ properties: [(String, String, String)], required: [String] = []) -> JSONValue {
        var props: [String: JSONValue] = [:]
        for (name, type, description) in properties {
            props[name] = .object(["type": .string(type), "description": .string(description)])
        }
        var out: [String: JSONValue] = ["type": .string("object"), "properties": .object(props), "additionalProperties": .bool(false)]
        if !required.isEmpty { out["required"] = .array(required.map(JSONValue.string)) }
        return .object(out)
    }

    public static let getEnvironment = AgentToolSpec(
        name: "get_environment",
        capabilityId: "session.environment",
        description: "List scoped terminal sessions available to the agent. Call this first for any task involving a live Netcatty terminal, remote server, SSH session, SFTP path, or terminal tab. Select the target by label or hostname, then pass its sessionId to terminal and SFTP tools. Call it again after the user opens, closes, or renames a session.",
        inputSchema: schema([]),
        policy: ToolPolicy.readOnly
    )

    public static let terminalExecute = AgentToolSpec(
        name: "terminal_execute",
        capabilityId: "terminal.execute",
        description: "Execute a short command in a terminal session and wait for completion. Use this instead of the local shell when the command is intended for a Netcatty terminal or remote host. Call get_environment first to resolve the sessionId. Use only for commands expected to finish within about 60 seconds. For long-running commands use terminal_start and terminal_poll. Commands run in an isolated subshell of the visible terminal: the user sees the output live, but shell state such as cd, export, or set does not persist between calls — use absolute paths or combine cd with the command (cd /path && cmd). If the shell prompt cannot be recognized while the connection is alive and no busy signal is present, the command is NOT sent and the tool returns SHELL_READINESS_UNKNOWN (a recoverable, non-terminal result, not a failed command): do not blind-type into a possible password prompt — inspect the terminal read-only with get_environment or terminal_read_context, re-check readiness after the user presses Enter, reuse another idle session, or ask the user to confirm the prompt before retrying.",
        inputSchema: schema([
            ("sessionId", "string", "The terminal session ID to execute on."),
            ("command", "string", "The shell command to execute in the target session."),
        ], required: ["sessionId", "command"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let terminalReadContext = AgentToolSpec(
        name: "terminal_read_context",
        capabilityId: "harness.terminal.read_context",
        description: "Read a bounded slice of the current terminal screen or scrollback from the active AI scope.",
        inputSchema: schema([
            ("sessionId", "string", "Terminal session ID. Required when the current AI scope contains more than one terminal."),
            ("range", "string", "Which terminal slice to read: viewport, tail, head, or lines. Defaults to viewport."),
            ("startLine", "number", "Zero-based terminal buffer line to start from when range is lines."),
            ("maxLines", "number", "Maximum terminal rows to return. Defaults to 80, capped at 300."),
        ]),
        policy: ToolPolicy.readOnly
    )

    public static let toolOutputRead = AgentToolSpec(
        name: "tool_output_read",
        capabilityId: "harness.tool_output.read",
        description: "Read stored tool output by handle id when a prior tool result was truncated.",
        inputSchema: schema([
            ("handleId", "string", "Tool output handle id from a prior truncated result."),
            ("mode", "string", "Which portion to read: head, tail, range, search, or bounded full."),
            ("maxChars", "number", "Requested characters to return. The service enforces a hard upper bound."),
            ("offset", "number", "Zero-based character offset for range reads or search continuation."),
            ("query", "string", "Case-insensitive search text when mode is search."),
        ], required: ["handleId"]),
        policy: ToolPolicy.readOnly
    )

    /// P0 set, in a fixed order (stable request prefix for prompt caches).
    public static let p0: [AgentToolSpec] = [getEnvironment, terminalExecute, terminalReadContext, toolOutputRead]

    /// P1 set, in a fixed order (terminalStart … hostGet).
    public static let p1: [AgentToolSpec] = [
        terminalStart, terminalPoll, terminalStop,
        sftpList, sftpStat, sftpHome, sftpReadFile, sftpWriteFile, sftpMkdir, sftpDelete, sftpRename, sftpChmod,
        snippetsList, snippetsGet, snippetsRun,
        portforwardRulesList, portforwardTunnelsList, portforwardStart, portforwardStop,
        sessionReconnect, sessionClose,
        workspaceGetInfo, workspaceGetSessionInfo,
        vaultHostsList, hostGet,
    ]

    public static let all: [AgentToolSpec] = p0 + p1

    public static func spec(named name: String) -> AgentToolSpec? { all.first { $0.name == name } }
}

/// Lenient argument access (models send numbers as strings and vice versa).
public struct ToolArguments: Sendable {
    public let values: [String: JSONValue]
    public let parseError: String?

    public init(json: String) {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { values = [:]; parseError = nil; return }
        if let data = trimmed.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
            values = value.objectValue ?? [:]
            parseError = value.objectValue == nil ? "Tool arguments must be a JSON object." : nil
        } else {
            values = [:]
            parseError = "Tool arguments are not valid JSON."
        }
    }

    public func string(_ key: String) -> String? {
        switch values[key] {
        case .string(let s): return s
        case .number(let n): return n.rounded() == n ? String(Self.safeInt(n) ?? Int(n.rounded())) : String(n)
        case .bool(let b): return String(b)
        default: return nil
        }
    }

    /// A string argument, or the compact JSON of a non-string value. Models
    /// sometimes pass a JSON object where the schema says "string".
    public func rawString(_ key: String) -> String? {
        if let s = string(key) { return s }
        guard let value = values[key], value != .null else { return nil }
        return value.jsonString
    }

    public func int(_ key: String) -> Int? {
        switch values[key] {
        case .number(let n): return Self.safeInt(n)
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            if let i = Int(trimmed) { return i }
            return Double(trimmed).flatMap { Self.safeInt($0) }
        default: return nil
        }
    }

    /// Clamps to Int's range before conversion (Swift traps on overflow).
    private static func safeInt(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        let clamped = min(max(value, -9.0e15), 9.0e15)
        return Int(clamped)
    }
}
