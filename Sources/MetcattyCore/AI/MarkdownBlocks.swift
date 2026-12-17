// Block-level Markdown for the AI chat panel (D-12).
//
// Approach "A": Foundation's `AttributedString(markdown:)` with the `.full`
// syntax does the CommonMark/GFM parsing; this file walks the resulting runs
// and groups them by their `presentationIntent` into renderable blocks.
//
// Empirically verified behaviour of Foundation on macOS 26 (see
// Tests/CoreChecks/MarkdownChecks.swift, which pins these down):
// - Blank lines / block separators are dropped; blocks are only told apart by
//   the identity of their presentation intents.
// - A soft line break inside a paragraph becomes a single " " run carrying
//   `inlinePresentationIntent.softBreak`; we keep it as that space.
// - A hard line break (two trailing spaces or a backslash) becomes a "\n" run
//   carrying `inlinePresentationIntent.lineBreak`; it survives as "\n".
// - Code block runs keep every newline and leading indentation, plus one
//   trailing "\n" which we trim.
// - GFM tables ARE parsed natively (`table(columns:)`, `tableHeaderRow`,
//   `tableRow(rowIndex:)`, `tableCell(columnIndex:)`), so no pipe-table
//   pre-pass is needed; that native path is the one used here. Empty cells
//   produce no runs, so cells are placed by column index and padded.
// - GFM task-list items are NOT recognised: "- [ ] x" yields a list item whose
//   text is the literal "[ ] x". We rewrite the marker to "☐ " / "☑ ".
// - `components` of a presentation intent are ordered innermost first.

import Foundation

public enum MarkdownBlockKind: Hashable, Sendable {
    case paragraph
    case heading(level: Int)
    /// The block's text is the raw code: newlines and indentation preserved,
    /// without a trailing newline.
    case codeBlock(language: String?)
    /// `depth` 0 = top level; `ordinal` is 1-based (as numbered in the source
    /// for ordered lists, the item position for unordered ones).
    case listItem(ordered: Bool, ordinal: Int, depth: Int)
    /// `depth` 0 = a top-level quote, 1 = a quote nested in a quote, …
    case blockQuote(depth: Int)
    /// Cells keep their inline styling. Every row is padded to the column
    /// count; `headerRowCount` is 0 or 1.
    case table(rows: [[AttributedString]], headerRowCount: Int)
    case thematicBreak
}

public struct MarkdownBlock: Identifiable, Hashable, Sendable {
    /// Stable: "<index>-<kind tag>".
    public var id: String
    public var kind: MarkdownBlockKind
    /// Inline-styled content without `presentationIntent`; for code blocks the
    /// raw code; for tables the cells joined by " | " and rows by "\n".
    public var text: AttributedString
    /// `String(text.characters)`.
    public var plain: String

    public init(id: String, kind: MarkdownBlockKind, text: AttributedString) {
        self.id = id
        self.kind = kind
        self.text = text
        self.plain = String(text.characters)
    }
}

public enum MarkdownBlockParser {
    /// Parses `markdown` into blocks numbered from 0.
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        parse(markdown, startIndex: 0)
    }

    /// Parses `markdown` into blocks whose ids start at `startIndex`.
    /// `rawFallback: false` (streaming chunks) accepts an empty result for
    /// input Foundation renders as nothing (e.g. a lone link reference
    /// definition), so chunked parsing matches a whole-document parse.
    static func parse(_ markdown: String, startIndex: Int, rawFallback: Bool = true) -> [MarkdownBlock] {
        if markdown.isEmpty { return [] }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            return fallback(markdown, startIndex: startIndex)
        }
        var builder = BlockBuilder(source: parsed, startIndex: startIndex)
        for run in parsed.runs {
            builder.add(run.range, intent: run.presentationIntent)
        }
        builder.flush()
        if builder.blocks.isEmpty, rawFallback {
            return fallback(markdown, startIndex: startIndex)
        }
        return builder.blocks
    }

    /// Used when Foundation fails or yields nothing for non-blank input.
    /// Whitespace-only input renders nothing; an empty fenced block (e.g. the
    /// opener of a code block that is still streaming) becomes an empty code
    /// block; anything else is shown verbatim as one paragraph.
    private static func fallback(_ markdown: String, startIndex: Int) -> [MarkdownBlock] {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        if let fence = MarkdownFence(line: Substring(trimmed.split(separator: "\n", maxSplits: 1).first ?? "")) {
            let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count <= 2, lines.dropFirst().allSatisfy({ fence.closes($0) || $0.isEmpty }) {
                return [MarkdownBlock(id: "\(startIndex)-code", kind: .codeBlock(language: fence.language),
                                      text: AttributedString())]
            }
        }
        return [MarkdownBlock(id: "\(startIndex)-p", kind: .paragraph, text: AttributedString(markdown))]
    }
}

