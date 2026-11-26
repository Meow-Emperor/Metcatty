// Metcatty — derived from Netcatty (components/terminal/sessionLogInitialLine.ts),
// GPL-3.0-or-later.
//
// When recording starts, the prompt already on screen is not part of any future
// output, so it has to be written to the log up front. The UI layer converts the
// terminal buffer into ``InitialLineInput`` and this pure function decides which
// text to seed.
import Foundation

/// Detects the prompt line to seed a freshly started session log with.
public enum SessionLogInitialLine {
    /// One screen row of the terminal buffer.
    public struct Row: Equatable, Sendable {
        /// The row's text, untrimmed (SwiftTerm's `getLine` equivalent).
        public var text: String
        /// `true` when this row is a soft-wrap continuation of the row above.
        public var isWrapped: Bool

        public init(text: String, isWrapped: Bool = false) {
            self.text = text
            self.isWrapped = isWrapped
        }
    }

    /// Everything the detector needs from the terminal.
    public struct Input: Sendable {
        /// Visible rows, oldest first.
        public var rows: [Row]
        /// Cursor column on `cursorRow` (0-based).
        public var cursorX: Int
        /// Cursor row index into `rows` (0-based, scrollback already included).
        public var cursorY: Int
        /// `true` while a full-screen program owns the screen.

        public var isAlternate: Bool

        public init(rows: [Row], cursorX: Int, cursorY: Int, isAlternate: Bool = false) {
            self.rows = rows
            self.cursorX = cursorX
            self.cursorY = cursorY
            self.isAlternate = isAlternate
        }
    }

    /// Returns the prompt line to write before live output starts, or `""`.
    ///
    /// The cursor's logical line wins when it looks like a prompt; otherwise the
    /// nearest prompt-looking logical line above is used; falling back to the
    /// cursor's own prefix.
    public static func detect(_ input: Input) -> String {
        if input.isAlternate { return "" }

        let cursorRow = min(max(input.cursorY, 0), max(input.rows.count - 1, 0))
        guard !input.rows.isEmpty else { return "" }

        let prefix = logicalLinePrefix(input, row: cursorRow)
        if isTrustedPrompt(prefix) { return prefix }

        if let found = nearestPromptLine(input, from: cursorRow) { return found }
        return prefix
    }

    // MARK: Logical lines

    private static func logicalLinePrefix(_ input: Input, row: Int) -> String {
        let start = logicalLineStart(input, row: row)
        var text = ""
        if start < row {
            for lineRow in start..<row { text += input.rows[lineRow].text }
        }
        text += String(input.rows[row].text.prefix(max(0, input.cursorX)))
        return text
    }

    private static func logicalLineText(_ input: Input, row: Int) -> String {
        let start = logicalLineStart(input, row: row)
        let end = logicalLineEnd(input, row: row)
        var text = ""
        for lineRow in start...end where lineRow < input.rows.count { text += input.rows[lineRow].text }
        return text
    }

    private static func nearestPromptLine(_ input: Input, from row: Int) -> String? {
        var visited = Set<Int>()
        var current = min(max(row, 0), input.rows.count - 1)
        while current >= 0 {
            let start = logicalLineStart(input, row: current)
            if visited.insert(start).inserted {
                let text = logicalLineText(input, row: current)
                if isTrustedPrompt(text) { return text }
            }
            current -= 1
        }
        return nil
    }

    private static func logicalLineStart(_ input: Input, row: Int) -> Int {
        var start = row
        while start > 0 && input.rows[start].isWrapped { start -= 1 }
        return start
    }

    private static func logicalLineEnd(_ input: Input, row: Int) -> Int {
        var end = row
        while end + 1 < input.rows.count && input.rows[end + 1].isWrapped { end += 1 }
        return end
    }

    // MARK: Prompt detection

    /// Text up to and including the first prompt-ish marker plus its trailing
    /// space (`user@host:~$ `), or `""`.
    private static func findPromptText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        // `^.*(?:[$#%]|[❯❮→➜➤⟩»›]|private-use)\s` — greedy, so the last marker wins.
        var bestEnd: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if isMarker(ch) {
                let next = text.index(after: index)
                if next < text.endIndex, text[next].isWhitespace {
                    bestEnd = text.index(after: next)
                }
            }
            index = text.index(after: index)
        }
        if let bestEnd { return String(text[text.startIndex..<bestEnd]) }

        let trimmed = trimEnd(text)
        if let range = trimmed.range(of: cmdPromptPattern, options: [.regularExpression, .caseInsensitive]) {
            return String(trimmed[range])
        }
        return ""
    }

    private static func isTrustedPrompt(_ text: String) -> Bool {
        let prompt = findPromptText(text)
        guard !prompt.isEmpty else { return false }
        // PROMPT_END_RE: the detected prompt must end with the marker + whitespace.
        if let last = prompt.last, last.isWhitespace,
           let marker = prompt.dropLast().last, isMarker(marker) {
            return true
        }
        // CMD_PROMPT_RE: `C:\dir>` / `D:\>`
        let trimmed = trimEnd(prompt)
        return cmdPromptRegex.firstMatch(
            in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)
        ) != nil
    }

    private static func isMarker(_ ch: Character) -> Bool {
        markers.contains(ch) || isPrivateUse(ch)
    }

    private static let markers: Set<Character> = ["$", "#", "%", "❯", "❮", "→", "➜", "➤", "⟩", "»", "›"]
    private static let cmdPromptPattern = #"^[A-Za-z]:\\.*>"#
    private static let cmdPromptRegex = try! NSRegularExpression(pattern: #"^[A-Za-z]:\\.*>$"#)

    private static func isPrivateUse(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (0xE000...0xF8FF).contains(scalar.value)
    }

    private static func trimEnd(_ text: String) -> String {
        var out = text
        while let last = out.last, last.isWhitespace { out.removeLast() }
        return out
    }
}
