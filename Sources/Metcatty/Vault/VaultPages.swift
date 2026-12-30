// Metcatty — GPL-3.0-or-later.
import Citadel
import Crypto
import MetcattyCore
import NIOSSH
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Keys

struct KeysView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var editing: KeyDraft?
    @ViewState private var selection: Set<String> = []

    var body: some View {
        Table(model.vault.keys, selection: $selection) {
            TableColumn("Label") { k in Label(k.label, systemImage: "key.fill") }
            TableColumn("Type") { k in Text(k.type.rawValue).foregroundStyle(.secondary) }.width(90)
            TableColumn("Public Key") { k in
                Text(k.publicKey ?? "—").font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
            TableColumn("Created") { k in
                Text(Date(timeIntervalSince1970: k.created / 1000).formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
            }.width(110)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let key = ids.first.flatMap(model.vault.key(id:)) {
                Button("Edit…") { editing = KeyDraft(existing: key, vault: model.vault) }
                Button("Copy Public Key") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(key.publicKey ?? "", forType: .string)
                }.disabled(key.publicKey == nil)
                Divider()
                Button("Delete", role: .destructive) { ids.forEach(model.vault.deleteKey(id:)) }
            }
        } primaryAction: { ids in
            if let key = ids.first.flatMap(model.vault.key(id:)) { editing = KeyDraft(existing: key, vault: model.vault) }
        }
        .overlay {
            if model.vault.keys.isEmpty {
                ContentUnavailableView("No Keys", systemImage: "key", description: Text("Generate a new ED25519 key or import an existing private key."))
            }
        }
        .navigationTitle("Keys")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Generate ED25519 Key") { editing = KeyDraft.generate() }
                    Button("Import Private Key…") { editing = KeyDraft() }
                } label: { Label("Add Key", systemImage: "plus") }
            }
        }
        .sheet(item: $editing) { draft in KeyEditor(draft: draft) }
    }
}

struct KeyDraft: Identifiable {
    var id = UUID().uuidString
    var label = ""
    var type: KeyType = .ed25519
    var privateKey = ""
    var publicKey = ""
    var passphrase = ""
    var certificate = ""
    var source = "imported"
    var isNew = true

    init() {}

    @MainActor
    init(existing key: SSHKey, vault: VaultStore) {
        id = key.id
        label = key.label
        type = key.type
        publicKey = key.publicKey ?? ""
        certificate = key.certificate ?? ""
        privateKey = vault.secrets.get(.keyPrivate(keyId: key.id)) ?? ""
        source = key.source
        isNew = false
    }

    static func generate() -> KeyDraft {
        var d = KeyDraft()
        let key = Curve25519.Signing.PrivateKey()
        d.label = "ed25519-\(Date().formatted(.iso8601.year().month().day()))"
        d.privateKey = key.makeSSHRepresentation(comment: "metcatty")
        d.publicKey = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: key).publicKey) + " metcatty"
        d.source = "generated"
        return d
    }
}

