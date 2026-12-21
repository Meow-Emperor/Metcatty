// Metcatty — GPL-3.0-or-later.
// Permission grants for Catty Agent "always allow" rules, bash command-prefix
// arity, and the shell command splitter used by both grants and the blocklist
// (docs/ai/spec-appendix-safety.md §2.4, §2.5, §2.6, §6.4).
import Foundation

// MARK: - Grant model

public struct PermissionGrant: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var capabilityId: String
    /// nil = every host; otherwise only this host id.
    public var hostId: String?
    /// e.g. "systemctl status *"; nil for whole-capability grants.
    public var commandPattern: String?
    /// Whether `commandPattern` is a user-written regular expression.
    /// nil = legacy record: inferred conservatively (patterns with whitespace
    /// are generated command globs, never regexes).
    public var isRegex: Bool?
    public var createdAt: Double
    public var note: String?

    public init(id: String = "", capabilityId: String, hostId: String? = nil,
                commandPattern: String? = nil, createdAt: Double = 0, note: String? = nil,
                isRegex: Bool? = nil) {
        self.id = id
        self.capabilityId = capabilityId
        self.hostId = hostId
        self.commandPattern = commandPattern
        self.isRegex = isRegex
        self.createdAt = createdAt
        self.note = note
    }

    private enum CodingKeys: String, CodingKey {
        case id, capabilityId, hostId, commandPattern, isRegex, createdAt, note
        /// Netcatty shape: "host:<id>" or "*".
        case sessionPattern
    }

    /// Accepts both Metcatty's `hostId` field and Netcatty's `sessionPattern`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.capabilityId = try c.decodeIfPresent(String.self, forKey: .capabilityId) ?? ""
        if let h = try c.decodeIfPresent(String.self, forKey: .hostId), !h.isEmpty {
            self.hostId = h
        } else if let sp = try c.decodeIfPresent(String.self, forKey: .sessionPattern), sp.hasPrefix("host:") {
            let value = String(sp.dropFirst("host:".count))
            // `host:` with an empty id is a malformed rule: never widen it to
            // every host (an empty hostId never matches a real host).
            self.hostId = value
        } else {
            self.hostId = nil
        }
        self.commandPattern = try c.decodeIfPresent(String.self, forKey: .commandPattern)
        self.isRegex = try c.decodeIfPresent(Bool.self, forKey: .isRegex)
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(capabilityId, forKey: .capabilityId)
        try c.encodeIfPresent(hostId, forKey: .hostId)
        try c.encodeIfPresent(commandPattern, forKey: .commandPattern)
        try c.encodeIfPresent(isRegex, forKey: .isRegex)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(note, forKey: .note)
    }
}

// MARK: - Bash arity table (136 entries, appendix D §2.5)

public enum BashArity {
    /// Command prefix -> number of tokens that identify the command.
    private static let arity: [String: Int] = [
        "cat": 1, // cat file.txt
        "cd": 1, // cd /path/to/dir
        "chmod": 1, // chmod 755 script.sh
        "chown": 1, // chown user:group file.txt
        "cp": 1, // cp source.txt dest.txt
        "echo": 1, // echo "hello world"
        "env": 1, // env
        "export": 1, // export PATH=/usr/bin
        "grep": 1, // grep pattern file.txt
        "kill": 1, // kill 1234
        "killall": 1, // killall process
        "ln": 1, // ln -s source target
        "ls": 1, // ls -la
        "mkdir": 1, // mkdir new-dir
        "mv": 1, // mv old.txt new.txt
        "ps": 1, // ps aux
        "pwd": 1, // pwd
        "rm": 1, // rm file.txt
        "rmdir": 1, // rmdir empty-dir
        "sleep": 1, // sleep 5
        "source": 1, // source ~/.bashrc
        "tail": 1, // tail -f log.txt
        "touch": 1, // touch file.txt
        "unset": 1, // unset VAR
        "which": 1, // which node
        "aws": 3, // aws s3 ls
        "az": 3, // az storage blob list
        "bazel": 2, // bazel build
        "brew": 2, // brew install node
        "bun": 2, // bun install
        "bun run": 3, // bun run dev
        "bun x": 3, // bun x vite
        "cargo": 2, // cargo build
        "cargo add": 3, // cargo add tokio
        "cargo run": 3, // cargo run main
        "cdk": 2, // cdk deploy
        "cf": 2, // cf push app
        "cmake": 2, // cmake build
        "composer": 2, // composer require laravel
        "consul": 2, // consul members
        "consul kv": 3, // consul kv get config/app
        "crictl": 2, // crictl ps
        "deno": 2, // deno run server.ts
        "deno task": 3, // deno task dev
        "doctl": 3, // doctl kubernetes cluster list
        "docker": 2, // docker run nginx
        "docker builder": 3, // docker builder prune
        "docker compose": 3, // docker compose up
        "docker container": 3, // docker container ls
        "docker image": 3, // docker image prune
        "docker network": 3, // docker network inspect
        "docker volume": 3, // docker volume ls
        "eksctl": 2, // eksctl get clusters
        "eksctl create": 3, // eksctl create cluster
        "firebase": 2, // firebase deploy
        "flyctl": 2, // flyctl deploy
        "gcloud": 3, // gcloud compute instances list
        "gh": 3, // gh pr list
        "git": 2, // git checkout main
        "git config": 3, // git config user.name
        "git remote": 3, // git remote add origin
        "git stash": 3, // git stash pop
        "go": 2, // go build
        "gradle": 2, // gradle build
        "helm": 2, // helm install mychart
        "heroku": 2, // heroku logs
        "hugo": 2, // hugo new site blog
        "ip": 2, // ip link show
        "ip addr": 3, // ip addr show
        "ip link": 3, // ip link set eth0 up
        "ip netns": 3, // ip netns exec foo bash
        "ip route": 3, // ip route add default via 1.1.1.1
        "kind": 2, // kind delete cluster
        "kind create": 3, // kind create cluster
        "kubectl": 2, // kubectl get pods
        "kubectl kustomize": 3, // kubectl kustomize overlays/dev
        "kubectl rollout": 3, // kubectl rollout restart deploy/api
        "kustomize": 2, // kustomize build .
        "make": 2, // make build
        "mc": 2, // mc ls myminio
        "mc admin": 3, // mc admin info myminio
        "minikube": 2, // minikube start
        "mongosh": 2, // mongosh test
        "mysql": 2, // mysql -u root
        "mvn": 2, // mvn compile
        "ng": 2, // ng generate component home
        "npm": 2, // npm install
        "npm exec": 3, // npm exec vite
        "npm init": 3, // npm init vue
        "npm run": 3, // npm run dev
        "npm view": 3, // npm view react version
        "nvm": 2, // nvm use 18
        "nx": 2, // nx build
        "openssl": 2, // openssl genrsa 2048
        "openssl req": 3, // openssl req -new -key key.pem
        "openssl x509": 3, // openssl x509 -in cert.pem
        "pip": 2, // pip install numpy
        "pipenv": 2, // pipenv install flask
        "pnpm": 2, // pnpm install
        "pnpm dlx": 3, // pnpm dlx create-next-app
        "pnpm exec": 3, // pnpm exec vite
        "pnpm run": 3, // pnpm run dev
        "poetry": 2, // poetry add requests
        "podman": 2, // podman run alpine
        "podman container": 3, // podman container ls
        "podman image": 3, // podman image prune
        "psql": 2, // psql -d mydb
        "pulumi": 2, // pulumi up
        "pulumi stack": 3, // pulumi stack output
        "pyenv": 2, // pyenv install 3.11
        "python": 2, // python -m venv env
        "rake": 2, // rake db:migrate
        "rbenv": 2, // rbenv install 3.2.0
        "redis-cli": 2, // redis-cli ping
        "rustup": 2, // rustup update
        "serverless": 2, // serverless invoke
        "sfdx": 3, // sfdx force:org:list
        "skaffold": 2, // skaffold dev
        "sls": 2, // sls deploy
        "sst": 2, // sst deploy
        "swift": 2, // swift build
        "systemctl": 2, // systemctl restart nginx
        "terraform": 2, // terraform apply
        "terraform workspace": 3, // terraform workspace select prod
        "tmux": 2, // tmux new -s dev
        "turbo": 2, // turbo run build
        "ufw": 2, // ufw allow 22
        "vault": 2, // vault login
        "vault auth": 3, // vault auth list
        "vault kv": 3, // vault kv get secret/api
        "vercel": 2, // vercel deploy
        "volta": 2, // volta install node
        "wp": 2, // wp plugin install
        "yarn": 2, // yarn add react
        "yarn dlx": 3, // yarn dlx create-react-app
        "yarn run": 3, // yarn run dev
    ]