// MARK: - Run grouping

private struct BlockBuilder {
    let source: AttributedString
    var nextIndex: Int
    var blocks: [MarkdownBlock] = []
    private var pending: Pending?

    private enum PendingKind: Equatable {
        case paragraph, heading(Int), code(String?), listItem(ordered: Bool, ordinal: Int, depth: Int)
        case quote(Int), rule, table(columns: Int)
    }

    /// One contiguous source range; `segment` tells paragraphs apart inside a
    /// list item and cells apart inside a table.
    private struct Segment {
        var range: Range<AttributedString.Index>
        var segment: Int
        var row: Int = 0          // table only: identity of the row intent
        var header = false        // table only
        var column = 0            // table only
    }

    private struct Pending {
        var key: Int
        var kind: PendingKind
        var segments: [Segment]
    }

    init(source: AttributedString, startIndex: Int) {
        self.source = source
        self.nextIndex = startIndex
    }

    mutating func add(_ range: Range<AttributedString.Index>, intent: PresentationIntent?) {
        let (key, kind, segment) = classify(intent)
        if var current = pending, current.key == key, current.kind == kind {
            if var last = current.segments.last, last.segment == segment.segment,
               last.range.upperBound == range.lowerBound {
                last.range = last.range.lowerBound..<range.upperBound
                current.segments[current.segments.count - 1] = last
            } else {
                var seg = segment
                seg.range = range
                current.segments.append(seg)
            }
            pending = current
            return
        }
        flush()
        var seg = segment
        seg.range = range
        pending = Pending(key: key, kind: kind, segments: [seg])
    }

    /// Decides which block a run belongs to. Returns the block identity, its
    /// kind and the segment template (range is filled in by the caller).
    private func classify(_ intent: PresentationIntent?) -> (Int, PendingKind, Segment) {
        let empty = source.startIndex..<source.startIndex
        guard let intent, let leaf = intent.components.first else {
            return (-1, .paragraph, Segment(range: empty, segment: -1))
        }
        let components = intent.components

        // Tables win over everything around them.
        if let table = components.first(where: { if case .table = $0.kind { return true }; return false }),
           case .table(let columns) = table.kind {
            var seg = Segment(range: empty, segment: leaf.identity)
            for c in components {
                switch c.kind {
                case .tableCell(let column): seg.column = column
                case .tableHeaderRow: seg.header = true; seg.row = c.identity
                case .tableRow: seg.row = c.identity
                default: break
                }
            }
            return (table.identity, .table(columns: columns.count), seg)
        }

        switch leaf.kind {
        case .codeBlock(let hint):
            let lang = hint?.trimmingCharacters(in: .whitespaces)
            return (leaf.identity, .code(lang?.isEmpty == false ? lang : nil), Segment(range: empty, segment: leaf.identity))
        case .thematicBreak:
            return (leaf.identity, .rule, Segment(range: empty, segment: leaf.identity))
        default:
            break
        }

        // Innermost list item: all its own paragraphs form one block.
        if let itemIndex = components.firstIndex(where: { if case .listItem = $0.kind { return true }; return false }),
           case .listItem(let ordinal) = components[itemIndex].kind {
            var ordered = false
            for c in components[itemIndex...] {
                if case .orderedList = c.kind { ordered = true; break }
                if case .unorderedList = c.kind { ordered = false; break }
            }
            let lists = components.filter {
                switch $0.kind { case .orderedList, .unorderedList: return true; default: return false }
            }.count
            return (components[itemIndex].identity,
                    .listItem(ordered: ordered, ordinal: max(ordinal, 1), depth: max(lists - 1, 0)),
                    Segment(range: empty, segment: leaf.identity))
        }

        let quotes = components.filter { if case .blockQuote = $0.kind { return true }; return false }.count
        if case .header(let level) = leaf.kind, quotes == 0 {
            return (leaf.identity, .heading(level), Segment(range: empty, segment: leaf.identity))
        }
        if quotes > 0 {
            return (leaf.identity, .quote(quotes - 1), Segment(range: empty, segment: leaf.identity))
        }
        return (leaf.identity, .paragraph, Segment(range: empty, segment: leaf.identity))
    }

