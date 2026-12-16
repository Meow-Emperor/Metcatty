// Interactive PTY checks (`swift run core-checks --pty`): the wrapper,
// marker parser, display filter and prompt detection against real
// interactive zsh / bash on a pseudo-terminal (forkpty), including ^C,
// background jobs, half-typed input and GBK output. The shells use their
// own rc files in a new directory under /tmp, so the user's history and
// configuration are not touched. Nothing is deleted.
import Darwin
import Foundation
import MetcattyCore

final class PTYShellHarness {
    let name: String
    private(set) var master: Int32 = -1
    private(set) var pid: pid_t = -1
    private(set) var raw = ""
    private(set) var display = ""
    var decoder: IconvStream?
    var parser: PTYExecParser?
    var filter: MarkerDisplayFilter?
    private var chunker = SessionLogTextChunker()

    init?(name: String, path: String, args: [String], env: [String: String]) {
        self.name = name
        let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: args.count + 2)
        argv[0] = strdup(path)
        for (i, a) in args.enumerated() { argv[i + 1] = strdup(a) }
        argv[args.count + 1] = nil
        let pairs = env.map { "\($0.key)=\($0.value)" }
        let envp = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: pairs.count + 1)
        for (i, p) in pairs.enumerated() { envp[i] = strdup(p) }
        envp[pairs.count] = nil
        let pathC = strdup(path)
        var ws = winsize(ws_row: 40, ws_col: 160, ws_xpixel: 0, ws_ypixel: 0)
        var m: Int32 = -1
        let child = forkpty(&m, nil, nil, &ws)
        if child == 0 {
            execve(pathC, argv, envp)
            _exit(127)
        }
        guard child > 0 else { return nil }
        master = m
        pid = child
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
    }

    func send(_ text: String) {
        let bytes = Array(text.utf8)
        var offset = 0
        let deadline = Date().addingTimeInterval(5)
        while offset < bytes.count, Date() < deadline {
            let n = bytes[offset...].withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
            if n > 0 { offset += n } else { pump(timeout: 0.01) } // keep reading: the echo must drain
        }
    }

    /// Reads for up to `timeout`, stopping early once `until` is true.
    @discardableResult
    func pump(timeout: TimeInterval, until: () -> Bool = { false }) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while Date() < end {
            if until() { return true }
            var fds = [pollfd(fd: master, events: Int16(POLLIN), revents: 0)]
            _ = poll(&fds, 1, 20)
            while true {
                let n = read(master, &buffer, buffer.count)
                guard n > 0 else { break }
                var bytes = Array(buffer[0..<n])
                if let decoder { bytes = decoder.convert(bytes[...]) }
                let text = chunker.consume(bytes)
                raw += text
                if var f = filter { display += f.process(text); filter = f } else { display += text }
                if parser != nil { parser!.feed(text) }
            }
        }
        return until()
    }

    /// The cursor line as a terminal would show it: a tiny line emulator for
    /// CR, BS, CSI K (erase to end), CSI n C / D (cursor moves). Returns the
    /// text before the cursor and whether anything is drawn after it.
    var cursorLine: (before: String, after: Bool) {
        let tail = String(raw.suffix(4000))
        let lineStart = tail.lastIndex(where: { $0 == "\n" || $0 == "\r\n" }).map { tail.index(after: $0) } ?? tail.startIndex
        var cells: [Character] = []
        var cursor = 0
        var chars = Array(tail[lineStart...])
        var i = 0
        func put(_ c: Character) {
            if cursor < cells.count { cells[cursor] = c } else {
                while cells.count < cursor { cells.append(" ") }
                cells.append(c)
            }
            cursor += 1
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\r" { cursor = 0; i += 1; continue }
            if c == "\u{08}" { cursor = max(0, cursor - 1); i += 1; continue }
            if c == "\u{1b}" {
                if i + 1 < chars.count, chars[i + 1] == "[" {
                    var j = i + 2
                    var param = ""
                    while j < chars.count, let a = chars[j].asciiValue, (0x30...0x3f).contains(a) { param.append(chars[j]); j += 1 }
                    while j < chars.count, let a = chars[j].asciiValue, (0x20...0x2f).contains(a) { j += 1 }
                    let final = j < chars.count ? chars[j] : " "
                    let n = Int(param) ?? 1
                    switch final {
                    case "K": if cursor < cells.count { cells.removeSubrange(cursor...) }
                    case "C": cursor += n
                    case "D": cursor = max(0, cursor - n)
                    default: break
                    }
                    i = j + 1
                } else if i + 1 < chars.count, chars[i + 1] == "]" {
                    var j = i + 2
                    while j < chars.count, chars[j] != "\u{07}", chars[j] != "\u{1b}" { j += 1 }
                    i = j + 1
                } else {
                    i += 2
                }
                continue
            }
            if let a = c.asciiValue, a < 0x20 { i += 1; continue }
            put(c)
            i += 1
        }
        chars = []
        let before = String(cells.prefix(cursor))
        let after = cells.dropFirst(cursor).contains { $0 != " " }
        return (before, after)
    }

    var lastLine: String { cursorLine.before }

    var isIdle: Bool {
        let line = cursorLine
        return ShellReadiness.observe(ShellReadinessInput(connected: true, alternateScreen: false,
                                                          lines: [line.before], textAfterCursor: line.after)) != .unknown
    }

    struct Run {
        var finished: Bool
        var exitCode: Int?
        var output: String
        var display: String
        var raw: String
        var elapsed: TimeInterval
    }

    func run(_ command: String, kind: ShellKind = .posix, interruptAfter: TimeInterval? = nil, timeout: TimeInterval = 10) -> Run {
        let marker = PTYExecProtocol.makeMarker()
        parser = PTYExecParser(marker: marker)
        filter = MarkerDisplayFilter(marker: marker)
        let displayStart = display.endIndex
        let rawStart = raw.endIndex
        let start = Date()
        let chunks = PTYExecProtocol.inputChunks(PTYExecProtocol.clearPendingInput + PTYExecProtocol.wrap(command, kind: kind, marker: marker))
        for (index, chunk) in chunks.enumerated() {
            if index > 0 { pump(timeout: Double(PTYExecProtocol.inputChunkDelayMs) / 1000) }
            send(chunk)
        }
        if let after = interruptAfter {
            pump(timeout: after) { self.parser?.finished == true }
            send("\u{03}")
            pump(timeout: 0.15) { self.parser?.finished == true }
            send("\u{03}")
        }
        pump(timeout: timeout) { self.parser?.finished == true }
        let elapsed = Date().timeIntervalSince(start)
        // Let the prompt come back and pass the rest through the filter.
        pump(timeout: 0.3)
        let p = parser!
        let shown = String(display[displayStart...])
        parser = nil
        filter = nil
        return Run(finished: p.finished, exitCode: p.exitCode,
                   output: PTYExecProtocol.cleanOutput(p.output, marker: marker), display: shown,
                   raw: String(raw[rawStart...]), elapsed: elapsed)
    }

    func close() {
        send("exit\n")
        pump(timeout: 0.3)
        Darwin.close(master)
        var status: Int32 = 0
        let end = Date().addingTimeInterval(2)
        while Date() < end, waitpid(pid, &status, WNOHANG) == 0 { usleep(20_000) }
        if waitpid(pid, &status, WNOHANG) == 0 { kill(pid, SIGKILL); _ = waitpid(pid, &status, 0) }
    }
}

