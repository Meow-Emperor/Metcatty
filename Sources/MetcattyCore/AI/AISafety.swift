// Metcatty — GPL-3.0-or-later.
// Permission model and command blocklist for the Catty Agent
// (docs/ai/netcatty-catty-spec.md §8; docs/ai/spec-appendix-safety.md §6).
//
// Differences from Netcatty (on purpose):
// - The blocklist is checked BEFORE the approval card (and again right before
//   execution), so a card never offers to run a command that will be refused.
// - Two tiers: `hardDeny` (B1–B7, always refused, built in, not editable) and
//   `confirm` (C1–C10, always needs a card — even in auto mode — and can never
//   be "always allowed"). Netcatty refuses all 21 of its patterns outright and
//   only after approval.
// - Patterns run against the whole command AND every split segment, so
//   segment-anchored rules (`sudo` at a command start) work inside `a && b`.
import Foundation

/// observer (read-only) / confirm (writes need approval) / auto. Default confirm.
public enum AIPermissionMode: String, Codable, CaseIterable, Sendable {
    case observer, confirm, auto

    /// Larger is stricter: observer > confirm > auto.
    public var strictness: Int {
        switch self {
        case .auto: 0
        case .confirm: 1
        case .observer: 2
        }
    }

    public static func stricter(_ a: Self, _ b: Self) -> Self { a.strictness >= b.strictness ? a : b }

    /// Missing or unknown stored values fall back to confirm (Netcatty behaviour).
    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .confirm }
}

/// Per-tool policy; field names follow Netcatty's `cattyToolSpecs.json`.
public struct ToolPolicy: Hashable, Sendable {
    public var write: Bool
    public var sensitiveRead: Bool
    public var longRunning: Bool
    public var bypassesObserverBlock: Bool
    public var bypassesApproval: Bool
    public var bypassesChatCancel: Bool
    /// Whether "always allow" may be offered (Metcatty addition, §6.1).
    public var grantable: Bool

    public init(write: Bool, sensitiveRead: Bool = false, longRunning: Bool = false, bypassesObserverBlock: Bool = false,
                bypassesApproval: Bool, bypassesChatCancel: Bool, grantable: Bool = false) {
        self.write = write; self.sensitiveRead = sensitiveRead; self.longRunning = longRunning
        self.bypassesObserverBlock = bypassesObserverBlock; self.bypassesApproval = bypassesApproval
        self.bypassesChatCancel = bypassesChatCancel; self.grantable = grantable
    }

    /// Read-only harness tool (get_environment, terminal_read_context, tool_output_read).
    public static let readOnly = ToolPolicy(write: false, bypassesApproval: true, bypassesChatCancel: true)
}

public enum BlockTier: String, Codable, Sendable {
    /// Refused in every mode; no card offers to run it.
    case hardDeny
    /// Always needs an explicit (mouse) approval; never "always allowed".
    case confirm
}

public struct BlockRule: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var pattern: String
    public var tier: BlockTier
    /// Plain-language summary shown on the card and returned to the model.
    public var summary: String
    public var builtIn: Bool

    public init(id: String, pattern: String, tier: BlockTier, summary: String, builtIn: Bool = true) {
        self.id = id; self.pattern = pattern; self.tier = tier; self.summary = summary; self.builtIn = builtIn
    }
}

public enum CommandBlocklist {
    /// Netcatty's `common` rm rule (recursive + force in one segment), verbatim.
    public static let rmRecursiveForce =
        #"\brm\s+(?=[^\n;&|]*(?:-[a-zA-Z]*r[a-zA-Z]*f[a-zA-Z]*\b|-[a-zA-Z]*f[a-zA-Z]*r[a-zA-Z]*\b|-[a-zA-Z]*r[a-zA-Z]*\b[^\n;&|]*-[a-zA-Z]*f[a-zA-Z]*\b|-[a-zA-Z]*f[a-zA-Z]*\b[^\n;&|]*-[a-zA-Z]*r[a-zA-Z]*\b|--recursive\b[^\n;&|]*(?:--force\b|-[a-zA-Z]*f[a-zA-Z]*\b)|(?:--force\b|-[a-zA-Z]*f[a-zA-Z]*\b)[^\n;&|]*--recursive\b))"#

