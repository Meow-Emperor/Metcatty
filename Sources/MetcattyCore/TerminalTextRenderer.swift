// Metcatty — derived from Netcatty (electron/bridges/terminalLogSanitizer.cjs),
// GPL-3.0-or-later.
//
// Terminal output is a stream of cursor movements and erases, not plain text
// with decoration. This renderer keeps a small virtual cell grid so txt/html
// logs show what the screen actually ends up displaying: progress bars
// overwritten by `\r` keep only their last state, `ESC[K` really erases, and
// SGR styles survive into the HTML output.
//
// Full-screen TUIs (vim/less/htop) switch to the alternate screen buffer
// (DECSET 47/1047/1049). While that mode is active all paint is discarded, so
// logs keep the shell history instead of tilde rows and status lines.
import Foundation

/// Renders a decoded terminal stream into plain text and HTML fragments.
///
/// Not thread-safe: feed and render from one thread (``SessionLogWriter`` does
/// this on its serial queue).
public final class TerminalTextRenderer {
    // MARK: Cell model

    struct Style: Equatable {
        var fg: String?
        var bg: String?
        var bold = false
        var italic = false
        var underline = false
        var inverse = false
    }

    struct Cell {
        var ch: String
        var style: Style
        /// 0 = combining/zero-width, 1 = normal, 2 = wide glyph.
        var width: Int = 1
        var continuation = false
    }

    struct Line {
        var cells: [Cell] = []
        var timestamp: Date?
    }

    private enum ParseState { case normal, esc, csi, osc, oscEsc }

    // MARK: State

    private var lines: [Line] = [Line()]
    private var row = 0
    private var col = 0
    private var screenBaseRow = 0
    private var state = ParseState.normal
    private var escapeBuffer: [Unicode.Scalar] = []
    private var style = Style()
    private var cursorMovedHomeByCsi = false
    private var justStartedLogScreen = false
    private var hasPreservedScreenHistory = false
    private var currentTimestamp: Date?

    /// Whether the remote program currently owns the alternate screen buffer
    /// (vim, less, htop …). Paint is dropped while this is `true`.
    public private(set) var alternateScreenActive: Bool

    /// - Parameter alternateScreenActive: initial mode, for logs started while a
    ///   full-screen program is already running.
    public init(alternateScreenActive: Bool = false) {
        self.alternateScreenActive = alternateScreenActive
    }

    // MARK: Feeding

    /// Feeds a chunk of decoded terminal output.
    /// - Parameter timestamp: arrival time recorded for every line this chunk
    ///   touches (used by the timestamped txt/html formats).
    public func feed(_ text: String, timestamp: Date? = nil) {
        guard !text.isEmpty else { return }
        currentTimestamp = timestamp
        for scalar in text.unicodeScalars { consume(scalar) }
    }

    /// Ends the stream: drops a half-received escape sequence and returns the
    /// current plain-text snapshot.
    @discardableResult
    public func finish() -> String {
        state = .normal
        escapeBuffer = []
        return plainText()
    }

    // MARK: Rendering

    /// Plain-text snapshot (`\n` per row, trailing blanks trimmed).
    /// - Parameter formatLine: optional per-line decorator, e.g. a timestamp.
    public func plainText(formatLine: ((String, Date?) -> String)? = nil) -> String {
        var out: [String] = []
        out.reserveCapacity(lines.count)
        for line in lines {
            var text = line.cells.map(cellText).joined()
            while text.hasSuffix(" ") || text.hasSuffix("\t") { text.removeLast() }
            out.append(formatLine?(text, line.timestamp) ?? text)
        }
        return trimTrailingNewlines(out.joined(separator: "\n"))
    }

    /// HTML fragment snapshot (per-line `<span style="…">` runs).
    /// - Parameter formatLine: optional per-line decorator, e.g. a timestamp.
    public func htmlContent(formatLine: ((String, Date?) -> String)? = nil) -> String {
        var out: [String] = []
        out.reserveCapacity(lines.count)
        for line in lines {
            let html = renderLineHtml(line)
            out.append(formatLine?(html, line.timestamp) ?? html)
        }
        return trimTrailingNewlines(out.joined(separator: "\n"))
    }

    /// Text of the row the cursor sits on (used for prompt tracking).
    public var currentLineText: String {
        guard row < lines.count else { return "" }
        return lines[row].cells.map(cellText).joined()
    }

    /// Zero-based cursor column.
    public var cursorColumn: Int { col }

    // MARK: Parsing

