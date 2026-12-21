// Metcatty — GPL-3.0-or-later.
// Pure parts of "run a command in the user's visible terminal"
// (docs/ai/netcatty-catty-spec.md §7.3; docs/ai/spec-appendix-tools.md §3.3–§3.5, §5.4).
//
// The command is typed into the PTY wrapped so that the shell prints random
// marker lines around it:
//
//     <M>_S            start of output
//     …command output…
//     <M>_E:<rc>       end + exit code
//
// `PTYExecParser` finds those markers in the decoded output stream,
// `MarkerDisplayFilter` hides the wrapper echo and the marker lines from the
// terminal view (and the session log), and `ShellPromptDetector` decides
// whether the shell is sitting at an empty prompt before anything is typed.
import Foundation

public enum ShellKind: String, Sendable {
    case posix, fish, unsupported

    /// From a shell path or name (`/bin/zsh`, `-bash`, `fish`).
    public init(shellPath: String?) {
        let name = ((shellPath ?? "") as NSString).lastPathComponent
            .trimmingCharacters(in: CharacterSet(charactersIn: "-")).lowercased()
        switch name {
        case "", "sh", "bash", "zsh", "dash", "ash", "ksh", "mksh", "pdksh", "busybox", "rbash", "yash", "posh": self = .posix
        case "fish": self = .fish
        default: self = .unsupported
        }
    }
}

public enum PTYExecProtocol {
    /// Wrapper text before the command: kill the rest of the line (^K) and the
    /// line before the cursor (^U), so half-typed input is not prepended.
    public static let clearPendingInput = "\u{0b}\u{15}"

    /// `__MCAT_<base36 ms>_<32 hex>__`; also a valid shell identifier.
    public static func makeMarker() -> String {
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "__MCAT_\(String(ms, radix: 36))_\(hex)__"
    }

    public static func escapePosixSingleQuoted(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }

