// Metcatty — GPL-3.0-or-later.
// Command line and terminal dialogue of an `scp` that runs on one server and
// sends files straight to another one.
import Foundation

public enum ScpCommand {
    /// Printed before scp starts; everything in front of it is shell noise.
    public static let startMarker = "METCATTY-SCP-START"

    public struct Target: Sendable {
        public var username: String
        public var hostname: String
        public var port: Int
        /// Types of the host keys the app trusts for this server.
        public var hostKeyTypes: [String]

        public init(username: String, hostname: String, port: Int, hostKeyTypes: [String]) {
            self.username = username
            self.hostname = hostname
            self.port = port
            self.hostKeyTypes = hostKeyTypes
        }
    }

    // MARK: Command

    /// Copies `source` (absolute path) to `path` on `target`. Needs a terminal:
    /// ssh asks there. stdout is dropped, which also turns the progress meter
    /// off, so an unfinished output line is always a question.
    public static func script(source: String, recursive: Bool, target: Target, path: String, extraOptions: [String] = []) -> String {
        var args = extraOptions
        // No known_hosts file: ssh always asks, and the answer is given by
        // comparing the fingerprint with the one the app trusts. This also
        // keeps the server's own known_hosts unchanged.
        var options = [
            "StrictHostKeyChecking=ask", "UserKnownHostsFile=/dev/null", "GlobalKnownHostsFile=/dev/null",
            "VerifyHostKeyDNS=no", "CheckHostIP=no", "ControlPath=none", "ForwardAgent=no",
            "PreferredAuthentications=publickey,keyboard-interactive,password",
            "NumberOfPasswordPrompts=1", "ConnectTimeout=10", "ServerAliveInterval=15",
        ]
        if let algorithms = hostKeyAlgorithms(target.hostKeyTypes) { options.append("HostKeyAlgorithms=" + algorithms) }
        for o in options { args += ["-o", o] }
        args += ["-P", String(target.port)]
        if recursive { args.append("-r") }

        let host = target.hostname.contains(":") ? "[\(target.hostname)]" : target.hostname
        let prefix = "\(target.username)@\(host):"
        let command: String
        if isPlain(path) {
            command = "scp " + (args + ["--", source, prefix + path]).map(quoted).joined(separator: " ")
        } else {
            // The old scp protocol passes the path through the remote shell,
            // the SFTP based one doesn't. Use the old one, so that quoting is
            // right for every version (-O exists only where SFTP does).
            let tail = (args + ["--", source, prefix + quoted(path)]).map(quoted).joined(separator: " ")
            command = "case \"$(scp 2>&1)\" in *COpq*) O=-O;; *) O=;; esac; scp $O " + tail
        }
        let script = "unset SSH_ASKPASS; echo \(startMarker); \(command) >/dev/null"
        return "exec sh -c " + quoted(script)
    }

    /// Limits the key exchange to key types the app can compare.
    static func hostKeyAlgorithms(_ types: [String]) -> String? {
        var out: [String] = []
        for type in types {
            switch type {
            case "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521": out.append(type)
            case "ssh-rsa": out += ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"]
            default: return nil
            }
        }
        return out.isEmpty ? nil : out.joined(separator: ",")
    }

    /// Means the same with and without a shell in between.
    static func isPlain(_ path: String) -> Bool {
        path.unicodeScalars.allSatisfy { c in
            !c.isASCII || "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./@%+=:,-".unicodeScalars.contains(c)
        }
    }

    static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: Dialogue

    public enum Prompt: Equatable, Sendable {
        /// SHA256 fingerprint without prefix; nil when none was printed.
        case hostKey(fingerprint: String?)
        case password
        /// A protected private key on the sending server.
        case passphrase
        case unknown(String)
    }

    /// The question ssh is waiting on. `output` is what was printed since the
    /// last answer, without carriage returns.
    public static func prompt(in output: String) -> Prompt? {
        let tail = lines(output, keepLast: true).last?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !tail.isEmpty else { return nil }
        let lower = tail.lowercased()
        if lower.contains("(yes/no") {
            let found = output.ranges(of: #/SHA256:[A-Za-z0-9+/]{43}/#).last
            return .hostKey(fingerprint: found.map { String(output[$0].dropFirst("SHA256:".count)) })
        }
        if lower.hasPrefix("enter passphrase for") { return .passphrase }
        if lower.hasSuffix("password:"), !["new", "old", "current", "retype"].contains(where: { lower.contains($0 + " ") }) {
            return .password
        }
        return .unknown(tail)
    }

    /// True when scp never got to work on the target (no route, no login, no
    /// scp …), as opposed to an error about the files.
    public static func neverConnected(exitCode: Int, output: String) -> Bool {
        if [126, 127, 255].contains(exitCode) { return true }
        let signs = ["Permission denied (", "Host key verification failed", "lost connection", "Connection closed",
                     "ssh: connect to host", "Could not resolve", "Bad configuration option", "usage: scp",
                     "unknown option", "illegal option"]
        return signs.contains { output.contains($0) }
    }

    /// The line that explains a failure best.
    public static func message(in output: String) -> String {
        let all = lines(output, keepLast: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
        // These follow the line with the actual reason.
        let vague = ["lost connection", "scp: Connection closed", "Connection closed", "scp: failed to upload"]
        return all.last { line in !vague.contains { line.hasPrefix($0) } } ?? all.last ?? ""
    }

    private static func lines(_ s: String, keepLast: Bool) -> [String] {
        s.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: !keepLast).map { String($0) }
    }
}
