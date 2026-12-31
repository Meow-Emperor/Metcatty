import Foundation

import MetcattyCore

typealias Host = MetcattyCore.Host  // Foundation also exports `Host` (NSHost)

// Run with: swift run core-checks

func hostDecodesNetcattyShapeLeniently() throws {
    let json = """
    [{"id":"h1","label":"Web","hostname":"10.0.0.1","port":2222.0,"username":"root","tags":["a"],
      "os":"linux","protocol":"ssh","group":"/prod//web/","createdAt":1700000000000,
      "hostChain":{"hostIds":["j1"]},"unknownField":{"x":1}},
     {"id":"h2","hostname":"plug","protocol":"plugin:db","tags":[]}]
    """
    let hosts = try JSONDecoder().decode([Host].self, from: Data(json.utf8))
    check(hosts.count == 2)
    check(hosts[0].port == 2222)
    check(hosts[0].hostChain?.hostIds == ["j1"])
    check(hosts[0].addressSummary == "root@10.0.0.1:2222")
    check(hosts[1].protocol == nil)
    check(hosts[1].label == "plug")
}

func groupTree() {
    var a = Host(label: "a", hostname: "a"); a.group = "prod/web"
    var b = Host(label: "b", hostname: "b"); b.group = "prod/db"
    let c = Host(label: "c", hostname: "c")
    let tree = GroupTree.build(hosts: [a, b, c], customGroups: ["/staging/", "prod"])
    check(tree.map(\.name) == ["prod", "staging"])
    check(tree[0].hostCount == 2)
    check(tree[0].children.map(\.path) == ["prod/db", "prod/web"])
    check(GroupTree.contains(path: "prod", hostGroup: "prod/web"))
    check(!GroupTree.contains(path: "pro", hostGroup: "prod/web"))
}

func sessionOrder() {
    let all: (String) -> Bool = { _ in true }
    let tabs = ["a", "b", "c", "d"]
    check(SessionOrder.move(tabs, inGroup: all, from: [0], to: 3) == ["b", "c", "a", "d"])
    check(SessionOrder.move(tabs, inGroup: all, from: [3], to: 0) == ["d", "a", "b", "c"])
    check(SessionOrder.move(tabs, inGroup: all, from: [1], to: 4) == ["a", "c", "d", "b"])
    check(SessionOrder.move(tabs, inGroup: all, from: [1], to: 1) == tabs)
    check(SessionOrder.move(tabs, inGroup: all, from: [1], to: 2) == tabs)
    check(SessionOrder.move(tabs, inGroup: all, from: [0, 2], to: 4) == ["b", "d", "a", "c"])
    // Out-of-range offsets (list changed during the drag) leave the order alone.
    check(SessionOrder.move(tabs, inGroup: all, from: [4], to: 0) == tabs)
    check(SessionOrder.move(tabs, inGroup: all, from: [0], to: 5) == tabs)
    // Detached tabs ("X", "Y") keep their slots when attached ones move, and vice versa.
    let mixed = ["a", "X", "b", "Y", "c"]
    let attached: (String) -> Bool = { $0 == $0.lowercased() }
    check(SessionOrder.move(mixed, inGroup: attached, from: [2], to: 0) == ["c", "X", "a", "Y", "b"])
    check(SessionOrder.move(mixed, inGroup: { !attached($0) }, from: [0], to: 2) == ["a", "Y", "b", "X", "c"])

    check(SessionOrder.below("b", in: tabs) == ["c", "d"])
    check(SessionOrder.below("d", in: tabs).isEmpty)
    check(SessionOrder.below("z", in: tabs).isEmpty)
}

func splitMetrics() {
    func first(_ space: Double, _ fraction: Double? = nil, ideal: Double? = nil) -> Double {
        SplitMetrics.firstLength(available: space, fraction: fraction, idealSecond: ideal, minFirst: 300, minSecond: 300)
    }
    check(SplitMetrics.isStacked(width: 599, minFirst: 300, minSecond: 300))
    check(!SplitMetrics.isStacked(width: 600, minFirst: 300, minSecond: 300))
    check(first(1000) == 500)
    check(first(1000, ideal: 380) == 620)
    // The second part never starts with more than half.
    check(first(700, ideal: 380) == 350)
    check(first(1000, 0.4) == 400)
    // Dragging stops at the minimums.
    check(first(1000, 0.05) == 300)
    check(first(1000, 0.99) == 700)
    // Too small for both minimums: shrink instead of overflowing.
    check(first(400, 0.9) == 200)
    check(first(-5) == 0)

    // Terminal panes: share the space by weight, never more than there is.
    func panes(_ space: Double, _ weights: [Double]) -> [Double] {
        SplitMetrics.lengths(available: space, weights: weights, minimum: 80)
    }
    check(panes(900, [1, 1, 1]) == [300, 300, 300])
    check(panes(1000, [3, 1]) == [750, 250])
    check(panes(1000, [100, 1, 1]) == [840, 80, 80])
    check(panes(200, [5, 1, 1, 1]) == [50, 50, 50, 50])
    check(panes(1000, [1, 1, 1]).reduce(0, +) == 1000)
    check(panes(-5, [1, 1]) == [0, 0])
    check(panes(500, []).isEmpty)
    // A divider only changes its two neighbours and stops at the minimum.
    check(SplitMetrics.moveDivider(after: 0, to: 200, lengths: [300, 300, 300], minimum: 80) == [200, 400, 300])
    check(SplitMetrics.moveDivider(after: 1, to: 900, lengths: [300, 300, 300], minimum: 80) == [300, 520, 80])
    check(SplitMetrics.moveDivider(after: 0, to: 10, lengths: [50, 50], minimum: 80) == [50, 50])
    check(SplitMetrics.moveDivider(after: 2, to: 10, lengths: [300, 300, 300], minimum: 80) == [300, 300, 300])
}