    /// Longest matching prefix wins; unknown commands fall back to the first token.
    /// Leading global options (`git -C /repo status`, `kubectl -n prod get pods`,
    /// `systemctl --user status x`) are skipped so an option is never taken for
    /// the subcommand and never becomes part of the generated rule.
    public static func prefix(_ tokens: [String]) -> [String] {
        if tokens.isEmpty { return [] }
        let base = tokens[0].lowercased()
        let optionEnd = indexAfterGlobalOptions(tokens, base: base)
        if optionEnd > 1, optionEnd < tokens.count {
            let rest = Array(tokens[optionEnd...])
            let restPrefix = prefix(rest)
            if restPrefix.count > 1 || (restPrefix.count == 1 && arity[tokens[0].lowercased()] == nil) {
                return [tokens[0]] + restPrefix
            }
        }
        for len in stride(from: tokens.count, through: 1, by: -1) {
            let key = tokens[0..<len].joined(separator: " ")
            if let count = arity[key] {
                if optionEnd > 1, optionEnd < tokens.count, count > 1 {
                    let rest = Array(tokens[optionEnd...])
                    let remaining = max(1, count - 1)
                    return [tokens[0]] + Array(rest.prefix(remaining))
                }
                return Array(tokens.prefix(count))
            }
        }
        return [tokens[0]]
    }

    /// Options that change how a CLI behaves and therefore must precede the
    /// subcommand in a generated rule (never be mistaken for it).
    private static let globalValueOptions: [String: Set<String>] = [
        "git": ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env", "--super-prefix"],
        "kubectl": ["-n", "--namespace", "--context", "--kubeconfig", "--cluster", "--user", "-s", "--server",
                    "--token", "--as", "--as-group", "--request-timeout", "-o", "--output", "-l", "--selector",
                    "--field-selector", "--sort-by", "--template", "--certificate-authority", "--client-certificate",
                    "--client-key", "--cache-dir"],
        "podman": ["-c", "--connection", "-H", "--host", "--context", "--url", "--identity"],
        "docker": ["-c", "--context", "-H", "--host", "--config", "-l", "--log-level", "--tlscacert", "--tlscert", "--tlskey"],
        "helm": ["-n", "--namespace", "--kube-context", "--kubeconfig", "--registry-config", "--repository-cache", "--repository-config"],
        "npm": ["--prefix", "--registry", "--userconfig", "--cache", "--workspace", "-w"],
        "pnpm": ["--dir", "-C", "--prefix", "--registry", "--workspace", "-w", "--filter", "-F"],
        "yarn": ["--cwd", "--registry", "--cache-folder", "--modules-folder"],
        "cargo": ["--manifest-path", "--config", "--color", "-C", "-Z", "--target-dir"],
        "cdk": ["-c", "--context", "--profile", "--app", "-a"],
        "gcloud": ["--project", "--account", "--configuration", "--format", "--filter", "--quiet", "-q"],
        "az": ["--subscription", "--resource-group", "-g", "--output", "-o", "--query"],
        "openssl": [],
        "vault": ["-address", "-ca-cert", "-ca-path", "-client-cert", "-client-key", "-namespace", "-tls-server-name", "-token"],
        "mc": ["--config-dir", "--host", "--json", "--no-color"],
        "psql": ["-h", "--host", "-p", "--port", "-U", "--username", "-d", "--dbname"],
        "mysql": ["-h", "--host", "-P", "--port", "-u", "--user", "-D", "--database", "--socket", "-S"],
        "redis-cli": ["-h", "-p", "-s", "-a", "-n", "--user", "--pass", "-u", "--tls"],
        "systemctl": ["-H", "--host", "-M", "--machine", "-t", "--type", "-p", "--property",
                      "--state", "-n", "--lines", "-o", "--output", "-s", "--signal"],
    ]

    /// Drops leading global options of option-taking CLIs
    /// (`git -C /repo status` → `git status`, `kubectl -n prod get pods` →
    /// `kubectl get pods`) so a rule generated from the canonical form still
    /// matches the same command written with options in either position.
    public static func stripLeadingGlobalOptions(_ tokens: [String]) -> [String] {
        guard tokens.count > 2 else { return tokens }
        let base = tokens[0].lowercased()
        let optionEnd = indexAfterGlobalOptions(tokens, base: base)
        guard optionEnd > 1, optionEnd < tokens.count else { return tokens }
        return [tokens[0]] + Array(tokens[optionEnd...])
    }

    private static func indexAfterGlobalOptions(_ tokens: [String], base: String) -> Int {
        guard tokens.count > 1, let valueOptions = globalValueOptions[base] else { return 1 }
        var idx = 1
        while idx < tokens.count {
            let token = tokens[idx]
            if token == "--" { return idx + 1 }
            guard token.hasPrefix("-"), token != "-" else { break }
            idx += valueOptions.contains(token) ? 2 : 1
        }
        return idx
    }
}

// MARK: - Shell command splitter

private struct HereDocTerminator {
    let text: String
    let stripLeadingTabs: Bool
}

private let cwdCommands: Set<String> = [
    "cd", "chdir", "popd", "pushd", "push-location", "set-location",
]

/// Returns true for `$(`, backtick, `<(`, or `>(` outside single quotes
/// (inside double quotes `$(` and backtick count as well).
private func hasExecutableShellExpansion(_ segment: String) -> Bool {
    let chars = Array(segment)
    var quote: Character?
    var i = 0
    while i < chars.count {
        let ch = chars[i]
        let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

        if let q = quote {
            if ch == "\\" && q == "\"" && next != nil { i += 2; continue }
            if ch == q { quote = nil; i += 1; continue }
            if q == "\"" && ch == "$" && next == "(" { return true }
            if q == "\"" && ch == "`" { return true }
            i += 1
            continue
        }

        if ch == "\\" && next != nil { i += 2; continue }
        if ch == "'" { quote = "'"; i += 1; continue }
        if ch == "\"" { quote = "\""; i += 1; continue }
        if ch == "`" { return true }
        if ch == "$" && next == "(" { return true }
        if (ch == "<" || ch == ">") && next == "(" { return true }
        i += 1
    }
    return false
}