struct KeyEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState var draft: KeyDraft
    @ViewState private var error: String?
    @ViewState private var importing = false
    @ViewState private var importingCert = false
    @ViewState private var certMode = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Label", text: $draft.label)
                Picker("Type", selection: $draft.type) {
                    ForEach(KeyType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                VStack(alignment: .leading) {
                    HStack {
                        Text("Private Key")
                        Spacer()
                        Button("Choose File…") { importing = true }.controlSize(.small)
                    }
                    TextEditor(text: $draft.privateKey).font(.caption.monospaced()).frame(height: 130)
                }
                SecureField("Passphrase", text: $draft.passphrase, prompt: Text("only for encrypted keys"))
                VStack(alignment: .leading) {
                    Text("Public Key")
                    TextEditor(text: $draft.publicKey).font(.caption.monospaced()).frame(height: 50)
                }
                VStack(alignment: .leading) {
                    HStack {
                        Text("Certificate")
                        Spacer()
                        Button("Choose File…") { importingCert = true }.controlSize(.small)
                    }
                    TextEditor(text: $draft.certificate).font(.caption.monospaced()).frame(height: 50)
                    Text("Optional OpenSSH certificate (…-cert.pub) signed by your CA.").font(.caption).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("Private keys are stored in the macOS Keychain.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(draft.label.isEmpty || draft.privateKey.isEmpty)
            }
            .padding(12)
        }
        .screenFittingFrame(width: 520, height: 660)
        .onChange(of: importingCert) { if importingCert { certMode = true; importing = true; importingCert = false } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text]) { result in
            let isCert = certMode
            certMode = false
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if isCert {
                draft.certificate = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return
            }
            draft.privateKey = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if draft.label.isEmpty { draft.label = url.lastPathComponent }
            if let pub = try? String(contentsOf: url.appendingPathExtension("pub"), encoding: .utf8) { draft.publicKey = pub }
            if draft.certificate.isEmpty,
               let cert = try? String(contentsOf: url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "-cert.pub"), encoding: .utf8) {
                draft.certificate = cert.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            detectType()
        }
        .onChange(of: draft.privateKey) { detectType() }
    }

    private func detectType() {
        // OpenSSH, PEM, PKCS#8 and PuTTY .ppk keys.
        guard let name = SSHKeyParser.detectTypeName(draft.privateKey) else { return }
        switch name {
        case "ssh-rsa": draft.type = .rsa
        case "ssh-ed25519": draft.type = .ed25519
        default: if name.hasPrefix("ecdsa-") { draft.type = .ecdsa }
        }
    }

    private func save() {
        do {
            let parsed = try SSHKeyParser.parse(draft.privateKey, passphrase: draft.passphrase)
            if draft.publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft.publicKey = String(openSSHPublicKey: parsed.publicKey)
            }
        } catch {
            self.error = "Cannot parse key: \(error.localizedDescription)"
            return
        }
        var key = SSHKey(id: draft.id, label: draft.label, type: draft.type,
                         publicKey: draft.publicKey.trimmingCharacters(in: .whitespacesAndNewlines), source: draft.source)
        if let existing = model.vault.key(id: draft.id) { key.created = existing.created }
        let cert = draft.certificate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cert.isEmpty && !cert.contains("-cert-v01@openssh.com") {
            self.error = String(localized: "The certificate must be an OpenSSH certificate (…-cert-v01@openssh.com).")
            return
        }
        key.certificate = cert.isEmpty ? nil : cert
        model.vault.upsert(key, privateKey: draft.privateKey, passphrase: draft.passphrase.isEmpty ? nil : draft.passphrase)
        dismiss()
    }
}

// MARK: - Identities

struct IdentitiesView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var editing: Identity?
    @ViewState private var password = ""

    var body: some View {
        List {
            ForEach(model.vault.identities) { i in
                HStack {
                    Image(systemName: "person.crop.circle.fill").foregroundStyle(.tint)
                    VStack(alignment: .leading) {
                        Text(i.label.isEmpty ? i.username : i.label)
                        Text("\(i.username) · \(i.authMethod)\(i.keyId.flatMap(model.vault.key(id:)).map { " · \($0.label)" } ?? "")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { password = ""; editing = i }
            }
        }
        .overlay {
            if model.vault.identities.isEmpty {
                ContentUnavailableView("No Identities", systemImage: "person.crop.circle", description: Text("Identities bundle a username with a password or key and can be shared by many hosts."))
            }
        }
        .navigationTitle("Identities")
        .toolbar {
            Button { password = ""; editing = Identity(label: "", username: "") } label: { Label("Add", systemImage: "plus") }
        }
        .sheet(item: $editing) { identity in
            IdentityEditor(identity: identity)
        }
    }
}

private struct IdentityEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState var identity: Identity
    @ViewState private var password = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Label", text: $identity.label)
                TextField("Username", text: $identity.username)
                Picker("Auth", selection: $identity.authMethod) {
                    Text("Password").tag("password")
                    Text("Key").tag("key")
                }
                if identity.authMethod == "password" {
                    SecureField("Password", text: $password, prompt: Text("leave empty to keep"))
                } else {
                    Picker("Key", selection: Binding(get: { identity.keyId ?? "" }, set: { identity.keyId = $0.isEmpty ? nil : $0 })) {
                        Text("None").tag("")
                        ForEach(model.vault.keys) { Text($0.label).tag($0.id) }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.vault.upsert(identity, password: password.isEmpty ? nil : password)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(identity.username.isEmpty)
            }
            .padding(12)
        }
        .frame(width: 420, height: 300)
    }
}

