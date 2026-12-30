// Metcatty — GPL-3.0-or-later.
import AppKit
import MetcattyCore
import SwiftTerm
import SwiftUI

struct WorkspaceTabView: View {
    @Environment(AppModel.self) private var model
    let tab: WorkspaceTab

    var body: some View {
        Group {
            if let sftp = tab.sftp {
                SFTPBrowserView(model: sftp)
            } else if let root = tab.root {
                AdaptiveSplit(idealSecond: 380, showsSecond: tab.showSFTPPanel && tab.focusedSession != nil) {
                    VStack(spacing: 0) {
                        PaneView(node: root, tab: tab)
                            .background(Color(nsColor: model.settings.appearance(for: nil).theme.background))
                        if model.isBroadcasting {
                            BroadcastBanner(tab: tab)
                        }
                        if tab.showComposeBar {
                            ComposeBar(tab: tab)
                        }
                    }
                } second: {
                    if let session = tab.focusedSession {
                        SFTPSidePanel(model: tab.sidePanel(for: session, transfers: model.transfers))
                            .id(session.id)
                    }
                }
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            if let session = tab.focusedSession { model.toggleSessionLog(for: session) }
                        } label: {
                            Label(
                                LocalizedStringKey(logging ? "Stop Session Log" : "Start Session Log…"),
                                systemImage: logging ? "record.circle.fill" : "doc.text"
                            )
                        }
                        .help(LocalizedStringKey(logging
                              ? "Stop recording this session's output"
                              : "Record this session's output to a file"))
                        .disabled(tab.focusedSession == nil)
                        Toggle(isOn: Binding(get: { model.broadcastEnabled }, set: { model.broadcastEnabled = $0 })) {
                            Label("Broadcast", systemImage: "dot.radiowaves.left.and.right")
                        }
                        .help("Send keyboard input to every open session (one pane per tab)")
                        .disabled(!model.broadcastEnabled && !model.canBroadcast)
                        Toggle(isOn: Binding(get: { tab.showComposeBar }, set: { tab.showComposeBar = $0 })) {
                            Label("Compose Bar", systemImage: "text.cursor")
                        }
                        .help("Edit a command before sending it")
                        Toggle(isOn: Binding(get: { tab.showSFTPPanel }, set: { tab.showSFTPPanel = $0 })) {
                            Label("SFTP Sidebar", systemImage: "sidebar.right")
                        }
                        .help("Show the SFTP sidebar for this terminal")
                    }
                }
            } else {
                ContentUnavailableView("Session closed", systemImage: "terminal")
            }
        }
        .navigationTitle(tab.title)
        .navigationSubtitle(subtitle)
    }

    /// Focused session is recording (drives the toolbar button and REC badge).
    private var logging: Bool { tab.focusedSession?.isSessionLogging == true }

    private var subtitle: String {
        guard let s = tab.focusedSession else { return "" }
        if let ssh = s as? SSHSession { return ssh.host.addressSummary }
        return s.currentDirectory.flatMap { URL(string: $0)?.path } ?? String(localized: "Local")
    }
}

private struct BroadcastBanner: View {
    @Environment(AppModel.self) private var model
    let tab: WorkspaceTab
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
            if tab.broadcastExcluded {
                Text("Broadcast is on — this tab is excluded")
                Spacer()
                Button("Include") { tab.broadcastExcluded = false }.controlSize(.small)
            } else {
                Text("Broadcasting input to \(model.broadcastTabs.count) sessions")
                Spacer()
                Button("Exclude This Tab") {
                    tab.broadcastExcluded = true
                    if !model.canBroadcast { model.broadcastEnabled = false }
                }
                .controlSize(.small)
            }
            Button("Stop") { model.broadcastEnabled = false }.controlSize(.small)
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background((tab.broadcastExcluded ? Color.gray : Color.orange).opacity(0.85))
        .foregroundStyle(.white)
    }
}