/// `$(( … ))` spans from `$` to after the matching `))`; nil if not arithmetic.
private func readArithmeticExpansionEnd(_ chars: [Character], _ start: Int) -> Int? {
    guard start + 2 < chars.count,
          chars[start] == "$", chars[start + 1] == "(", chars[start + 2] == "(" else { return nil }

    var depth = 1
    var quote: Character?
    var i = start + 3
    while i < chars.count {
        let ch = chars[i]
        let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

        if let q = quote {
            if ch == "\\" && q != "'" && next != nil { i += 2; continue }
            if ch == q { quote = nil }
            i += 1
            continue
        }

        if ch == "\\" && next != nil { i += 2; continue }
        if ch == "\"" || ch == "'" || ch == "`" { quote = ch; i += 1; continue }
        if ch == "(" { depth += 1; i += 1; continue }
        if ch == ")" {
            if depth == 1 && next == ")" { return i + 2 }
            if depth > 1 { depth -= 1 }
        }
        i += 1
    }
    return chars.count
}

/// Scan a balanced `( … )` group starting at `openParenIndex`; returns the
/// index just past the closing `)`, or the end of the text if unclosed.
private func readParenGroupEnd(_ chars: [Character], openParenIndex: Int) -> Int {
    var depth = 1
    var quote: Character?
    var i = openParenIndex + 1
    while i < chars.count {
        let ch = chars[i]
        let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

        if let q = quote {
            if ch == "\\" && q != "'" && next != nil { i += 2; continue }
            if ch == q { quote = nil }
            i += 1
            continue
        }

        if ch == "\\" && next != nil { i += 2; continue }
        if ch == "'" || ch == "\"" || ch == "`" { quote = ch; i += 1; continue }
        if ch == "(" { depth += 1; i += 1; continue }
        if ch == ")" {
            depth -= 1
            i += 1
            if depth == 0 { return i }
            continue
        }
        i += 1
    }
    return chars.count
}

private func codePointToString(_ codePoint: Int) -> String {
    guard codePoint >= 0, codePoint <= 0x10FFFF,
          let scalar = UnicodeScalar(UInt32(codePoint)) else { return "" }
    var s = ""
    s.unicodeScalars.append(scalar)
    return s
}

private func readEscapeDigits(_ chars: [Character], _ start: Int, _ maxLength: Int,
                              _ allowed: (Character) -> Bool) -> (digits: String, nextIndex: Int)? {
    var end = start
    while end < chars.count && end < start + maxLength && allowed(chars[end]) {
        end += 1
    }
    if end == start { return nil }
    return (String(chars[start..<end]), end)
}

/// Decodes one ANSI-C escape starting at the backslash at `backslashIndex`.
private func readAnsiCEscape(_ chars: [Character], _ backslashIndex: Int) -> (text: String, nextIndex: Int) {
    let escapeIndex = backslashIndex + 1
    guard escapeIndex < chars.count else { return ("\\", backslashIndex + 1) }
    let ch = chars[escapeIndex]

    let simple: [Character: String] = [
        "a": "\u{07}", "b": "\u{08}", "e": "\u{1B}", "E": "\u{1B}", "f": "\u{0C}",
        "n": "\n", "r": "\r", "t": "\t", "v": "\u{0B}", "\\": "\\",
        "'": "'", "\"": "\"", "?": "?",
    ]
    if let text = simple[ch] { return (text, escapeIndex + 1) }

    if ch == "x" {
        guard let digits = readEscapeDigits(chars, escapeIndex + 1, 2, { $0.isHexDigit }),
              let value = Int(digits.digits, radix: 16) else {
            return ("\\x", escapeIndex + 1)
        }
        return (codePointToString(value), digits.nextIndex)
    }

    if ch == "u" || ch == "U" {
        let count = ch == "u" ? 4 : 8
        guard let digits = readEscapeDigits(chars, escapeIndex + 1, count, { $0.isHexDigit }),
              let value = Int(digits.digits, radix: 16) else {
            return ("\\" + String(ch), escapeIndex + 1)
        }
        return (codePointToString(value), digits.nextIndex)
    }

    if ch >= "0" && ch <= "7" {
        let digits = readEscapeDigits(chars, escapeIndex, 3, { $0 >= "0" && $0 <= "7" })
        if let digits, let value = Int(digits.digits, radix: 8) {
            return (codePointToString(value), digits.nextIndex)
        }
    }

    return ("\\" + String(ch), escapeIndex + 1)
}

private func readHereDocDelimiterWord(_ chars: [Character], _ startIndex: Int) -> (text: String, endIndex: Int)? {
    var i = startIndex
    while i < chars.count && chars[i].isWhitespace { i += 1 }

    var text = ""
    var quote: Character?
    var ansiQuote = false

    while i < chars.count {
        let ch = chars[i]
        let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

        if let q = quote {
            if ansiQuote && ch == "\\" {
                let escape = readAnsiCEscape(chars, i)
                text += escape.text
                i = escape.nextIndex
                continue
            }
            if ch == "\\" && q != "'", let next {
                text.append(next)
                i += 2
                continue
            }
            if ch == q {
                quote = nil
                ansiQuote = false
                i += 1
                continue
            }
            text.append(ch)
            i += 1
            continue
        }

        if ch.isWhitespace || ch == ";" || ch == "|" || ch == "&" || ch == ">" || ch == "<" || ch == "(" || ch == ")" { break }

        if ch == "\\", let next {
            text.append(next)
            i += 2
            continue
        }

        if ch == "$", let next, next == "'" || next == "\"" {
            quote = next
            ansiQuote = (next == "'")
            i += 2
            continue
        }

        if ch == "\"" || ch == "'" || ch == "`" {
            quote = ch
            ansiQuote = false
            i += 1
            continue
        }

        text.append(ch)
        i += 1
    }

    return text.isEmpty ? nil : (text, i)
}

private func extractHereDocTerminators(_ segment: String) -> [HereDocTerminator] {
    let chars = Array(segment)
    var terminators: [HereDocTerminator] = []
    var quote: Character?
    var i = 0

    while i < chars.count {
        let ch = chars[i]
        let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

        if let q = quote {
            if ch == "\\" && q != "'" && next != nil { i += 2; continue }
            if ch == q { quote = nil }
            i += 1
            continue
        }

        if let arithmeticEnd = readArithmeticExpansionEnd(chars, i) {
            i = arithmeticEnd
            continue
        }

        if ch == "\\" && next != nil { i += 2; continue }
        if ch == "\"" || ch == "'" || ch == "`" { quote = ch; i += 1; continue }

        guard ch == "<" && next == "<" else { i += 1; continue }

        // `<<<` is a here-string, not a here-doc.
        if i + 2 < chars.count && chars[i + 2] == "<" {
            i += 3
            continue
        }

        let stripLeadingTabs = i + 2 < chars.count && chars[i + 2] == "-"
        let delimiterStart = i + (stripLeadingTabs ? 3 : 2)
        if let delimiter = readHereDocDelimiterWord(chars, delimiterStart) {
            terminators.append(HereDocTerminator(text: delimiter.text, stripLeadingTabs: stripLeadingTabs))
            i = delimiter.endIndex
        } else {
            i += 1
        }
    }

    return terminators
}