// MARK: - Snippets

struct SnippetsView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var editing: Snippet?
    @ViewState private var search = ""

    var body: some View {
        let q = search.lowercased()
        let snippets = model.vault.snippets.filter { q.isEmpty || $0.label.lowercased().contains(q) || $0.command.lowercased().contains(q) }
        List {
            ForEach(snippets) { s in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(s.label).fontWeight(.medium)
                        Text(s.command).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                    }
                    Spacer()
                    Button { model.sendSnippet(s) } label: { Label("Run", systemImage: "play.fill") }
                        .help("Send to the active terminal")
                        .disabled(model.activeSession == nil)
                }
                .padding(.vertical, 2)
                .contextMenu {
                    Button("Run in Active Terminal") { model.sendSnippet(s) }
                    Button("Edit…") { editing = s }
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(s.command, forType: .string)
                    }
                    Divider()
                    Button("Delete", role: .destructive) { model.vault.deleteSnippet(id: s.id) }
                }
                .onTapGesture(count: 2) { editing = s }
            }
        }
        .overlay {
            if model.vault.snippets.isEmpty {
                ContentUnavailableView("No Snippets", systemImage: "chevron.left.forwardslash.chevron.right", description: Text("Save frequently used commands and send them to any terminal."))
            }
        }
        .searchable(text: $search, placement: .toolbar)
        .navigationTitle("Snippets")
        .toolbar {
            Button { editing = Snippet(label: "", command: "") } label: { Label("Add", systemImage: "plus") }
        }
        .sheet(item: $editing) { s in SnippetEditor(snippet: s) }
    }
}

private struct SnippetEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState var snippet: Snippet

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Label", text: $snippet.label)
                VStack(alignment: .leading) {
                    Text("Command")
                    TextEditor(text: $snippet.command).font(.body.monospaced()).frame(height: 150)
                }
                Toggle("Paste only (don't press Enter)", isOn: Binding(get: { snippet.noAutoRun ?? false }, set: { snippet.noAutoRun = $0 }))
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { model.vault.upsert(snippet); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(snippet.label.isEmpty || snippet.command.isEmpty)
            }
            .padding(12)
        }
        .frame(width: 480, height: 380)
    }
}

// MARK: - Known hosts

struct KnownHostsView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var selection: Set<String> = []

    var body: some View {
        Table(model.vault.knownHosts, selection: $selection) {
            TableColumn("Host") { k in Text("\(k.hostname):\(k.port)") }
            TableColumn("Type") { k in Text(k.keyType).foregroundStyle(.secondary) }.width(160)
            TableColumn("Fingerprint") { k in
                Text(k.fingerprint.map { "SHA256:\($0)" } ?? k.publicKey).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            Button("Remove", role: .destructive) { ids.forEach(model.vault.deleteKnownHost(id:)) }
        }
        .overlay {
            if model.vault.knownHosts.isEmpty {
                ContentUnavailableView("No Known Hosts", systemImage: "checkmark.shield", description: Text("Host keys you trust are remembered here."))
            }
        }
        .navigationTitle("Known Hosts")
    }
}

// MARK: - Import

struct ImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var result: String?
    @ViewState private var choosing = false
    private let latest = NetcattyImporter.latestLocalBackup()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Import from Netcatty", systemImage: "square.and.arrow.down").font(.title3.weight(.semibold))
            Text("Imports hosts, keys, identities, snippets, group defaults and known hosts. Passwords and private keys are moved into the macOS Keychain.")
                .foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    if let latest {
                        Text("Latest local Netcatty backup:").font(.callout)
                        Text(latest.lastPathComponent).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Text("macOS will ask to allow access to “netcatty Safe Storage” in your Keychain to decrypt it.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Import Latest Backup") { result = model.importNetcatty(from: latest) }
                    } else {
                        Text("No local Netcatty backup found.").foregroundStyle(.secondary)
                    }
                    Divider()
                    Button("Choose File…") { choosing = true }
                    Text("Accepts a Netcatty vault backup (vault-backup-*.json) or a plain SyncPayload JSON export.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            if let result {
                ScrollView { Text(result).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 120)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { r in
            guard case .success(let url) = r else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            result = model.importNetcatty(from: url)
        }
    }
}