/// Netcatty TerminalComposeBar: edit a line (or several) before sending it.
/// ↩ sends, ⌥↩ inserts a newline, ↑ / ↓ walk the history.
struct ComposeBar: View {
    @Environment(AppModel.self) private var model
    let tab: WorkspaceTab
    @ViewState private var text = ""
    @ViewState private var historyIndex: Int?
    @FocusState private var focused: Bool
    private static let historyKey = "compose.history"

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Image(systemName: model.isBroadcasting && !tab.broadcastExcluded ? "dot.radiowaves.left.and.right" : "chevron.right")
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            TextField("Type a command and press Return to send", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.body.monospaced())
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(send)
                .onKeyPress(.upArrow) { navigate(-1) }
                .onKeyPress(.downArrow) { navigate(1) }
            Button("Send", action: send)
                .controlSize(.small)
                .disabled(text.isEmpty)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .onAppear { focused = true }
    }

    private func send() {
        guard !text.isEmpty, let session = tab.focusedSession else { return }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r")
        session.send(normalized + "\r")
        var history = UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
        history.removeAll { $0 == text }
        history.append(text)
        UserDefaults.standard.set(Array(history.suffix(100)), forKey: Self.historyKey)
        text = ""
        historyIndex = nil
    }

    private func navigate(_ delta: Int) -> KeyPress.Result {
        let history = UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
        guard !history.isEmpty, !text.contains("\n") else { return .ignored }
        let current = historyIndex ?? history.count
        let next = current + delta
        if next >= history.count {
            historyIndex = nil
            text = ""
        } else if next >= 0 {
            historyIndex = next
            text = history[next]
        }
        return .handled
    }
}

struct PaneView: View {
    let node: PaneNode
    let tab: WorkspaceTab

    var body: some View {
        if let session = node.session {
            TerminalPane(session: session, tab: tab)
        } else {
            PaneSplit(node: node, tab: tab)
        }
    }
}

/// Resizable panes next to or above each other. `HSplitView` / `VSplitView`
/// are not used here: they extend under the window toolbar, which hides the
/// first lines and the close button, and their minimum sizes can push panes
/// out of the window.
private struct PaneSplit: View {
    let node: PaneNode
    let tab: WorkspaceTab
    private let handle: CGFloat = 5
    private let minimum = 80.0

    var body: some View {
        GeometryReader { geo in
            let stacked = node.axis == .vertical
            let children = node.children
            let space = (stacked ? geo.size.height : geo.size.width) - handle * CGFloat(max(0, children.count - 1))
            let lengths = SplitMetrics.lengths(available: space, weights: children.map(\.weight), minimum: minimum)
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                    if index > 0 {
                        // Clear: the terminal background shows through.
                        SplitDivider(stacked: stacked, thickness: handle, fill: .clear, space: "panes") { position in
                            move(dividerAfter: index - 1, to: position, lengths: lengths)
                        }
                    }
                    PaneView(node: child, tab: tab)
                        .frame(width: stacked ? geo.size.width : lengths[index], height: stacked ? lengths[index] : geo.size.height)
                        .clipped()
                }
            }
            .coordinateSpace(.named("panes"))
        }
    }

    private func move(dividerAfter index: Int, to position: CGFloat, lengths: [Double]) {
        let start = lengths[..<index].reduce(0, +) + Double(handle) * Double(index)
        let moved = SplitMetrics.moveDivider(after: index, to: Double(position) - start, lengths: lengths, minimum: minimum)
        guard moved != lengths, moved.count == node.children.count else { return }
        for (child, length) in zip(node.children, moved) { child.weight = length }
    }
}

struct TerminalPane: View {
    @Environment(AppModel.self) private var model
    let session: TerminalSession
    let tab: WorkspaceTab
    @ViewState private var hovering = false

