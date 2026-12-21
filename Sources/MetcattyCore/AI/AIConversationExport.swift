// Metcatty — GPL-3.0-or-later.
// Conversation export (docs/ai/spec-appendix-prompt-context.md §6.3):
// Markdown, JSON (the persisted session) and plain text.
import Foundation

public enum AIConversationExport {
    public enum Format: String, CaseIterable, Sendable {
        case markdown, json, plainText

        public var fileExtension: String {
            switch self {
            case .markdown: "md"
            case .json: "json"
            case .plainText: "txt"
            }
        }
    }

    public static func string(for session: AIChatSession, format: Format, locale: Locale = .current) -> String {
        switch format {
        case .markdown: markdown(session: session, locale: locale)
        case .json: json(session: session)
        case .plainText: plainText(session: session, locale: locale)
        }
    }

    /// `metcatty-<slug>-<yyyy-MM-dd>.<ext>` (empty title → `chat`).
    public static func filename(for session: AIChatSession, format: Format) -> String {
        let title = session.title.lowercased()
        var slug = ""
        var lastDash = false
        for ch in title.unicodeScalars {
            let ok = (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9")
            if ok { slug.unicodeScalars.append(ch); lastDash = false }
            else if !lastDash { slug.append("-"); lastDash = true }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        slug = String(slug.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty { slug = "chat" }
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return "metcatty-\(slug)-\(df.string(from: session.createdAt)).\(format.fileExtension)"
    }

    private static func time(_ date: Date, locale: Locale) -> String {
        let df = DateFormatter()
        df.locale = locale
        df.timeStyle = .medium
        df.dateStyle = .none
        return df.string(from: date)
    }

    private static func dateTime(_ date: Date, locale: Locale) -> String {
        let df = DateFormatter()
        df.locale = locale
        df.dateStyle = .short
        df.timeStyle = .medium
        return df.string(from: date)
    }

    private static func fence(_ text: String, language: String = "") -> String {
        var longest = 0
        var run = 0
        for ch in text {
            if ch == "`" { run += 1; longest = max(longest, run) } else { run = 0 }
        }
        let ticks = String(repeating: "`", count: max(3, longest + 1))
        return "\(ticks)\(language)\n\(text)\n\(ticks)"
    }

    private static func prettyArguments(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = value.objectValue else { return raw }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(JSONValue.object(obj))).map { String(decoding: $0, as: UTF8.self) } ?? raw
    }

    public static func markdown(session: AIChatSession, locale: Locale = .current) -> String {
        var out = "# \(session.title.isEmpty ? "Untitled Chat" : session.title)\n\n"
        out += "- **Agent:** \(session.agentId)\n"
        let target = session.scope.targetId.map { " (\($0))" } ?? ""
        out += "- **Scope:** \(session.scope.type.rawValue)\(target)\n"
        out += "- **Created:** \(dateTime(session.createdAt, locale: locale))\n"
        out += "- **Updated:** \(dateTime(session.updatedAt, locale: locale))\n\n---\n\n"
        var pendingCalls: [String: AIChatToolCall] = [:]
        for m in session.messages where m.role != .system {
            switch m.role {
            case .user:
                out += "## User [\(time(m.timestamp, locale: locale))]\n\n\(m.content)\n\n"
            case .assistant:
                var header = "## Assistant [\(time(m.timestamp, locale: locale))]"
                if let model = m.model, !model.isEmpty { header += " (\(model))" }
                out += header + "\n\n"
                if !m.content.isEmpty { out += m.content + "\n\n" }
                for call in m.toolCalls ?? [] {
                    pendingCalls[call.id] = call
                    out += "### Tool Call: `\(call.name)`\n\n" + fence(prettyArguments(call.arguments), language: "json") + "\n\n"
                }
            case .tool:
                for r in m.toolResults ?? [] {
                    let name = pendingCalls[r.toolCallId].map { " `\($0.name)`" } ?? ""
                    out += "### Tool Result\(r.isError ? " (Error)" : "")\(name)\n\n" + fence(r.content) + "\n\n"
                }
            case .system:
                break
            }
        }
        return out
    }

    public static func json(session: AIChatSession) -> String {
        // Exported files may leave the machine: never include secrets that
        // appeared in tool output or message content.
        var redacted = session
        redacted.messages = session.messages.map { m in
            var copy = m
            copy.content = SecretRedactor.redact(m.content)
            if let runs = copy.toolRuns {
                copy.toolRuns = runs.mapValues { run in
                    var r = run
                    r.output = run.output.map(SecretRedactor.redact)
                    r.detail = run.detail.map(SecretRedactor.redact)
                    return r
                }
            }
            if let results = copy.toolResults {
                copy.toolResults = results.map { r in
                    var x = r
                    x.content = SecretRedactor.redact(r.content)
                    return x
                }
            }
            return copy
        }
        if var c = redacted.contextCompaction {
            c.summary = SecretRedactor.redact(c.summary)
            redacted.contextCompaction = c
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(redacted)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    public static func plainText(session: AIChatSession, locale: Locale = .current) -> String {
        let title = session.title.isEmpty ? "Untitled" : session.title
        var out = "Chat: \(title)\nDate: \(dateTime(session.createdAt, locale: locale))\n"
        out += String(repeating: "=", count: 60) + "\n\n"
        var pendingCalls: [String: AIChatToolCall] = [:]
        for m in session.messages where m.role != .system {
            switch m.role {
            case .user:
                out += "[\(time(m.timestamp, locale: locale))] You:\n\(m.content)\n\n"
            case .assistant:
                out += "[\(time(m.timestamp, locale: locale))] Assistant:\n\(m.content)\n"
                for call in m.toolCalls ?? [] {
                    pendingCalls[call.id] = call
                    out += "  > Tool: \(call.name)(\(call.arguments))\n"
                }
                if !(m.toolCalls ?? []).isEmpty || !m.content.isEmpty { out += "\n" }
            case .tool:
                for r in m.toolResults ?? [] {
                    let name = pendingCalls[r.toolCallId]?.name ?? "tool"
                    out += "  > Result\(r.isError ? " [ERROR]" : ""): \(name)\n  \(r.content.replacingOccurrences(of: "\n", with: "\n  "))\n\n"
                }
            case .system:
                break
            }
        }
        return out
    }
}