    private static let blockDevices = "(sd|nvme|disk|rdisk|hd|vd|xvd|mmcblk)"

    /// B1–B7 (docs/ai/spec-appendix-safety.md §6.5). B5 is matched in code.
    public static let hardDeny: [BlockRule] = [
        BlockRule(id: "B1.forkbomb", pattern: #":\(\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"#, tier: .hardDeny,
                  summary: "fork bomb"),
        BlockRule(id: "B2.mkfs", pattern: #"\bmkfs(\.\w+)?\b"#, tier: .hardDeny,
                  summary: "formats a file system"),
        BlockRule(id: "B3.dd-device", pattern: #"\bdd\b[^\n;&|]*\bof=/dev/+"# + blockDevices, tier: .hardDeny,
                  summary: "dd writes to a block device"),
        BlockRule(id: "B4.redirect-device", pattern: #">\|?\s*/dev/+"# + blockDevices, tier: .hardDeny,
                  summary: "redirects output onto a block device"),
        BlockRule(id: "B5.rm-root", pattern: rmRecursiveForce, tier: .hardDeny,
                  summary: "recursively deletes the root or home directory"),
        BlockRule(id: "B6.chmod-root", pattern: #"\bch(mod|own)\s+(-[a-z]*R[a-z]*|--recursive)\b[^\n;&|]*\s/(\*)?(\s|$)"#,
                  tier: .hardDeny, summary: "recursively changes permissions or owner of /"),
        BlockRule(id: "B7.diskutil-erase",
                  pattern: #"\bdiskutil\s+(eraseDisk|eraseVolume|zeroDisk|randomDisk|secureErase|partitionDisk)\b"#,
                  tier: .hardDeny, summary: "erases a disk (macOS diskutil)"),
    ]