    private func consume(_ scalar: Unicode.Scalar) {
        switch state {
        case .esc:
            consumeEsc(scalar)
            return
        case .csi:
            escapeBuffer.append(scalar)
            if isCsiFinal(scalar) {
                applyCsi()
                state = .normal
                escapeBuffer = []
            }
            return
        case .osc:
            if scalar.value == 0x07 { // BEL
                state = .normal
                escapeBuffer = []
            } else if scalar.value == 0x1B {
                state = .oscEsc
            }
            return
        case .oscEsc:
            state = scalar == "\\" ? .normal : .osc
            return
        case .normal:
            break
        }

        switch scalar.value {
        case 0x1B: // ESC
            state = .esc
            escapeBuffer = []
        case 0x9B: // 8-bit CSI
            state = .csi
            escapeBuffer = []
        case 0x08: // BS
            guard !alternateScreenActive else { return }
            col = max(0, col - 1)
        case 0x0D: // CR
            guard !alternateScreenActive else { return }
            col = 0
            cursorMovedHomeByCsi = false
        case 0x0A: // LF
            guard !alternateScreenActive else { return }
            row += 1
            col = 0
            cursorMovedHomeByCsi = false
            ensureLine()
        case 0x09: // TAB
            guard !alternateScreenActive else { return }
            writeText(String(repeating: " ", count: 8 - (col % 8)))
        default:
            guard !alternateScreenActive else { return }
            if scalar.value >= 0x20 && scalar.value != 0x7F {
                writeText(String(scalar))
            }
        }
    }

    private func consumeEsc(_ scalar: Unicode.Scalar) {
        switch scalar {
        case "[":
            state = .csi
            escapeBuffer = []
            return
        case "]":
            state = .osc
            escapeBuffer = []
            return
        case "c": // RIS — full reset
            applyRisReset()
        default:
            break
        }
        // Other single-character ESC sequences are terminal controls: consume
        // them so they never leak into the log.
        state = .normal
        escapeBuffer = []
    }

    private func isCsiFinal(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x40 && scalar.value <= 0x7E
    }

    private func applyRisReset() {
        alternateScreenActive = false
        style = Style()

        // Drop trailing blank rows so `before\n` + RIS does not leave an empty
        // separator before the new screen, then rebase so cursor-home after the
        // reset cannot overwrite the preserved history.
        while let last = lines.last, trimmedLength(last) == 0 { lines.removeLast() }

        if lines.isEmpty {
            lines = [Line()]
            row = 0
            col = 0
            screenBaseRow = 0
            hasPreservedScreenHistory = false
        } else {
            lines.append(Line())
            screenBaseRow = lines.count - 1
            row = screenBaseRow
            col = 0
            hasPreservedScreenHistory = true
        }

        cursorMovedHomeByCsi = false
        justStartedLogScreen = true
    }

    private func applyCsi() {
        guard let final = escapeBuffer.last else { return }
        let paramScalars = escapeBuffer.dropLast()
        let paramString = String(String.UnicodeScalarView(paramScalars))
        let isPrivateMode = paramString.contains("?")
        let cleaned = paramString.filter { !"?><=".contains($0) }
        let values: [Int?] = cleaned
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { Int(String($0)) }
        let first = values.first.flatMap { $0 }

        func value(_ index: Int, default fallback: Int) -> Int {
            guard index < values.count, let v = values[index], v != 0 else { return fallback }
            return v
        }

        let count = value(0, default: 1)

        if (final == "h" || final == "l") && isPrivateMode {
            let alternateModes = values.compactMap { $0 }.filter { $0 == 47 || $0 == 1047 || $0 == 1049 }
            if !alternateModes.isEmpty {
                alternateScreenActive = (final == "h")
                return
            }
        }

        if alternateScreenActive { return }

        switch final {
        case "A":
            row = max(screenBaseRow, row - count)
            cursorMovedHomeByCsi = false
            ensureLine()
        case "B":
            row += count
            cursorMovedHomeByCsi = false
            ensureLine()
        case "E":
            row += count
            col = 0
            cursorMovedHomeByCsi = false
            ensureLine()
        case "C":
            col += count
            cursorMovedHomeByCsi = false
        case "D":
            col = max(0, col - count)
            cursorMovedHomeByCsi = false
        case "F":
            row = max(screenBaseRow, row - count)
            col = 0
            cursorMovedHomeByCsi = false
            ensureLine()
        case "G":
            col = max(0, count - 1)
            cursorMovedHomeByCsi = false
        case "H", "f":
            row = screenBaseRow + max(0, value(0, default: 1) - 1)
            col = max(0, value(1, default: 1) - 1)
            cursorMovedHomeByCsi = (row == screenBaseRow && col == 0)
            ensureLine()
        case "J":
            eraseDisplay(first ?? 0)
        case "K":
            eraseLine(first ?? 0)
        case "m":
            applySgr(values)
        default:
            // Unsupported CSI controls are intentionally ignored.
            break
        }
    }

