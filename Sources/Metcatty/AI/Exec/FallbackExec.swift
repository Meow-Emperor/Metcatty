// Metcatty — GPL-3.0-or-later.
// Invisible fallback execution (docs/ai/netcatty-catty-spec.md §7.3; fixes
// D-06 and D-07). Used only when the visible PTY cannot take the command
// (unsupported local shell, SSH connection without an interactive channel).
import Citadel
import Darwin
import Foundation
import MetcattyCore
import NIOCore

/// Raw outcome of a fallback run, decoded on the main actor.
struct FallbackOutcome: Sendable {
    var stdout: [UInt8] = []
    var stderr: [UInt8] = []
    var exitCode: Int?
    var signal: Int32?
    var timedOut = false
    var cancelled = false
    var overLimit = false
    var failure: String?
    var timeoutSeconds = 60

    func result(charset: String?) -> TerminalExecResult {
        func decode(_ bytes: [UInt8]) -> String {
            var b = bytes
            if !TerminalCharset.isUTF8(charset), let cs = charset, let converted = TerminalCharset.convert(bytes, from: cs, to: "UTF-8") {
                b = converted
            }
            return TextCompression.stripAnsi(String(decoding: b, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var r = TerminalExecResult()
        r.stdout = decode(stdout)
        r.stderr = decode(stderr)
        r.exitCode = exitCode
        r.timedOut = timedOut
        r.cancelled = cancelled
        r.outputTruncated = overLimit
        if let failure { r.error = failure }
        else if cancelled { r.error = "Cancelled" }
        else if timedOut { r.error = "Command timed out after \(timeoutSeconds)s without output" }
        else if overLimit { r.error = "Command output exceeded the \(LocalFallbackExec.outputLimit) byte limit" }
        else if let signal { r.error = "Command terminated by signal \(signal)" }
        else if exitCode == nil { r.error = "Command terminated unexpectedly (connection lost or signal)" }
        return r
    }
}

enum LocalFallbackExec {
    static let outputLimit = 1 << 20

    /// posix_spawn in a new process group; reads both pipes with poll();
    /// SIGTERM → (2 s) → SIGKILL to the group on timeout / cancel / overflow.
    static func run(shell: String, command: String, cwd: String, timeout: TimeInterval, limit: Int,
                    cancel: CancelFlag) -> FallbackOutcome {
        var outcome = FallbackOutcome()
        outcome.timeoutSeconds = Int(timeout)
        var isDir: ObjCBool = false
        let cwd = FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) && isDir.boolValue ? cwd : NSHomeDirectory()
        var outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            outcome.failure = "Failed to create pipes"
            return outcome
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, cwd)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        var env = ProcessInfo.processInfo.environment
        env["PAGER"] = "cat"; env["GIT_PAGER"] = "cat"; env["SYSTEMD_PAGER"] = ""; env["TERM"] = "dumb"
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(shell), strdup("-c"), strdup(command), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, shell, &actions, &attr, argv, envp)
        close(outPipe[1]); close(errPipe[1])
        guard spawned == 0 else {
            close(outPipe[0]); close(errPipe[0])
            outcome.failure = "Failed to start \(shell): \(String(cString: strerror(spawned)))"
            return outcome
        }
        for fd in [outPipe[0], errPipe[0]] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }

        var open: [Int32: Bool] = [outPipe[0]: true, errPipe[0]: true]
        var lastOutput = Date()
        var exited = false
        var exitedAt: Date?
        var status: Int32 = 0
        var buffer = [UInt8](repeating: 0, count: 65536)