func scpCommand() {
    let target = ScpCommand.Target(username: "me", hostname: "10.0.0.2", port: 2222, hostKeyTypes: ["ssh-ed25519"])
    let plain = ScpCommand.script(source: "/a/it's", recursive: true, target: target, path: "/b/c")
    check(plain.hasPrefix("exec sh -c '") && plain.contains("me@10.0.0.2:/b/c") && !plain.contains("-O"))
    check(plain.contains("HostKeyAlgorithms=ssh-ed25519") && plain.contains("2222"))
    // Paths the remote shell would change use the old protocol.
    check(ScpCommand.script(source: "/a", recursive: false, target: target, path: "/b/$x y").contains("O=-O"))
    var v6 = target
    v6.hostname = "fe80::1"
    check(ScpCommand.script(source: "/a", recursive: false, target: v6, path: "/b").contains("me@[fe80::1]:/b"))

    let fp = String(repeating: "Ab+/", count: 10) + "xyz"
    let ask = "The authenticity of host 'h' can't be established.\nED25519 key fingerprint is SHA256:\(fp).\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "
    check(ScpCommand.prompt(in: ask) == .hostKey(fingerprint: fp))
    check(ScpCommand.prompt(in: "Are you sure you want to continue connecting (yes/no)? ") == .hostKey(fingerprint: nil))
    check(ScpCommand.prompt(in: "Warning: Permanently added 'h'\nme@h's password: ") == .password)
    check(ScpCommand.prompt(in: "(me@h) Password: ") == .password)
    check(ScpCommand.prompt(in: "Enter passphrase for key '/k': ") == .passphrase)
    // Never answered with the saved password.
    check(ScpCommand.prompt(in: "New password: ") == .unknown("New password:"))
    check(ScpCommand.prompt(in: "Verification code: ") == .unknown("Verification code:"))
    check(ScpCommand.prompt(in: "me@h's password: \n") == nil && ScpCommand.prompt(in: "") == nil)

    let denied = "me@h: Permission denied (publickey,password).\nlost connection\n"
    check(ScpCommand.neverConnected(exitCode: 1, output: denied))
    check(ScpCommand.message(in: denied) == "me@h: Permission denied (publickey,password).")
    check(ScpCommand.message(in: "scp: dest open \"/b\": Permission denied\nscp: failed to upload file /a to /b\n") == "scp: dest open \"/b\": Permission denied")
    check(!ScpCommand.neverConnected(exitCode: 1, output: "scp: dest open \"/b\": Permission denied\n"))
}

func fileModes() {
    func file(_ source: UInt32, _ created: UInt32) -> UInt32 { FileMode.copied(source: source, created: created, isDirectory: false) }
    func dir(_ source: UInt32, _ created: UInt32) -> UInt32 { FileMode.copied(source: source, created: created, isDirectory: true) }
    check(file(0o755, 0o644) == 0o755)
    check(file(0o600, 0o644) == 0o600)
    check(file(0o400, 0o644) == 0o400)
    // The target's umask still applies.
    check(file(0o777, 0o644) == 0o755)
    check(file(0o755, 0o600) == 0o700)
    // setuid / setgid / sticky are not copied.
    check(file(0o4755, 0o644) == 0o755)
    check(dir(0o700, 0o755) == 0o700)
    check(dir(0o777, 0o755) == 0o755)
    // A read-only folder must stay writable for its content.
    check(dir(0o555, 0o755) == 0o755)
}

func safeStorageRoundTrip() throws {
    let s = ElectronSafeStorage(password: "secret-password")
    let blob = try s.encrypt(Data("hello 世界".utf8))
    check(blob.prefix(3) == Data("v10".utf8))
    try check(String(data: try s.decrypt(blob), encoding: .utf8) == "hello 世界")
}

func importEncryptedBackupWithFieldSecrets() throws {
    let storage = ElectronSafeStorage(password: "pw")
    let encPassword = "enc:v1:" + (try storage.encrypt(Data("p@ss".utf8))).base64EncodedString()
    let payload: [String: Any] = [
        "hosts": [["id": "h1", "label": "A", "hostname": "a.example", "username": "u", "tags": [], "os": "linux", "password": encPassword]],
        "keys": [["id": "k1", "label": "K", "type": "ED25519", "privateKey": "-----BEGIN OPENSSH PRIVATE KEY-----\nX\n-----END OPENSSH PRIVATE KEY-----", "source": "imported", "category": "key", "created": 1]],
        "identities": [["id": "i1", "label": "I", "username": "u", "authMethod": "password", "password": "plain", "created": 1]],
        "snippets": [["id": "s1", "label": "ls", "command": "ls -la"]],
        "customGroups": ["/x/y/"],
    ]
    let inner = try JSONSerialization.data(withJSONObject: payload)
    let record: [String: Any] = [
        "formatVersion": 1,
        "payloadEncoding": "safeStorage-v1",
        "payloadData": try storage.encrypt(inner).base64EncodedString(),
    ]
    let importer = NetcattyImporter(safeStorageProvider: { storage })
    let result = try importer.importData(try JSONSerialization.data(withJSONObject: record))
    check(result.snapshot.hosts.count == 1)
    check(result.snapshot.customGroups == ["x/y"])
    check(result.secrets[.hostPassword(hostId: "h1")] == "p@ss")
    check(result.secrets[.identityPassword(identityId: "i1")] == "plain")
    check(result.secrets[.keyPrivate(keyId: "k1")] != nil)
    check(result.warnings.isEmpty)
}

func importPlainPayloadDoesNotTouchKeychain() throws {
    let payload: [String: Any] = ["hosts": [["id": "h1", "hostname": "h", "password": "x"]]]
    var keychainRead = false
    let importer = NetcattyImporter(safeStorageProvider: { keychainRead = true; return nil })
    let result = try importer.importData(try JSONSerialization.data(withJSONObject: payload))
    check(result.secrets[.hostPassword(hostId: "h1")] == "x")
    check(!keychainRead)
}

@MainActor
func vaultStorePersistsWithoutSecrets() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let url = dir.appendingPathComponent("vault.json")
    let secrets = InMemorySecretStore()
    let store = VaultStore(fileURL: url, secrets: secrets)
    var h = Host(label: "A", hostname: "a"); h.group = "/g/"
    store.upsert(h, password: "topsecret")
    let text = try String(contentsOf: url, encoding: .utf8)
    check(!text.contains("topsecret"))
    check(secrets.get(.hostPassword(hostId: h.id)) == "topsecret")
    let reloaded = VaultStore(fileURL: url, secrets: secrets)
    check(reloaded.hosts.first?.group == "g")
    store.deleteHost(id: h.id)
    check(secrets.get(.hostPassword(hostId: h.id)) == nil)
}

@MainActor
func groupRenameAndDelete() {
    let store = VaultStore(fileURL: nil, secrets: InMemorySecretStore())
    var a = Host(label: "a", hostname: "a"); a.group = "prod/web"
    var b = Host(label: "b", hostname: "b"); b.group = "prod/web/edge"
    var c = Host(label: "c", hostname: "c"); c.group = "production"
    [a, b, c].forEach { store.upsert($0) }
    store.addGroup("prod/web/empty")

    store.renameGroup("prod/web", to: "live")
    check(store.host(id: a.id)?.group == "live")
    check(store.host(id: b.id)?.group == "live/edge")
    check(store.host(id: c.id)?.group == "production")   // prefix match must respect "/"
    check(store.groupTree.map(\.name).contains("live"))
    check(store.hostCount(inGroup: "live") == 2)

    let moved = store.deleteGroup("live/edge")
    check(moved == 1)
    check(store.host(id: b.id)?.group == "live")
    check(store.deleteGroup("live") == 2)
    check(store.host(id: a.id)?.group == nil)
    check(!store.groupTree.map(\.name).contains("live"))
}

// MARK: - Port forwarding