    private func applySgr(_ values: [Int?]) {
        let codes = values.isEmpty ? [0] : values
        var i = 0
        while i < codes.count {
            let code = codes[i] ?? 0
            switch code {
            case 0:
                style = Style()
            case 1: style.bold = true
            case 3: style.italic = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 22: style.bold = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 30...37:
                style.fg = ansiColorVar(code - 30)
            case 39:
                style.fg = nil
            case 40...47:
                style.bg = ansiColorVar(code - 40)
            case 49:
                style.bg = nil
            case 90...97:
                style.fg = ansiColorVar(8 + code - 90)
            case 100...107:
                style.bg = ansiColorVar(8 + code - 100)
            case 38, 48:
                let isForeground = code == 38
                if i + 1 < codes.count, codes[i + 1] == 5 {
                    let index = i + 2 < codes.count ? (codes[i + 2] ?? -1) : -1
                    if let color = colorFromAnsi256(index) {
                        if isForeground { style.fg = color } else { style.bg = color }
                    }
                    i += 2
                } else if i + 1 < codes.count, codes[i + 1] == 2 {
                    let r = i + 2 < codes.count ? (codes[i + 2] ?? -1) : -1
                    let g = i + 3 < codes.count ? (codes[i + 3] ?? -1) : -1
                    let b = i + 4 < codes.count ? (codes[i + 4] ?? -1) : -1
                    if let color = colorFromRgb(r, g, b) {
                        if isForeground { style.fg = color } else { style.bg = color }
                    }
                    i += 4
                }
            default:
                break
            }
            i += 1
        }
    }

    // MARK: Cell writing

    private func writeText(_ text: String) {
        ensureLine()
        if let ts = currentTimestamp { lines[row].timestamp = ts }
        while lines[row].cells.count < col { lines[row].cells.append(Cell(ch: " ", style: Style())) }

        for scalar in text.unicodeScalars {
            let ch = String(scalar)
            let width = cellWidth(of: scalar)

            if width == 0 {
                var previous = col - 1
                if previous >= 0, previous < lines[row].cells.count, lines[row].cells[previous].continuation {
                    previous -= 1
                }
                if previous >= 0, previous < lines[row].cells.count {
                    lines[row].cells[previous].ch += ch
                } else {
                    let existing = (col < lines[row].cells.count && lines[row].cells[col].width == 0)
                        ? lines[row].cells[col].ch : ""
                    let cell = Cell(ch: existing + ch, style: style, width: 0)
                    if col < lines[row].cells.count { lines[row].cells[col] = cell } else { lines[row].cells.append(cell) }
                }
                continue
            }

            let prefix = (col < lines[row].cells.count && lines[row].cells[col].width == 0)
                ? lines[row].cells[col].ch : ""
            for offset in 0..<width { clearWideCell(at: col + offset) }
            while lines[row].cells.count <= col { lines[row].cells.append(Cell(ch: " ", style: Style())) }
            lines[row].cells[col] = Cell(ch: prefix + ch, style: style, width: width)
            if width == 2 {
                let continuation = Cell(ch: "", style: style, continuation: true)
                if col + 1 < lines[row].cells.count { lines[row].cells[col + 1] = continuation } else {
                    lines[row].cells.append(continuation)
                }
            }
            col += width
        }

        cursorMovedHomeByCsi = false
        justStartedLogScreen = false
    }

    /// Overwriting either half of a wide glyph removes it.
    private func clearWideCell(at column: Int) {
        guard column >= 0, column < lines[row].cells.count else { return }
        let start = lines[row].cells[column].continuation ? column - 1 : column
        guard start >= 0, start < lines[row].cells.count, lines[row].cells[start].width == 2 else { return }
        for i in start...(start + 1) where i < lines[row].cells.count {
            lines[row].cells[i] = Cell(ch: " ", style: Style())
        }
    }