        func drain(_ fd: Int32) {
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n > 0 {
                    lastOutput = Date()
                    if fd == outPipe[0] { outcome.stdout += buffer[0..<n] } else { outcome.stderr += buffer[0..<n] }
                    if outcome.stdout.count + outcome.stderr.count > limit { outcome.overLimit = true; return }
                } else if n == 0 {
                    open[fd] = false
                    return
                } else {
                    return // EAGAIN
                }
            }
        }

        while true {
            if cancel.isSet { outcome.cancelled = true; break }
            if Date().timeIntervalSince(lastOutput) >= timeout { outcome.timedOut = true; break }
            var fds = open.filter(\.value).map { pollfd(fd: $0.key, events: Int16(POLLIN), revents: 0) }
            if !fds.isEmpty { _ = poll(&fds, nfds_t(fds.count), 100) } else { usleep(50_000) }
            for fd in fds where fd.revents != 0 { drain(fd.fd) }
            if outcome.overLimit { break }
            if !exited, waitpid(pid, &status, WNOHANG) == pid { exited = true; exitedAt = Date() }
            if exited {
                // A background child may keep the pipes open: stop shortly after the shell exits.
                if open.values.allSatisfy({ !$0 }) || Date().timeIntervalSince(exitedAt ?? Date()) >= 0.2 { break }
            }
        }
        if !exited {
            killpg(pid, SIGTERM)
            let graceEnd = Date().addingTimeInterval(2)
            while Date() < graceEnd {
                if waitpid(pid, &status, WNOHANG) == pid { exited = true; break }
                usleep(50_000)
            }
            if !exited {
                killpg(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
            }
        } else if outcome.cancelled || outcome.timedOut || outcome.overLimit {
            killpg(pid, SIGTERM)
        }
        close(outPipe[0]); close(errPipe[0])
        // WIFEXITED / WEXITSTATUS / WIFSIGNALED / WTERMSIG are macros in C.
        let low = status & 0x7f
        if low == 0 { outcome.exitCode = Int((status >> 8) & 0xff) }
        else if low != 0x7f { outcome.signal = low }
        return outcome
    }
}

// MARK: - SSH

/// Collects exec-channel output across tasks.
final class ExecSink: @unchecked Sendable {
    enum End { case finished, overflow, failed(String) }
    private let lock = NSLock()
    private(set) var stdout: [UInt8] = []
    private(set) var stderr: [UInt8] = []
    private(set) var exitStatus: Int?
    private(set) var lastOutput = Date()
    private(set) var end: End?

    func append(_ bytes: [UInt8], stderr isErr: Bool) -> Int {
        lock.lock(); defer { lock.unlock() }
        if isErr { stderr += bytes } else { stdout += bytes }
        lastOutput = Date()
        return stdout.count + stderr.count
    }

    func setExit(_ code: Int) { lock.lock(); exitStatus = code; lock.unlock() }

    func finish(_ how: End) { lock.lock(); if end == nil { end = how }; lock.unlock() }

    func snapshot() -> (stdout: [UInt8], stderr: [UInt8], exit: Int?, last: Date, end: End?) {
        lock.lock(); defer { lock.unlock() }
        return (stdout, stderr, exitStatus, lastOutput, end)
    }
}

enum SSHFallbackExec {
    struct Overflow: Error {}

    /// Owns the exec channel: it is closed on completion, timeout, overflow and
    /// cancellation. stdout / stderr are kept apart and decoded once at the end;
    /// a missing `exit-status` yields `exitCode == nil`, never 0 (D-07).
    ///
    /// The channel runs in its own task and the result is returned as soon as
    /// the output ends, times out or is cancelled — closing an SSH channel waits
    /// for the server, which keeps it open until the remote process exits.
    static func run(client: SSHClient, command: String, timeout: TimeInterval, limit: Int) async -> FallbackOutcome {
        let sink = ExecSink()
        let client = UncheckedSendable(value: client)
        var outcome = FallbackOutcome()
        outcome.timeoutSeconds = Int(timeout)
        let channelTask = Task {
            do {
                try await client.value.withExec(command, onExitStatus: { sink.setExit($0) }) { inbound, _ in
                    do {
                        for try await chunk in inbound {
                            let total: Int
                            switch chunk {
                            case .stdout(let b): total = sink.append(Array(buffer: b), stderr: false)
                            case .stderr(let b): total = sink.append(Array(buffer: b), stderr: true)
                            }
                            if total > limit { throw Overflow() }
                        }
                    } catch is SSHClient.CommandFailed {
                        // Non-zero exit: the status already arrived through onExitStatus.
                    }
                    sink.finish(.finished)
                }
            } catch is Overflow {
                sink.finish(.overflow)
            } catch {
                sink.finish(Task.isCancelled ? .finished : .failed("Stream error: \(error)"))
            }
        }
        let flag = CancelFlag()
        await withTaskCancellationHandler {
            while true {
                let snap = sink.snapshot()
                if snap.end != nil { break }
                if flag.isSet || Task.isCancelled { outcome.cancelled = true; break }
                if Date().timeIntervalSince(snap.last) >= timeout { outcome.timedOut = true; break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        } onCancel: {
            flag.set()
        }
        let snap = sink.snapshot()
        switch snap.end {
        case .overflow: outcome.overLimit = true
        case .failed(let message): outcome.failure = message
        default: break
        }
        // Timeout / cancel / overflow: close the channel in the background.
        if snap.end == nil || outcome.overLimit { channelTask.cancel() }
        outcome.stdout = snap.stdout
        outcome.stderr = snap.stderr
        outcome.exitCode = snap.exit
        return outcome
    }
}
