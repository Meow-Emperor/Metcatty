// Metcatty — GPL-3.0-or-later.
// Tool-result shaping before a result enters the model history
// (docs/ai/netcatty-catty-spec.md §7.6; docs/ai/spec-appendix-tools.md §2.0, §4):
//   redact → (terminal output) compressVerboseText → head/tail truncation,
//   with the full text kept in `ToolOutputStore` and readable through
//   `tool_output_read`. Ports Netcatty `requestPayloadCompression.ts`,
//   `toolResultFitting.ts`, `terminalCompression.ts`, `toolOutputStore.ts`
//   and `toolResultDedup.ts`.
import Foundation

// MARK: - Text compression

public enum TextCompression {
    private static let cache = RegexCache()

    // Netcatty requestPayloadCompression.ts ANSI_ESCAPE_PATTERN (ICU needs `[` escaped in sets).
    private static let ansiPattern =
        #"[\u001b\u009b][\[\]()#;?]*(?:(?:(?:[a-zA-Z\d]*(?:;[-a-zA-Z\d/#&.:=?%@~_]+)*)?\u0007)|(?:(?:\d{1,4}(?:[;:]\d{0,4})*)?[\dA-PR-TZcf-nq-uy=><~]))"#
    private static let largeBase64 = #"(?:[A-Za-z0-9+/]{4}){125,}(?:==|=)?"#
    private static let maxVerboseLineChars = 2_000
    public static let truncationMarker = "\n\n[... output truncated for request size ...]\n\n"

    // Netcatty shellUtils.cjs stripAnsi (terminal output from the PTY).
    private static let oscPattern = #"\u001B\][^\u0007]*?(?:\u0007|\u001B\\)"#
    private static let controlStringPattern = #"\u001B[PX^_][^\u001B]*\u001B\\"#
    private static let csiPattern = #"\u001B\[[0-?]*[ -/]*[@-~]"#
    private static let shortEscapePattern = #"\u001B(?:[ -/]+[0-~]|[0-OQ-WYZ\\`-~])"#

    static func replace(_ pattern: String, in text: String, with template: String = "") -> String {
        guard let regex = cache.regex(pattern, options: []) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// Removes OSC, DCS/APC/PM/SOS strings, CSI and short escapes.
    public static func stripAnsi(_ text: String) -> String {
        guard text.contains("\u{1b}") else { return text }
        var out = replace(oscPattern, in: text)
        out = replace(controlStringPattern, in: out)
        out = replace(csiPattern, in: out)
        return replace(shortEscapePattern, in: out)
    }

    /// Collapses noisy terminal / build output (spec-appendix-tools.md §2.0-6).
    public static func compressVerboseText(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        var text = replace(ansiPattern, in: value)
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        text = collapseCarriageReturnFrames(text)
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: text.unicodeScalars.filter { s in
            let v = s.value
            return !((v <= 0x08) || v == 0x0B || v == 0x0C || (0x0E...0x1F).contains(v) || v == 0x7F)
        })
        text = String(kept)
        if let regex = cache.regex(largeBase64, options: []) {
            let ns = text as NSString
            var out = ""
            var last = 0
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                out += "[base64-like payload omitted: \(m.range.length) chars]"
                last = m.range.location + m.range.length
            }
            out += ns.substring(from: last)
            text = out
        }
        text = replace(#"\n{4,}"#, in: text, with: "\n\n\n")

        var deduped: [String] = []
        var repeatCount = 0
        for raw in text.components(separatedBy: "\n") {
            let line = shortenVerboseLine(raw)
            if let previous = deduped.last, previous == line {
                repeatCount += 1
                if repeatCount <= 2 { deduped.append(line) }
                continue
            }
            repeatCount = 0
            deduped.append(line)
        }
        return deduped.joined(separator: "\n")
    }

    static func collapseCarriageReturnFrames(_ value: String) -> String {
        guard value.contains("\r") else { return value }
        var output: [String] = []
        var current = ""
        for ch in value {
            if ch == "\r" { current = "" }
            else if ch == "\n" { output.append(current); current = "" }
            else { current.append(ch) }
        }
        output.append(current)
        return output.joined(separator: "\n")
    }

    static func shortenVerboseLine(_ line: String) -> String {
        let count = line.count
        guard count > maxVerboseLineChars else { return line }
        let edge = (maxVerboseLineChars - 80) / 2
        return "\(line.prefix(edge))[... long line shortened: \(count) chars ...]\(line.suffix(edge))"
    }