    private func eraseLine(_ mode: Int) {
        ensureLine()
        let lineLength = trimmedLength(lines[row])
        let changesContent: Bool
        switch mode {
        case 1:
            changesContent = (0..<min(col + 1, lineLength)).contains { i in
                guard i < lines[row].cells.count else { return false }
                let cell = lines[row].cells[i]
                return cell.ch != " " || cell.style != Style()
            }
        case 2:
            changesContent = lineLength > 0
        default:
            changesContent = col < lineLength
        }
        if changesContent, let ts = currentTimestamp { lines[row].timestamp = ts }

        if mode == 1 {
            var i = 0
            while i <= col && i < lines[row].cells.count {
                clearWideCell(at: i)
                if i < lines[row].cells.count { lines[row].cells[i] = Cell(ch: " ", style: Style()) }
                i += 1
            }
            return
        }
        if mode == 2 {
            lines[row].cells = []
            return
        }
        if col < lines[row].cells.count, lines[row].cells[col].continuation { clearWideCell(at: col) }
        if col < lines[row].cells.count { lines[row].cells.removeSubrange(col...) }
    }

    private func eraseDisplay(_ mode: Int) {
        ensureLine()
        // ED 3 (clear scrollback): log history is what we are here to keep, so
        // there is nothing left to do once the on-screen part is handled below.
        if mode == 3 { return }

        if mode == 2 {
            if hasPreservedScreenHistory {
                clearCurrentLogScreen()
            } else {
                startNewLogScreen()
            }
            return
        }

        if mode == 1 {
            var i = screenBaseRow
            while i < row && i < lines.count {
                lines[i].cells = []
                i += 1
            }
            eraseLine(1)
            return
        }

        if row == screenBaseRow && col == 0 && cursorMovedHomeByCsi && !hasPreservedScreenHistory {
            startNewLogScreen()
            return
        }
        eraseLine(0)
        if lines.count > row + 1 { lines.removeSubrange((row + 1)...) }
    }

    private func clearCurrentLogScreen() {
        var i = screenBaseRow
        while i < lines.count {
            lines[i].cells = []
            i += 1
        }
        row = max(screenBaseRow, row)
        ensureLine()
        cursorMovedHomeByCsi = false
        justStartedLogScreen = true
    }

    private func startNewLogScreen() {
        if justStartedLogScreen { return }
        let hasContent = lines.contains { trimmedLength($0) > 0 }
        if hasContent {
            lines.append(Line())
            row = lines.count - 1
        } else {
            lines = [Line()]
            row = 0
        }
        screenBaseRow = row
        col = 0
        cursorMovedHomeByCsi = false
        justStartedLogScreen = true
        hasPreservedScreenHistory = hasContent
    }

    private func ensureLine() {
        while lines.count <= row { lines.append(Line()) }
    }

    // MARK: Cell helpers

    private func cellText(_ cell: Cell) -> String {
        if cell.continuation { return "" }
        return cell.ch.isEmpty ? " " : cell.ch
    }

    private func trimmedLength(_ line: Line) -> Int {
        var length = line.cells.count
        while length > 0 {
            let cell = line.cells[length - 1]
            if cell.continuation { break }
            let ch = cell.ch.isEmpty ? " " : cell.ch
            if ch != " " && ch != "\t" { break }
            if !styleToCss(cell.style).isEmpty { break }
            length -= 1
        }
        return length
    }

    private func cellWidth(of scalar: Unicode.Scalar) -> Int {
        if isZeroWidth(scalar) { return 0 }
        return isWide(scalar.value) ? 2 : 1
    }

    private func isZeroWidth(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        if category == .nonspacingMark || category == .enclosingMark { return true }
        if category == .format && scalar.value != 0x00AD { return true }
        if (0x1160...0x11FF).contains(scalar.value) { return true }
        if (0xD7B0...0xD7FF).contains(scalar.value) { return true }
        return false
    }

    /// Simplified East-Asian-Width "W/F" test: CJK, Hangul, fullwidth forms and
    /// the emoji blocks occupy two columns.
    private func isWide(_ code: UInt32) -> Bool {
        var low = 0
        var high = Self.wideRanges.count - 1
        while low <= high {
            let middle = (low + high) / 2
            let (start, end) = Self.wideRanges[middle]
            if code < start { high = middle - 1 }
            else if code > end { low = middle + 1 }
            else { return true }
        }
        return false
    }

    private static let wideRanges: [(UInt32, UInt32)] = [
        (0x1100, 0x115F), (0x2E80, 0x303E), (0x3041, 0x33FF), (0x3400, 0x4DBF),
        (0x4E00, 0x9FFF), (0xA000, 0xA4CF), (0xA960, 0xA97F), (0xAC00, 0xD7A3),
        (0xF900, 0xFAFF), (0xFE10, 0xFE19), (0xFE30, 0xFE6F), (0xFF00, 0xFF60),
        (0xFFE0, 0xFFE6), (0x1F1E6, 0x1F1FF), (0x1F300, 0x1F64F), (0x1F680, 0x1F6FF),
        (0x1F900, 0x1F9FF), (0x1FA70, 0x1FAFF), (0x20000, 0x3FFFD),
    ]

