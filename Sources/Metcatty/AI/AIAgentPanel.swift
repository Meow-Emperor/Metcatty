// Metcatty — GPL-3.0-or-later.
import SwiftUI

struct AIAgentPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let ai = app.ai
        @Bindable var bindable = ai
        VStack(spacing: 0) {
            HStack {
                Label("Catty Agent", systemImage: "sparkles").font(.headline)
                Spacer()
                Text(targetName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Button { ai.reset() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.borderless).help("New conversation")
            }
            .padding(10)
            Divider()
            if let issue = ai.setupIssue {
                ContentUnavailableView {
                    Label("Set up an AI provider", systemImage: "key")
                } description: {
                    switch issue {
                    case .model: Text("Choose a provider and a model in Settings → Catty Agent.")
                    case .baseURL: Text("Enter the Base URL of your OpenAI-compatible endpoint.")
                    case .apiKey: Text("Save an API key for \(ai.provider.name).")
                    }
                } actions: {
                    Button("Open Settings") { openSettings() }
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if ai.items.isEmpty {
                                Text("Ask about the server in your active terminal — e.g. “Why is the disk full?” or “Check nginx status”. Commands run only after you approve them.")
                                    .foregroundStyle(.secondary).font(.callout)
                            }
                            ForEach(ai.items) { item in
                                AIItemView(item: item).id(item.id)
                            }
                            if ai.isRunning {
                                if !ai.liveReasoning.isEmpty {
                                    Label {
                                        Text(ai.liveReasoning.suffix(600)).font(.caption).foregroundStyle(.secondary)
                                    } icon: {
                                        Image(systemName: "brain").foregroundStyle(.secondary)
                                    }
                                }
                                if !ai.liveText.isEmpty {
                                    Text(ai.liveText)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                ProgressView().controlSize(.small)
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding(10)
                    }
                    .onChange(of: ai.items.count) {
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .onChange(of: ai.liveText.count / 80) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                Divider()
                HStack(alignment: .bottom, spacing: 6) {
                    TextField("Message Catty Agent…", text: $bindable.draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...6)
                        .onSubmit { ai.send() }
                    if ai.isRunning {
                        Button { ai.stop() } label: { Image(systemName: "stop.circle.fill").font(.title3) }
                            .buttonStyle(.borderless)
                    } else {
                        Button { ai.send() } label: { Image(systemName: "arrow.up.circle.fill").font(.title3) }
                            .buttonStyle(.borderless)
                            .disabled(ai.draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(10)
            }
        }
    }

    private var targetName: String {
        guard let s = app.activeSession else { return String(localized: "No terminal") }
        return (s as? SSHSession)?.host.displayName ?? String(localized: "Local")
    }
}

private struct AIItemView: View {
    @Environment(AppModel.self) private var app
    let item: AIAgentModel.Item

    var body: some View {
        switch item {
        case .user(_, let text):
            Text(text)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                .textSelection(.enabled)
        case .assistant(_, let text):
            Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        case .note(_, let text):
            Text(text).font(.callout).foregroundStyle(.secondary)
        case .command(let request):
            CommandCard(request: request)
        }
    }
}

private struct CommandCard: View {
    @Environment(AppModel.self) private var app
    let request: AIAgentModel.CommandRequest
    @ViewState private var expanded = false
    @FocusState private var focused: Bool

    /// Only the oldest waiting card reacts to ⌘↩; later ones are queued.
    private var isFirstPending: Bool { app.ai.firstPendingRequestId == request.id }
    /// High-risk (confirm-tier) commands need a mouse click; ⌘↩ does nothing.
    private var needsClick: Bool { request.warning != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: isBlocked ? "hand.raised.fill" : "terminal").foregroundStyle(isBlocked ? .red : .secondary)
                Text("Run on \(request.target)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                stateBadge
            }
            Text(request.command)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
            if case .blocked(let summary) = request.state {
                Text("Blocked by the command blocklist: \(summary). It was not run.")
                    .font(.caption).foregroundStyle(.red)
            }
            if let rule = request.warning, request.state == .pending {
                Label("High-risk command: \(rule.summary). Check it carefully; ⌘↩ is disabled for this card.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            if case .notSent(let reason) = request.state, !reason.isEmpty {
                Text(reason).font(.caption).foregroundStyle(.orange)
            }
            if request.invisible {
                Text("Ran in the background (not shown in the terminal).").font(.caption).foregroundStyle(.secondary)
            }
            if request.state == .pending {
                // No `.defaultAction`: Return must never approve a command (D-09).
                HStack {
                    Button("Run") { app.ai.decide(request, .run) }
                    Button("Type into Terminal") { app.ai.decide(request, .typeIntoTerminal) }
                    Spacer()
                    Button("Reject", role: .destructive) { app.ai.decide(request, .reject) }
                }
                .controlSize(.small)
                Text(isFirstPending ? (needsClick ? "Click Run to approve · Esc reject" : "⌘↩ approve once · Esc reject") : "Queued")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if !request.output.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    ScrollView {
                        Text(request.output).font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 200)
                } label: {
                    Text("Output (\(request.output.split(separator: "\n").count) lines)").font(.caption)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor, lineWidth: focused && request.state == .pending ? 2 : 0)
        }
        .focusable(request.state == .pending)
        .focused($focused)
        // Keys only act while this card has focus: ⌘↩ approves once, Esc rejects,
        // plain Return is swallowed so it can never approve.
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard request.state == .pending else { return .ignored }
            if press.modifiers.contains(.command), isFirstPending, !needsClick { app.ai.decide(request, .run) }
            return .handled
        }
        .onKeyPress(.escape) {
            guard request.state == .pending else { return .ignored }
            app.ai.decide(request, .reject)
            return .handled
        }
    }

    private var isBlocked: Bool {
        if case .blocked = request.state { return true }
        return false
    }

    @ViewBuilder private var stateBadge: some View {
        switch request.state {
        case .pending: Text("Awaiting approval").font(.caption2).foregroundStyle(.orange)
        case .running: ProgressView().controlSize(.mini)
        case .done(let code): Text("exit \(code.map(String.init) ?? "?")").font(.caption2).foregroundStyle(code == 0 ? .green : .red)
        case .sentToTerminal: Text("Typed").font(.caption2).foregroundStyle(.secondary)
        case .rejected: Text("Rejected").font(.caption2).foregroundStyle(.secondary)
        case .cancelled: Text("Cancelled").font(.caption2).foregroundStyle(.secondary)
        case .failed(let message): Text("Failed").font(.caption2).foregroundStyle(.red).help(message)
        case .blocked: Text("Blocked").font(.caption2).foregroundStyle(.red)
        case .notSent: Text("Not sent").font(.caption2).foregroundStyle(.orange)
        }
    }
}

