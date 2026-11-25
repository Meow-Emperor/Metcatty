// Metcatty — derived from Netcatty (domain/quickConnect.ts), GPL-3.0-or-later.
import Foundation

/// Parses quick-connect input such as `user@host`, `user@host:2222`,
/// `ssh -p 2222 user@host`, `ssh://user@host:22`, `[::1]:22`.
public struct QuickConnectTarget: Equatable, Sendable {
    public var username: String?
    public var hostname: String
    public var port: Int?

    public init(username: String? = nil, hostname: String, port: Int? = nil) {
        self.username = username; self.hostname = hostname; self.port = port
    }

    public static func parse(_ raw: String) -> QuickConnectTarget? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 512 else { return nil }
        var port: Int?
        var username: String?

        if text.lowercased().hasPrefix("ssh://") {
            guard let comps = URLComponents(string: text), let host = comps.host, !host.isEmpty else { return nil }
            return QuickConnectTarget(username: comps.user.flatMap { $0.isEmpty ? nil : $0 },
                                      hostname: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                                      port: comps.port)
        }
        // `ssh [-p port] [-l user] target`
        var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.first == "ssh" { tokens.removeFirst() }
        var target: String?
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if t == "-p", i + 1 < tokens.count {
                port = Int(tokens[i + 1]); i += 2; continue
            } else if t == "-l", i + 1 < tokens.count {
                username = tokens[i + 1]; i += 2; continue
            } else if t.hasPrefix("-") {
                return nil
            } else if target == nil {
                target = t
            } else {
                return nil
            }
            i += 1
        }
        guard let t = target else { return nil }
        text = t
        if let at = text.lastIndex(of: "@") {
            let user = String(text[..<at])
            guard !user.isEmpty else { return nil }
            username = user
            text = String(text[text.index(after: at)...])
        }
        var host = text
        if host.hasPrefix("[") {
            // [ipv6]:port
            guard let close = host.firstIndex(of: "]") else { return nil }
            let inner = String(host[host.index(after: host.startIndex)..<close])
            let rest = host[host.index(after: close)...]
            if rest.hasPrefix(":") { port = Int(rest.dropFirst()) ?? port }
            host = inner
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.firstIndex(of: ":") {
            guard let p = Int(host[host.index(after: colon)...]) else { return nil }
            port = p
            host = String(host[..<colon])
        }
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || ".-_:%".contains($0) }) else { return nil }
        if let p = port, !(1...65535).contains(p) { return nil }
        return QuickConnectTarget(username: username, hostname: host, port: port)
    }

    /// Looks like an address rather than a search term (has `@`, a dot, a
    /// colon or starts with `ssh`).
    public static func looksLikeAddress(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespaces)
        guard parse(t) != nil else { return false }
        return t.contains("@") || t.contains(".") || t.contains(":") || t.hasPrefix("ssh") || t == "localhost"
    }
}
