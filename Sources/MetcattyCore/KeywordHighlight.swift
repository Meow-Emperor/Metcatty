// Metcatty — derived from Netcatty (domain/models/terminal.ts, keywordHighlight), GPL-3.0-or-later.
//
// Keyword highlighting works on the raw output byte stream (before it reaches
// the terminal emulator): plain text runs outside escape sequences are matched
// against the rules and wrapped in a truecolor foreground SGR. Text that the
// remote program already colored, and everything on the alternate screen
// (vim, htop, less …) is left untouched.
import Foundation

public struct KeywordHighlightRule: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var patterns: [String]
    /// "#RRGGBB"
    public var color: String
    public var enabled: Bool

    public init(id: String = UUID().uuidString, label: String, patterns: [String], color: String, enabled: Bool = true) {
        self.id = id; self.label = label; self.patterns = patterns; self.color = color; self.enabled = enabled
    }

    public static let defaults: [KeywordHighlightRule] = [
        .init(id: "error", label: "Error", patterns: [#"\[error\]"#, #"\[err\]"#, #"\berror\b"#, #"\bfail(ed)?\b"#, #"\bfatal\b"#, #"\bcritical\b"#, #"\bexception\b"#], color: "#F87171"),
        .init(id: "warning", label: "Warning", patterns: [#"\[warn(ing)?\]"#, #"\bwarn(ing)?\b"#, #"\bcaution\b"#, #"\bdeprecated\b"#], color: "#FBBF24"),
        .init(id: "ok", label: "OK", patterns: [#"\[ok\]"#, #"\bok\b"#, #"\bsuccess(ful)?\b"#, #"\bpassed\b"#, #"\bcompleted\b"#, #"\bdone\b"#], color: "#34D399"),
        .init(id: "info", label: "Info", patterns: [#"\[info\]"#, #"\[notice\]"#, #"\[note\]"#, #"\bnotice\b"#, #"\bnote\b"#], color: "#3B82F6"),
        .init(id: "debug", label: "Debug", patterns: [#"\[debug\]"#, #"\[trace\]"#, #"\[verbose\]"#, #"\bdebug\b"#, #"\btrace\b"#, #"\bverbose\b"#], color: "#A78BFA"),
        .init(id: "ip-mac", label: "URL, IP & MAC", patterns: [
            #"\bhttps?://[^\s"'<>]+"#,
            #"\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:/\d{1,2})?(?::\d{1,5})?\b"#,
            #"\b(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}\b"#,
            #"\b(?:[0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}\b"#,
        ], color: "#EC4899"),
        .init(id: "unix-path", label: "Unix paths", patterns: [#"(?<![\w.:/"'\u0080-\uFFFF])(?:/|~/)[^\s"']+"#], color: "#A78BFA", enabled: false),
    ]

    /// Built-in defaults first (keeping the user's color / enabled state and
    /// edits), then the user's own rules.
    public static func normalize(_ rules: [KeywordHighlightRule]?) -> [KeywordHighlightRule] {
        guard let rules, !rules.isEmpty else { return defaults }
        var out = rules
        for d in defaults where !out.contains(where: { $0.id == d.id }) { out.append(d) }
        return out
    }
}

public final class KeywordHighlighter {
    private struct Compiled { let regex: NSRegularExpression; let sgr: [UInt8] }
    private let compiled: [Compiled]

    private enum State { case ground, esc, csi, string, stringEsc }
    private var state = State.ground
    private var csiBuffer: [UInt8] = []
    /// Remote program set a non-default foreground color.
    private var foregroundActive = false
    private var altScreen = false
    /// Incomplete UTF-8 sequence carried to the next chunk.
    private var carry: [UInt8] = []

    public var isEmpty: Bool { compiled.isEmpty }

    public init(rules: [KeywordHighlightRule]) {
        compiled = rules.filter(\.enabled).compactMap { rule in
            let valid = rule.patterns.filter { (try? NSRegularExpression(pattern: $0)) != nil }
            guard !valid.isEmpty,
                  let re = try? NSRegularExpression(pattern: valid.map { "(?:\($0))" }.joined(separator: "|"), options: [.caseInsensitive])
            else { return nil }
            let (r, g, b) = KeywordHighlighter.rgb(rule.color)
            return Compiled(regex: re, sgr: Array("\u{1b}[38;2;\(r);\(g);\(b)m".utf8))
        }
    }

    static func rgb(_ hex: String) -> (Int, Int, Int) {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        let v = Int(h.prefix(6), radix: 16) ?? 0xffffff
        return ((v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff)
    }

    /// Transforms one chunk of terminal output.
    public func process(_ input: ArraySlice<UInt8>) -> [UInt8] {
        if compiled.isEmpty { return Array(input) }
        var out: [UInt8] = []
        out.reserveCapacity(input.count + 32)
        var run: [UInt8] = carry
        carry = []

        func flushRun(final: Bool) {
            guard !run.isEmpty else { return }
            if final {
                // Hold back a trailing incomplete UTF-8 sequence.
                let cut = Self.incompleteSuffixLength(run)
                if cut > 0 {
                    carry = Array(run.suffix(cut))
                    run.removeLast(cut)
                }
            }
            if foregroundActive || altScreen {
                out += run
            } else {
                out += highlight(run)
            }
            run.removeAll(keepingCapacity: true)
        }

        for byte in input {
            switch state {
            case .ground:
                if byte == 0x1b {
                    flushRun(final: false)
                    out.append(byte)
                    state = .esc
                } else if byte < 0x20 || byte == 0x7f {
                    flushRun(final: false)
                    out.append(byte)
                } else {
                    run.append(byte)
                }
            case .esc:
                out.append(byte)
                switch byte {
                case UInt8(ascii: "["): state = .csi; csiBuffer.removeAll()
                case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"): state = .string
                case 0x20...0x2f: state = .esc // intermediate, keep waiting for the final byte
                default: state = .ground
                }
            case .csi:
                out.append(byte)
                if byte >= 0x40 && byte <= 0x7e {
                    handleCSI(final: byte)
                    state = .ground
                } else {
                    csiBuffer.append(byte)
                    if csiBuffer.count > 256 { state = .ground }
                }
            case .string:
                out.append(byte)
                if byte == 0x07 { state = .ground } else if byte == 0x1b { state = .stringEsc }
            case .stringEsc:
                out.append(byte)
                state = byte == UInt8(ascii: "\\") ? .ground : .string
            }
        }
        if state == .ground { flushRun(final: true) } else { out += run }
        return out
    }

    private func handleCSI(final: UInt8) {
        let text = String(decoding: csiBuffer, as: UTF8.self)
        if final == UInt8(ascii: "m") {
            guard !text.hasPrefix(">") && !text.hasPrefix("?") else { return }
            let params = text.split(separator: ";", omittingEmptySubsequences: false).map { Int($0.split(separator: ":").first ?? "") ?? 0 }
            var i = 0
            while i < params.count {
                let p = params[i]
                switch p {
                case 0: foregroundActive = false
                case 30...37, 90...97: foregroundActive = true
                case 39: foregroundActive = false
                case 38:
                    foregroundActive = true
                    if i + 1 < params.count { i += params[i + 1] == 5 ? 2 : params[i + 1] == 2 ? 4 : 0 }
                case 48, 58:
                    if i + 1 < params.count { i += params[i + 1] == 5 ? 2 : params[i + 1] == 2 ? 4 : 0 }
                default: break
                }
                i += 1
            }
            if params.isEmpty { foregroundActive = false }
        } else if (final == UInt8(ascii: "h") || final == UInt8(ascii: "l")) && text.hasPrefix("?") {
            let modes = text.dropFirst().split(separator: ";").compactMap { Int($0) }
            if modes.contains(where: { $0 == 1049 || $0 == 47 || $0 == 1047 }) {
                altScreen = final == UInt8(ascii: "h")
            }
        }
    }

    private func highlight(_ bytes: [UInt8]) -> [UInt8] {
        guard let text = String(bytes: bytes, encoding: .utf8) else { return bytes }
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var spans: [(NSRange, Int)] = []
        for (idx, c) in compiled.enumerated() {
            for m in c.regex.matches(in: text, range: whole) where m.range.length > 0 {
                if !spans.contains(where: { NSIntersectionRange($0.0, m.range).length > 0 }) {
                    spans.append((m.range, idx))
                }
            }
        }
        guard !spans.isEmpty else { return bytes }
        spans.sort { $0.0.location < $1.0.location }
        var out: [UInt8] = []
        var pos = 0
        for (range, idx) in spans {
            if range.location > pos { out += Array(ns.substring(with: NSRange(location: pos, length: range.location - pos)).utf8) }
            out += compiled[idx].sgr
            out += Array(ns.substring(with: range).utf8)
            out += Array("\u{1b}[39m".utf8)
            pos = range.location + range.length
        }
        if pos < ns.length { out += Array(ns.substring(from: pos).utf8) }
        return out
    }

    /// Number of trailing bytes forming an incomplete UTF-8 sequence (0…3).
    public static func incompleteSuffixLength(_ bytes: [UInt8]) -> Int {
        var i = bytes.count - 1
        var continuation = 0
        while i >= 0, continuation < 3, bytes[i] & 0xC0 == 0x80 { continuation += 1; i -= 1 }
        guard i >= 0 else { return 0 }
        let lead = bytes[i]
        let need: Int
        if lead & 0xE0 == 0xC0 { need = 1 } else if lead & 0xF0 == 0xE0 { need = 2 } else if lead & 0xF8 == 0xF0 { need = 3 } else { return 0 }
        return continuation < need ? continuation + 1 : 0
    }
}