private func skipHereDocBodies(_ chars: [Character], _ startIndex: Int,
                               _ terminators: [HereDocTerminator]) -> Int {
    var cursor = startIndex
    for terminator in terminators {
        while cursor < chars.count {
            var lineEnd = cursor
            while lineEnd < chars.count && chars[lineEnd] != "\n" { lineEnd += 1 }
            var line = String(chars[cursor..<lineEnd])
            if terminator.stripLeadingTabs {
                while line.hasPrefix("\t") { line.removeFirst() }
            }
            cursor = lineEnd == chars.count ? chars.count : lineEnd + 1
            if line == terminator.text { break }
        }
    }
    return cursor
}

private func lastNonWhitespaceChar(_ value: String) -> Character? {
    value.last(where: { !$0.isWhitespace })
}

public enum ShellCommandSplitter {
    /// Splits a shell command into segments on `;`, newline, `&&`, `||`, `|`,
    /// `|&`, and a standalone `&` (not `>&`, `&>`, `<&`). Quoted text,
    /// arithmetic `$(( … ))`, `$( … )`, backticks, `<(...)`, `>(...)` stay
    /// intact; comments are dropped and here-doc bodies are skipped.
    public static func segments(_ command: String) -> [String] {
        let chars = Array(command)
        var segments: [String] = []
        var current = ""
        var quote: Character?
        var inComment = false
        var lineHereDocTerminators: [HereDocTerminator] = []

        func flush() {
            let segment = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty { segments.append(segment) }
            current = ""
        }

        func flushCommandSegment() {
            lineHereDocTerminators.append(contentsOf: extractHereDocTerminators(current))
            flush()
        }

        func finishLine(_ bodyStartIndex: Int) -> Int {
            flushCommandSegment()
            let terminators = lineHereDocTerminators
            lineHereDocTerminators = []
            if terminators.isEmpty { return bodyStartIndex }
            return skipHereDocBodies(chars, bodyStartIndex, terminators)
        }

        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

            if inComment {
                if ch == "\n" {
                    inComment = false
                    i = finishLine(i + 1)
                    continue
                }
                i += 1
                continue
            }

            if let q = quote {
                current.append(ch)
                if ch == "\\" && q != "'", let next {
                    current.append(next)
                    i += 2
                    continue
                }
                if ch == q { quote = nil }
                i += 1
                continue
            }

            if ch == "\\" && next == "\n" {
                i += 2
                continue
            }

            if ch == "\\", let next {
                current.append(ch)
                current.append(next)
                i += 2
                continue
            }

            if ch == "\"" || ch == "'" || ch == "`" {
                quote = ch
                current.append(ch)
                i += 1
                continue
            }

            if let arithmeticEnd = readArithmeticExpansionEnd(chars, i) {
                current.append(contentsOf: chars[i..<arithmeticEnd])
                i = arithmeticEnd
                continue
            }

            if ch == "$", next == "(" {
                let end = readParenGroupEnd(chars, openParenIndex: i + 1)
                current.append(contentsOf: chars[i..<end])
                i = end
                continue
            }

            if (ch == "<" || ch == ">"), next == "(" {
                let end = readParenGroupEnd(chars, openParenIndex: i + 1)
                current.append(contentsOf: chars[i..<end])
                i = end
                continue
            }

            if ch == "#" {
                let previous: Character? = current.last
                if previous == nil || previous!.isWhitespace {
                    inComment = true
                    i += 1
                    continue
                }
            }

            if ch == "\n" {
                i = finishLine(i + 1)
                continue
            }

            if ch == ";" {
                flushCommandSegment()
                i += 1
                continue
            }

            if ch == "&" && next == "&" {
                flushCommandSegment()
                i += 2
                continue
            }

            if ch == "|" && next == "|" {
                flushCommandSegment()
                i += 2
                continue
            }

            if ch == "&" {
                let previous = lastNonWhitespaceChar(current)
                if next == ">" || previous == ">" || previous == "<" {
                    current.append(ch)
                    i += 1
                    continue
                }
                flushCommandSegment()
                i += 1
                continue
            }

            if ch == "|" {
                if lastNonWhitespaceChar(current) == ">" {
                    // `>|` is a clobber redirection, not a pipe.
                    current.append(ch)
                    i += 1
                    continue
                }
                flushCommandSegment()
                i += next == "&" ? 2 : 1
                continue
            }

            current.append(ch)
            i += 1
        }

