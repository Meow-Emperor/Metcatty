// Metcatty — derived from Netcatty (electron/bridges/sessionLogsBridge.cjs,
// electron/bridges/sessionLogStreamManager.cjs), GPL-3.0-or-later.
//
// Session log formats, file naming and the timestamp format shared by the
// txt/html renderers. Pure Foundation: no UI, no AppKit, no SwiftTerm.
import Foundation

/// File format of a session log.
///
/// `raw` stores the decoded terminal byte stream verbatim (escape sequences
/// included), while `txt`/`html` store the text that actually remains on screen
/// (rendered by ``TerminalTextRenderer``) with an optional per-line timestamp.
public enum SessionLogFormat: String, Codable, CaseIterable, Sendable {
    case txt
    case raw
    case html

    /// File name extension, matching Netcatty (`raw` is saved as `.log`).
    public var fileExtension: String {
        switch self {
        case .txt: return "txt"
        case .raw: return "log"
        case .html: return "html"
        }
    }
}

/// File name / path helpers ported from Netcatty's `sessionLogsBridge.cjs`.
public enum SessionLogNaming {
    private static let unsafeCharacters: Set<Character> = ["<", ">", ":", "\"", "/", "\\", "|", "?", "*"]

    /// `yyyy-MM-ddTHH-mm-ss` in the current time zone (local, not UTC).
    public static func localISOString(_ date: Date = Date()) -> String {
        let c = components(from: date, timeZone: .current)
        return "\(pad(c.year, 4))-\(pad(c.month))-\(pad(c.day))T\(pad(c.hour))-\(pad(c.minute))-\(pad(c.second))"
    }

    /// `yyyy-MM-dd HH:mm:ss.SSS` — the per-line prefix format used by txt/html logs.
    public static func logTimestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        let c = components(from: date, timeZone: timeZone)
        return "\(pad(c.year, 4))-\(pad(c.month))-\(pad(c.day)) "
            + "\(pad(c.hour)):\(pad(c.minute)):\(pad(c.second)).\(pad(c.millisecond, 3))"
    }

    /// Turns arbitrary text into a single safe path component: file-name
    /// separators and control characters become `_`, trailing dots are
    /// neutralised, `.`/`..` and empty input fall back to `fallback`, and
    /// Windows reserved device names get a trailing `_`.
    public static func safePathSegment(_ value: String?, fallback: String = "unknown") -> String {
        let raw = value ?? ""
        var safe = String(raw.map { ch -> Character in
            if unsafeCharacters.contains(ch) || isControlCharacter(ch) { return "_" }
            return ch
        })
        .trimmingCharacters(in: .whitespacesAndNewlines)

        if safe.isEmpty || safe == "." || safe == ".." { return fallback }

        // Trailing dots are invalid on Windows: `logs...` → `logs___`.
        var trailingDots = 0
        var end = safe.endIndex
        while end > safe.startIndex {
            let previous = safe.index(before: end)
            guard safe[previous] == "." else { break }
            trailingDots += 1
            end = previous
        }
        if trailingDots > 0 {
            safe = String(safe[safe.startIndex..<end]) + String(repeating: "_", count: trailingDots)
        }

        if isWindowsReservedDeviceName(safe) { safe += "_" }
        return safe
    }

    /// `${safeSessionName}_${localISOString}.${ext}` — the default file name
    /// used by the manual "start session log" save panel.
    public static func defaultFileName(
        sessionName: String?,
        date: Date = Date(),
        format: SessionLogFormat
    ) -> String {
        let safe = safePathSegment(sessionName, fallback: "session")
        return "\(safe)_\(localISOString(date)).\(format.fileExtension)"
    }

    /// Appends the format extension when the URL does not already carry it
    /// (case-insensitive comparison, like Netcatty's `normalizeManualSessionLogFilePath`).
    public static func normalizedURL(_ url: URL, format: SessionLogFormat) -> URL {
        if url.pathExtension.lowercased() == format.fileExtension { return url }
        return url.appendingPathExtension(format.fileExtension)
    }

    /// `[yyyy-MM-dd HH:mm:ss.SSS] line`; empty lines stay empty (no prefix).
    public static func timestampedLine(_ line: String, timestamp: Date) -> String {
        line.isEmpty ? line : "[\(logTimestamp(timestamp))] \(line)"
    }

    // MARK: Internals

    private struct DateParts {
        var year = 1970, month = 1, day = 1, hour = 0, minute = 0, second = 0, millisecond = 0
    }

    private static func components(from date: Date, timeZone: TimeZone) -> DateParts {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date
        )
        var parts = DateParts()
        parts.year = c.year ?? 1970
        parts.month = c.month ?? 1
        parts.day = c.day ?? 1
        parts.hour = c.hour ?? 0
        parts.minute = c.minute ?? 0
        parts.second = c.second ?? 0
        parts.millisecond = min(999, max(0, Int((Double(c.nanosecond ?? 0) / 1_000_000).rounded())))
        return parts
    }

    private static func pad(_ value: Int, _ width: Int = 2) -> String {
        let text = String(value)
        guard text.count < width else { return text }
        return String(repeating: "0", count: width - text.count) + text
    }

    private static func isControlCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let code = scalar.value
        return code <= 0x1F || (code >= 0x7F && code <= 0x9F)
    }

    private static func isWindowsReservedDeviceName(_ name: String) -> Bool {
        let base = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? name
        let lowered = base.lowercased()
        if ["con", "prn", "aux", "nul"].contains(lowered) { return true }
        if lowered.count == 4,
           lowered.hasPrefix("com") || lowered.hasPrefix("lpt"),
           let digit = lowered.last, digit >= "1", digit <= "9" {
            return true
        }
        return false
    }
}