func portForwardingRuleDecodesNetcattyShape() throws {
    let json = """
    [{"id":"r1","label":"","type":"local","localPort":8080.0,"bindAddress":"","remoteHost":"db.internal",
      "remotePort":"3306","hostId":"h1","autoStart":true,"status":"active","error":"boom","createdAt":1700000000000},
     {"id":"r2","label":"Proxy","type":"dynamic","localPort":1080,"bindAddress":"0.0.0.0","hostId":"h1",
      "autoStart":true,"autoReconnect":false,"status":"inactive","createdAt":1},
     {"id":"r3","type":"remote","localPort":9000,"remotePort":3000,"createdAt":2,"lastUsedAt":3,"order":2},
     {"id":"r4","type":"weird","localPort":"x"}]
    """
    let rules = try JSONDecoder().decode([PortForwardingRule].self, from: Data(json.utf8))
    check(rules.count == 4)
    check(rules[0].localPort == 8080)
    check(rules[0].remotePort == 3306)
    check(rules[0].bindAddress == "127.0.0.1")
    check(rules[0].effectiveAutoReconnect)            // defaults to autoStart
    check(rules[0].displayLabel == "Local:8080 -> db.internal:3306")
    check(rules[1].type == .dynamic && rules[1].bindAddress == "0.0.0.0")
    check(!rules[1].effectiveAutoReconnect)           // explicit false wins
    check(rules[1].displayLabel == "Proxy")
    check(rules[2].type == .remote && rules[2].effectiveRemoteHost == "127.0.0.1")
    check(rules[2].lastUsedAt == 3 && rules[2].order == 2)
    check(rules[2].displayLabel == "Remote:9000 -> :3000")
    check(rules[3].type == .local && rules[3].localPort == 0)
    // Runtime status / error are never written back.
    let encoded = String(decoding: try JSONEncoder().encode(rules[0]), as: UTF8.self)
    check(!encoded.contains("status") && !encoded.contains("boom"))
    var dyn = PortForwardingRule(type: .dynamic, localPort: 1080)
    check(dyn.displayLabel == "SOCKS:1080")
    dyn.label = "  "
    check(dyn.displayLabel == "SOCKS:1080")
    check(rules[0].matches(search: "DB.INT") && rules[0].matches(search: "3306") && !rules[0].matches(search: "zzz"))
}

func portForwardingRuleValidation() {
    var r = PortForwardingRule(type: .local, localPort: 8080, remoteHost: "db", remotePort: 5432, hostId: "h")
    check(r.validate().isEmpty)
    r.localPort = 0
    check(r.validate().count == 1)
    r.localPort = 70000
    check(r.validate().count == 1)
    r.localPort = 8080
    r.hostId = nil
    check(r.validate().count == 1)
    r.hostId = "h"
    r.remoteHost = " "
    r.remotePort = nil
    check(r.validate().count == 2)
    r.type = .dynamic
    check(r.validate().isEmpty)                       // dynamic needs no target
    r.type = .remote
    r.remoteHost = "127.0.0.1"; r.remotePort = 65535
    check(r.validate().isEmpty)
}