        flush()
        return segments
    }

    /// Drops directory-change segments (without executable expansions or
    /// redirections) since they do not need authorization and never get a
    /// rule. A redirecting `cd` / `pushd` segment (`cd /tmp > ~/.zshrc`)
    /// writes a file, so it stays and is checked like any other segment.
    public static func grantableSegments(_ command: String) -> [String] {
        segments(command).filter { segment in
            let tokens = CommandBlocklist.shellWords(segment)
            guard let first = tokens.first else { return false }
            let cmd = first.lowercased()
            if cwdCommands.contains(cmd) && !hasExecutableShellExpansion(segment)
                && !hasRedirection(segment) {
                return false
            }
            return true
        }
    }

    /// True when the command contains `$(`, a backtick, `<(`, or `>(`.
    public static func hasCommandSubstitution(_ command: String) -> Bool {
        hasExecutableShellExpansion(command)
    }

    /// True when the command uses shell syntax the segment splitter does not
    /// model faithfully (ANSI-C / locale quotes, backslash escapes, grouping,
    /// zsh glob qualifiers, comments, unsafe here-doc forms, complex `${…}`).
    /// Such commands are never auto-approved by a stored grant.
    public static func hasSuspiciousSyntax(_ command: String) -> Bool {
        let chars = Array(command)
        var quote: Character?
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

            if let q = quote {
                if q == "'" {
                    if ch == "'" { quote = nil }
                    i += 1
                    continue
                }
                // Inside double quotes: check expansions, then escapes.
                if ch == "$", let n = next {
                    if n == "(" || n == "'" { return true }
                    if n == "{" {
                        let end = readBraceExpansionEnd(chars, openBrace: i + 1)
                        if braceBodyIsSuspicious(chars, from: i + 2, to: end) { return true }
                        i = min(chars.count, end + 1)
                        continue
                    }
                }
                if ch == "`" { return true }
                if ch == "\\", let n = next {
                    if n == "`" || n == "$" || n == "\\" || n == "\"" || n == "\n" { i += 2; continue }
                    i += 1
                    continue
                }
                if ch == "\"" { quote = nil }
                i += 1
                continue
            }

            if ch == "'" { quote = "'"; i += 1; continue }
            if ch == "\"" { quote = "\""; i += 1; continue }
            if ch == "`" { return true }
            if ch == "$", let n = next {
                if n == "(" || n == "'" || n == "\"" { return true }
                if n == "{" {
                    let end = readBraceExpansionEnd(chars, openBrace: i + 1)
                    if braceBodyIsSuspicious(chars, from: i + 2, to: end) { return true }
                    i = min(chars.count, end + 1)
                    continue
                }
            }
            // Unquoted parentheses: subshells, function definitions, zsh
            // glob qualifiers `*(e:…)` and `=(…)`.
            if ch == "(" || ch == ")" { return true }
            if ch == "\\" {
                if next == "\n" { i += 2; continue }
                return true
            }
            if ch == "#" { return true }
            if ch == "<", next == "<" {
                // Here-string `<<<` is simple; here-doc delimiters must be
                // followed only by whitespace up to a line end / separator.
                if i + 2 < chars.count, chars[i + 2] == "<" {
                    i += 3
                    continue
                }
                var j = i + 2
                if j < chars.count, chars[j] == "-" { j += 1 }
                while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
                var delimiter = ""
                var dq: Character?
                while j < chars.count {
                    let c = chars[j]
                    if let q2 = dq {
                        if c == "\\" && q2 != "'", j + 1 < chars.count {
                            delimiter.append(chars[j + 1]); j += 2; continue
                        }
                        if c == q2 { dq = nil; j += 1; continue }
                        delimiter.append(c); j += 1; continue
                    }
                    if c == " " || c == "\t" || c == "\n" || c == ";" || c == "|" || c == "&"
                        || c == ">" || c == "<" || c == "(" || c == ")" { break }
                    if c == "\\", j + 1 < chars.count { delimiter.append(chars[j + 1]); j += 2; continue }
                    if c == "'" || c == "\"" { dq = c; j += 1; continue }
                    delimiter.append(c); j += 1
                }
                if delimiter.isEmpty || dq != nil { return true }
                while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
                if j < chars.count, chars[j] != "\n", chars[j] != ";", chars[j] != "|", chars[j] != "&" {
                    return true
                }
                i = j
                continue
            }
            i += 1
        }
        return quote != nil
    }

    private static func readBraceExpansionEnd(_ chars: [Character], openBrace: Int) -> Int {
        var depth = 1
        var i = openBrace + 1
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count { i += 2; continue }
            if chars[i] == "{" { depth += 1 }
            if chars[i] == "}" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return chars.count
    }

    private static func braceBodyIsSuspicious(_ chars: [Character], from: Int, to: Int) -> Bool {
        guard from < to, to <= chars.count else { return true }
        let body = String(chars[from..<to])
        if body.contains("$(") || body.contains("`") || body.contains("\\") || body.contains("${") { return true }
        if body.contains(":=") { return true }
        return false
    }

    /// True when a segment contains a file redirection operator (`>`, `<`,
    /// `>>`, `>|`, …) outside quotes. Here-doc / here-string operators (`<<`,
    /// `<<<`) are not treated as redirections.
    public static func hasRedirection(_ segment: String) -> Bool {
        let chars = Array(segment)
        var quote: Character?
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if let q = quote {
                if ch == "\\" && q == "\"" && next != nil { i += 2; continue }
                if ch == q { quote = nil }
                i += 1
                continue
            }
            if ch == "\\" && next != nil { i += 2; continue }
            if ch == "'" || ch == "\"" { quote = ch; i += 1; continue }
            if ch == "<" && next == "<" {
                i += (i + 2 < chars.count && chars[i + 2] == "<") ? 3 : 2
                continue
            }
            if ch == ">" || ch == "<" { return true }
            i += 1
        }
        return false
    }
}

// MARK: - Grants

private let shellCommandNames: Set<String> = ["bash", "sh", "zsh", "dash", "ksh", "fish"]

/// Shell reserved words that introduce or continue control flow. A segment
/// that starts with one is never always-allowed: `if true; then kill …; fi`
/// would otherwise produce broad `if *` / `then *` / `fi *` rules.
private let shellKeywordNames: Set<String> = [
    "if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done",
    "case", "esac", "select", "in", "function", "coproc", "[[", "]]",
]

/// Commands that run another command or code passed in their arguments. A
/// prefix rule such as `command *`, `exec *` or `watch *` would effectively
/// grant every command, so those never get an always-allow rule (`sudo`,
/// `env`, `xargs`, … are wrappers and are stripped instead).
private let noAlwaysAllowCommands: Set<String> = [
    "command", "builtin", "exec", "eval", "setsid", "stdbuf", "chroot", "su", "ssh",
    "watch", "script", "nsenter", "unshare", "flock", "ionice", "taskset", "strace",
    "ltrace", "gdb", "find", "parallel",
    // Interpreters: `python *` / `node *` would also match `-c` / `-e`.
    "python", "python3", "node", "nodejs", "perl", "ruby", "php", "lua", "osascript",
    "awk", "gawk", "mawk", "nawk", "tar", "bsdtar", "gtar",
    // Shell builtins that run or define commands: `trap *` would fire on exit.
    "[", "test", "trap", ".", "source", "declare", "typeset", "local", "let", "alias",
    "export", "read", "readonly", "eval", "fc", "hash",
]

/// Versioned interpreters (`python3.11`, `node18`, `perl5.36`, …) are
/// interpreters too: a prefix rule would also match their `-c` / `-e`.
private func isVersionedInterpreter(_ base: String) -> Bool {
    for family in ["python", "perl", "ruby", "node", "php", "lua"] {
        guard base.hasPrefix(family) else { continue }
        let rest = base.dropFirst(family.count)
        if rest.isEmpty { return true }
        if rest.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
    }
    return false
}

/// `{`, `}`, `!`, `(cmd)`, `[[` and reserved shell words.
private func isShellKeywordToken(_ token: String) -> Bool {
    if token.isEmpty { return true }
    if token == "{" || token == "}" || token == "!" || token == "(" || token == ")" { return true }
    if token.hasPrefix("{") || token.hasPrefix("(") || token.hasPrefix("!") { return true }
    return shellKeywordNames.contains(token.lowercased())
}

/// Strips a leading keyword or grouping punctuation without losing the real
/// command attached to it (`(kill 1)` → `kill 1`, `!rm x` → `rm x`).
private func stripKeywordPrefix(_ tokens: [String]) -> [String]? {
    var current = tokens
    while let head = current.first {
        if head.isEmpty { current.removeFirst(); continue }
        if shellKeywordNames.contains(head.lowercased()) {
            current.removeFirst()
            continue
        }
        if let first = head.first, first == "{" || first == "(" || first == "!" {
            let rest = String(head.drop(while: { $0 == "{" || $0 == "(" || $0 == "!" }))
            if rest.isEmpty {
                current.removeFirst()
            } else {
                current[0] = rest
            }
            continue
        }
        break
    }
    return current.isEmpty ? nil : current
}

private let sudoValueOptions: Set<String> = [
    "-u", "--user", "-g", "--group", "-C", "--close-from", "-h", "--host",
    "-p", "--prompt", "-r", "--role", "-t", "--type", "-U", "--other-user",
]
private let envValueOptions: Set<String> = ["-u", "--unset", "-C", "--chdir", "-S", "--split-string"]
private let xargsValueOptions: Set<String> = [
    "-I", "-n", "-P", "-L", "-s", "-d", "-E", "-a", "-R", "-S",
    "--max-args", "--max-procs", "--delimiter", "--replace", "--arg-file",
    "--max-lines", "--eof",
]
private let timeoutValueOptions: Set<String> = ["-s", "--signal", "-k", "--kill-after"]
private let niceValueOptions: Set<String> = ["-n", "--adjustment"]
private let systemctlValueOptions: Set<String> = [
    "-H", "--host", "-M", "--machine", "-t", "--type", "-p", "--property",
    "--state", "-n", "--lines", "-o", "--output", "-s", "--signal",
]

