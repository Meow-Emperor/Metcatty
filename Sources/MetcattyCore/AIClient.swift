// Metcatty — GPL-3.0-or-later.
// Minimal OpenAI-compatible Chat Completions client with tool calling.
// Works with OpenAI, DeepSeek, Moonshot, Ollama (/v1), LM Studio, etc.
import Foundation

public struct AIToolCall: Codable, Hashable, Sendable {
    public struct Function: Codable, Hashable, Sendable {
        public var name: String
        public var arguments: String
    }
    public var id: String
    public var type: String = "function"
    public var function: Function
}

public struct AIMessage: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable { case system, user, assistant, tool }
    public var id = UUID()
    public var role: Role
    public var content: String?
    public var toolCalls: [AIToolCall]?
    public var toolCallId: String?

    public init(role: Role, content: String?, toolCalls: [AIToolCall]? = nil, toolCallId: String? = nil) {
        self.role = role; self.content = content; self.toolCalls = toolCalls; self.toolCallId = toolCallId
    }

    enum CodingKeys: String, CodingKey {
        case role, content
        case toolCalls = "tool_calls"
        case toolCallId = "tool_call_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(Role.self, forKey: .role)
        content = try c.decodeIfPresent(String.self, forKey: .content)
        toolCalls = try c.decodeIfPresent([AIToolCall].self, forKey: .toolCalls)
        toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        // Assistant messages with tool calls must still send `content` (null ok).
        try c.encode(content, forKey: .content)
        try c.encodeIfPresent(toolCalls, forKey: .toolCalls)
        try c.encodeIfPresent(toolCallId, forKey: .toolCallId)
    }
}

public struct AIConfig: Sendable, Equatable {
    public var baseURL: String
    public var model: String
    public var apiKey: String

    public init(baseURL: String, model: String, apiKey: String) {
        self.baseURL = baseURL; self.model = model; self.apiKey = apiKey
    }
}

public enum AIClientError: Error, LocalizedError {
    case badURL, http(Int, String), emptyResponse
    public var errorDescription: String? {
        switch self {
        case .badURL: String(localized: "Invalid AI base URL.")
        case .http(let code, let body): String(localized: "AI request failed (\(code)): \(String(body.prefix(400)))")
        case .emptyResponse: String(localized: "AI returned an empty response.")
        }
    }
}

public struct AIClient: Sendable {
    public var config: AIConfig
    public init(config: AIConfig) { self.config = config }

    /// Tools exposed to the model. Execution always requires user approval in the UI.
    public static let tools: [[String: Any]] = [
        [
            "type": "function",
            "function": [
                "name": "run_command",
                "description": "Run a non-interactive shell command on the host of the active terminal session and return stdout/stderr. The user must approve every call. Avoid interactive programs (vim, top, less); use flags like -b / --no-pager.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": ["type": "string", "description": "The shell command to run."],
                        "reason": ["type": "string", "description": "One sentence explaining why this command is needed."],
                    ],
                    "required": ["command"],
                ],
            ],
        ],
        [
            "type": "function",
            "function": [
                "name": "read_terminal",
                "description": "Read the most recent visible output of the active terminal session.",
                "parameters": [
                    "type": "object",
                    "properties": ["lines": ["type": "integer", "description": "How many trailing lines (default 80)."]],
                ],
            ],
        ],
    ]

    public func complete(messages: [AIMessage]) async throws -> AIMessage {
        var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/chat/completions") else { throw AIClientError.badURL }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty { req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }

        let msgData = try JSONEncoder().encode(messages)
        let msgJSON = try JSONSerialization.jsonObject(with: msgData)
        let body: [String: Any] = [
            "model": config.model,
            "messages": msgJSON,
            "tools": Self.tools,
            "tool_choice": "auto",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw AIClientError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        struct Response: Decodable {
            struct Choice: Decodable { var message: AIMessage }
            var choices: [Choice]
        }
        guard let msg = try JSONDecoder().decode(Response.self, from: data).choices.first?.message else {
            throw AIClientError.emptyResponse
        }
        return msg
    }
}