    // MARK: HTML

    private func renderLineHtml(_ line: Line) -> String {
        var html = ""
        var runText = ""
        var runStyle: Style?

        func flush() {
            guard !runText.isEmpty else { return }
            let escaped = SessionLogHTML.escape(runText)
            let css = styleToCss(runStyle)
            html += css.isEmpty ? escaped : "<span style=\"\(css)\">\(escaped)</span>"
            runText = ""
        }

        let length = trimmedLength(line)
        for i in 0..<length {
            let cell = i < line.cells.count ? line.cells[i] : Cell(ch: " ", style: Style())
            if cell.continuation { continue }
            if runStyle != cell.style {
                flush()
                runStyle = cell.style
            }
            runText += cell.ch.isEmpty ? " " : cell.ch
        }
        flush()
        return html
    }

    private func styleToCss(_ style: Style?) -> String {
        guard let style else { return "" }
        var declarations: [String] = []
        var fg = style.inverse
            ? (style.bg ?? "var(--term-default-bg, \(Self.defaultBackground))")
            : style.fg
        var bg = style.inverse
            ? (style.fg ?? "var(--term-default-fg, \(Self.defaultForeground))")
            : style.bg

        // Keep the original color pair when output supplies a background, so a
        // dark-on-light run does not become unreadable in the light theme.
        if style.bg != nil || (style.inverse && style.fg != nil) {
            fg = originalColor(fg) ?? Self.defaultForeground
            bg = originalColor(bg)
        } else if let current = fg, current.hasPrefix("#") {
            // The wrapper page supplies a readable light variant for extended colors.
            fg = "var(--term-custom-\(current.dropFirst()), \(current))"
        }

        if let fg { declarations.append("color: \(fg)") }
        if let bg { declarations.append("background-color: \(bg)") }
        if style.bold { declarations.append("font-weight: 700") }
        if style.italic { declarations.append("font-style: italic") }
        if style.underline { declarations.append("text-decoration: underline") }
        return declarations.joined(separator: "; ")
    }

    /// `var(--ansi-3, #e5e510)` → `#e5e510`; plain colors pass through.
    private func originalColor(_ color: String?) -> String? {
        guard let color else { return nil }
        guard color.hasPrefix("var(") else { return color.hasPrefix("#") ? color : nil }
        guard let comma = color.lastIndex(of: ",") else { return nil }
        var hex = color[color.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        if hex.hasSuffix(")") { hex.removeLast() }
        return hex.hasPrefix("#") ? hex : nil
    }

    private func trimTrailingNewlines(_ text: String) -> String {
        var out = text
        while out.hasSuffix("\n") { out.removeLast() }
        return out
    }

    // MARK: Colors

    private static let defaultForeground = "#d4d4d4"
    private static let defaultBackground = "#1e1e1e"

    private static let basicColors = [
        "#000000", "#cd3131", "#0dbc79", "#e5e510",
        "#2472c8", "#bc3fbc", "#11a8cd", "#e5e5e5",
    ]
    private static let brightColors = [
        "#666666", "#f14c4c", "#23d18b", "#f5f543",
        "#3b8eea", "#d670d6", "#29b8db", "#ffffff",
    ]

    private func ansiColorVar(_ index: Int) -> String {
        guard index >= 0 && index < 16 else { return Self.defaultForeground }
        let fallback = index < 8 ? Self.basicColors[index] : Self.brightColors[index - 8]
        return "var(--ansi-\(index), \(fallback))"
    }

    private func colorFromAnsi256(_ value: Int) -> String? {
        guard value >= 0 && value <= 255 else { return nil }
        if value < 16 { return ansiColorVar(value) }
        if value < 232 {
            let n = value - 16
            let r = n / 36
            let g = (n % 36) / 6
            let b = n % 6
            return colorFromRgb(cubeValue(r), cubeValue(g), cubeValue(b))
        }
        let level = 8 + (value - 232) * 10
        return colorFromRgb(level, level, level)
    }

    private func cubeValue(_ n: Int) -> Int { n == 0 ? 0 : 55 + n * 40 }

    private func colorFromRgb(_ r: Int, _ g: Int, _ b: Int) -> String? {
        guard (0...255).contains(r), (0...255).contains(g), (0...255).contains(b) else { return nil }
        return "#" + hex2(r) + hex2(g) + hex2(b)
    }

    private func hex2(_ value: Int) -> String {
        let clamped = max(0, min(255, value))
        let text = String(clamped, radix: 16)
        return text.count < 2 ? "0" + text : text
    }
}