private let highRiskCommands: Set<String> = [
    "rm", "dd", "chmod", "chown", "kill", "killall", "shutdown", "reboot",
    "poweroff", "halt", "iptables", "ufw",
]

/// `NAME=value` environment assignment token.
private func isAssignmentToken(_ token: String) -> Bool {
    guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { return false }
    let name = token[..<eq]
    guard let first = name.first, first == "_" || first.isLetter else { return false }
    for ch in name.dropFirst() where !(ch == "_" || ch.isLetter || ch.isNumber) {
        return false
    }
    return true
}

private func commandBasename(_ token: String) -> String {
    if let slash = token.lastIndex(of: "/") {
        return String(token[token.index(after: slash)...])
    }
    return token
}

/// True when a shell is invoked with `-c` (e.g. `bash -c "…"`), which cannot
/// be safely turned into an always-allow rule.
private func shellHasDashC(_ tokens: [String]) -> Bool {
    for token in tokens.dropFirst() {
        if token == "--" { break }
        if token.hasPrefix("-") {
            if token == "-c" { return true }
            if !token.hasPrefix("--") && token.dropFirst().contains("c") { return true }
        } else {
            break
        }
    }
    return false
}

/// Strips leading shell keywords (`then`, `do`, `{`, `!`, …) so the command
/// that actually runs is what gets checked. Returns nil when the segment is
/// only keywords (never always-allowed).
private func stripLeadingKeywords(_ tokens: [String]) -> [String]? {
    stripKeywordPrefix(tokens)
}

private func skipOptionsAndValues(_ current: [String], valueOptions: Set<String>) -> Int {
    var idx = 1
    while idx < current.count {
        let token = current[idx]
        if token == "--" { return idx + 1 }
        if token.hasPrefix("-") {
            idx += valueOptions.contains(token) ? 2 : 1
            continue
        }
        break
    }
    return idx
}

/// Strips leading assignments and wrappers (`sudo`, `env`, `timeout`, …),
/// returning the wrapper names and the inner command tokens.
private func unwrapCommand(_ tokens: [String]) -> (wrappers: [String], inner: [String])? {
    var current = tokens
    var wrappers: [String] = []

    stripLoop: while true {
        while let first = current.first, isAssignmentToken(first) {
            current.removeFirst()
        }
        // `then kill …`, `do cmd`, `{ cmd`, `! cmd`: drop the keyword and keep
        // judging the real command. A keyword after a wrapper (`sudo -c`,
        // `env {`) fails the wrapper step below.
        guard let stripped = stripLeadingKeywords(current) else { return nil }
        current = stripped
        guard let raw = current.first else { return nil }
        let base = commandBasename(raw).lowercased()

        // Commands that launch other commands or interpreters can never be
        // turned into a safe prefix rule (`command *`, `exec *`, `python *`).
        if noAlwaysAllowCommands.contains(base) || isVersionedInterpreter(base) { return nil }
        // Any shell invocation (`bash script.sh`, `sh -c …`) would yield a
        // `bash *` rule that also matches `bash -c …`.
        if shellCommandNames.contains(base) { return nil }

        switch base {
        case "sudo", "doas":
            let idx = skipOptionsAndValues(current, valueOptions: sudoValueOptions)
            guard idx < current.count else { return nil }
            wrappers.append(raw)
            current = Array(current[idx...])

        case "env":
            var idx = 1
            while idx < current.count {
                let token = current[idx]
                if token == "--" { idx += 1; break }
                if token.hasPrefix("-") {
                    idx += envValueOptions.contains(token) ? 2 : 1
                    continue
                }
                if isAssignmentToken(token) { idx += 1; continue }
                break
            }
            guard idx < current.count else { return nil }
            wrappers.append(raw)
            current = Array(current[idx...])

        case "xargs":
            let idx = skipOptionsAndValues(current, valueOptions: xargsValueOptions)
            guard idx < current.count else { return nil }
            wrappers.append(raw)
            current = Array(current[idx...])

        case "nohup":
            var idx = 1
            if idx < current.count && current[idx] == "--" { idx += 1 }
            while idx < current.count && current[idx].hasPrefix("-") { idx += 1 }
            guard idx < current.count else { return nil }
            wrappers.append(raw)
            current = Array(current[idx...])

        case "timeout":
            var idx = skipOptionsAndValues(current, valueOptions: timeoutValueOptions)
            // Skip the duration argument.
            guard idx < current.count else { return nil }
            idx += 1
            guard idx < current.count else { return nil }
            wrappers.append(raw)
            current = Array(current[idx...])

        case "nice":
            let idx = skipOptionsAndValues(current, valueOptions: niceValueOptions)
            guard idx < current.count else { return nil }
            wrappers.append(raw)
            current = Array(current[idx...])

        case "time":
            var idx = 1
            while idx < current.count && current[idx].hasPrefix("-") { idx += 1 }
            guard idx < current.count else { return nil }
            wrappers.append(raw)
            current = Array(current[idx...])

        default:
            break stripLoop
        }
    }

    guard !current.isEmpty else { return nil }
    return (wrappers, current)
}

/// §6.4 high-risk prefixes; unknown means safe to always-allow.
private func isHighRiskCommand(_ tokens: [String]) -> Bool {
    guard let first = tokens.first else { return true }
    let base = commandBasename(first).lowercased()

    if base == "systemctl" {
        var idx = 1
        while idx < tokens.count {
            let token = tokens[idx]
            if token == "--" { idx += 1; break }
            if token.hasPrefix("-") {
                idx += systemctlValueOptions.contains(token) ? 2 : 1
                continue
            }
            break
        }
        guard idx < tokens.count else { return true }
        let sub = tokens[idx].lowercased()
        if sub == "status" || sub == "show" || sub.hasPrefix("list-") || sub.hasPrefix("is-") {
            return false
        }
        return true
    }

    if highRiskCommands.contains(base) { return true }
    if base.hasPrefix("mkfs") { return true }
    return false
}

private let grantIdAlphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")

private func makeGrantId(now: Date) -> (id: String, ms: Double) {
    let ms = (now.timeIntervalSince1970 * 1000).rounded(.down)
    let stamp = Int64(ms)
    let suffix = String((0..<6).map { _ in grantIdAlphabet[Int.random(in: 0..<36)] })
    return ("grant_\(stamp)_\(suffix)", ms)
}

private func regexOptions(for flags: String) -> NSRegularExpression.Options {
    var options: NSRegularExpression.Options = []
    for flag in flags {
        switch flag {
        case "i": options.insert(.caseInsensitive)
        case "m": options.insert(.anchorsMatchLines)
        case "s": options.insert(.dotMatchesLineSeparators)
        case "x": options.insert(.allowCommentsAndWhitespace)
        default: break
        }
    }
    return options
}