    /// C1–C10 (docs/ai/spec-appendix-safety.md §6.5).
    public static let confirm: [BlockRule] = [
        BlockRule(id: "C1.rm-rf", pattern: rmRecursiveForce, tier: .confirm, summary: "recursive forced delete"),
        BlockRule(id: "C2.power", pattern: #"\b(shutdown|reboot|poweroff|halt)\b|\binit\s+[06]\b"#, tier: .confirm,
                  summary: "shuts down or reboots the machine"),
        BlockRule(id: "C3.pipe-shell", pattern: #"\b(curl|wget)\b[^\n;&]*\|\s*(sudo\s+)?(ba|z|da|k)?sh\b"#, tier: .confirm,
                  summary: "downloads a script and runs it"),
        BlockRule(id: "C4.base64-shell", pattern: #"base64[^\n]*\|[^\n]*\b(ba|z)?sh\b"#, tier: .confirm,
                  summary: "decodes data and runs it as a script"),
        BlockRule(id: "C5.eval-subst", pattern: #"\beval\b|\$\(|`.+`"#, tier: .confirm,
                  summary: "dynamic evaluation or command substitution"),
        BlockRule(id: "C6.sudo", pattern: #"(^|[;&|(]\s*)sudo\b"#, tier: .confirm, summary: "runs with elevated privileges"),
        BlockRule(id: "C7.find-delete", pattern: #"\bfind\b[^\n;&|]*\s-(delete|exec\s+rm)\b"#, tier: .confirm,
                  summary: "bulk delete with find"),
        BlockRule(id: "C8.overwrite-etc", pattern: #"(^|[^>])>\s*/etc/|\btruncate\b"#, tier: .confirm,
                  summary: "overwrites or truncates system files"),
        BlockRule(id: "C9.kill-init", pattern: #"\bkill\b[^\n;&|]*\s1(\s|$)|\bkillall\b"#, tier: .confirm,
                  summary: "kills init or processes by name"),
        BlockRule(id: "C10.chmod-777", pattern: #"\bchmod\s+(-[a-z]*\s+)*0?777\b"#, tier: .confirm,
                  summary: "makes files world-writable"),
    ]

    /// Commands longer than this are never pattern-matched; they need a card.
    public static let maxCheckedBytes = 64 * 1024
    public static let tooLongRule = BlockRule(id: "C0.too-long", pattern: "", tier: .confirm,
                                              summary: "command is too long to check automatically")

    /// Returns the first matching rule (hard-deny rules first), or nil.
    /// - `includeConfirm`: false checks only the hard-deny tier.
    /// - `skipShellRules`: serial / network devices (Cisco `shutdown` closes a port).
    /// - `disabled`: ids of built-in confirm rules switched off in settings.
    /// - `userRules`: rules added by the user (any tier).
    public static func check(_ command: String, includeConfirm: Bool = true, skipShellRules: Bool = false,
                             disabled: Set<String> = [], userRules: [BlockRule] = []) -> BlockRule? {
        if command.utf8.count > maxCheckedBytes { return includeConfirm ? tooLongRule : nil }
        let normalized = normalizedForMatching(command)
        var candidates = [command] + segments(of: command)
        if normalized != command {
            candidates.append(normalized)
            candidates.append(contentsOf: segments(of: normalized))
        }
        for rule in hardDeny {
            if rule.id == "B5.rm-root" {
                if deletesRootOrHome(command) || deletesRootOrHome(normalized) { return rule }
                continue
            }
            if candidates.contains(where: { matches(rule.pattern, $0) }) { return rule }
        }
        for rule in userRules where rule.tier == .hardDeny {
            if candidates.contains(where: { matches(rule.pattern, $0) }) { return rule }
        }
        guard includeConfirm else { return nil }
        for rule in confirm where !disabled.contains(rule.id) {
            if skipShellRules && rule.id == "C2.power" { continue }
            if candidates.contains(where: { matches(rule.pattern, $0) }) { return rule }
        }
        for rule in userRules where rule.tier == .confirm && !disabled.contains(rule.id) {
            if candidates.contains(where: { matches(rule.pattern, $0) }) { return rule }
        }
        return nil
    }

    /// Shell-dequoted form used for blocklist matching: quotes are removed and
    /// backslash / ANSI-C escapes are decoded, so `"rm" -rf ~`, `r''m` and
    /// `dd of="/dev/sda"` match the same rules as their plain forms.
    public static func normalizedForMatching(_ command: String) -> String {
        let chars = Array(command)
        var out = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if ch == "'" {
                i += 1
                while i < chars.count, chars[i] != "'" {
                    out.append(chars[i])
                    i += 1
                }
                if i < chars.count { i += 1 }
                continue
            }
            if ch == "\"" {
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", let n = i + 1 < chars.count ? chars[i + 1] : nil {
                        if n == "\n" { i += 2; continue }
                        if n == "\"" || n == "\\" || n == "$" || n == "`" {
                            out.append(n)
                            i += 2
                            continue
                        }
                    }
                    out.append(chars[i])
                    i += 1
                }
                if i < chars.count { i += 1 }
                continue
            }
            if ch == "$", next == "'" {
                i += 2
                while i < chars.count, chars[i] != "'" {
                    if chars[i] == "\\", i + 1 < chars.count {
                        let decoded = decodeAnsiCEscape(Array(chars), i)
                        out += decoded.text
                        i = decoded.nextIndex
                        continue
                    }
                    out.append(chars[i])
                    i += 1
                }
                if i < chars.count { i += 1 }
                continue
            }
            if ch == "\\", let n = next {
                if n == "\n" { i += 2; continue }
                out.append(n)
                i += 2
                continue
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    private static func decodeAnsiCEscape(_ chars: [Character], _ backslashIndex: Int) -> (text: String, nextIndex: Int) {
        let escapeIndex = backslashIndex + 1
        guard escapeIndex < chars.count else { return ("\\", backslashIndex + 1) }
        let ch = chars[escapeIndex]
        let simple: [Character: String] = [
            "a": "\u{07}", "b": "\u{08}", "e": "\u{1B}", "E": "\u{1B}", "f": "\u{0C}",
            "n": "\n", "r": "\r", "t": "\t", "v": "\u{0B}", "\\": "\\",
            "'": "'", "\"": "\"", "?": "?",
        ]
        if let text = simple[ch] { return (text, escapeIndex + 1) }
        func codePoint(_ value: Int) -> String {
            guard value >= 0, value <= 0x10FFFF, let scalar = UnicodeScalar(UInt32(value)) else { return "" }
            return String(Character(scalar))
        }
        if ch == "x" || ch == "u" || ch == "U" {
            let maxDigits = ch == "x" ? 2 : (ch == "u" ? 4 : 8)
            let radix = ch == "x" ? 16 : 16
            var end = escapeIndex + 1
            while end < chars.count, end < escapeIndex + 1 + maxDigits, chars[end].isHexDigit { end += 1 }
            if end > escapeIndex + 1, let value = Int(String(chars[(escapeIndex + 1)..<end]), radix: radix) {
                return (codePoint(value), end)
            }
            return ("\\" + String(ch), escapeIndex + 1)
        }
        if ch >= "0" && ch <= "7" {
            var end = escapeIndex
            while end < chars.count, end < escapeIndex + 3, chars[end] >= "0" && chars[end] <= "7" { end += 1 }
            if let value = Int(String(chars[escapeIndex..<end]), radix: 8) {
                return (codePoint(value), end)
            }
        }
        return ("\\" + String(ch), escapeIndex + 1)
    }

    // MARK: B5

    private static let rootOrHomeTargets: Set<String> = [
        "/", "/*", "~", "~/", "~/*", "$HOME", "$HOME/", "$HOME/*", "${HOME}", "${HOME}/", "${HOME}/*",
    ]

    /// rm with recursive + force whose arguments include `/`, `~` or `$HOME`
    /// (also inside quoted `bash -c "…"` payloads).
    static func deletesRootOrHome(_ command: String) -> Bool {
        var pending = [command]
        var seen = 0
        while let text = pending.popLast(), seen < 32 {
            seen += 1
            for segment in segments(of: text) {
                let tokens = shellWords(segment)
                if let rm = tokens.firstIndex(where: { $0 == "rm" || $0.hasSuffix("/rm") }),
                   matches(rmRecursiveForce, segment),
                   tokens[(rm + 1)...].contains(where: { rootOrHomeTargets.contains($0) }) {
                    return true
                }
                // Look into quoted payloads such as bash -c "rm -rf /".
                pending.append(contentsOf: tokens.filter { $0.contains(" ") })
            }
        }
        return false
    }

    // MARK: Splitting

    /// Splits on `;`, `|`, `&` and newlines outside quotes. `|&` and `>|`
    /// are operators but never command separators.
    public static func segments(of command: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        func flush() {
            let s = current.trimmingCharacters(in: .whitespaces)
            if !s.isEmpty { out.append(s) }
            current = ""
        }
        for ch in command {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" && quote != "'" { current.append(ch); escaped = true; continue }
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            switch ch {
            case "'", "\"":
                quote = ch; current.append(ch)
            case ";", "|", "&", "\n":
                flush()
            default:
                current.append(ch)
            }
        }
        flush()
        return out
    }

    /// Whitespace-separated words with quotes removed (no expansion).
    public static func shellWords(_ segment: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for ch in segment {
            if escaped { current.append(ch); escaped = false; inWord = true; continue }
            if ch == "\\" && quote != "'" { escaped = true; inWord = true; continue }
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; inWord = true; continue }
            if ch.isWhitespace {
                if inWord { words.append(current); current = ""; inWord = false }
                continue
            }
            current.append(ch); inWord = true
        }
        if inWord { words.append(current) }
        return words
    }