func runAIPTYChecks() {
    currentTest = "aiInteractivePTY"
    let before = failures
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
    let dir = URL(fileURLWithPath: "/tmp/metcatty-ai-pty-\(stamp)-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? "PROMPT='%n@%m %1~ %# '\nHISTFILE=\(dir.path)/zsh_history\nunsetopt BEEP\n"
        .write(to: dir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
    try? "PS1='\\u@\\h:\\w\\$ '\nHISTFILE=\(dir.path)/bash_history\n"
        .write(to: dir.appendingPathComponent("bashrc"), atomically: true, encoding: .utf8)
    var env = ProcessInfo.processInfo.environment
    env["TERM"] = "xterm-256color"
    env["LANG"] = "en_US.UTF-8"
    env["ZDOTDIR"] = dir.path
    env["BASH_SILENCE_DEPRECATION_WARNING"] = "1"
    env.removeValue(forKey: "PROMPT_COMMAND")
    var log = ""

    let shells: [(String, String, [String])] = [
        ("zsh", "/bin/zsh", ["-i"]),
        ("bash", "/bin/bash", ["--rcfile", dir.appendingPathComponent("bashrc").path, "-i"]),
    ]
    for (name, path, args) in shells {
        guard let sh = PTYShellHarness(name: name, path: path, args: args, env: env) else {
            print("  ✘ \(name): forkpty failed"); failures += 1; continue
        }
        var lastRun: PTYShellHarness.Run?
        func expect(_ ok: Bool, _ what: String) {
            if !ok {
                print("  ✘ \(name): \(what)"); failures += 1
                if let r = lastRun { log += "-- \(name) failed: \(what)\n\(r.raw.debugDescription)\n" }
            }
        }
        expect(sh.pump(timeout: 10) { sh.isIdle }, "initial prompt not recognised (last line: \(sh.lastLine.debugDescription))")

        var r = sh.run("echo hello; printf 'x\\ny\\n'")
        lastRun = r
        log += "== \(name) display ==\n\(r.display.debugDescription)\n"
        expect(r.finished && r.exitCode == 0 && r.output == "hello\nx\ny", "basic run → \(r.exitCode ?? -1) \(r.output.debugDescription)")
        expect(!r.display.contains("__MCAT_") && !r.display.contains("PAGER=cat"), "display leaks the wrapper: \(r.display.debugDescription)")
        expect(r.display.contains("hello"), "display misses output")
        expect(sh.pump(timeout: 3) { sh.isIdle }, "prompt not back after run")

        r = sh.run("echo out; exit 7")
        lastRun = r
        expect(r.finished && r.exitCode == 7 && r.output == "out", "exit 7 → \(r.exitCode ?? -1) \(r.output.debugDescription)")
        expect(sh.pump(timeout: 3) { sh.isIdle }, "shell did not survive `exit`")

        r = sh.run("for i in 1 2; do echo \"n=$i\"; done\necho 'it''s'", timeout: 5)
        lastRun = r
        expect(r.finished && r.exitCode == 0 && r.output == "n=1\nn=2\nits", "multi-line → \(r.output.debugDescription)")
        sh.pump(timeout: 3) { sh.isIdle }

        r = sh.run("echo " + String(repeating: "z", count: 1200))
        lastRun = r
        expect(r.finished && r.output == String(repeating: "z", count: 1200), "long command (\(r.output.count) chars)")
        sh.pump(timeout: 3) { sh.isIdle }

        r = sh.run("sleep 30", interruptAfter: 0.5, timeout: 5)
        lastRun = r
        expect(r.finished && r.exitCode == 130 && r.elapsed < 1.6, "^C → finished=\(r.finished) rc=\(r.exitCode ?? -1) \(String(format: "%.2f", r.elapsed))s")
        expect(sh.pump(timeout: 3) { sh.isIdle }, "prompt not back after ^C")

        r = sh.run("sleep 60 >/dev/null 2>&1 & echo started", timeout: 5)
        lastRun = r
        expect(r.finished && r.exitCode == 0 && r.output == "started" && r.elapsed < 3, "background job → \(r.output.debugDescription) \(String(format: "%.2f", r.elapsed))s")
        sh.pump(timeout: 3) { sh.isIdle }

        // GBK output decoded before parsing: 你好 = C4 E3 BA C3.
        sh.decoder = IconvStream(from: "GBK", to: "UTF-8")
        r = sh.run("printf '\\304\\343\\272\\303\\n'")
        lastRun = r
        sh.decoder = nil
        expect(r.finished && r.output == "你好", "GBK → \(r.output.debugDescription)")
        sh.pump(timeout: 3) { sh.isIdle }

        // Half-typed input is not an idle prompt; ^U clears it.
        sh.send("partial")
        sh.pump(timeout: 0.4)
        expect(!sh.isIdle, "half-typed input looked idle: \(sh.lastLine.debugDescription)")
        sh.send("\u{15}")
        expect(sh.pump(timeout: 2) { sh.isIdle }, "prompt not idle after ^U: \(sh.lastLine.debugDescription)")

        // The clear prefix removes pending input before the wrapper.
        sh.send("garbage")
        sh.pump(timeout: 0.3)
        r = sh.run("echo clean")
        lastRun = r
        expect(r.finished && r.exitCode == 0 && r.output == "clean", "clear prefix → \(r.exitCode ?? -1) \(r.output.debugDescription)")
        sh.close()
        log += "== \(name) raw tail ==\n\(String(sh.raw.suffix(3000)).debugDescription)\n"
    }
    try? log.write(to: dir.appendingPathComponent("pty-log.txt"), atomically: true, encoding: .utf8)
    print(failures == before ? "✔ aiInteractivePTY (log: \(dir.path))" : "✘ aiInteractivePTY (log: \(dir.path))")
}