public enum PermissionGrants {
    private static let regexCache = RegexCache()

    // MARK: Pattern matching

    /// Appendix D §2.4 `patternMatches`:
    /// `*` matches everything, `/body/flags` is a case-sensitive regex,
    /// patterns without wildcards match exactly, otherwise glob matching
    /// (`*` → `.*`, `?` → `.`, trailing ` .*` becomes `( .*)?`, anchored).
    public static func patternMatches(_ pattern: String, _ text: String) -> Bool {
        if pattern.isEmpty { return false }
        if pattern == "*" { return true }
        if pattern.hasPrefix("host:") {
            return globOrRegexMatch(String(pattern.dropFirst("host:".count)), text)
        }
        return globOrRegexMatch(pattern, text)
    }

    /// Matching for a stored grant. Generated glob rules (including ones that
    /// begin with `/`, such as `/bin/ls *`) are never treated as regular
    /// expressions. Legacy grants (isRegex == nil) are inferred: a pattern
    /// containing whitespace is a generated command glob, otherwise the
    /// `/body/flags` form is a user regex.
    static func grantMatches(_ grant: PermissionGrant, _ value: String) -> Bool {
        guard let pattern = grant.commandPattern, !pattern.isEmpty else { return false }
        if pattern.hasPrefix("host:") { return false }
        if pattern == "*" { return false }
        let regex: Bool
        if let explicit = grant.isRegex {
            regex = explicit
        } else {
            // Legacy records: only the `/body/flags` form without whitespace
            // is a regex; generated globs (e.g. `/bin/ls *`, `systemctl status *`)
            // are always treated as globs.
            regex = looksLikeRegex(pattern)
        }
        if regex {
            return regexMatch(pattern: pattern, value: value)
        }
        return globMatch(pattern: pattern, value: value)
    }

    private static func regexMatch(pattern: String, value: String) -> Bool {
        guard pattern.count <= 512, pattern.hasPrefix("/"),
              let lastSlash = pattern.lastIndex(of: "/"), lastSlash > pattern.startIndex else { return false }
        let body = String(pattern[pattern.index(after: pattern.startIndex)..<lastSlash])
        let flags = String(pattern[pattern.index(after: lastSlash)...])
        if CommandBlocklist.isPotentiallyCatastrophic(body) { return false }
        guard let regex = regexCache.regex(body, options: regexOptions(for: flags)) else { return false }
        return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    private static func globMatch(pattern: String, value: String) -> Bool {
        if !pattern.contains("*") && !pattern.contains("?") {
            return value == pattern
        }
        // OpenCode Wildcard.match semantics (trailing " *" allows optional args).
        var escaped = ""
        for ch in pattern {
            switch ch {
            case ".", "+", "^", "$", "{", "}", "(", ")", "|", "[", "]", "\\":
                escaped.append("\\")
                escaped.append(ch)
            case "*":
                escaped += ".*"
            case "?":
                escaped += "."
            default:
                escaped.append(ch)
            }
        }
        if escaped.hasSuffix(" .*") {
            escaped = String(escaped.dropLast(3)) + "( .*)?"
        }
        guard let regex = regexCache.regex("^\(escaped)$", options: [.dotMatchesLineSeparators]) else { return false }
        let fullRange = NSRange(value.startIndex..., in: value)
        guard let match = regex.firstMatch(in: value, range: fullRange) else { return false }
        return match.range == fullRange
    }

    private static func globOrRegexMatch(_ pattern: String, _ value: String) -> Bool {
        if pattern.hasPrefix("/"), let lastSlash = pattern.lastIndex(of: "/"), lastSlash > pattern.startIndex {
            return regexMatch(pattern: pattern, value: value)
        }
        return globMatch(pattern: pattern, value: value)
    }

    // MARK: Matching grants

    private static func ruleMatchesHost(_ rule: PermissionGrant, hostId: String?) -> Bool {
        if let ruleHost = rule.hostId {
            guard !ruleHost.isEmpty else { return false }
            return hostId == ruleHost
        }
        return true
    }

    /// Whether this grant's pattern is a user regex rather than a glob.
    /// Only the `/body/flags` form with valid regex flags (`i m s x`) is a
    /// regex. Generated command globs always end in ` *` (or are a plain
    /// absolute path like `/bin/ls`), so they never satisfy the `/…/flags`
    /// shape: a generated rule starting with `/` is never mistaken for a regex.
    public static func looksLikeRegex(_ pattern: String) -> Bool {
        guard pattern.hasPrefix("/"), pattern.count >= 3 else { return false }
        guard let lastSlash = pattern.lastIndex(of: "/"), lastSlash > pattern.startIndex else { return false }
        let body = String(pattern[pattern.index(after: pattern.startIndex)..<lastSlash])
        let flags = String(pattern[pattern.index(after: lastSlash)...])
        guard !body.isEmpty, flags.allSatisfy({ "imsx".contains($0) }) else { return false }
        return true
    }

    /// Whether this capability + command + host is already allowed. Every
    /// grantable segment must be covered by a matching rule; command
    /// substitution or suspicious shell syntax never matches; no grantable
    /// segments at all is NOT enough (it must be approved, not auto-run).
    public static func isGranted(capabilityId: String, command: String?, hostId: String?,
                                 grants: [PermissionGrant]) -> Bool {
        guard !capabilityId.isEmpty else { return false }

        if let command {
            if ShellCommandSplitter.hasCommandSubstitution(command) { return false }
            if ShellCommandSplitter.hasSuspiciousSyntax(command) { return false }
            let segments = ShellCommandSplitter.grantableSegments(command)
            if segments.isEmpty { return false }

            let candidates = grants.filter {
                $0.capabilityId == capabilityId
                    && $0.hostId.map { !$0.isEmpty } ?? true
                    && ruleMatchesHost($0, hostId: hostId)
                    && $0.commandPattern != nil
            }
            if candidates.isEmpty { return false }
            for segment in segments {
                // Redirection could write arbitrary files (`echo x >> ~/.zshrc`):
                // no command rule covers a redirected segment.
                if ShellCommandSplitter.hasRedirection(segment) { return false }
                // Segments the grant generator refuses (keywords, launchers,
                // shells, …) are never covered by stored rules either, so old
                // `if *` / `command *` rules cannot bypass the checks.
                let tokens = CommandBlocklist.shellWords(segment)
                if tokens.isEmpty || unwrapCommand(tokens) == nil { return false }
                // A segment led by a control-flow keyword or grouping (`then …`,
                // `{ …`, `!…`) can never be covered — not even by an old
                // `if *` / `then *` rule stored before keywords were excluded.
                if let first = tokens.first, isShellKeywordToken(first) { return false }
                // Option-taking CLIs: a canonical rule (`git status *`) also
                // covers the same command written with leading options
                // (`git -C /repo status`).
                if hasUnsafeInvocation(tokens) { return false }
                let canonicalSegments = canonicalForms(tokens)
                let covered = candidates.contains { grant in
                    grantMatches(grant, segment)
                        || canonicalSegments.contains { grantMatches(grant, $0) }
                }
                if !covered { return false }
            }
            return true
        }

        return grants.contains {
            $0.capabilityId == capabilityId
                && ruleMatchesHost($0, hostId: hostId)
                && $0.commandPattern == nil
        }
    }

    /// Invocations that run arbitrary commands through options, so a prefix
    /// rule can never cover them: `git -c core.pager=…`, `--exec-path`,
    /// `--config-env`, `--upload-pack`.
    private static func hasUnsafeInvocation(_ tokens: [String]) -> Bool {
        guard let first = tokens.first else { return true }
        let base = commandBasename(first).lowercased()
        let rest = tokens.dropFirst()
        if base == "git" {
            for token in rest {
                if token == "-c" || (token.hasPrefix("-c") && !token.hasPrefix("--")) { return true }
                if token.hasPrefix("--exec-path") || token.hasPrefix("--config-env")
                    || token.hasPrefix("--upload-pack") || token.hasPrefix("--receive-pack") {
                    return true
                }
            }
        }
        if base == "ssh" || base == "scp" || base == "rsync" {
            // `-o ProxyCommand=…` / `-e …` run local commands.
            for token in rest where token == "-o" || token.hasPrefix("-o") {
                return true
            }
        }
        return false
    }

    /// Other spellings of the same segment that a generated rule may cover:
    /// wrapper assignments removed (`env FOO=1 ls` → `env ls`) and leading
    /// global options stripped (`git -C /repo status` → `git status`).
    private static func canonicalForms(_ tokens: [String]) -> [String] {
        var forms: [String] = []
        if let unwrapped = unwrapCommand(tokens) {
            let strippedInner = BashArity.stripLeadingGlobalOptions(unwrapped.inner)
            let joined = unwrapped.wrappers + strippedInner
            if joined.count != tokens.count {
                let text = joined.joined(separator: " ")
                if !forms.contains(text) { forms.append(text) }
            }
        }
        let top = BashArity.stripLeadingGlobalOptions(tokens)
        if top.count != tokens.count {
            let text = top.joined(separator: " ")
            if !forms.contains(text) { forms.append(text) }
        }
        return forms
    }

    // MARK: Always-allow patterns

    /// Computes the always-allow command patterns for a command, one per
    /// grantable segment, deduplicated. Returns [] when the command cannot be
    /// always-allowed (command substitution, high-risk prefix, unwrappable
    /// shell `-c`, …).
    public static func patterns(forCommand command: String) -> [String] {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        if ShellCommandSplitter.hasCommandSubstitution(trimmed) { return [] }
        if ShellCommandSplitter.hasSuspiciousSyntax(trimmed) { return [] }

        let segments = ShellCommandSplitter.grantableSegments(trimmed)
        if segments.isEmpty { return [] }

        var patterns: [String] = []
        var seen = Set<String>()

        for segment in segments {
            // A redirecting segment can write or read arbitrary files; never
            // give it an always-allow rule.
            if ShellCommandSplitter.hasRedirection(segment) { return [] }
            let tokens = CommandBlocklist.shellWords(segment)
            if tokens.isEmpty { continue }
            if hasUnsafeInvocation(tokens) { return [] }
            guard let unwrapped = unwrapCommand(tokens) else { return [] }
            if isHighRiskCommand(unwrapped.inner) { return [] }

            let innerBase = commandBasename(unwrapped.inner[0]).lowercased()
            if cwdCommands.contains(innerBase) { continue }

            let prefix = BashArity.prefix(unwrapped.inner)
            if prefix.isEmpty { continue }
            // Generated rules are command globs, never regular expressions.
            let pattern = (unwrapped.wrappers + prefix).joined(separator: " ") + " *"
            if seen.insert(pattern).inserted { patterns.append(pattern) }
        }

        return patterns
    }

    /// Whether the approval card may offer "Always allow": patterns exist and
    /// no blocklist rule (hard-deny or confirm) hits the command.
    public static func canAlwaysAllow(command: String, skipShellRules: Bool = false,
                                      disabled: Set<String> = [], userRules: [BlockRule] = []) -> Bool {
        guard !patterns(forCommand: command).isEmpty else { return false }
        return CommandBlocklist.check(command, includeConfirm: true, skipShellRules: skipShellRules,
                                      disabled: disabled, userRules: userRules) == nil
    }

    // MARK: Creating grants

    /// Builds rules for an "Always allow" action. Command capabilities get one
    /// rule per pattern; non-command capabilities (command == nil) get one
    /// capability rule. Returns [] when the operation cannot be granted.
    public static func makeGrants(capabilityId: String, command: String?, hostId: String?,
                                  note: String? = nil, skipShellRules: Bool = false,
                                  disabled: Set<String> = [], userRules: [BlockRule] = [],
                                  now: Date = Date()) -> [PermissionGrant] {
        let capability = capabilityId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !capability.isEmpty else { return [] }

        let cleanHost: String? = hostId.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let cleanNote: String? = note.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(240))
        }