    // MARK: Regex

    private static let cache = RegexCache()

    static func matches(_ pattern: String, _ text: String) -> Bool {
        guard let regex = cache.regex(pattern) else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Validates a user rule: compiles, is not blank, does not match "" and
    /// has no nested/inner quantifiers that can cause catastrophic backtracking.
    public static func isUsablePattern(_ pattern: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              !isPotentiallyCatastrophic(trimmed),
              let regex = try? NSRegularExpression(pattern: trimmed, options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: "", range: NSRange(location: 0, length: 0)) == nil
    }

    /// Conservative static check for catastrophic backtracking: a group whose
    /// body contains a quantifier (`+ * {m,n}`) that is itself quantified, or
    /// an alternation group that is quantified (`(a|aa)+`). Works across
    /// nested groups, unlike a single-pass regex.
    public static func isPotentiallyCatastrophic(_ pattern: String) -> Bool {
        let chars = Array(pattern)
        struct Frame {
            var hasQuantifier = false
            var hasAlternation = false
        }
        var stack: [Frame] = []
        var escaped = false
        var inClass = false
        var i = 0

        func quantified(at index: Int) -> Bool {
            guard index < chars.count else { return false }
            let c = chars[index]
            if c == "*" || c == "+" { return true }
            if c == "{" {
                // `{m}`, `{m,}`, `{m,n}` is a quantifier; `{name}` is not.
                var j = index + 1
                var digits = 0
                while j < chars.count, chars[j].isNumber { j += 1; digits += 1 }
                guard digits > 0 else { return false }
                if j < chars.count, chars[j] == "," {
                    j += 1
                    while j < chars.count, chars[j].isNumber { j += 1 }
                }
                return j < chars.count && chars[j] == "}"
            }
            return false
        }

        while i < chars.count {
            let c = chars[i]
            if escaped { escaped = false; i += 1; continue }
            if c == "\\" { escaped = true; i += 1; continue }
            if inClass {
                if c == "]" { inClass = false }
                i += 1
                continue
            }
            if c == "[" { inClass = true; i += 1; continue }
            if c == "(" {
                stack.append(Frame())
            } else if c == "|" {
                if !stack.isEmpty { stack[stack.count - 1].hasAlternation = true }
            } else if c == ")" {
                let frame = stack.popLast() ?? Frame()
                if quantified(at: i + 1) {
                    if frame.hasQuantifier || frame.hasAlternation { return true }
                    if !stack.isEmpty { stack[stack.count - 1].hasQuantifier = true }
                }
            } else if c == "*" || c == "+" || (c == "{" && quantified(at: i)) {
                if !stack.isEmpty { stack[stack.count - 1].hasQuantifier = true }
            }
            i += 1
        }
        return false
    }
}

/// Compiled case-insensitive patterns, shared across threads.
final class RegexCache: @unchecked Sendable {
    private var compiled: [String: NSRegularExpression] = [:]
    private let lock = NSLock()

    func regex(_ pattern: String, options: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression? {
        let key = "\(options.rawValue)|\(pattern)"
        lock.lock(); defer { lock.unlock() }
        if let r = compiled[key] { return r }
        guard let r = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        compiled[key] = r
        return r
    }
}

/// Approval timeout constants (docs/ai/spec-appendix-safety.md §2.1, §6.8):
/// idle 5 minutes; hard deadline 15 minutes. Timeouts never auto-approve.
public enum AIApprovalTimeouts {
    public static var idle: TimeInterval = 300
    public static var hard: TimeInterval = 900
}