    /// Keeps ~20% head and ~80% tail (spec-appendix-tools.md §2.0-7).
    public static func truncateHeadTail(_ value: String, maxChars: Int, marker: String = truncationMarker) -> String {
        let total = value.count
        guard total > maxChars else { return value }
        let markerLength = marker.count
        if maxChars <= markerLength + 16 { return String(value.prefix(maxChars)) }
        let budget = maxChars - markerLength
        var head: Int, tail: Int
        if budget > 800 + 4_000 {
            head = max(800, budget / 5)
            tail = max(0, budget - head)
        } else {
            head = 800; tail = 4_000
        }
        head = min(head, budget)
        tail = min(tail, max(0, budget - head))
        if head + tail >= total || head + tail <= 0 { return String(value.prefix(maxChars)) }
        let headText = String(value.prefix(head))
        let tailText = String(value.suffix(tail))
        return trimEnd(headText) + marker + trimStart(tailText)
    }

    static func trimEnd(_ s: String) -> String {
        var t = Substring(s)
        while let last = t.last, last.isWhitespace { t = t.dropLast() }
        return String(t)
    }

    static func trimStart(_ s: String) -> String {
        String(s.drop(while: { $0.isWhitespace }))
    }

    /// 32-bit FNV-1a, base36 (Netcatty `hashToolResult`).
    public static func fnv1a(_ text: String) -> String {
        var hash: UInt32 = 0x811c9dc5
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x01000193
        }
        return String(hash, radix: 36)
    }
}

// MARK: - Tool output store

/// In-memory store for full tool output that was truncated for the model.
/// Limits as Netcatty: 4M chars per handle; 64 handles / 8M chars per chat;
/// 256 handles / 32M chars overall; 30 minute TTL. Lost when the app quits.
@MainActor
public final class ToolOutputStore {
    public struct Entry: Sendable {
        public let id: String
        public let chatSessionId: String
        public let capabilityId: String
        public let content: String
        public let totalChars: Int
        public let sourceTruncated: Bool
        public let createdAt: Date
    }

    public static let maxHandleChars = 4_000_000
    public static let maxChatHandles = 64
    public static let maxChatChars = 8_000_000
    public static let maxGlobalHandles = 256
    public static let maxGlobalChars = 32_000_000
    public static let ttl: TimeInterval = 30 * 60
    public static let maxReadChars = 12_000
    public static let turnReadBudget = 24_000

    private var entries: [Entry] = []
    private var budgetUsed: [String: Int] = [:]
    public var now: () -> Date = Date.init

    public init() {}

    public var count: Int { entries.count }

