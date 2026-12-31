// Metcatty — GPL-3.0-or-later.
// "Copy to Session/Host": sends files from an SFTP pane to another machine
// (replaces typing scp). Between two servers, scp runs on the source server
// and the data goes straight to the target (ScpSender). When the source can't
// reach or log in to the target, and for files of this Mac, the shared
// TransferQueue streams the data over SFTP.
import AppKit
import Foundation
import MetcattyCore
import SwiftUI

/// Files waiting for the user to confirm the destination folder.
struct SendRequest: Identifiable {
    let id = UUID()
    let entries: [FileEntry]
    let host: Host
    /// Destination folders to offer; the first one is pre-filled.
    let folders: [String]
    /// The files are on a server, which can send them itself.
    let fromServer: Bool
}

private struct SendFolderMissing: LocalizedError {
    let path: String
    var errorDescription: String? { String(localized: "The destination folder “\(path)” does not exist.") }
}

@MainActor
private enum SendHistory {
    /// Last destination folder per host id (this run only).
    static var folders: [String: String] = [:]
}

extension AppModel {
    // MARK: Menu

    /// Submenu entries: connected SSH sessions, then the vault's SSH hosts.
    /// The machine shown in `pane` is left out. Empty when there is no target.
    func sendMenu(for entries: [FileEntry], in pane: FilePaneModel, pick: @escaping (SendRequest) -> Void) -> [FileMenuItem] {
        let sourceId = pane.host?.id
        let sourceFolder = pane.isLocal ? nil : pane.path
        func item(_ host: Host, cwd: String?) -> FileMenuItem {
            let title = "\(host.displayName)  \(host.addressSummary)" + (cwd.map { "  —  \($0)" } ?? "")
            return .item(title) { [weak self] in
                let marks = (self?.vault.host(id: host.id) ?? host).sftpBookmarks ?? []
                var seen: Set<String> = []
                let folders = ([cwd, SendHistory.folders[host.id], "~", sourceFolder] + marks.map(\.path))
                    .compactMap { $0 }
                    .filter { !$0.isEmpty && seen.insert($0).inserted }
                pick(SendRequest(entries: entries, host: host, folders: folders, fromServer: !pane.isLocal))
            }
        }

        var menu: [FileMenuItem] = []
        var seen: Set<String> = []
        for session in connectedSSHSessions where session.host.id != sourceId {
            let cwd = session.workingDirectory
            // Several terminals in the same folder of a host are one target.
            guard seen.insert(session.host.id + "\n" + (cwd ?? "")).inserted else { continue }
            if menu.isEmpty { menu.append(.header(String(localized: "Open Sessions"))) }
            menu.append(item(session.host, cwd: cwd))
        }
        let hosts = vault.hosts.filter { $0.effectiveProtocol == .ssh && $0.id != sourceId }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        if !hosts.isEmpty {
            menu.append(.header(String(localized: "Hosts")))
            menu += hosts.map { item($0, cwd: nil) }
        }
        return menu
    }

    private var connectedSSHSessions: [SSHSession] {
        tabs.flatMap(\.sessions).compactMap { $0 as? SSHSession }
            .filter { $0.status == .connected && $0.connection?.client.isConnected == true }
    }

    // MARK: Transfer

    /// Copies `entries` of `pane` into `folder` on `host`. Connection problems
    /// are reported in the pane, or on `retried` (the failed queue row).
    func send(_ entries: [FileEntry], from pane: FilePaneModel, to host: Host, folder: String, retrying retried: TransferItem? = nil) {
        guard let source = pane.backend, !entries.isEmpty else { return }
        let sourceId = pane.host?.id
        if let retried { retried.state = .queued } else { pane.busy = String(localized: "Connecting to \(host.displayName)…") }
        Task {
            do {
                let target = try await openSendBackend(host)
                let dir: String
                do { dir = try await Self.resolveSendFolder(folder, on: target) } catch { await target.close(); throw error }
                SendHistory.folders[host.id] = dir
                if let retried { transfers.remove(retried) }
                var remaining = entries.count
                let items = transfers.enqueue(entries, from: source, to: dir, on: target,
                                              targetName: host.displayName, keepMode: true,
                                              scp: scpSender(from: source, to: host)) {
                    remaining -= 1
                    if remaining == 0 { Task { await target.close() } }
                }
                // The target is closed after the batch, so a retry connects again.
                for (item, entry) in zip(items, entries) {
                    setRetry(of: item, entry: entry, from: pane, sourceId: sourceId, to: host, folder: dir)
                }
            } catch {
                let message = SSHSession.describe(error)
                if let retried { retried.state = .failed(message) } else { pane.error = "\(host.displayName): \(message)"; NSSound.beep() }
            }
            if retried == nil { pane.busy = nil }
        }
    }