    mutating func flush() {
        guard let current = pending else { return }
        pending = nil
        let index = nextIndex
        nextIndex += 1
        let block: MarkdownBlock
        switch current.kind {
        case .code(let language):
            var code = current.segments.map { String(source[$0.range].characters) }.joined()
            if code.hasSuffix("\n") { code.removeLast() }
            block = MarkdownBlock(id: "\(index)-code", kind: .codeBlock(language: language), text: AttributedString(code))
        case .rule:
            block = MarkdownBlock(id: "\(index)-hr", kind: .thematicBreak, text: AttributedString())
        case .table(let columns):
            block = makeTable(current.segments, columns: columns, index: index)
        case .paragraph:
            block = MarkdownBlock(id: "\(index)-p", kind: .paragraph, text: joined(current.segments))
        case .heading(let level):
            block = MarkdownBlock(id: "\(index)-h\(level)", kind: .heading(level: level), text: joined(current.segments))
        case .quote(let depth):
            block = MarkdownBlock(id: "\(index)-quote", kind: .blockQuote(depth: depth), text: joined(current.segments))
        case .listItem(let ordered, let ordinal, let depth):
            block = MarkdownBlock(id: "\(index)-li", kind: .listItem(ordered: ordered, ordinal: ordinal, depth: depth),
                                  text: taskMarker(joined(current.segments)))
        }
        blocks.append(block)
    }

    /// Concatenates segments, separating different paragraphs with "\n", and
    /// drops the block-level attribute.
    private func joined(_ segments: [Segment]) -> AttributedString {
        var out = AttributedString()
        var previous: Int?
        for seg in segments {
            if let previous, previous != seg.segment { out.append(AttributedString("\n")) }
            out.append(source[seg.range])
            previous = seg.segment
        }
        out.presentationIntent = nil
        return out
    }

    /// Foundation has no GFM task lists: rewrite a leading "[ ] " / "[x] ".
    private func taskMarker(_ text: AttributedString) -> AttributedString {
        let chars = text.characters
        guard chars.count >= 4 else { return text }
        let head = String(chars.prefix(4))
        let symbol: String
        switch head {
        case "[ ] ": symbol = "☐"
        case "[x] ", "[X] ": symbol = "☑"
        default: return text
        }
        var out = text
        let end = out.index(out.startIndex, offsetByCharacters: 3)
        out.replaceSubrange(out.startIndex..<end, with: AttributedString(symbol))
        return out
    }

    private func makeTable(_ segments: [Segment], columns: Int, index: Int) -> MarkdownBlock {
        var rowOrder: [Int] = []
        var rowCells: [Int: [Int: AttributedString]] = [:]
        var headerRows = Set<Int>()
        var width = columns
        for seg in segments {
            if rowCells[seg.row] == nil { rowOrder.append(seg.row); rowCells[seg.row] = [:] }
            if seg.header { headerRows.insert(seg.row) }
            var cell = rowCells[seg.row]?[seg.column] ?? AttributedString()
            cell.append(source[seg.range])
            rowCells[seg.row]?[seg.column] = cell
            width = max(width, seg.column + 1)
        }
        var rows: [[AttributedString]] = []
        for row in rowOrder {
            var cells: [AttributedString] = []
            for column in 0..<width {
                var cell = rowCells[row]?[column] ?? AttributedString()
                cell.presentationIntent = nil
                cells.append(cell)
            }
            rows.append(cells)
        }
        let headerCount = rowOrder.first.map { headerRows.contains($0) ? 1 : 0 } ?? 0
        let summary = rows.map { $0.map { String($0.characters) }.joined(separator: " | ") }.joined(separator: "\n")
        return MarkdownBlock(id: "\(index)-table", kind: .table(rows: rows, headerRowCount: headerCount),
                             text: AttributedString(summary))
    }
}

// MARK: - Fences

/// A fenced-code opener (``` or ~~~, three or more).
struct MarkdownFence {
    var marker: Character
    var count: Int
    var indent: String
    var language: String?

    init?(line: Substring) {
        let indentPart = line.prefix(while: { $0 == " " || $0 == "\t" })
        let rest = line.dropFirst(indentPart.count)
        guard let first = rest.first, first == "`" || first == "~" else { return nil }
        let run = rest.prefix(while: { $0 == first })
        guard run.count >= 3 else { return nil }
        let info = rest.dropFirst(run.count).trimmingCharacters(in: .whitespacesAndNewlines)
        if first == "`", info.contains("`") { return nil }   // inline code, not a fence
        marker = first
        count = run.count
        indent = String(indentPart)
        let lang = info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)
        language = (lang?.isEmpty ?? true) ? nil : lang
    }

    /// Whether `line` closes this fence.
    func closes(_ line: Substring) -> Bool {
        let rest = line.drop(while: { $0 == " " || $0 == "\t" })
        let run = rest.prefix(while: { $0 == marker })
        return run.count >= count && rest.dropFirst(run.count).allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }

    var closingLine: String { indent + String(repeating: marker, count: count) }
}

// MARK: - Streaming

