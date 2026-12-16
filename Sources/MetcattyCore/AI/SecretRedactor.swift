// Metcatty — GPL-3.0-or-later.
// Irreversible masking of likely credentials in text that is about to be sent
// to the model (docs/ai/spec-appendix-safety.md §5.1, §6.7). Port of Netcatty
// `modelSecretRedaction.ts` (same 8 rules, same order) plus two rules for the
// cases Netcatty misses: `mysql -p<password>` and `sshpass -p <password>`.
//
// Applied to tool results, terminal snapshots and stored-output reads. NOT
// applied to the user's own messages or to what the approval card shows.
import Foundation

public enum SecretRedactor {
    public static let redacted = "[REDACTED]"

    private struct Rule {
        let pattern: String
        let template: String
        let caseInsensitive: Bool
    }

    private static let secretWords =
        #"(?:password|passwd|passphrase|pwd|token|secret|api[_-]?key|access[_-]?key|secret[_-]?key|private[_-]?key|credential)"#

    private static let rules: [Rule] = [
        // 1. PEM private key blocks.
        Rule(pattern: #"-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----[\s\S]*?-----END \1-----"#,
             template: redacted, caseInsensitive: false),
        // 2. Bearer tokens.
        Rule(pattern: #"\b(Bearer)\s+[A-Za-z0-9._~+/=-]{8,}"#, template: "$1 [REDACTED]", caseInsensitive: true),
        // 3. URL credentials scheme://user:pass@
        Rule(pattern: #"([a-z][a-z0-9+.-]*://[^\s:/@]+:)([^\s@]+)(@)"#, template: "$1[REDACTED]$3", caseInsensitive: true),
        // 4. "key": "value" with a secret-looking key.
        Rule(pattern: #"(["'])([A-Za-z0-9_.-]*"# + secretWords + #"[A-Za-z0-9_.-]*)\1\s*([:=])\s*(["'])((?:\\.|(?!\4)[\s\S])*?)\4"#,
             template: "$1$2$1$3$4[REDACTED]$4", caseInsensitive: true),
        // 5. key = "value".
        Rule(pattern: #"\b([A-Za-z0-9_.-]*"# + secretWords + #"[A-Za-z0-9_.-]*)\s*([:=])\s*(["'])((?:\\.|(?!\3)[\s\S])*?)\3"#,
             template: "$1$2$3[REDACTED]$3", caseInsensitive: true),
        // 6. KEY=value / key: value.
        Rule(pattern: #"\b([A-Za-z0-9_.-]*"# + secretWords + #"[A-Za-z0-9_.-]*)\s*([:=])\s*(["']?)([^\s"',;]+)\3"#,
             template: "$1$2[REDACTED]", caseInsensitive: true),
        // 7. --password value.
        Rule(pattern: #"(--(?:password|passwd|passphrase|token|secret|api-key|access-key|secret-key|private-key))\s+(?:["']([^"']+)["']|([^\s]+))"#,
             template: "$1 [REDACTED]", caseInsensitive: true),
        // 8. Well-known token prefixes.
        Rule(pattern: #"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9_-]{20,})\b"#, template: redacted, caseInsensitive: false),
        // Metcatty: mysql -p<password> (attached form only; `-p db` prompts and is left alone; `-P` is the port).
        Rule(pattern: #"(\b(?:mysql|mysqldump|mariadb|mysqladmin)\b[^\n]*?\s-p)(?=\S)(\S+)"#,
             template: "$1[REDACTED]", caseInsensitive: false),
        // Metcatty: sshpass -p <password>.
        Rule(pattern: #"(\bsshpass\s+-p\s*)(\S+)"#, template: "$1[REDACTED]", caseInsensitive: false),
    ]

    private static let cache = RegexCache()

    /// Masks likely secrets in `text`.
    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        for rule in rules {
            guard let regex = cache.regex(rule.pattern, options: rule.caseInsensitive ? [.caseInsensitive] : []) else { continue }
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: rule.template)
        }
        return out
    }

    /// Key names whose whole value is masked in structured results
    /// (non-alphanumerics removed, lowercased, matched at the end).
    public static func isSecretKey(_ key: String) -> Bool {
        let normalized = String(key.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
        let suffixes = ["password", "passwd", "passphrase", "pwd", "token", "secret", "apikey", "accesskey",
                        "secretkey", "privatekey", "credential", "credentials"]
        return suffixes.contains { normalized.hasSuffix($0) }
    }

    /// Recursive version for structured tool results.
    public static func redact(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let s): return .string(redact(s))
        case .array(let a): return .array(a.map(redact))
        case .object(let o):
            var out: [String: JSONValue] = [:]
            for (k, v) in o { out[k] = isSecretKey(k) ? .string(redacted) : redact(v) }
            return .object(out)
        default: return value
        }
    }
}
