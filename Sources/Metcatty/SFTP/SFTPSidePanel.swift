// Metcatty — GPL-3.0-or-later.
// SFTP side panel inside a terminal tab (Netcatty SftpSidePanel): reuses the
// terminal's SSH connection and can follow the shell's working directory.
import MetcattyCore
import SwiftUI

@MainActor
@Observable
final class SFTPSidePanelModel {
    let pane: FilePaneModel
    private(set) weak var session: TerminalSession?
    var follow = true
    @ObservationIgnored private var attachTask: Task<Void, Never>?
    @ObservationIgnored private var started = false

    init(session: TerminalSession, transfers: TransferQueue) {
        self.session = session
        pane = FilePaneModel(transfers: transfers)
    }

    /// OSC 7 reports `file://host/path`; plain paths are accepted too.
    var terminalDirectory: String? {
        guard let raw = session?.currentDirectory, !raw.isEmpty else { return nil }
        if raw.hasPrefix("/") { return raw }
        return URL(string: raw)?.path.nilIfEmpty
    }

    func start() {
        guard !started, let session else { return }
        started = true
        let cwd = terminalDirectory
        if let ssh = session as? SSHSession {
            pane.status = .connecting(String(localized: "Waiting for the terminal connection…"))
            attachTask = Task { [weak self] in
                // The terminal may still be connecting; wait up to ~2 minutes.
                for _ in 0..<240 {
                    if Task.isCancelled { return }
                    if let conn = ssh.connection {
                        do {
                            let sftp = try await conn.client.openSFTP()
                            guard let self else { try? await sftp.close(); return }
                            // Owns only the SFTP channel; the SSH connection belongs to the terminal.
                            self.pane.attach(SFTPFileBackend(sftp: sftp, ownedConnection: nil, execClient: conn.client),
                                             owned: true, host: ssh.host, startPath: cwd)
                        } catch {
                            self?.pane.status = .failed(SSHSession.describe(error))
                        }
                        return
                    }
                    if case .failed(let msg) = ssh.status { self?.pane.status = .failed(msg); return }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                self?.pane.status = .failed(String(localized: "The terminal is not connected."))
            }
        } else {
            pane.attach(LocalFileBackend.shared, owned: false, startPath: cwd.map { ($0 as NSString).expandingTildeInPath })
        }
    }

    func retry() {
        started = false
        attachTask?.cancel()
        pane.detach()
        start()
    }

    func stop() {
        attachTask?.cancel()
        pane.detach()
        started = false
    }

    func terminalDirectoryChanged() {
        guard follow, pane.isConnected, let dir = terminalDirectory, dir != pane.path else { return }
        pane.go(dir)
    }

    func locateTerminalDirectory() {
        if let dir = terminalDirectory { pane.go(dir) } else { NSSound.beep() }
    }

    /// Types `cd '<path>'` into the terminal.
    func cdTerminalToPane() {
        guard !pane.path.isEmpty else { return }
        session?.send(" cd " + FilePath.shellQuoted(pane.path) + "\r")
    }

    /// Installs a prompt hook (bash/zsh) that reports the cwd via OSC 7.
    func enableDirectoryTracking() {
        let hook = #" __mc_osc7(){ printf '\e]7;file://%s%s\a' "${HOSTNAME:-$(hostname)}" "$PWD"; }; if [ -n "$ZSH_VERSION" ]; then precmd_functions+=(__mc_osc7); else PROMPT_COMMAND="__mc_osc7${PROMPT_COMMAND:+;$PROMPT_COMMAND}"; fi; __mc_osc7"#
        session?.send(hook + "\r")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct SFTPSidePanel: View {
    @Bindable var model: SFTPSidePanelModel
    @ViewState private var queueExpanded = true

    var body: some View {
        VStack(spacing: 0) {
            FilePaneView(pane: model.pane, focused: false, allowHostPicker: false) {
                HStack(spacing: 6) {
                    Button { model.locateTerminalDirectory() } label: { Image(systemName: "scope") }
                        .help("Go to the terminal's current directory")
                        .disabled(model.terminalDirectory == nil)
                    Button { model.cdTerminalToPane() } label: { Image(systemName: "arrow.right.to.line") }
                        .help("cd the terminal to this path")
                    Toggle(isOn: $model.follow) { Image(systemName: "link") }
                        .toggleStyle(.button)
                        .help(model.follow ? LocalizedStringKey("Stop following the terminal directory") : LocalizedStringKey("Follow the terminal directory"))
                    Menu {
                        Button("Enable Directory Tracking") { model.enableDirectoryTracking() }
                        Button("Reconnect SFTP") { model.retry() }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("More")
                }
                .buttonStyle(.borderless)
            }
            if !model.pane.transfers.items.isEmpty {
                Divider()
                TransferQueueView(queue: model.pane.transfers, expanded: $queueExpanded, limit: 5)
            }
        }
        .onAppear { model.start() }
        .onChange(of: model.session?.currentDirectory) { model.terminalDirectoryChanged() }
        .overlay(alignment: .bottom) {
            if model.pane.isConnected && model.terminalDirectory == nil && model.follow {
                Text("Directory tracking is off for this shell. Use ⋯ → Enable Directory Tracking.")
                    .font(.caption)
                    .padding(8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 34)
                    .padding(.horizontal, 8)
            }
        }
    }
}

private extension FilePaneView where Extra: View {
    init(pane: FilePaneModel, focused: Bool, allowHostPicker: Bool, @ViewBuilder extra: @escaping () -> Extra) {
        self.init(pane: pane, focused: focused, onFocus: {}, copyToOther: nil, allowHostPicker: allowHostPicker, extraToolbar: extra)
    }
}
