// Metcatty — GPL-3.0-or-later.
// Host editor (Netcatty HostDetailsPanel): connection, proxy, authentication
// (keys, agent, certificate, MFA / TOTP), terminal appearance overrides and
// advanced options. Secrets go to the Keychain, never into vault.json.
import Combine
import MetcattyCore
import SwiftUI

private enum ProxyChoice: String, CaseIterable, Identifiable {
    case none, http, socks5, command
    var id: String { rawValue }
}

struct HostEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var host: Host
    @ViewState private var password: String
    @ViewState private var tagsText: String
    @ViewState private var envText: String
    @ViewState private var jumpIds: [String]
    @ViewState private var proxy: ProxyChoice
    @ViewState private var proxyHost: String
    @ViewState private var proxyPort: Int
    @ViewState private var proxyUser: String
    @ViewState private var proxyCommand: String
    @ViewState private var proxyPassword = ""
    @ViewState private var totpURI = ""
    @ViewState private var totpPreview = ""
    private let isNew: Bool
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(host: Host) {
        _host = State(initialValue: host)
        _password = State(initialValue: "")
        _tagsText = State(initialValue: host.tags.joined(separator: ", "))
        _envText = State(initialValue: (host.environmentVariables ?? []).map { "\($0.name)=\($0.value)" }.joined(separator: "\n"))
        _jumpIds = State(initialValue: host.hostChain?.hostIds ?? [])
        let p = host.proxyConfig
        _proxy = State(initialValue: p.map { ProxyChoice(rawValue: $0.type.rawValue) ?? .none } ?? .none)
        _proxyHost = State(initialValue: p?.host ?? "")
        _proxyPort = State(initialValue: p?.port ?? 1080)
        _proxyUser = State(initialValue: p?.username ?? "")
        _proxyCommand = State(initialValue: p?.command ?? "")
        isNew = host.hostname.isEmpty || host.id.hasPrefix("quick-")
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                generalSection
                if host.effectiveProtocol == .ssh {
                    connectionSection
                    proxySection
                    authSection
                    mfaSection
                    jumpSection
                }
                terminalSection
                if host.effectiveProtocol == .ssh { advancedSection }
                Section("Notes") {
                    TextEditor(text: Binding(get: { host.notes ?? "" }, set: { host.notes = $0.isEmpty ? nil : $0 }))
                        .frame(height: 60)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if !isNew {
                    Button("Delete", role: .destructive) { model.vault.deleteHost(id: host.id); dismiss() }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(connect: false) }.disabled(!isValid)
                Button("Save & Connect") { save(connect: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
            .padding(12)
        }
        .screenFittingFrame(width: 560, height: 700)
        .onReceive(tick) { _ in updateTotpPreview() }
        .onAppear(perform: updateTotpPreview)
    }

    // MARK: Sections

    private var generalSection: some View {
        Section("General") {
            TextField("Label", text: $host.label, prompt: host.hostname.isEmpty ? Text("My Server") : Text(verbatim: host.hostname))
            Picker("Protocol", selection: Binding(get: { host.effectiveProtocol }, set: { host.protocol = $0 })) {
                Text("SSH").tag(HostProtocol.ssh)
                Text("Local Shell").tag(HostProtocol.local)
            }
            TextField("Group", text: Binding(get: { host.group ?? "" }, set: { host.group = $0.isEmpty ? nil : $0 }), prompt: Text("e.g. prod/web"))
            TextField("Tags", text: $tagsText, prompt: Text("comma separated"))
        }
    }

    private var connectionSection: some View {
        Section("Connection") {
            TextField("Hostname", text: $host.hostname, prompt: Text("192.168.1.10 or example.com"))
            TextField("Port", value: Binding(get: { host.port ?? 22 }, set: { host.port = $0 }), format: .number.grouping(.never))
            TextField("Username", text: $host.username, prompt: Text(NSUserName()))
        }
    }

    private var proxySection: some View {
        Section("Proxy") {
            Picker("Proxy", selection: $proxy) {
                Text("None").tag(ProxyChoice.none)
                Text("HTTP CONNECT").tag(ProxyChoice.http)
                Text("SOCKS5").tag(ProxyChoice.socks5)
                Text("Command (ProxyCommand)").tag(ProxyChoice.command)
            }
            switch proxy {
            case .none:
                EmptyView()
            case .command:
                TextField("Command", text: $proxyCommand, prompt: Text(verbatim: "nc -X connect -x proxy:8080 %h %p"))
                    .font(.body.monospaced())
                Text("%h and %p are replaced with the target host and port; the command's stdin/stdout carry the SSH connection.")
                    .font(.caption).foregroundStyle(.secondary)
            case .http, .socks5:
                TextField("Proxy Host", text: $proxyHost, prompt: Text(verbatim: "127.0.0.1"))
                TextField("Proxy Port", value: $proxyPort, format: .number.grouping(.never))
                TextField("Proxy Username", text: $proxyUser, prompt: Text("optional"))
                SecureField("Proxy Password", text: $proxyPassword,
                            prompt: hasSecret(.proxyPassword(hostId: host.id)) ? Text("•••••• (saved in Keychain)") : Text("optional"))
            }
        }
    }

    private var authSection: some View {
        Section("Authentication") {
            Picker("Method", selection: Binding(get: { host.authMethod ?? .auto }, set: { host.authMethod = $0 })) {
                Text("Auto (keys, then password)").tag(HostAuthMethod.auto)
                Text("Password").tag(HostAuthMethod.password)
                Text("Key").tag(HostAuthMethod.key)
                Text("Certificate").tag(HostAuthMethod.certificate)
            }
            if host.authMethod != .key && host.authMethod != .certificate {
                SecureField("Password", text: $password, prompt: hasSecret(.hostPassword(hostId: host.id)) ? Text("•••••• (saved in Keychain)") : Text("optional"))
            }
            if host.authMethod != .password {
                Picker("Key", selection: Binding(get: { host.identityFileId ?? "" }, set: { host.identityFileId = $0.isEmpty ? nil : $0 })) {
                    Text("None / default ~/.ssh keys").tag("")
                    ForEach(model.vault.keys) { key in
                        Text(verbatim: "\(key.label) (\(key.type.rawValue))\(key.certificate == nil ? "" : " + cert")").tag(key.id)
                    }
                }
            }
            Picker("Identity", selection: Binding(get: { host.identityId ?? "" }, set: { host.identityId = $0.isEmpty ? nil : $0 })) {
                Text("None").tag("")
                ForEach(model.vault.identities) { i in Text("\(i.label) (\(i.username))").tag(i.id) }
            }
            Toggle("Use SSH agent (SSH_AUTH_SOCK)", isOn: Binding(get: { host.useSshAgent ?? false }, set: { host.useSshAgent = $0 }))
            Toggle("Forward SSH agent to the server", isOn: Binding(get: { host.agentForwarding ?? false }, set: { host.agentForwarding = $0 }))
            if host.agentForwarding == true {
                Text("Agent forwarding is saved (Netcatty compatible) but not implemented in Metcatty yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var mfaSection: some View {
        Section {
            Toggle("Server uses MFA (try keyboard-interactive first)", isOn: Binding(get: { host.requiresMfa ?? false }, set: { host.requiresMfa = $0 }))
            SecureField("TOTP secret or otpauth:// URI", text: $totpURI,
                        prompt: hasSecret(.hostTotp(hostId: host.id)) ? Text("•••••• (saved in Keychain)") : Text("optional"))
            if !totpPreview.isEmpty {
                LabeledContent("Current code") {
                    HStack {
                        Text(totpPreview).font(.body.monospaced()).textSelection(.enabled)
                        if totpURI.isEmpty && hasSecret(.hostTotp(hostId: host.id)) {
                            Button("Remove", role: .destructive) {
                                model.vault.setHostSecret("", .hostTotp(hostId: host.id))
                                updateTotpPreview()
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } else if !totpURI.isEmpty {
                Text("Not a valid TOTP secret.").font(.caption).foregroundStyle(.red)
            }
            Toggle("Answer verification-code prompts automatically", isOn: Binding(
                get: { host.totp?.autoSubmit ?? true },
                set: { v in var t = host.totp ?? HostTotpConfig(); t.autoSubmit = v; host.totp = t }
            ))
            TextField("Extra prompt pattern (regex)", text: Binding(
                get: { host.totp?.promptPattern ?? "" },
                set: { v in var t = host.totp ?? HostTotpConfig(); t.promptPattern = v.isEmpty ? nil : v; host.totp = t }
            ), prompt: Text(verbatim: "^Dynamic code:"))
        } header: {
            Text("Two-Factor (TOTP)")
        } footer: {
            Text("When a keyboard-interactive prompt asks for a verification code, Metcatty fills in the code generated from this secret.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var jumpSection: some View {
        Section("Jump Hosts") {
            ForEach(Array(jumpIds.enumerated()), id: \.offset) { idx, id in
                HStack {
                    Text("\(idx + 1).").foregroundStyle(.secondary)
                    Text(model.vault.host(id: id)?.displayName ?? String(localized: "Missing host"))
                    Spacer()
                    Button(role: .destructive) { jumpIds.remove(at: idx) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            Menu("Add Jump Host") {
                ForEach(model.vault.hosts.filter { $0.id != host.id && $0.effectiveProtocol == .ssh && !jumpIds.contains($0.id) }) { h in
                    Button(h.displayName) { jumpIds.append(h.id) }
                }
            }
        }
    }

    private var terminalSection: some View {
        Section("Terminal") {
            if host.effectiveProtocol == .local {
                TextField("Shell", text: Binding(get: { host.localShell ?? "" }, set: { host.localShell = $0.isEmpty ? nil : $0 }), prompt: Text("/bin/zsh"))
                TextField("Start Directory", text: Binding(get: { host.localStartDir ?? "" }, set: { host.localStartDir = $0.isEmpty ? nil : $0 }), prompt: Text("~"))
            }
            TextField("Startup Command", text: Binding(get: { host.startupCommand ?? "" }, set: { host.startupCommand = $0.isEmpty ? nil : $0 }))
            Picker("Theme", selection: Binding(get: { host.theme ?? "" }, set: { host.theme = $0.isEmpty ? nil : $0 })) {
                Text("Default").tag("")
                ForEach(TerminalTheme.all) { t in Text(t.name).tag(t.id) }
            }
            Picker("Font", selection: Binding(get: { host.fontFamily ?? "" }, set: { host.fontFamily = $0.isEmpty ? nil : $0 })) {
                Text("Default").tag("")
                ForEach(AppSettings.monospacedFonts, id: \.self) { Text($0).tag($0) }
            }
            HStack {
                Toggle("Custom font size", isOn: Binding(get: { host.fontSize != nil }, set: { host.fontSize = $0 ? (host.fontSize ?? model.settings.fontSize) : nil }))
                if let size = host.fontSize {
                    Stepper("\(Int(size)) pt", value: Binding(get: { size }, set: { host.fontSize = $0 }), in: 8...32)
                }
            }
            if host.effectiveProtocol == .ssh {
                Picker("Character Encoding", selection: Binding(get: { host.charset ?? "" }, set: { host.charset = $0.isEmpty || $0 == "UTF-8" ? nil : $0 })) {
                    Text("Default (UTF-8)").tag("")
                    ForEach(TerminalCharset.common.dropFirst(), id: \.self) { Text($0).tag($0) }
                }
            }
        }
    }

    private var advancedSection: some View {
        Section("Advanced") {
            Picker("Keepalive", selection: Binding(get: { host.keepaliveInterval ?? -1 }, set: { host.keepaliveInterval = $0 < 0 ? nil : $0 })) {
                Text("Default (\(model.settings.keepaliveInterval == 0 ? String(localized: "off") : "\(model.settings.keepaliveInterval) s"))").tag(-1)
                Text("Off").tag(0)
                ForEach([10, 15, 30, 60, 120], id: \.self) { Text(verbatim: "\($0) s").tag($0) }
            }
            VStack(alignment: .leading) {
                Text("Environment Variables")
                TextEditor(text: $envText).font(.body.monospaced()).frame(height: 54)
            }
            Toggle("Legacy algorithms (old network devices)", isOn: Binding(get: { host.legacyAlgorithms ?? false }, set: { host.legacyAlgorithms = $0 }))
        }
    }

    // MARK: Helpers

    private func hasSecret(_ key: SecretKey) -> Bool { model.vault.secrets.get(key) != nil }

    private var isValid: Bool {
        guard host.effectiveProtocol == .ssh else { return true }
        guard !host.hostname.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch proxy {
        case .none: return true
        case .command: return !proxyCommand.trimmingCharacters(in: .whitespaces).isEmpty
        case .http, .socks5: return !proxyHost.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(proxyPort)
        }
    }

    private func updateTotpPreview() {
        let uri = totpURI.isEmpty ? (model.vault.secrets.get(.hostTotp(hostId: host.id)) ?? "") : totpURI
        if let cfg = TOTPConfig(uri: uri) {
            totpPreview = "\(TOTP.code(cfg))  ·  \(TOTP.remaining(cfg))s"
        } else {
            totpPreview = ""
        }
    }

    private func save(connect: Bool) {
        var h = host
        h.hostname = h.hostname.trimmingCharacters(in: .whitespaces)
        if h.label.isEmpty { h.label = h.effectiveProtocol == .local ? "Local Shell" : h.hostname }
        h.tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        h.hostChain = jumpIds.isEmpty ? nil : HostChainConfig(hostIds: jumpIds)
        let env = envText.split(separator: "\n").compactMap { line -> EnvVar? in
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return EnvVar(name: parts[0].trimmingCharacters(in: .whitespaces), value: parts[1])
        }
        h.environmentVariables = env.isEmpty ? nil : env
        switch proxy {
        case .none: h.proxyConfig = nil
        case .command: h.proxyConfig = ProxyConfig(type: .command, host: "", port: 0, command: proxyCommand.trimmingCharacters(in: .whitespaces))
        case .http, .socks5:
            h.proxyConfig = ProxyConfig(type: proxy == .http ? .http : .socks5, host: proxyHost.trimmingCharacters(in: .whitespaces),
                                        port: proxyPort, username: proxyUser.isEmpty ? nil : proxyUser)
        }
        if h.id.hasPrefix("quick-") { h.id = UUID().uuidString }
        model.vault.upsert(h, password: password.isEmpty ? nil : password)
        if !proxyPassword.isEmpty { model.vault.setHostSecret(proxyPassword, .proxyPassword(hostId: h.id)) }
        if proxy == .none || proxy == .command { model.vault.setHostSecret("", .proxyPassword(hostId: h.id)) }
        if !totpURI.isEmpty { model.vault.setHostSecret(totpURI.trimmingCharacters(in: .whitespacesAndNewlines), .hostTotp(hostId: h.id)) }
        dismiss()
        if connect { model.connect(h) }
    }
}