    /// Stores `content` and returns its handle id.
    @discardableResult
    public func store(chatSessionId: String, capabilityId: String, content: String) -> String {
        purge()
        let total = content.count
        let kept = total > Self.maxHandleChars ? String(content.suffix(Self.maxHandleChars)) : content
        let id = "out_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        entries.append(Entry(id: id, chatSessionId: chatSessionId, capabilityId: capabilityId, content: kept,
                             totalChars: total, sourceTruncated: total > Self.maxHandleChars, createdAt: now()))
        enforceLimits(chatSessionId: chatSessionId)
        return id
    }

    /// Stores `content` unless an identical entry for the same chat and
    /// capability is still cached; returns the existing handle in that case.
    @discardableResult
    public func storeIfAbsent(chatSessionId: String, capabilityId: String, content: String) -> String {
        purge()
        let kept = content.count > Self.maxHandleChars ? String(content.suffix(Self.maxHandleChars)) : content
        if let existing = entries.first(where: {
            $0.chatSessionId == chatSessionId && $0.capabilityId == capabilityId && $0.content == kept
        }) {
            return existing.id
        }
        return store(chatSessionId: chatSessionId, capabilityId: capabilityId, content: content)
    }

    public func entry(_ id: String) -> Entry? {
        purge()
        return entries.first { $0.id == id }
    }

    /// Starts a new model turn: resets the per-turn read budget.
    public func beginTurn(chatSessionId: String) { budgetUsed[chatSessionId] = 0 }

    public func deleteChat(_ chatSessionId: String) {
        entries.removeAll { $0.chatSessionId == chatSessionId }
        budgetUsed[chatSessionId] = nil
    }

    /// `tool_output_read` (spec-appendix-tools.md §2.7). Errors use `{error}`.
    public func read(handleId: String, chatSessionId: String, mode rawMode: String?, maxChars: Int?,
                     offset: Int?, query: String?) -> JSONValue {
        purge()
        guard let entry = entries.first(where: { $0.id == handleId && $0.chatSessionId == chatSessionId }) else {
            return .object(["error": .string("Handle \"\(handleId)\" was not found for this chat session.")])
        }
        let used = budgetUsed[chatSessionId] ?? 0
        let remaining = Self.turnReadBudget - used
        guard remaining > 0 else {
            return .object(["error": .string("This turn has reached its \(Self.turnReadBudget)-character saved-output read budget. Continue in the next turn or narrow the search.")])
        }
        let limit = min(max(1, maxChars ?? Self.maxReadChars), Self.maxReadChars, remaining)
        let mode = (rawMode ?? "head").lowercased()
        let content = entry.content
        let stored = content.count
        var result: [String: JSONValue] = [
            "handleId": .string(entry.id), "mode": .string(mode),
            "totalChars": .number(Double(entry.totalChars)), "storedChars": .number(Double(stored)),
            "sourceTruncated": .bool(entry.sourceTruncated),
        ]
        var text: String
        var start: Int
        switch mode {
        case "tail":
            start = max(0, stored - limit)
            text = String(content.suffix(limit))
        case "range":
            start = min(max(0, offset ?? 0), stored)
            text = slice(content, from: start, length: limit)
        case "search":
            guard let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else {
                return .object(["error": .string("Search query is required.")])
            }
            let (snippet, offsets, next) = search(content, query: q, from: max(0, offset ?? 0), limit: limit)
            if offsets.isEmpty {
                text = "No matches found for \"\(q)\"."
            } else {
                text = snippet
            }
            result["matchOffsets"] = .array(offsets.map { .number(Double($0)) })
            start = offsets.first ?? 0
            let end = next ?? stored
            result["startOffset"] = .number(Double(start))
            result["endOffset"] = .number(Double(end))
            result["nextOffset"] = next.map { .number(Double($0)) } ?? .null
            result["hasMore"] = .bool(next != nil)
            budgetUsed[chatSessionId] = used + text.count
            result["content"] = .string(SecretRedactor.redact(text))
            return .object(result)
        default: // head, full
            start = 0
            text = String(content.prefix(limit))
        }
        let end = start + text.count
        result["content"] = .string(SecretRedactor.redact(text))
        result["startOffset"] = .number(Double(start))
        result["endOffset"] = .number(Double(end))
        let hasMore = mode == "tail" ? start > 0 : end < stored
        result["hasMore"] = .bool(hasMore)
        result["nextOffset"] = (mode != "tail" && hasMore) ? .number(Double(end)) : .null
        budgetUsed[chatSessionId] = used + text.count
        return .object(result)
    }

    private func slice(_ s: String, from start: Int, length: Int) -> String {
        guard start < s.count else { return "" }
        let a = s.index(s.startIndex, offsetBy: start)
        let b = s.index(a, offsetBy: length, limitedBy: s.endIndex) ?? s.endIndex
        return String(s[a..<b])
    }

    /// Up to 20 case-insensitive matches with ±320 characters of context.
    private func search(_ content: String, query: String, from offset: Int, limit: Int) -> (String, [Int], Int?) {
        var pieces: [String] = []
        var offsets: [Int] = []
        var used = 0
        guard offset < content.count else { return ("", [], nil) }
        var searchStart = content.index(content.startIndex, offsetBy: offset)
        var next: Int?
        while let range = content.range(of: query, options: .caseInsensitive, range: searchStart..<content.endIndex) {
            let at = content.distance(from: content.startIndex, to: range.lowerBound)
            if offsets.count >= 20 || used >= limit { next = at; break }
            let lo = content.index(range.lowerBound, offsetBy: -320, limitedBy: content.startIndex) ?? content.startIndex
            let hi = content.index(range.upperBound, offsetBy: 320, limitedBy: content.endIndex) ?? content.endIndex
            var piece = "[match offset=\(at)]\n" + content[lo..<hi]
            if used + piece.count > limit { piece = String(piece.prefix(max(0, limit - used))) }
            pieces.append(piece)
            offsets.append(at)
            used += piece.count
            searchStart = range.upperBound
        }
        return (pieces.joined(separator: "\n\n"), offsets, next)
    }

    private func purge() {
        let cutoff = now().addingTimeInterval(-Self.ttl)
        entries.removeAll { $0.createdAt < cutoff }
    }

    private func enforceLimits(chatSessionId: String) {
        func chatEntries() -> [Entry] { entries.filter { $0.chatSessionId == chatSessionId } }
        while chatEntries().count > Self.maxChatHandles || chatEntries().reduce(0, { $0 + $1.content.count }) > Self.maxChatChars,
              let oldest = chatEntries().first {
            entries.removeAll { $0.id == oldest.id }
        }
        while entries.count > Self.maxGlobalHandles || entries.reduce(0, { $0 + $1.content.count }) > Self.maxGlobalChars,
              !entries.isEmpty {
            entries.removeFirst()
        }
    }
}

// MARK: - Fitting

