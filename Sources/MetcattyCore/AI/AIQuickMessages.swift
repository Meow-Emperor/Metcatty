// Metcatty — GPL-3.0-or-later.
// Quick messages and slash commands (docs/ai/spec-appendix-prompt-context.md §6.1–§6.2).
// Quick messages are user-defined snippets inserted into the composer by slug.
// System slash commands are handled by the composer instead of being sent.
import Foundation

public struct AIQuickMessage: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var slug: String
    public var content: String
    public var description: String?

    public init(id: String = "", name: String, slug: String, content: String, description: String? = nil) {
        self.id = id; self.name = name; self.slug = slug; self.content = content; self.description = description
    }
}

public enum AIQuickMessages {
    public static let maxName = 120
    public static let maxSlug = 48
    public static let maxDescription = 240
    public static let maxContent = 10_000
    public static let maxItems = 200

    /// Lowercase, non `[a-z0-9]` runs → "-", trim "-", ≤ 48.
    public static func normalizeSlug(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var lastDash = false
        for ch in lower.unicodeScalars {
            let ok = (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9")
            if ok {
                out.unicodeScalars.append(ch)
                lastDash = false
            } else if !lastDash {
                out.append("-")
                lastDash = true
            }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(out.prefix(maxSlug)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// Slugs that are reserved for system slash commands; a quick message
    /// with one of these names could never be inserted.
    public static let reservedSlugs: Set<String> = ["compact", "stop", "rename", "clear", "help"]

    public static func isValidSlug(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.count <= maxSlug, !reservedSlugs.contains(slug) else { return false }
        return slug.range(of: #"^[a-z0-9]+(?:-[a-z0-9]+)*$"#, options: .regularExpression) != nil
    }

    /// Drops invalid items, trims fields, dedupes slugs (first wins), caps at 200.
    public static func sanitize(_ items: [AIQuickMessage]) -> [AIQuickMessage] {
        var out: [AIQuickMessage] = []
        var seen = Set<String>()
        for raw in items {
            guard out.count < maxItems else { break }
            let name = String(raw.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxName))
            let slug = normalizeSlug(raw.slug)
            let content = String(raw.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxContent))
            guard !name.isEmpty, isValidSlug(slug), !content.isEmpty, seen.insert(slug).inserted else { continue }
            var item = raw
            item.name = name
            item.slug = slug
            item.content = content
            var desc = raw.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            if desc?.isEmpty == true { desc = nil }
            item.description = desc.map { String($0.prefix(maxDescription)) }
            if item.id.isEmpty || item.id.count > 64 {
                item.id = "qm_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6).lowercased())"
            }
            out.append(item)
        }
        return out
    }

    /// Slug prefix match or name contains (case-insensitive). Empty query returns all.
    public static func filter(_ items: [AIQuickMessage], query: String) -> [AIQuickMessage] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { $0.slug.hasPrefix(q) || $0.name.lowercased().contains(q) }
    }
}

/// A system slash command entered in the composer (appendix E §6.2).
public enum AISlashCommand: Equatable, Sendable {
    case compact
    case stop
    case rename(String)

    /// `/stop`, `/rename <title>` (arguments allowed) and `/compact` (exact, ignoring case and surrounding spaces).
    public static func parse(_ raw: String) -> AISlashCommand? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return nil }
        let lower = text.lowercased()
        if lower == "/compact" { return .compact }
        if lower == "/stop" { return .stop }
        if lower == "/rename" { return .rename("") }
        if lower.hasPrefix("/rename") {
            let rest = text.dropFirst("/rename".count)
            guard let first = rest.first, first.isWhitespace else { return nil }
            return .rename(rest.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}