    var body: some View {
        let split = tab.sessions.count > 1
        let focused = tab.focusedSessionId == session.id && split
        TerminalHost(session: session) { tab.focusedSessionId = session.id }
            .padding(6)
            .overlay(alignment: .top) { statusBanner }
            .overlay {
                if focused {
                    Rectangle().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if split && (hovering || focused) {
                    Button { model.closePane(session, in: tab) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 18, height: 18)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Close Pane (⌘W)")
                    .padding(6)
                    .opacity(hovering ? 1 : 0.5)
                }
            }
            .overlay(alignment: .bottomTrailing) { recordingBadge }
            .onHover { hovering = $0 }
    }

    /// Small “● REC” pill while the session log records; click stops it.
    /// Sits in the bottom-right corner and stays out of the text.
    @ViewBuilder private var recordingBadge: some View {
        if session.isSessionLogging {
            Button { model.stopSessionLog(for: session) } label: {
                HStack(spacing: 4) {
                    Circle().fill(Color.red).frame(width: 6, height: 6)
                    Text("REC")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(session.lastSessionLogURL?.lastPathComponent ?? String(localized: "Recording session log"))
            .padding(8)
            .opacity(hovering ? 1 : 0.55)
        }
    }

    @ViewBuilder private var statusBanner: some View {
        switch session.status {
        case .connecting(let msg):
            Label(msg, systemImage: "bolt.horizontal")
                .font(.caption)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.thinMaterial, in: Capsule())
                .padding(8)
        case .failed(let msg):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(msg).lineLimit(2)
                if let ssh = session as? SSHSession {
                    Button("Reconnect") { ssh.reconnect() }
                    Button("Edit Host") { model.editingHost = ssh.host }
                }
            }
            .font(.callout)
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(10)
        case .closed(let msg) where !session.isLocal:
            HStack(spacing: 8) {
                Text(msg ?? String(localized: "Disconnected"))
                if let ssh = session as? SSHSession { Button("Reconnect") { ssh.reconnect() } }
            }
            .font(.callout)
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(10)
        default:
            EmptyView()
        }
    }
}

/// Hosts a session's long-lived `TerminalView` (the NSView is reused when
/// SwiftUI rebuilds the layout, e.g. after a split).
struct TerminalHost: NSViewRepresentable {
    let session: TerminalSession
    let onFocus: () -> Void

    func makeNSView(context: Context) -> TerminalContainerView {
        let container = TerminalContainerView()
        container.onFocus = onFocus
        container.claim(session.terminalView)
        return container
    }

    func updateNSView(_ nsView: TerminalContainerView, context: Context) {
        nsView.onFocus = onFocus
        nsView.refresh(session.terminalView)
    }

    static func dismantleNSView(_ nsView: TerminalContainerView, coordinator: ()) {
        nsView.teardown()
        nsView.release()
    }
}

final class TerminalContainerView: NSView {
    var onFocus: (() -> Void)?
    private weak var terminal: MetTerminalView?
    private var monitor: Any?

    /// Takes ownership of the terminal view (newest container wins).
    func claim(_ view: MetTerminalView?) {
        guard let view else { return }
        view.hostContainer = self
        attach(view)
    }

    /// SwiftUI update: re-attach only if this container still owns the view,
    /// or nobody does any more.
    func refresh(_ view: MetTerminalView?) {
        guard let view else { return }
        if view.hostContainer === self || view.hostContainer == nil {
            claim(view)
        }
    }

    /// Container is going away: give up ownership without touching the view
    /// if another container already took it.
    func release() {
        if let terminal, terminal.hostContainer === self {
            terminal.hostContainer = nil
            if terminal.superview === self { terminal.removeFromSuperview() }
        }
        terminal = nil
    }

    private func attach(_ view: MetTerminalView) {
        terminal = view
        guard view.superview !== self else { return }
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        view.needsLayout = true
        view.needsDisplay = true
        DispatchQueue.main.async { [weak self, weak view] in
            guard let view, let self, view.superview === self, let window = self.window else { return }
            window.makeFirstResponder(view)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            // Back on screen and still the owner: make sure the view is here.
            if let terminal, terminal.hostContainer === self { attach(terminal) }
        }
        if window != nil, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                let p = self.convert(event.locationInWindow, from: nil)
                if self.bounds.contains(p) { self.onFocus?() }
                return event
            }
        } else if window == nil {
            teardown()
        }
    }

    func teardown() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