    public static func escapeFishSingleQuoted(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    /// The bytes typed into the shell (ends with a newline = Enter).
    ///
    /// POSIX (Netcatty `buildPosixWrapperBody` without its `_I` probe line and
    /// bash history cleanup): leading space (HISTCONTROL=ignorespace), the
    /// command stored in a variable and `eval`ed in a subshell so `exit`, `cd`
    /// or `set -e` cannot break the user's shell, `trap ':' INT` so ^C stops
    /// only the command and `_E` is still printed, pagers disabled, every
    /// physical line ≤ ~350 bytes and carrying the marker (BusyBox line editor
    /// limit; lets the display filter recognise the echo).
    public static func wrap(_ command: String, kind: ShellKind, marker m: String) -> String {
        switch kind {
        case .fish:
            return " set \(m) 0; function __mcat_int --on-signal INT; printf '%s\\n' '\(m)_E:130'; functions -e __mcat_int; end; "
                + "set -l \(m)_cmd '\(escapeFishSingleQuoted(command))'; "
                + "begin; set -gx PAGER cat; set -gx SYSTEMD_PAGER ''; set -gx GIT_PAGER cat; set -gx LESS ''; "
                + "printf '\\n%s\\n' '\(m)_S'; eval $\(m)_cmd; set __MCAT_rc $status; "
                + "functions -e __mcat_int; printf '%s\\n' '\(m)_E:'$__MCAT_rc; end\n"
        case .posix, .unsupported:
            let lines = command.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
            var assign = lines.count > 1
                ? "\(m)_cmd=$(printf '%s\\n' " + lines.map { "'\(escapePosixSingleQuoted($0))'" }.joined(separator: " ") + ")"
                : "\(m)_cmd='\(escapePosixSingleQuoted(command))'"
            if assign.utf8.count > 350 {
                var writes: [String] = []
                for (index, line) in lines.enumerated() {
                    var chunk = ""
                    var bytes = 0
                    for ch in line {
                        let quoted = escapePosixSingleQuoted(String(ch))
                        let size = quoted.utf8.count
                        if bytes + size > 300 {
                            writes.append("printf '%s' '\(chunk)'")
                            chunk = ""; bytes = 0
                        }
                        chunk += quoted; bytes += size
                    }
                    writes.append("printf '\(index < lines.count - 1 ? "%s\\n" : "%s")' '\(chunk)'")
                }
                assign = "\(m)_cmd=$(" + writes.joined(separator: "; \\\n: '\(m)'; ") + ")"
            }
            let parts = [
                " : '\(m)'; \(assign)",
                "{ printf '\\n%s\\n' '\(m)_S'; trap ':' INT; ( PAGER=cat SYSTEMD_PAGER= GIT_PAGER=cat LESS= eval \"$\(m)_cmd\" ); __MCAT_rc=$?; trap - INT",
                "printf '%s\\n' '\(m)_E:'\"$__MCAT_rc\"",
                "unset \(m)_cmd; (exit $__MCAT_rc); }",
            ]
            return parts.joined(separator: "; \\\n: '\(m)'; ") + "\n"
        }
    }

    /// Final output cleanup (Netcatty `normalizePtyOutput`, but `\r` redraw
    /// frames are collapsed instead of concatenated): strip ANSI, normalise
    /// line ends, drop lines with this run's marker, trim.
    public static func cleanOutput(_ raw: String, marker: String) -> String {
        var text = TextCompression.stripAnsi(raw).replacingOccurrences(of: "\r\n", with: "\n")
        text = TextCompression.collapseCarriageReturnFrames(text)
        if text.contains(marker) {
            text = text.components(separatedBy: "\n").filter { !$0.contains(marker) }.joined(separator: "\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The echo shown in place of the hidden wrapper (`\n` → `\r\n`).
    public static func syntheticEcho(_ command: String) -> String {
        command.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
    }

    /// Input larger than this is typed in paced chunks: the tty input queue
    /// (about 1 KiB on macOS and Linux) discards bytes the line editor has
    /// not read yet, which corrupted long wrappers in interactive zsh.
    public static let inputChunkBytes = 256
    public static let inputChunkDelayMs = 20

    /// Splits `text` into pieces of at most `inputChunkBytes` UTF-8 bytes,
    /// never inside a character.
    public static func inputChunks(_ text: String, maxBytes: Int = inputChunkBytes) -> [String] {
        guard text.utf8.count > maxBytes * 2 else { return [text] }
        var chunks: [String] = []
        var current = ""
        var size = 0
        for ch in text {
            let n = String(ch).utf8.count
            if size + n > maxBytes, !current.isEmpty {
                chunks.append(current); current = ""; size = 0
            }
            current.append(ch); size += n
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// `SHELL_READINESS_UNKNOWN_MESSAGE`, verbatim from Netcatty.
    public static let readinessUnknownMessage = [
        "Shell readiness unknown (SHELL_READINESS_UNKNOWN): the terminal connection is",
        "alive and no busy, pending-input, or credential-prompt signal was observed, but",
        "the prompt could not be recognized (custom theme, colored/starship/root prompt,",
        "or continuation). The command was NOT sent — never blind-type into a possible",
        "password prompt, editor, or half-typed command. This is a recoverable,",
        "non-terminal state, not a failed command. Read-only next steps: call",
        "get_environment or terminal_read_context to inspect the visible buffer, re-check",
        "readiness after the user presses Enter or a recognized prompt appears, reuse",
        "another idle session, or ask the user to confirm the prompt before retrying.",
        "Retrying once the prompt is recognized is safe.",
    ].joined(separator: " ")
}

// MARK: - Output parser

/// Incremental parser for the decoded output of one wrapped command.
public struct PTYExecParser: Sendable {
    public let marker: String
    /// Output kept after the start marker (UTF-8 bytes); older output is dropped.
    public let captureLimitBytes: Int
    public private(set) var started = false
    public private(set) var finished = false
    public private(set) var exitCode: Int?
    /// Raw output between the start and end markers (ANSI still present).
    public private(set) var output = ""
    public private(set) var droppedBytes = 0
    /// Cumulative characters appended after the start marker (monotonic).
    public private(set) var totalAppendedChars = 0
    private var pre = ""
    private var endSearchFrom = 0

    public init(marker: String, captureLimitBytes: Int = 2 << 20) {
        self.marker = marker
        self.captureLimitBytes = captureLimitBytes
    }

    private var startNeedle: String { marker + "_S" }
    private var endNeedle: String { marker + "_E:" }

    /// Feeds decoded text; returns true when the end marker was found by this call.
    @discardableResult
    public mutating func feed(_ text: String) -> Bool {
        guard !finished, !text.isEmpty else { return false }
        if !started {
            pre += text
            guard let rest = Self.afterStartLine(pre, needle: startNeedle) else {
                if pre.utf8.count > captureLimitBytes { pre = String(decoding: Array(pre.utf8.suffix(captureLimitBytes / 2)), as: UTF8.self) }
                return false
            }
            started = true
            pre = ""
            append(rest)
        } else {
            append(text)
        }
        return scanForEnd()
    }

    private mutating func append(_ text: String) {
        totalAppendedChars += text.count
        output += text
        let size = output.utf8.count
        if size > captureLimitBytes {
            let drop = size - captureLimitBytes
            droppedBytes += drop
            output = String(decoding: Array(output.utf8.dropFirst(drop)), as: UTF8.self)
            endSearchFrom = 0
        }
    }

    /// Text after the first `\n<M>_S\r?\n` line, or nil when not seen yet.
    /// The marker must start a line and end it, so the echoed wrapper (where
    /// it is quoted) never matches.
    static func afterStartLine(_ buffer: String, needle: String) -> String? {
        var searchStart = buffer.startIndex
        while let r = buffer.range(of: needle, range: searchStart..<buffer.endIndex) {
            searchStart = r.upperBound
            guard r.lowerBound > buffer.startIndex else { continue }
            let before = buffer[buffer.index(before: r.lowerBound)]
            guard before == "\n" || before == "\r" || before == "\r\n" else { continue }
            var i = r.upperBound
            var sawBreak = false
            while i < buffer.endIndex, buffer[i] == "\r" || buffer[i] == "\n" || buffer[i] == "\r\n" {
                sawBreak = true
                let isNewline = buffer[i] == "\n" || buffer[i] == "\r\n"
                i = buffer.index(after: i)
                if isNewline { break }
            }
            if !sawBreak {
                if i == buffer.endIndex { return nil } // wait for the line end
                continue
            }
            return String(buffer[i...])
        }
        return nil
    }

    /// Byte-level search (the marker is ASCII): `<M>_E:<digits>` followed by a line end.
    private mutating func scanForEnd() -> Bool {
        let utf8 = output.utf8
        let needle = Array(endNeedle.utf8)
        var searchStart = utf8.index(utf8.startIndex, offsetBy: max(0, min(endSearchFrom, utf8.count)))
        while let r = utf8[searchStart...].firstRange(of: needle) {
            var i = r.upperBound
            var code = 0
            var digits = 0
            while i < utf8.endIndex, (48...57).contains(utf8[i]) {
                if digits < 9 { code = code * 10 + Int(utf8[i] - 48) }
                digits += 1
                i = utf8.index(after: i)
            }
            if i == utf8.endIndex {
                // The exit code may continue in the next chunk: rescan from here.
                endSearchFrom = utf8.distance(from: utf8.startIndex, to: r.lowerBound)
                return false
            }
            if digits > 0, digits < 10, utf8[i] == 13 || utf8[i] == 10 {
                exitCode = code
                finished = true
                output = String(decoding: utf8[..<r.lowerBound], as: UTF8.self)
                return true
            }
            searchStart = r.upperBound
        }
        endSearchFrom = max(0, utf8.count - needle.count - 24)
        return false
    }
}

// MARK: - Display filter

/// Hides the wrapper echo and the marker lines from what the terminal shows
/// (Netcatty preload `filterMcpChunk`). Armed when the command is typed:
/// everything is hidden until the `_S` line, output is shown live, the `_E`
/// line is dropped. Lines containing the marker are always dropped.
public struct MarkerDisplayFilter: Sendable {
    public enum State: Sendable { case hiding, visible, finished }
    public let marker: String
    public private(set) var state: State = .hiding
    private var pending = ""
    private static let maxPending = 64 * 1024

    public init(marker: String) { self.marker = marker }

    /// Stops hiding (the command never started, e.g. cancelled or timed out).
    public mutating func reveal() {
        if state == .hiding { state = .visible; pending = "" }
    }

    public mutating func process(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let buffer = pending + text
        pending = ""
        // Fast path: plain output without the marker only needs the tail check.
        if state != .hiding, !buffer.contains(marker) { return filterPartial(buffer) }
        var out = ""
        var start = buffer.startIndex
        while let nl = buffer[start...].firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
            out += filterLine(String(buffer[start...nl]))
            start = buffer.index(after: nl)
        }
        out += filterPartial(String(buffer[start...]))
        return out
    }

    /// Releases text held back while waiting for a line end.
    public mutating func flush() -> String {
        defer { pending = "" }
        if state == .hiding || pending.contains(marker) { return "" }
        return pending
    }

    private mutating func filterLine(_ line: String) -> String {
        switch state {
        case .hiding:
            if line.contains(marker + "_S") { state = .visible }
            return ""
        case .visible, .finished:
            guard let r = line.range(of: marker) else { return line }
            if line.range(of: marker + "_E:") != nil {
                state = .finished
                let prefix = String(line[..<r.lowerBound])
                return TextCompression.stripAnsi(prefix).trimmingCharacters(in: .whitespaces).isEmpty ? "" : prefix + "\r\n"
            }
            return ""
        }
    }

    private mutating func filterPartial(_ partial: String) -> String {
        guard !partial.isEmpty else { return "" }
        if state == .hiding {
            // Only keep enough to recognise the start marker when its line completes.
            let keep = marker.count + 4
            pending = partial.count > keep ? String(partial.suffix(keep)) : partial
            if partial.contains(marker + "_S") { pending = partial }
            return ""
        }
        if partial.contains(marker) {
            if partial.utf8.count > Self.maxPending { return "" }
            pending = partial
            return ""
        }
        // Hold back a suffix that could be the start of the marker.
        let maxLength = min(partial.count, marker.count - 1)
        var hold = 0
        if maxLength > 0 {
            for length in stride(from: maxLength, through: 1, by: -1) where marker.hasPrefix(String(partial.suffix(length))) {
                hold = length
                break
            }
        }
        pending = String(partial.suffix(hold))
        return String(partial.dropLast(hold))
    }
}

// MARK: - Prompt detection

public enum ShellPromptDetector {
    private static let cache = RegexCache()

    static func test(_ pattern: String, _ text: String) -> Bool {
        guard let regex = cache.regex(pattern, options: []) else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // Netcatty shellUtils.cjs whitelist (+ the default `bash-5.2$` prompt).
    static let posix = #"^(?:[^\s@]+@[^\s:]+(?::[^\n\r]*)?|\[[^\s@\]]+@[^\s\]:]+(?:\s+[^\n\r]+)?\])[#$]$"#
    static let bracketTime = #"^\[[^\s@\]]+\s+\d{2}:\d{2}:\d{2}(?:\s+[^\n\r\]]+)?\][#$]$"#
    static let bracketPath = #"^\[[^\s@\]]+\s+[^\n\r\]]+\][#$]$"#
    static let zsh = #"^[^\s@]+@[^\s:]+ [^\s%#$][^%#$\r\n]* [#$%]$"#
    static let paren = #"^\([^\s@()]+@[^\s:()]+\s+(?:[^()\r\n]|\([^()\r\n]*\))+\)[#$]$"#
    static let alpine = #"^[A-Za-z0-9_][A-Za-z0-9_.-]*:(?:~(?:/[^#$\n\r]*)?|/[^#$\n\r]*)[#$]$"#
    static let macosRoot = #"^[A-Za-z0-9_][A-Za-z0-9_.-]*:(?:~|/|[^\s:#$>\\]+)\s+[A-Za-z0-9_.-]+[#$]$"#
    static let p10k = #"^(?:[^\s@]+@[^\s:]+\s+)?[^\s❯][^❯\r\n]*\s+❯$"#
    static let robbyrussell = #"^➜(?:\s{2,}[^\s➜][^\s➜]*|\s~)(?:\s+git:\([^)\r\n]+\))?(?:\s+[✗✓])?$"#
    static let shVersion = #"^(?:ba|z|k|da)?sh-\d+(?:\.\d+)*[#$]$"#
    static let hostLine = #"^[^\s@]+@[^\s:]+(?::[^\n\r]*)?$"#
    static let ysHostLine = #"^#\s+[^\s@]+\s+@\s+[^\s]+(?:\s+[^\n\r]+)?$"#
    static let kaliHostLine = #"^┌──(?:\([^()\r\n]+\)─{0,2})*\([^\s@㉿()]+[@㉿][^\s()]+\)-\[[^\r\n]+\]$"#
    static let kaliMarker = #"^└─[$#](?:\s+\d+\s+[⨯⚙])*$"#
    static let envPrefix = #"^\([^()\n\r]+\)\s+"#
    static let decorativeToken = #"^\s*[^\s\w\p{L}\p{N}@:#$\\/>\[\]().]{1,4}\s+"#

    static let blockingInput = [
        #"^(?:\[sudo\]\s*|enter\s+|please\s+enter\s+)?(?:password|passphrase|pin)(?:\s+for\s+[^:]+)?\s*:?\s*$"#,
        #"^sorry,\s*try\s+again\.?\s*$"#,
    ]

    /// One-line idle prompt shapes (Netcatty `isDefaultPosixPromptLine`).
    public static func isIdlePromptLine(_ line: String) -> Bool {
        var prompt = TextCompression.trimEnd(line)
        guard !prompt.isEmpty else { return false }
        prompt = TextCompression.replace(envPrefix, in: prompt)
        var guardCount = 0
        while guardCount < 4 {
            guardCount += 1
            for p in [posix, bracketTime, bracketPath, paren, alpine, macosRoot, zsh, p10k, robbyrussell, shVersion] where test(p, prompt) {
                return true
            }
            let stripped = TextCompression.replace(decorativeToken, in: prompt)
            if stripped == prompt { return false }
            prompt = stripped
        }
        return false
    }

    /// Returns the idle prompt when `lines` (screen rows up to and including
    /// the cursor row, the last one cut at the cursor) end at an empty prompt.
    public static func idlePrompt(lines: [String]) -> String? {
        guard let last = lines.last else { return nil }
        let trimmed = TextCompression.trimEnd(last)
        guard !trimmed.isEmpty else { return nil }
        if isIdlePromptLine(trimmed) { return last }
        let bare = trimmed == "$" || trimmed == "#"
        let kali = test(kaliMarker, trimmed)
        guard bare || kali else { return nil }
        // Two-line PS1: a host line followed by a bare `$` / `#` (or Kali's └─$).
        var i = lines.count - 2
        while i >= 0 {
            let candidate = TextCompression.trimEnd(lines[i])
            if candidate.isEmpty || candidate == trimmed || (kali && test(kaliMarker, candidate)) { i -= 1 } else { break }
        }
        guard i >= 0 else { return nil }
        let host = TextCompression.replace(envPrefix, in: TextCompression.trimEnd(lines[i]))
        let ok = kali ? test(kaliHostLine, host) : (test(hostLine, host) || test(ysHostLine, host))
        return ok ? lines[i...].joined(separator: "\n") : nil
    }

    /// The last non-empty line looks like a password / passphrase prompt.
    public static func isCredentialPrompt(_ lines: [String]) -> Bool {
        guard let line = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
            .trimmingCharacters(in: .whitespaces) else { return false }
        return blockingInput.contains { pattern in
            guard let regex = cache.regex(pattern, options: [.caseInsensitive]) else { return false }
            return regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
    }
}

/// One readiness observation (spec-appendix-tools.md §3.3).
public struct ShellReadinessInput: Sendable {
    public var connected: Bool
    public var alternateScreen: Bool
    /// OSC 133: a command is running (C seen after the last A).
    public var osc133Running: Bool
    /// OSC 133: the cursor is still where B (end of prompt) left it.
    public var osc133EmptyPrompt: Bool
    /// Rows up to the cursor row; the cursor row is cut at the cursor.
    public var lines: [String]
    /// Something is drawn to the right of the cursor (typed input, RPROMPT).
    public var textAfterCursor: Bool

    public init(connected: Bool, alternateScreen: Bool, osc133Running: Bool = false, osc133EmptyPrompt: Bool = false,
                lines: [String], textAfterCursor: Bool) {
        self.connected = connected; self.alternateScreen = alternateScreen; self.osc133Running = osc133Running
        self.osc133EmptyPrompt = osc133EmptyPrompt; self.lines = lines; self.textAfterCursor = textAfterCursor
    }
}

public enum ShellReadiness: Equatable, Sendable {
    case ready(prompt: String)
    /// Proven busy: not connected, full-screen program, running command, password prompt.
    case busy(String)
    /// Alive, nothing busy, but the prompt is not recognised.
    case unknown

    /// One poll. `.unknown` here means "keep waiting".
    public static func observe(_ input: ShellReadinessInput) -> ShellReadiness {
        if !input.connected { return .busy("Session is not connected") }
        if input.alternateScreen { return .busy("A full-screen program is running") }
        if input.osc133Running { return .busy("A command is running") }
        if input.osc133EmptyPrompt { return .ready(prompt: input.lines.last ?? "") }
        if !input.textAfterCursor, let prompt = ShellPromptDetector.idlePrompt(lines: input.lines) {
            return .ready(prompt: prompt)
        }
        return .unknown
    }

    /// Classification after the wait budget ran out (Netcatty `classifyShellReadiness`).
    public static func classifyTimeout(_ input: ShellReadinessInput) -> ShellReadiness {
        switch observe(input) {
        case .ready(let p): return .ready(prompt: p)
        case .busy(let reason): return .busy(reason)
        case .unknown:
            if ShellPromptDetector.isCredentialPrompt(input.lines) { return .busy("The terminal is waiting for a password") }
            return .unknown
        }
    }
}
