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
        BlockRule(id: "B3.dd-device", pattern: #"\bdd\b[^\n;&|]*\bof=/dev/"# + blockDevices, tier: .hardDeny,
                  summary: "dd writes to a block device"),
        BlockRule(id: "B4.redirect-device", pattern: #">\s*/dev/"# + blockDevices, tier: .hardDeny,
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
    public static func check(_ command: String, includeConfirm: Bool = true, skipShellRules: Bool = false,
                             disabled: Set<String> = []) -> BlockRule? {
        if command.utf8.count > maxCheckedBytes { return includeConfirm ? tooLongRule : nil }
        let candidates = [command] + segments(of: command)
        for rule in hardDeny where !disabled.contains(rule.id) {
            if rule.id == "B5.rm-root" {
                if deletesRootOrHome(command) { return rule }
                continue
            }
            if candidates.contains(where: { matches(rule.pattern, $0) }) { return rule }
        }
        guard includeConfirm else { return nil }
        for rule in confirm where !disabled.contains(rule.id) {
            if skipShellRules && rule.id == "C2.power" { continue }
            if candidates.contains(where: { matches(rule.pattern, $0) }) { return rule }
        }
        return nil
    }

    // MARK: B5

    private static let rootOrHomeTargets: Set<String> = ["/", "/*", "~", "~/", "~/*", "$HOME", "$HOME/", "$HOME/*", "${HOME}", "${HOME}/"]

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

    /// Splits on `;`, `&&`, `||`, `|`, `&` and newlines outside quotes.
    /// Not a shell parser — good enough to anchor rules at command starts.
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

    /// Validates a user rule: compiles, is not blank and does not match "".
    public static func isUsablePattern(_ pattern: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              let regex = try? NSRegularExpression(pattern: trimmed, options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: "", range: NSRange(location: 0, length: 0)) == nil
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