@MainActor
public enum ToolResultFitter {
    public static let defaultMaxChars = 24_000

    /// Clamps the user setting to 2 000–200 000 (default 24 000).
    public static func normalizedMaxChars(_ value: Int?) -> Int {
        guard let value, value > 0 else { return defaultMaxChars }
        return min(max(value, 2_000), 200_000)
    }

    /// Generic fitting of every string field (spec-appendix-tools.md §2.0-5).
    public static func fit(_ value: JSONValue, capabilityId: String, maxStringChars: Int, compress: Bool,
                           store: ToolOutputStore, chatSessionId: String, path: String = "") -> JSONValue {
        switch value {
        case .string(let s):
            var text = SecretRedactor.redact(s)
            if compress { text = TextCompression.compressVerboseText(text) }
            let total = text.count
            guard total > maxStringChars else { return .string(text) }
            let id = store.store(chatSessionId: chatSessionId, capabilityId: capabilityId, content: text)
            let field = path.isEmpty ? "value" : path
            return .string(TextCompression.truncateHeadTail(text, maxChars: maxStringChars)
                + "\n\n[tool output handle: capability=\(capabilityId) field=\(field) chars=\(total) truncated for model context handleId=\(id) restartPersistence=unavailable (kept 30 minutes while the app is open, read soon)]")
        case .array(let items):
            return .array(items.enumerated().map { index, item in
                fit(item, capabilityId: capabilityId, maxStringChars: maxStringChars, compress: compress,
                    store: store, chatSessionId: chatSessionId, path: "\(path)[\(index)]")
            })
        case .object(let o):
            var out: [String: JSONValue] = [:]
            for (k, v) in o {
                if SecretRedactor.isSecretKey(k) { out[k] = .string(SecretRedactor.redacted); continue }
                out[k] = fit(v, capabilityId: capabilityId, maxStringChars: maxStringChars, compress: compress,
                             store: store, chatSessionId: chatSessionId, path: path.isEmpty ? k : "\(path).\(k)")
            }
            return .object(out)
        default:
            return value
        }
    }

    /// `terminal_execute` result fitting (Netcatty `fitTerminalExecuteResultForModel`):
    /// stdout limit = max, stderr limit = min(max, max(2 000, max / 2)).
    public static func fitTerminalOutput(stdout: String, stderr: String, command: String, sessionId: String,
                                         maxChars: Int, store: ToolOutputStore, chatSessionId: String)
        -> (stdout: String, stderr: String, command: String, handleId: String?) {
        let safeCommand = SecretRedactor.redact(command)
        let out = TextCompression.compressVerboseText(SecretRedactor.redact(stdout))
        let err = TextCompression.compressVerboseText(SecretRedactor.redact(stderr))
        let stderrLimit = min(maxChars, max(2_000, maxChars / 2))
        guard out.count > maxChars || err.count > stderrLimit else { return (out, err, safeCommand, nil) }
        let full = "command: \(safeCommand)\n\nstdout:\n\(out)\n\nstderr:\n\(err)"
        let id = store.store(chatSessionId: chatSessionId, capabilityId: "terminal.execute", content: full)
        let note = "\n\n[output handle: session=\(sessionId) command=\(safeCommand) stdout=\(out.count) chars truncated for model context handleId=\(id) restartPersistence=unavailable (kept 30 minutes while the app is open, read soon)]"
        let fittedOut = TextCompression.truncateHeadTail(out, maxChars: maxChars) + note
        let fittedErr = err.isEmpty ? err : TextCompression.truncateHeadTail(err, maxChars: stderrLimit) + note
        return (fittedOut, fittedErr, safeCommand, id)
    }
}

// MARK: - Dedup

/// Same-turn duplicate reads return `[cached] same as turn N for <tool>`
/// (Netcatty `ToolResultDedup`; a new instance per user turn, N is always 1).
public final class ToolResultDedup {
    private var seen: Set<String> = []
    public init() {}

    /// Returns the cached marker when `fingerprint` was already seen this turn; otherwise records it.
    public func check(tool: String, fingerprint: String) -> String? {
        let key = "\(tool)|\(fingerprint)"
        if seen.contains(key) { return "[cached] same as turn 1 for \(tool)" }
        seen.insert(key)
        return nil
    }

    /// True when this fingerprint was already read this turn (does not record).
    public func isSeen(tool: String, fingerprint: String) -> Bool {
        seen.contains("\(tool)|\(fingerprint)")
    }

    /// Records a fingerprint after the read succeeded.
    public func record(tool: String, fingerprint: String) {
        seen.insert("\(tool)|\(fingerprint)")
    }

    public func reset() { seen = [] }
}