/// Incremental parsing for a reply that is still streaming in.
///
/// The text is split into a stable prefix (everything before the last blank
/// line that is not inside an open ``` / ~~~ fence) and a tail. The prefix is
/// cached by its exact string and re-parsed only when a new paragraph boundary
/// arrives; the tail is parsed on every call. An unclosed fence in the tail is
/// closed before parsing so an in-progress code block already renders as a
/// code block. Prefix block ids stay stable; tail ids continue the numbering
/// after the prefix blocks.
///
/// To keep a long stream linear instead of quadratic, the start of the prefix
/// is additionally frozen in chunks, but only at "safe" blank lines: those
/// followed by a complete, unindented line that cannot continue the previous
/// block (not a list marker, not HTML). Across such a line CommonMark keeps no
/// state, so chunked parsing gives the same blocks as a whole-document parse
/// (link reference definitions used across chunks are the known exception).
/// Only the final prefix/tail boundary can differ temporarily, e.g. a nested
/// list item that directly follows a blank line.
public final class MarkdownStreamingParser {
    /// Text already parsed for good; it ends right after a safe blank line.
    private var frozenSource = ""
    private var frozenBlocks: [MarkdownBlock] = []
    /// The rest of the stable prefix, after `frozenSource`.
    private var cachedLive: String?
    private var cachedLiveBlocks: [MarkdownBlock] = []

    public init() {}

    public func blocks(for text: String) -> [MarkdownBlock] {
        if !text.utf8.starts(with: frozenSource.utf8) {   // a different message
            frozenSource = ""
            frozenBlocks = []
            cachedLive = nil
        }
        let start = text.utf8.index(text.startIndex, offsetBy: frozenSource.utf8.count)
        let scan = Self.scan(text, from: start)

        let liveEnd = scan.lastBlank?.lowerBound ?? start
        let live = String(text[start..<liveEnd])
        if live != cachedLive {
            var liveStart = start
            if let safe = scan.lastSafeBlank {
                let chunk = String(text[start..<safe.lowerBound])
                frozenBlocks += MarkdownBlockParser.parse(chunk, startIndex: frozenBlocks.count, rawFallback: false)
                frozenSource += String(text[start..<safe.upperBound])
                liveStart = safe.upperBound
            }
            let rest = liveStart < liveEnd ? String(text[liveStart..<liveEnd]) : ""
            cachedLive = rest
            cachedLiveBlocks = MarkdownBlockParser.parse(rest, startIndex: frozenBlocks.count, rawFallback: false)
        }

        let stable = frozenBlocks + cachedLiveBlocks
        let tailStart = scan.lastBlank?.upperBound ?? start
        var tail = String(text[tailStart...])
        if let fence = scan.openFence {
            if !tail.hasSuffix("\n") { tail += "\n" }
            tail += fence.closingLine
        }
        return stable + MarkdownBlockParser.parse(tail, startIndex: stable.count)
    }

    struct Scan {
        /// The last blank line outside a fence, including its "\n".
        var lastBlank: Range<String.Index>?
        /// The last such blank line that is followed by a safe, complete line.
        var lastSafeBlank: Range<String.Index>?
        /// The fence still open at the end of the text.
        var openFence: MarkdownFence?
    }

    /// Scans lines from `start`, which must not be inside a fence.
    static func scan(_ text: String, from start: String.Index) -> Scan {
        var result = Scan()
        var pendingBlank: Range<String.Index>?
        let utf8 = text.utf8
        var lineStart = start
        while lineStart < text.endIndex {
            let newline = utf8[lineStart...].firstIndex(of: UInt8(ascii: "\n"))
            let line = text[lineStart..<(newline ?? text.endIndex)]
            if let fence = result.openFence {
                if fence.closes(line) { result.openFence = nil }
            } else if line.utf8.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) {
                if let newline {
                    let blank = lineStart..<utf8.index(after: newline)
                    result.lastBlank = blank
                    pendingBlank = blank
                }
            } else {
                if let blank = pendingBlank, newline != nil, isSafeStart(line) { result.lastSafeBlank = blank }
                pendingBlank = nil
                if let fence = MarkdownFence(line: line) { result.openFence = fence }
            }
            guard let newline else { break }
            lineStart = utf8.index(after: newline)
        }
        return result
    }

    /// Whether a line after a blank line starts a block that is independent of
    /// everything before it.
    static func isSafeStart(_ line: Substring) -> Bool {
        let bytes = Array(line.utf8.prefix(12))
        guard let first = bytes.first, first != 0x20, first != 0x09, first != UInt8(ascii: "<") else { return false }
        func separates(_ i: Int) -> Bool { i >= bytes.count || bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0D }
        if first == UInt8(ascii: "-") || first == UInt8(ascii: "*") || first == UInt8(ascii: "+"), separates(1) {
            return false   // bullet list item: may continue a list
        }
        var digits = 0
        while digits < bytes.count, bytes[digits] >= 0x30, bytes[digits] <= 0x39 { digits += 1 }
        if digits > 0, digits < bytes.count, bytes[digits] == UInt8(ascii: ".") || bytes[digits] == UInt8(ascii: ")"),
           separates(digits + 1) {
            return false   // ordered list item
        }
        return true
    }
}