@MainActor
func portForwardingVaultCrudAndImport() throws {
    let store = VaultStore(fileURL: nil, secrets: InMemorySecretStore())
    let r = PortForwardingRule(label: "MySQL", type: .local, localPort: 3307, remoteHost: "127.0.0.1", remotePort: 3306, hostId: "h1")
    store.upsert(r)
    check(store.portForwardingRules.count == 1)
    var edited = r; edited.localPort = 3308
    store.upsert(edited)
    check(store.portForwardingRules.count == 1 && store.rule(id: r.id)?.localPort == 3308)
    let copy = store.duplicateRule(id: r.id)
    check(copy?.label == "MySQL (Copy)" && copy?.id != r.id)
    check(store.portForwardingRules.count == 2 && store.portForwardingRules[1].id == copy?.id)
    store.markRuleUsed(id: r.id)
    check(store.rule(id: r.id)?.lastUsedAt != nil)
    // Deleting a host keeps its rules.
    store.upsert(Host(id: "h1", label: "x", hostname: "x"))
    store.deleteHost(id: "h1")
    check(store.portForwardingRules.count == 2)
    store.deleteRule(id: copy!.id)
    check(store.portForwardingRules.map(\.id) == [r.id])

    // Netcatty payload import merges rules by id.
    let payload: [String: Any] = [
        "hosts": [[String: Any]](),
        "portForwardingRules": [
            ["id": r.id, "label": "Imported", "type": "local", "localPort": 1111, "bindAddress": "127.0.0.1",
             "remoteHost": "a", "remotePort": 1, "hostId": "h1", "status": "active", "createdAt": 1],
            ["id": "new", "label": "SOCKS", "type": "dynamic", "localPort": 1080, "bindAddress": "127.0.0.1", "createdAt": 1],
        ],
    ]
    let result = try NetcattyImporter(safeStorageProvider: { nil }).importData(try JSONSerialization.data(withJSONObject: payload))
    check(result.snapshot.portForwardingRules.count == 2)
    let summary = store.merge(result)
    check(summary.portForwardingRules == 2)
    check(store.portForwardingRules.count == 2)
    check(store.rule(id: r.id)?.label == "Imported" && store.rule(id: r.id)?.localPort == 1111)
    check(store.rule(id: "new")?.type == .dynamic)

    // Snapshots without the key (older vault.json) still decode.
    let old = try JSONDecoder().decode(VaultSnapshot.self, from: Data(#"{"version":1,"hosts":[]}"#.utf8))
    check(old.portForwardingRules.isEmpty)
}

func socks5HandshakeIPv4AndLeftover() {
    var h = SOCKS5Handshake()
    // Greeting split across two packets.
    var out = h.feed([0x05])
    check(out.event == .needMore && out.reply.isEmpty)
    out = h.feed([0x02, 0x02, 0x00])
    check(out.reply == [0x05, 0x00] && out.event == .needMore)
    // CONNECT 10.0.0.5:443 followed by early application bytes.
    out = h.feed([0x05, 0x01, 0x00, 0x01, 10, 0, 0, 5, 0x01, 0xBB, 0x16, 0x03])
    check(out.reply.isEmpty)
    check(out.event == .connect(host: "10.0.0.5", port: 443, addressType: .ipv4, leftover: [0x16, 0x03]))
    check(h.isFinished)
    check(SOCKS5Handshake.successReply == [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
    check(SOCKS5Handshake.connectionRefusedReply.prefix(2) == [5, 5])
}

func socks5HandshakeDomainIPv6AndErrors() {
    // Greeting + domain request in one packet.
    var h = SOCKS5Handshake()
    let domain = Array("example.com".utf8)
    var out = h.feed([0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, UInt8(domain.count)] + domain + [0x00, 0x50])
    check(out.reply == [0x05, 0x00])
    check(out.event == .connect(host: "example.com", port: 80, addressType: .domain, leftover: []))

    // IPv6 ::1 port 22
    h = SOCKS5Handshake()
    _ = h.feed([0x05, 0x01, 0x00])
    out = h.feed([0x05, 0x01, 0x00, 0x04] + [UInt8](repeating: 0, count: 15) + [1, 0x00, 0x16])
    check(out.event == .connect(host: "0:0:0:0:0:0:0:1", port: 22, addressType: .ipv6, leftover: []))

    // No acceptable auth method → 05 FF.
    h = SOCKS5Handshake()
    out = h.feed([0x05, 0x01, 0x02])
    check(out.reply == [0x05, 0xFF])
    if case .fail = out.event {} else { check(false) }

    // BIND command → reply 0x07.
    h = SOCKS5Handshake()
    out = h.feed([0x05, 0x01, 0x00, 0x05, 0x02, 0x00, 0x01, 1, 2, 3, 4, 0, 80])
    check(out.reply == [0x05, 0x00] + SOCKS5Handshake.failureReply(0x07))
    if case .fail = out.event {} else { check(false) }

    // Unknown ATYP → reply 0x08.
    h = SOCKS5Handshake()
    _ = h.feed([0x05, 0x01, 0x00])
    out = h.feed([0x05, 0x01, 0x00, 0x09, 0, 0])
    check(out.reply == SOCKS5Handshake.failureReply(0x08))

    // SOCKS4 / garbage → fail without reply.
    h = SOCKS5Handshake()
    out = h.feed([0x04, 0x01, 0x00, 0x50])
    check(out.reply.isEmpty)
    if case .fail = out.event {} else { check(false) }

    // Oversized handshake is rejected.
    h = SOCKS5Handshake()
    _ = h.feed([0x05, 0x01, 0x00])
    out = h.feed([0x05, 0x01, 0x00, 0x03, 0xFF] + [UInt8](repeating: 0x61, count: 1100))
    if case .fail = out.event {} else { check(false) }
}

func totpRFC6238Vectors() {
    // RFC 6238 appendix B, SHA1 secret "12345678901234567890".
    let uri = "otpauth://totp/Test:me?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8&issuer=Test"
    guard let cfg = TOTPConfig(uri: uri) else { check(false); return }
    check(cfg.digits == 8 && cfg.period == 30 && cfg.algorithm == .sha1)
    check(TOTP.code(cfg, at: Date(timeIntervalSince1970: 59)) == "94287082")
    check(TOTP.code(cfg, at: Date(timeIntervalSince1970: 1111111109)) == "07081804")
    check(TOTP.code(cfg, at: Date(timeIntervalSince1970: 20000000000)) == "65353130")
    let bare = TOTPConfig(uri: "gezd gnbv gy3t qojq gezd gnbv gy3t qojq")
    check(bare?.secret == cfg.secret && bare?.digits == 6)
    check(TOTPConfig(uri: "otpauth://hotp/x?secret=GEZDGNBVGY3TQOJQ") == nil)
    check(TOTP.isTotpPrompt("Verification code: "))
    check(TOTP.isTotpPrompt("[MFA auth]: "))
    check(TOTP.isTotpPrompt("Enter your one-time password: "))
    check(!TOTP.isTotpPrompt("Password: "))
    check(!TOTP.isTotpPrompt("Send SMS code? [y/n]"))
    check(TOTP.isTotpPrompt("Dynamic key:", extraPattern: "^Dynamic key"))
}

func keywordHighlighting() {
    let h = KeywordHighlighter(rules: KeywordHighlightRule.defaults)
    let out = String(decoding: h.process(Array("build failed: error 1\r\n".utf8)[...]), as: UTF8.self)
    check(out.contains("\u{1b}[38;2;248;113;113mfailed\u{1b}[39m"))
    check(out.contains("\u{1b}[38;2;248;113;113merror\u{1b}[39m"))
    // Already colored by the program → untouched.
    let colored = "\u{1b}[31merror\u{1b}[0m ok"
    let out2 = String(decoding: h.process(Array(colored.utf8)[...]), as: UTF8.self)
    check(out2.hasPrefix("\u{1b}[31merror\u{1b}[0m "))
    check(out2.hasSuffix("\u{1b}[38;2;52;211;153mok\u{1b}[39m"))
    // Alternate screen is skipped.
    let alt = String(decoding: h.process(Array("\u{1b}[?1049herror\u{1b}[?1049l".utf8)[...]), as: UTF8.self)
    check(alt == "\u{1b}[?1049herror\u{1b}[?1049l")
    // OSC title is not highlighted; split UTF-8 survives chunking.
    let osc = String(decoding: h.process(Array("\u{1b}]0;error\u{07}".utf8)[...]), as: UTF8.self)
    check(osc == "\u{1b}]0;error\u{07}")
    let bytes = Array("完成 done".utf8)
    let a = h.process(bytes[0..<2]), b = h.process(bytes[2...])
    check(String(decoding: a + b, as: UTF8.self).hasPrefix("完成 "))
    check(KeywordHighlighter.incompleteSuffixLength([0xE5, 0xAE]) == 2)
    check(KeywordHighlighter.incompleteSuffixLength(Array("a".utf8)) == 0)
}

func charsetConversion() {
    let gbk = TerminalCharset.convert(Array("中文".utf8), from: "UTF-8", to: "GBK")
    check(gbk == [0xD6, 0xD0, 0xCE, 0xC4])
    guard let s = IconvStream(from: "GBK", to: "UTF-8") else { check(false); return }
    let part1 = s.convert([0xD6, 0xD0, 0xCE][...])
    let part2 = s.convert([0xC4, 0x41][...])
    check(String(decoding: part1 + part2, as: UTF8.self) == "中文A")
    check(IconvStream(from: "NOPE-XYZ", to: "UTF-8") == nil)
    check(TerminalCharset.isUTF8(nil) && TerminalCharset.isUTF8("utf8") && !TerminalCharset.isUTF8("GBK"))
}

func quickConnectParsing() {
    check(QuickConnectTarget.parse("root@10.0.0.1") == .init(username: "root", hostname: "10.0.0.1"))
    check(QuickConnectTarget.parse("root@example.com:2222") == .init(username: "root", hostname: "example.com", port: 2222))
    check(QuickConnectTarget.parse("ssh -p 2200 admin@db.local") == .init(username: "admin", hostname: "db.local", port: 2200))
    check(QuickConnectTarget.parse("ssh://me@host.io:23") == .init(username: "me", hostname: "host.io", port: 23))
    check(QuickConnectTarget.parse("u@[fe80::1]:22") == .init(username: "u", hostname: "fe80::1", port: 22))
    check(QuickConnectTarget.parse("fe80::1") == .init(hostname: "fe80::1"))
    check(QuickConnectTarget.parse("host:99999") == nil)
    check(QuickConnectTarget.parse("two words") == nil)
    check(QuickConnectTarget.parse("ssh -X host") == nil)
    check(QuickConnectTarget.looksLikeAddress("a@b"))
    check(!QuickConnectTarget.looksLikeAddress("prod"))
}

func connectionLogLifecycle() {
    MainActor.assumeIsolated {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("metcatty-log-\(UUID().uuidString).json")
        let store = ConnectionLogStore(fileURL: url)
        let id = store.begin(hostId: "h", hostLabel: "Web", address: "root@web:22", protocolName: "SSH")
        store.event(id, "Connecting…")
        store.connected(id)
        check(store.entries.first?.outcome == .connected)
        store.closed(id, message: "bye")
        store.failed(id, message: "late") // failed after closed still records the failure
        check(store.entries.first?.events == ["Connecting…"])
        store.save()
        let reloaded = ConnectionLogStore(fileURL: url)
        check(reloaded.entries.count == 1 && reloaded.entries[0].hostLabel == "Web")
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Session logs

/// Captures a `stop` result across the writer's serial queue.
final class SessionLogStopBox: @unchecked Sendable {
    var result: Result<URL, Error>?
}

struct SessionLogTestError: Error {}

/// Synchronously waits for a writer to finish.
func finishSessionLog(_ writer: SessionLogWriter) throws -> URL {
    let box = SessionLogStopBox()
    let semaphore = DispatchSemaphore(value: 0)
    writer.stop { result in
        box.result = result
        semaphore.signal()
    }
    semaphore.wait()
    guard let result = box.result else { throw SessionLogTestError() }
    return try result.get()
}

/// Fresh sub-directory under the system temporary directory.
func sessionLogDirectory(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("metcatty-sessionlog-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func readLog(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

/// Compares the file at `url` with `expected` without the `try`-in-autoclosure
/// restriction of `check`.
func checkLog(_ url: URL, _ expected: String, _ line: UInt = #line) throws {
    let actual = try readLog(url)
    if actual != expected {
        failures += 1
        print("  ✘ \(currentTest) — log mismatch at line \(line): \(actual.debugDescription) != \(expected.debugDescription)")
    }
}

func fixedDate(
    _ year: Int, _ month: Int, _ day: Int,
    _ hour: Int, _ minute: Int, _ second: Int, _ millisecond: Int = 0
) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    var components = DateComponents()
    components.year = year; components.month = month; components.day = day
    components.hour = hour; components.minute = minute; components.second = second
    components.nanosecond = millisecond * 1_000_000
    return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
}

func sessionLogNaming() throws {
    // safePathSegment: separators, control characters, dots, reserved names.
    check(SessionLogNaming.safePathSegment("prod/web:db*1", fallback: "x") == "prod_web_db_1")
    check(SessionLogNaming.safePathSegment("Web Server") == "Web Server")
    check(SessionLogNaming.safePathSegment("..") == "unknown")
    check(SessionLogNaming.safePathSegment("") == "unknown")
    check(SessionLogNaming.safePathSegment("  ") == "unknown")
    check(SessionLogNaming.safePathSegment("logs...") == "logs___")
    check(SessionLogNaming.safePathSegment("CON", fallback: "x") == "CON_")
    check(SessionLogNaming.safePathSegment("com1.txt", fallback: "x") == "com1.txt_")
    check(SessionLogNaming.safePathSegment("bad\u{7}name", fallback: "x") == "bad_name")

    let date = fixedDate(2024, 1, 2, 3, 4, 5, 678)
    check(SessionLogNaming.localISOString(date) == "2024-01-02T03-04-05")
    check(SessionLogNaming.logTimestamp(date) == "2024-01-02 03:04:05.678")
    check(SessionLogNaming.timestampedLine("echo hi", timestamp: date) == "[2024-01-02 03:04:05.678] echo hi")
    check(SessionLogNaming.timestampedLine("", timestamp: date) == "")

    check(SessionLogNaming.defaultFileName(sessionName: "Web Server", date: date, format: .txt)
        == "Web Server_2024-01-02T03-04-05.txt")
    check(SessionLogNaming.defaultFileName(sessionName: "a/b", date: date, format: .raw)
        == "a_b_2024-01-02T03-04-05.log")
    check(SessionLogFormat.allCases.map(\.fileExtension) == ["txt", "log", "html"])

    // Extension completion is case-insensitive.
    let plain = URL(fileURLWithPath: "/tmp/log")
    check(SessionLogNaming.normalizedURL(plain, format: .txt).path == "/tmp/log.txt")
    check(SessionLogNaming.normalizedURL(plain, format: .raw).path == "/tmp/log.log")
    check(SessionLogNaming.normalizedURL(plain, format: .html).path == "/tmp/log.html")
    check(SessionLogNaming.normalizedURL(URL(fileURLWithPath: "/tmp/a.TXT"), format: .txt).path == "/tmp/a.TXT")
}

func sessionLogRendererBasics() throws {
    // `\r` overwrites: a progress bar keeps only its last state.
    let progress = TerminalTextRenderer()
    progress.feed("10%\r20%\r100%\n")
    check(progress.plainText() == "100%")

    // Backspace moves the cursor, it does not delete.
    let backspace = TerminalTextRenderer()
    backspace.feed("abc\u{8}\u{8}X\n")
    check(backspace.plainText() == "aXc")

    // EL 0 (`ESC[K`) truncates from the cursor.
    let erase = TerminalTextRenderer()
    erase.feed("abcdef\u{1B}[3G\u{1B}[K\n")
    check(erase.plainText() == "ab")

    // SGR styles are stripped from txt but rendered as spans in HTML.
    let styled = TerminalTextRenderer()
    styled.feed("\u{1B}[1;31mred\u{1B}[0m plain\n")
    check(styled.plainText() == "red plain")
    let styledHtml = styled.htmlContent()
    check(styledHtml.contains("<span style=\"color: var(--ansi-1, #cd3131); font-weight: 700\">red</span>"))
    check(styledHtml.contains(" plain"))

    // Truecolor and 256-color become CSS variables with hex fallbacks.
    let rgb = TerminalTextRenderer()
    rgb.feed("\u{1B}[38;2;18;52;86mX\u{1B}[0m\n")
    check(rgb.htmlContent().contains("var(--term-custom-123456, #123456)"))
    check(SessionLogHTML.wrap(htmlContent: rgb.htmlContent(), hostLabel: "h", startTime: Date())
        .contains("--term-custom-123456"))

    let ansi256 = TerminalTextRenderer()
    ansi256.feed("\u{1B}[38;5;196mX\u{1B}[0m\n")
    check(ansi256.htmlContent().contains("var(--term-custom-ff0000, #ff0000)"))

    // Alternate screen: vim/less/htop paint is dropped, shell history is kept.
    let alternate = TerminalTextRenderer()
    alternate.feed("before\n")
    alternate.feed("\u{1B}[?1049h")
    alternate.feed("TUI junk\r\n~ tilde rows\n")
    check(alternate.alternateScreenActive)
    alternate.feed("\u{1B}[?1049l")
    check(!alternate.alternateScreenActive)
    alternate.feed("after\n")
    let alternateText = alternate.plainText()
    check(!alternateText.contains("TUI junk"))
    check(!alternateText.contains("tilde"))
    check(alternateText.contains("before") && alternateText.contains("after"))

    // OSC (window title) never leaks into the log.
    let osc = TerminalTextRenderer()
    osc.feed("\u{1B}]0;my title\u{7}prompt$ \n")
    check(osc.plainText() == "prompt$")

    // CJK/emoji are two columns wide.
    let wide = TerminalTextRenderer()
    wide.feed("你好")
    check(wide.cursorColumn == 4)
    // Overwriting either half of a wide glyph removes it; the next glyph is intact.
    wide.feed("\u{1B}[1Gx\n")
    check(!wide.plainText().contains("你"))
    check(wide.plainText().hasSuffix("好"))
    let emoji = TerminalTextRenderer()
    emoji.feed("🙂\n")
    check(emoji.cursorColumn == 0 && emoji.plainText() == "🙂")

    // RIS resets styles and keeps what was already logged.
    let ris = TerminalTextRenderer()
    ris.feed("\u{1B}[;H\u{1B}[2Jold\n\u{1B}[31mred\u{1B}cnew\n")
    let risText = ris.plainText()
    check(risText.contains("new"))
    check(!ris.alternateScreenActive)

    // `clear` (ED2) keeps the history already logged and appends the new screen.
    let cleared = TerminalTextRenderer()
    cleared.feed("first\nsecond\n\u{1B}[H\u{1B}[2Jprompt$ ")
    let clearedText = cleared.plainText()
    check(clearedText.contains("first") && clearedText.contains("second"))
    check(clearedText.hasSuffix("prompt$"))

    // `ESC[2K` clears the whole current line.
    let wholeLine = TerminalTextRenderer()
    wholeLine.feed("keep\nremove me\u{1B}[2K\n")
    check(wholeLine.plainText() == "keep")

    // Remote output cannot inject markup into the HTML log.
    let markup = TerminalTextRenderer()
    markup.feed("<b>&</b>\n")
    let markupHtml = markup.htmlContent()
    check(markupHtml == "&lt;b&gt;&amp;&lt;/b&gt;")
    check(!markupHtml.contains("<b>"))

    // Cursor addressing + erase display 1 (everything above the cursor row).
    let addressed = TerminalTextRenderer()
    addressed.feed("aaa\nbbb\nccc\u{1B}[2;2H\u{1B}[1J")
    let addressedText = addressed.plainText()
    check(!addressedText.contains("aaa"))
    check(addressedText.contains("  b") && addressedText.hasSuffix("ccc"))
}

func sessionLogInitialLineDetection() throws {
    // Prompt at the cursor.
    let prompt = SessionLogInitialLine.detect(.init(
        rows: [.init(text: "user@host:~$ ")], cursorX: 13, cursorY: 0
    ))
    check(prompt == "user@host:~$ ")

    // Alternate screen: nothing to seed.
    check(SessionLogInitialLine.detect(.init(
        rows: [.init(text: "user@host:~$ ")], cursorX: 13, cursorY: 0, isAlternate: true
    )) == "")

    // Command already typed: the nearest prompt row wins.
    check(SessionLogInitialLine.detect(.init(
        rows: [.init(text: "user@host:~$ "), .init(text: "ls -la")],
        cursorX: 6, cursorY: 1
    )) == "user@host:~$ ")

    // Wrapped logical line is joined before matching.
    check(SessionLogInitialLine.detect(.init(
        rows: [.init(text: "user@host:~$ a-very-long"), .init(text: "command", isWrapped: true)],
        cursorX: 7, cursorY: 1
    )) == "user@host:~$ a-very-longcommand")

    // Windows cmd prompt.
    check(SessionLogInitialLine.detect(.init(
        rows: [.init(text: "C:\\Users\\me>")], cursorX: 13, cursorY: 0
    )) == "C:\\Users\\me>")

    // No prompt at all: falls back to the cursor's logical prefix.
    check(SessionLogInitialLine.detect(.init(
        rows: [.init(text: "plain output")], cursorX: 5, cursorY: 0
    )) == "plain")
}

func sessionLogWriterFormats() throws {
    let directory = try sessionLogDirectory("formats")
    defer { try? FileManager.default.removeItem(at: directory) }

    // raw: bytes are kept verbatim, escape sequences included.
    let rawURL = directory.appendingPathComponent("raw.log")
    let rawWriter = try SessionLogWriter(
        fileURL: rawURL, format: .raw, hostLabel: "test", timestampsEnabled: false
    )
    rawWriter.append("abc\u{1B}[31mdef\r\n")
    let finishedRaw = try finishSessionLog(rawWriter)
    check(finishedRaw == rawURL)
    try checkLog(rawURL, "abc\u{1B}[31mdef\r\n")

    // txt: rendered screen text, no escape sequences.
    let txtURL = directory.appendingPathComponent("plain.txt")
    let txtWriter = try SessionLogWriter(
        fileURL: txtURL, format: .txt, hostLabel: "test", timestampsEnabled: false
    )
    txtWriter.append("one\r\ntwo\n")
    txtWriter.append("progress\rprogress done\n")
    _ = try finishSessionLog(txtWriter)
    try checkLog(txtURL, "one\ntwo\nprogress done")

    // html: full document with styled spans.
    let htmlURL = directory.appendingPathComponent("styled.html")
    let htmlWriter = try SessionLogWriter(
        fileURL: htmlURL, format: .html, hostLabel: "web-1", timestampsEnabled: false
    )
    htmlWriter.append("\u{1B}[32mok\u{1B}[0m done\n")
    _ = try finishSessionLog(htmlWriter)
    let html = try readLog(htmlURL)
    check(html.hasPrefix("<!DOCTYPE html>"))
    check(html.contains("Host: web-1"))
    check(html.contains("color: var(--ansi-2, #0dbc79)\">ok</span>"))
    check(!html.contains("\u{1B}"))

    // Repeated stop is safe and reports the same file.
    let stoppedAgain = try finishSessionLog(htmlWriter)
    check(stoppedAgain == htmlURL)
    check(htmlWriter.lastError == nil)

    // Initial prompt line: a leading `\r` must not overwrite it.
    let seededURL = directory.appendingPathComponent("seeded.txt")
    let seeded = try SessionLogWriter(
        fileURL: seededURL, format: .txt, hostLabel: "test", timestampsEnabled: false,
        initialLine: "user@host:~$ "
    )
    seeded.append("\rls\n")
    _ = try finishSessionLog(seeded)
    // Trailing blanks are trimmed per line (Netcatty `replace(/[ \t]+$/g, "")`).
    let seededText = try readLog(seededURL)
    check(seededText == "user@host:~$\nls")

    // A log started inside vim seeds the alternate-screen guard: nothing is written.
    let vimURL = directory.appendingPathComponent("vim.txt")
    let vim = try SessionLogWriter(
        fileURL: vimURL, format: .txt, hostLabel: "test", timestampsEnabled: false,
        alternateScreenActive: true
    )
    check(vim.alternateScreenActive)
    vim.append("~ tilde rows\r\nstatus line\n")
    _ = try finishSessionLog(vim)
    let vimText = try readLog(vimURL)
    check(!vimText.contains("tilde") && vimText.isEmpty)
}

func sessionLogWriterFlushing() throws {
    let directory = try sessionLogDirectory("flushing")
    defer { try? FileManager.default.removeItem(at: directory) }

    // The periodic timer writes the snapshot without waiting for `stop`.
    let url = directory.appendingPathComponent("timer.txt")
    let writer = try SessionLogWriter(
        fileURL: url, format: .txt, hostLabel: "test", timestampsEnabled: false
    )
    writer.append("tick\n")
    let deadline = Date().addingTimeInterval(5)
    var flushed = ""
    while Date() < deadline {
        flushed = (try? readLog(url)) ?? ""
        if flushed.contains("tick") { break }
        Thread.sleep(forTimeInterval: 0.05)
    }
    check(flushed.contains("tick"))
    _ = try finishSessionLog(writer)

    // Exceeding 64 KB flushes immediately on the appending thread.
    let bigURL = directory.appendingPathComponent("big.log")
    let bigWriter = try SessionLogWriter(
        fileURL: bigURL, format: .raw, hostLabel: "test", timestampsEnabled: false
    )
    let line = String(repeating: "x", count: 1024) + "\n"
    for _ in 0..<70 { bigWriter.append(line) }
    let bigDeadline = Date().addingTimeInterval(5)
    var bigSize = 0
    while Date() < bigDeadline {
        bigSize = (try? Data(contentsOf: bigURL).count) ?? 0
        if bigSize > 0 { break }
        Thread.sleep(forTimeInterval: 0.02)
    }
    check(bigSize >= 64 * 1024)
    _ = try finishSessionLog(bigWriter)
    let finalSize = (try? Data(contentsOf: bigURL).count) ?? 0
    check(finalSize == 70 * line.utf8.count)
}

func sessionLogWriterTimestamps() throws {
    let directory = try sessionLogDirectory("timestamps")
    defer { try? FileManager.default.removeItem(at: directory) }

    let date = fixedDate(2024, 1, 2, 3, 4, 5, 678)
    let url = directory.appendingPathComponent("stamped.txt")
    let writer = try SessionLogWriter(
        fileURL: url, format: .txt, hostLabel: "test", startTime: date,
        timestampsEnabled: true, now: { date }
    )
    writer.append("echo hi\n")
    _ = try finishSessionLog(writer)
    let stamped = try readLog(url)
    check(stamped == "[2024-01-02 03:04:05.678] echo hi")

    // html lines get the same prefix, inside the document body.
    let htmlURL = directory.appendingPathComponent("stamped.html")
    let htmlWriter = try SessionLogWriter(
        fileURL: htmlURL, format: .html, hostLabel: "test", startTime: date,
        timestampsEnabled: true, now: { date }
    )
    htmlWriter.append("echo hi\n")
    _ = try finishSessionLog(htmlWriter)
    let stampedHtml = try readLog(htmlURL)
    check(stampedHtml.contains("[2024-01-02 03:04:05.678] echo hi"))

    // raw never gets timestamps.
    let rawURL = directory.appendingPathComponent("stamped.log")
    let rawWriter = try SessionLogWriter(
        fileURL: rawURL, format: .raw, hostLabel: "test", startTime: date,
        timestampsEnabled: true, now: { date }
    )
    rawWriter.append("echo hi\n")
    _ = try finishSessionLog(rawWriter)
    let rawStamped = try readLog(rawURL)
    check(rawStamped == "echo hi\n")
}

/// The app feeds decoded transport bytes to the log; a chunk boundary inside a
/// multi-byte character must not produce replacement characters. Also replays
/// the manual acceptance scenario (`echo hello; printf 'a\rb\n'`).
func sessionLogTextChunking() throws {
    // A 3-byte character split across two chunks, plus an emoji split twice.
    var chunker = SessionLogTextChunker()
    let text = "你e\u{1F600}"
    let bytes = Array(text.utf8)
    check(bytes.count == 3 + 1 + 4)
    check(chunker.consume(Array(bytes[0..<1])) == "")
    check(chunker.pending.count == 1)
    check(chunker.consume(Array(bytes[1..<4])) == "你e")
    check(chunker.pending.isEmpty)
    check(chunker.consume(Array(bytes[4..<6])) == "")
    check(chunker.pending.count == 2)
    let rest = chunker.consume(Array(bytes[6...]))
    check(chunker.pending.isEmpty)
    // The emoji's remaining bytes complete it (its first half was pending).
    check(rest == "\u{1F600}")
    // Nothing is lost across the boundary.
    var whole = SessionLogTextChunker()
    var joined = ""
    for byte in bytes { joined += whole.consume([byte]) }
    joined += whole.flush()
    check(joined == text)

    // Plain ASCII passes through unchanged.
    var ascii = SessionLogTextChunker()
    check(ascii.consume(Array("hello\n".utf8)) == "hello\n")
    check(ascii.pending.isEmpty)
    check(ascii.flush() == "")

    // A dangling lead byte is emitted by `flush`, not swallowed.
    var dangling = SessionLogTextChunker()
    let broken = Array("x".utf8) + [0xE4, 0xBD]
    check(dangling.consume(broken) == "x")
    check(dangling.pending.count == 2)
    check(!dangling.flush().isEmpty)
    check(dangling.pending.isEmpty)

    // Acceptance scenario: `echo hello; printf 'a\rb\n'` on a txt log. The
    // chunker splits the echo deliberately in the middle of "hello".
    let directory = try sessionLogDirectory("acceptance")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("acceptance.txt")
    let writer = try SessionLogWriter(fileURL: url, format: .txt, hostLabel: "local")
    var stream = SessionLogTextChunker()
    let typed = Array("user@host:~$ echo hello\r\n".utf8)
    writer.append(stream.consume(Array(typed[0..<20])))
    writer.append(stream.consume(Array(typed[20...])))
    writer.append(stream.consume(Array("hello\r\n".utf8)))
    writer.append(stream.consume(Array("user@host:~$ printf 'a\\rb\\n'\r\n".utf8)))
    writer.append(stream.consume(Array("a\rb\n".utf8)))
    let tail = stream.flush()
    if !tail.isEmpty { writer.append(tail) }
    _ = try finishSessionLog(writer)

    let log = try readLog(url)
    let lines = log.components(separatedBy: "\n")
    check(log.contains("hello"))
    check(lines.contains("b"))
    check(!lines.contains("a"))
    check(!log.contains("\u{FFFD}"))
}

/// `yes | head -200000`-sized output: everything ends up in the file, and the
/// throttled snapshot keeps the total cost roughly linear.
func sessionLogWriterLargeOutput() throws {
    let directory = try sessionLogDirectory("large")
    defer { try? FileManager.default.removeItem(at: directory) }

    let lineCount = 200_000
    let chunk = String(repeating: "y\r\n", count: 1024) // ~3 KB, like a PTY read
    for format in [SessionLogFormat.txt, .raw] {
        let url = directory.appendingPathComponent("yes.\(format.fileExtension)")
        let writer = try SessionLogWriter(fileURL: url, format: format, hostLabel: "local")
        let started = Date()
        var appendTime: TimeInterval = 0
        for _ in 0..<(lineCount / 1024) {
            let t = Date()
            writer.append(chunk)
            appendTime += Date().timeIntervalSince(t)
        }
        let remainder = lineCount % 1024
        writer.append(String(repeating: "y\r\n", count: remainder))
        _ = try finishSessionLog(writer)
        let elapsed = Date().timeIntervalSince(started)
        print("    \(format.rawValue): \(lineCount) lines in \(String(format: "%.2f", elapsed))s "
            + "(append on caller: \(String(format: "%.3f", appendTime))s)")
        // `append` only enqueues: the caller (the main thread in the app) never waits.
        check(appendTime < 0.5)
        check(elapsed < 20)
        let data = try Data(contentsOf: url)
        if format == .raw {
            check(data.count == lineCount * 3)
        } else {
            let text = String(decoding: data, as: UTF8.self)
            check(text.split(separator: "\n", omittingEmptySubsequences: false).count == lineCount)
        }
    }
}

/// `flush` brings a running txt/html log up to date on disk (used before
/// Open / Open With…), and a later `stop` still finalises the same file.
func sessionLogWriterExplicitFlush() throws {
    let directory = try sessionLogDirectory("flush")
    defer { try? FileManager.default.removeItem(at: directory) }

    for format in [SessionLogFormat.txt, .html, .raw] {
        let url = directory.appendingPathComponent("flush.\(format.fileExtension)")
        let writer = try SessionLogWriter(fileURL: url, format: format, hostLabel: "h")
        writer.append("first\n")
        let box = SessionLogStopBox()
        let semaphore = DispatchSemaphore(value: 0)
        writer.flush { result in
            box.result = result
            semaphore.signal()
        }
        check(semaphore.wait(timeout: .now() + 5) == .success)
        if case .success(let flushedURL)? = box.result { check(flushedURL == url) } else { check(false) }
        // Visible immediately, without waiting for the 500 ms timer.
        let early = try readLog(url)
        check(early.contains("first"))

        writer.append("second\n")
        _ = try finishSessionLog(writer)
        let final = try readLog(url)
        check(final.contains("first") && final.contains("second"))

        // Flushing a stopped writer is harmless.
        let after = DispatchSemaphore(value: 0)
        writer.flush { _ in after.signal() }
        check(after.wait(timeout: .now() + 5) == .success)
        try checkLog(url, final)
    }
}

// MARK: - Minimal runner

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var currentTest = ""

func check(_ condition: @autoclosure () throws -> Bool, _ file: StaticString = #fileID, _ line: UInt = #line) rethrows {
    if try !condition() {
        failures += 1
        print("  ✘ \(currentTest) — check failed at \(file):\(line)")
    }
}

@MainActor
func run(_ name: String, _ body: () throws -> Void) {
    currentTest = name
    let before = failures
    do { try body() } catch {
        failures += 1
        print("  ✘ \(name) threw \(error)")
    }
    print(failures == before ? "✔ \(name)" : "✘ \(name)")
}

await MainActor.run {
    run("hostDecodesNetcattyShapeLeniently", hostDecodesNetcattyShapeLeniently)
    run("groupTree", groupTree)
    run("sessionOrder", sessionOrder)
    run("scpCommand", scpCommand)
    run("fileModes", fileModes)
    run("splitMetrics", splitMetrics)
    run("safeStorageRoundTrip", safeStorageRoundTrip)
    run("importEncryptedBackupWithFieldSecrets", importEncryptedBackupWithFieldSecrets)
    run("importPlainPayloadDoesNotTouchKeychain", importPlainPayloadDoesNotTouchKeychain)
    run("vaultStorePersistsWithoutSecrets", vaultStorePersistsWithoutSecrets)
    run("groupRenameAndDelete", groupRenameAndDelete)
    run("portForwardingRuleDecodesNetcattyShape", portForwardingRuleDecodesNetcattyShape)
    run("portForwardingRuleValidation", portForwardingRuleValidation)
    run("portForwardingVaultCrudAndImport", portForwardingVaultCrudAndImport)
    run("socks5HandshakeIPv4AndLeftover", socks5HandshakeIPv4AndLeftover)
    run("socks5HandshakeDomainIPv6AndErrors", socks5HandshakeDomainIPv6AndErrors)
    run("totpRFC6238Vectors", totpRFC6238Vectors)
    run("keywordHighlighting", keywordHighlighting)
    run("charsetConversion", charsetConversion)
    run("quickConnectParsing", quickConnectParsing)
    run("connectionLogLifecycle", connectionLogLifecycle)
    run("sessionLogNaming", sessionLogNaming)
    run("sessionLogRendererBasics", sessionLogRendererBasics)
    run("sessionLogInitialLineDetection", sessionLogInitialLineDetection)
    run("sessionLogWriterFormats", sessionLogWriterFormats)
    run("sessionLogWriterFlushing", sessionLogWriterFlushing)
    run("sessionLogWriterTimestamps", sessionLogWriterTimestamps)
    run("sessionLogTextChunking", sessionLogTextChunking)
    run("sessionLogWriterLargeOutput", sessionLogWriterLargeOutput)
    run("sessionLogWriterExplicitFlush", sessionLogWriterExplicitFlush)
    // AI (Catty Agent)
    run("aiDecodeStandardToolCall", aiDecodeStandardToolCall)
    run("aiDecodeToolCallMissingType", aiDecodeToolCallMissingType)
    run("aiDecodeToolCallMissingId", aiDecodeToolCallMissingId)
    run("aiDecodeToolCallObjectArguments", aiDecodeToolCallObjectArguments)
    run("aiDecodeToolCallMissingArguments", aiDecodeToolCallMissingArguments)
    run("aiDecodeContentArray", aiDecodeContentArray)
    run("aiDecodeContentMissingOrNull", aiDecodeContentMissingOrNull)
    run("aiDecodeRoleMissing", aiDecodeRoleMissing)
    run("aiReasoningContentRoundTrip", aiReasoningContentRoundTrip)
    run("aiAssistantWithoutToolCallsNeverEncodesNull", aiAssistantWithoutToolCallsNeverEncodesNull)
    run("aiResponseStandardAndFinishReason", aiResponseStandardAndFinishReason)
    run("aiResponseErrorBody", aiResponseErrorBody)
    run("aiResponseUndecodable", aiResponseUndecodable)
    run("aiCancellationIsNotAnError", aiCancellationIsNotAnError)
    run("aiReasoningReplayRule", aiReasoningReplayRule)
    run("aiHistoryRepair", aiHistoryRepair)
    runAIWireChecks()
    runAIExecChecks()
    runMarkdownChecks()
    runAIChatChecks()
    runAIPermissionChecks()
    runAIContextChecks()
    runAIStage5Checks()
    runUpdateChecks()
}
await runAIAsyncChecks()
await runAIChatAsyncChecks()
await aiApprovalTimeoutChecks()
// Interactive zsh / bash on a pseudo-terminal (stage 3 execution protocol).
if CommandLine.arguments.contains("--pty") {
    runAIPTYChecks()
}
// End-to-end run against scripts/ai-fake-endpoint.py (scripts/ai-e2e.sh).
if let flag = CommandLine.arguments.firstIndex(of: "--e2e"), flag + 1 < CommandLine.arguments.count {
    await runAIEndToEnd(base: CommandLine.arguments[flag + 1])
}
print(failures == 0 ? "All checks passed." : "\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)
