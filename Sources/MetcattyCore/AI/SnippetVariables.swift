// Metcatty — GPL-3.0-or-later.
// Snippet variable substitution (ports Netcatty's domain/snippetVariables.ts):
// `{{name}}` and `{{name:default}}` placeholders. Go-template-like actions
// (`{{ if .Field }}`, `{{ $x }}`, …) are left untouched.
import Foundation

public enum SnippetVariables {
    public struct Variable: Sendable, Equatable {
        public var name: String
        public var defaultValue: String?
        public init(name: String, defaultValue: String? = nil) {
            self.name = name
            self.defaultValue = defaultValue
        }
    }

    private struct Match {
        let range: Range<String.Index>
        let name: String
        let defaultValue: String?
    }

    private static let goTemplateControl = ["break", "continue", "else", "end", "if", "range", "with"]

    private static func isGoTemplateAction(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        // Go template field references / variables / comments always start
        // with `.`, `$` or `/` — a bare name like `name` is our own variable.
        if trimmed == "." { return true }
        if trimmed.hasPrefix(".") || trimmed.hasPrefix("$") || trimmed.hasPrefix("/") { return true }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = words.first else { return false }
        let cleaned = first.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if goTemplateControl.contains(cleaned) { return true }
        // Pipeline / assignment / parenthesised expression (`.Field = x`,
        // `printf "%s" .Name`, `(printf ...)`).
        if trimmed.contains("|") || trimmed.contains(":=") || trimmed.contains("(") { return true }
        return false
    }

    private static func matches(_ command: String) -> [Match] {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{([^}:]+)(?::([^}]*))?\}\}"#) else { return [] }
        let ns = command as NSString
        var out: [Match] = []
        for m in regex.matches(in: command, range: NSRange(location: 0, length: ns.length)) {
            guard let swiftRange = Range(m.range, in: command),
                  let nameRange = Range(m.range(at: 1), in: command) else { continue }
            let rawBody = ns.substring(with: m.range)
            if isGoTemplateAction(String(rawBody.dropFirst(2).dropLast(2))) { continue }
            var name = String(command[nameRange]).trimmingCharacters(in: .whitespaces)
            if name.isEmpty { continue }
            // Go template field access written as `.Name` or `$Name` is not a variable.
            if name.hasPrefix(".") || name.hasPrefix("$") { continue }
            var defaultValue: String?
            if m.range(at: 2).location != NSNotFound, let r = Range(m.range(at: 2), in: command) {
                defaultValue = String(command[r])
            }
            name = name.lowercased()
            out.append(Match(range: swiftRange, name: name, defaultValue: defaultValue))
        }
        return out
    }

    /// Distinct variables referenced by `command`, in first-seen order.
    public static func parse(_ command: String) -> [Variable] {
        var seen = Set<String>()
        var out: [Variable] = []
        for m in matches(command) where seen.insert(m.name).inserted {
            out.append(Variable(name: m.name, defaultValue: m.defaultValue))
        }
        return out
    }

    /// Substitutes provided values, falling back to defaults. Returns nil and
    /// the missing variable names when a required variable has no value.
    public static func apply(_ command: String, values: [String: String]) -> (command: String?, missing: [String]) {
        let defs = parse(command)
        guard !defs.isEmpty else { return (command, []) }
        var resolved: [String: String] = [:]
        var missing: [String] = []
        for def in defs {
            let key = def.name.lowercased()
            if let provided = values.first(where: { $0.key.lowercased() == key })?.value,
               !provided.trimmingCharacters(in: .whitespaces).isEmpty {
                resolved[key] = provided
            } else if let fallback = def.defaultValue {
                resolved[key] = fallback
            } else if let empty = values.first(where: { $0.key.lowercased() == key })?.value {
                resolved[key] = empty
            } else {
                missing.append(def.name)
            }
        }
        guard missing.isEmpty else { return (nil, missing) }
        var result = command
        for m in matches(command).reversed() {
            let key = m.name.lowercased()
            guard let value = resolved[key] else { continue }
            result.replaceSubrange(m.range, with: value)
        }
        return (result, [])
    }
}
