// Metcatty — GPL-3.0-or-later.
// Runs `scp` on the source server so that files go straight to the target
// server. ssh's questions are answered here: the host key must be the one this
// app trusts, and only then is the saved password of the target given.
import Citadel
import Foundation
import MetcattyCore
import NIOCore
import NIOSSH

/// Shared by all items of one "Copy to Session/Host" batch.
@MainActor
final class ScpSender {
    enum Outcome {
        case done
        /// The source server cannot use the target; nothing was copied.
        case unavailable(String)
        case failed(String)
    }

    /// Set once a direct copy turned out to be impossible: the rest of the
    /// batch doesn't try again.
    var unavailable: String?

    private let client: UncheckedSendable<SSHClient>
    private let target: ScpCommand.Target
    private let fingerprints: Set<String>
    private let password: String?

    #if DEBUG
    /// Self test only: options for the scp on the source server.
    static var extraOptions: [String] = []
    #else
    private static let extraOptions: [String] = []
    #endif

    init(client: SSHClient, target: ScpCommand.Target, fingerprints: Set<String>, password: String?) {
        self.client = UncheckedSendable(value: client)
        self.target = target
        self.fingerprints = fingerprints
        self.password = password
    }

    /// `path` is a new item, or an existing folder (ending in "/") to copy into.
    func copy(_ source: String, recursive: Bool, to path: String) async throws -> Outcome {
        let script = ScpCommand.script(source: source, recursive: recursive, target: target, path: path,
                                       extraOptions: Self.extraOptions)
        let sink = ExecSink()
        let input = InputBox()
        let client = client
        let channel = Task {
            do {
                let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
                    wantReply: true, term: "dumb", terminalCharacterWidth: 250, terminalRowHeight: 24,
                    terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: SSHTerminalModes([:])
                )
                try await client.value.withExec(script, pty: pty, onExitStatus: { sink.setExit($0) }) { inbound, outbound in
                    input.set(outbound)
                    do {
                        for try await chunk in inbound {
                            switch chunk {
                            case .stdout(let b), .stderr(let b): _ = sink.append(Array(buffer: b), stderr: false)
                            }
                        }
                    } catch is SSHClient.CommandFailed {
                        // The status already arrived through onExitStatus.
                    }
                    sink.finish(.finished)
                }
            } catch {
                sink.finish(.failed(error.localizedDescription))
            }
        }
        // Closing the channel hangs up the terminal, which ends scp.
        defer { channel.cancel() }

        let marker = Array((ScpCommand.startMarker + "\n").utf8)
        let begin = Date()
        var answered = 0
        var verified = false
        var passwordsSent = 0, passphrasesSkipped = 0
        var unknownSince: Date?

        while true {
            try Task.checkCancellation()
            let snap = sink.snapshot()
            let bytes = snap.stdout.filter { $0 != 13 }
            guard let start = bytes.firstRange(of: marker)?.upperBound else {
                // An account limited to SFTP never runs the command.
                if snap.end != nil || Date().timeIntervalSince(begin) > 15 {
                    return .unavailable(String(localized: "the source server doesn't allow running commands"))
                }
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            let output = String(decoding: bytes[min(start + answered, bytes.count)...], as: UTF8.self)

            if let end = snap.end {
                if case .failed(let message) = end { return .failed(message) }
                guard let code = snap.exit else { return .failed(String(localized: "The connection to the source server was lost.")) }
                if code == 0 { return .done }
                let message = ScpCommand.message(in: output)
                if code == 127 { return .unavailable(String(localized: "scp is not installed on the source server")) }
                return ScpCommand.neverConnected(exitCode: code, output: output)
                    ? .unavailable(message) : .failed(message.isEmpty ? "scp: exit \(code)" : message)
            }

            var answer: String?
            switch ScpCommand.prompt(in: output) {
            case nil:
                unknownSince = nil
            case .hostKey(let fingerprint):
                guard let fingerprint, fingerprints.contains(fingerprint) else {
                    return .unavailable(String(localized: "the source server reaches a different machine at \(target.hostname)"))
                }
                verified = true
                answer = "yes"
            case .password:
                guard let password, verified, passwordsSent < 2 else {
                    return .unavailable(String(localized: "the source server has no accepted key and no password is saved for the destination"))
                }
                passwordsSent += 1
                answer = password
            case .passphrase:
                // Skip a protected key; ssh goes on with the next method.
                guard passphrasesSkipped < 10 else { return .unavailable(ScpCommand.message(in: output)) }
                passphrasesSkipped += 1
                answer = ""
            case .unknown(let text):
                // Maybe the rest of the line is still on its way.
                let since = unknownSince ?? Date()
                unknownSince = since
                if Date().timeIntervalSince(since) > 5 { return .unavailable(text) }
            }
            if let answer {
                unknownSince = nil
                answered = bytes.count - start
                try await input.write(answer + "\n")
            }
            try await Task.sleep(for: .milliseconds(verified ? 100 : 50))
        }
    }

    private final class InputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var writer: TTYStdinWriter?
        func set(_ w: TTYStdinWriter) { lock.withLock { writer = w } }
        func write(_ text: String) async throws {
            try await lock.withLock { writer }?.write(ByteBuffer(string: text))
        }
    }
}