    /// nil when the files are on this Mac. Call after connecting to `host`:
    /// that is what makes its host key known.
    private func scpSender(from source: any FileBackend, to host: Host) -> ScpSender? {
        guard let client = (source as? SFTPFileBackend)?.execClient else { return nil }
        let port = connector.effectivePort(host)
        let known = vault.knownHost(hostname: host.hostname, port: port)
        let fingerprints = known.flatMap { k in
            [k.fingerprint, k.publicKey, KnownHostsValidator.fingerprint(base64: k.publicKey)].compactMap { $0 }
                .map { $0.hasPrefix("SHA256:") ? String($0.dropFirst(7)) : $0 }
        }
        let target = ScpCommand.Target(username: connector.username(for: host), hostname: host.hostname, port: port,
                                       hostKeyTypes: known.map(\.keyType))
        return ScpSender(client: client, target: target, fingerprints: Set(fingerprints),
                         password: connector.savedPassword(for: host))
    }

    private func setRetry(of item: TransferItem, entry: FileEntry, from pane: FilePaneModel, sourceId: String?,
                          to host: Host, folder: String) {
        item.restart = { [weak self, weak pane, weak item] in
            guard let self, let item else { return }
            // The source pane may have been closed or switched to another host.
            guard let pane, pane.isConnected, pane.host?.id == sourceId else {
                item.state = .failed(String(localized: "The copied items belong to a closed connection."))
                return
            }
            self.send([entry], from: pane, to: host, folder: folder, retrying: item)
        }
    }

    /// A new SFTP channel on an open session of the same host, otherwise on a
    /// connection of its own (closed together with the backend).
    private func openSendBackend(_ host: Host) async throws -> SFTPFileBackend {
        if let shared = connectedSSHSessions.first(where: { $0.host == host })?.connection {
            return SFTPFileBackend(sftp: try await shared.client.openSFTP(), ownedConnection: nil, execClient: shared.client)
        }
        syncConnectorSettings()
        let own = try await connector.connect(host) { _ in }
        do {
            return SFTPFileBackend(sftp: try await own.client.openSFTP(), ownedConnection: own)
        } catch {
            await own.close()
            throw error
        }
    }

    /// Absolute path of an existing folder; "~" and relative paths start at
    /// the remote home folder (as in scp).
    private static func resolveSendFolder(_ input: String, on target: SFTPFileBackend) async throws -> String {
        var path = input.trimmingCharacters(in: .whitespaces)
        if !path.hasPrefix("/") {
            let home = try await target.home()
            if path == "~" || path.hasPrefix("~/") { path = String(path.dropFirst(path == "~" ? 1 : 2)) }
            path = FilePath.resolve(path, relativeTo: home, local: false)
        }
        let resolved = (try? await target.realPath(path)) ?? path
        guard try await target.stat(resolved)?.isDirectory == true else {
            throw SendFolderMissing(path: path)
        }
        return resolved
    }
}

/// Destination folder prompt.
struct SendToHostDialog: View {
    @Environment(\.dismiss) private var dismiss
    let request: SendRequest
    let apply: (String) -> Void
    @ViewState private var path = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Copy to \(request.host.displayName)").font(.headline)
                Text(request.entries.count == 1 ? request.entries[0].name : String(localized: "\(request.entries.count) items"))
                    .foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 6) {
                TextField("Destination folder", text: $path)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onSubmit(submit)
                Menu {
                    ForEach(request.folders, id: \.self) { f in
                        Button { path = f } label: { Text(verbatim: f) }
                    }
                } label: { Image(systemName: "folder") }
                .fixedSize()
                .help("Suggested folders")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Absolute path, or relative to the home folder.")
                if request.fromServer {
                    Text("The source server sends the files directly with scp. It logs in with its own keys, or with the password saved here for the destination. If that is not possible, the data passes through this Mac.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { path = request.folders.first ?? "~" }
    }

    private var trimmed: String { path.trimmingCharacters(in: .whitespaces) }

    private func submit() {
        guard !trimmed.isEmpty else { return }
        apply(trimmed)
        dismiss()
    }
}