        if let command {
            guard canAlwaysAllow(command: command, skipShellRules: skipShellRules,
                                 disabled: disabled, userRules: userRules) else { return [] }
            let commandPatterns = patterns(forCommand: command)
            if commandPatterns.isEmpty { return [] }
            return commandPatterns.map { pattern in
                let (id, ms) = makeGrantId(now: now)
                return PermissionGrant(id: id, capabilityId: capability, hostId: cleanHost,
                                       commandPattern: pattern, createdAt: ms, note: cleanNote,
                                       isRegex: false)
            }
        }

        let (id, ms) = makeGrantId(now: now)
        return [PermissionGrant(id: id, capabilityId: capability, hostId: cleanHost,
                                commandPattern: nil, createdAt: ms, note: cleanNote)]
    }

    // MARK: Sanitising stored rules

    /// Cleans rules read from storage: trims capability id (dropping empty),
    /// truncates id to 64 chars or generates a missing one, trims
    /// command patterns (empty -> nil) and note (truncated to 240).
    public static func sanitize(_ grants: [PermissionGrant]) -> [PermissionGrant] {
        var result: [PermissionGrant] = []
        for var grant in grants {
            let capability = grant.capabilityId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !capability.isEmpty else { continue }
            grant.capabilityId = capability

            let id = grant.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty {
                grant.id = makeGrantId(now: Date()).id
            } else {
                grant.id = String(id.prefix(64))
            }

            if let pattern = grant.commandPattern {
                let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == "*" || trimmed == "host:*" || trimmed.hasPrefix("host:") {
                    // Catch-all / host-prefixed patterns never survive storage.
                    continue
                }
                grant.commandPattern = trimmed.isEmpty ? nil : trimmed
                if let stored = grant.commandPattern {
                    if grant.isRegex == true {
                        guard stored.count <= 512, CommandBlocklist.isUsablePattern(stored) else { continue }
                    } else if grant.isRegex == nil && looksLikeRegex(stored) {
                        // Legacy regex records: validate them against ReDoS too.
                        guard CommandBlocklist.isUsablePattern(stored) else { continue }
                    }
                }
            }

            if let host = grant.hostId {
                let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    // Explicitly empty / blank host (e.g. Netcatty `sessionPattern: "host:"`)
                    // is malformed: never widen it to every host.
                    continue
                }
                grant.hostId = trimmed
            }

            if let note = grant.note {
                let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
                grant.note = trimmed.isEmpty ? nil : String(trimmed.prefix(240))
            }

            result.append(grant)
        }
        return result
    }
}
