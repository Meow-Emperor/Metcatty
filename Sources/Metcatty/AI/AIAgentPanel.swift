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
            if !ai.isConfigured || ai.apiKey.isEmpty && app.settings.aiBaseURL.contains("openai.com") {
                ContentUnavailableView {
                    Label("Set up an AI provider", systemImage: "key")
                } description: {
                    Text("Any OpenAI-compatible endpoint works (OpenAI, DeepSeek, Ollama, LM Studio…).")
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
                                ProgressView().controlSize(.small).id("progress")
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: ai.items.count) {
                        withAnimation { proxy.scrollTo(ai.items.last?.id, anchor: .bottom) }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "terminal").foregroundStyle(.secondary)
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
            if let reason = request.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
            if request.state == .pending {
                HStack {
                    Button("Run") { app.ai.decide(request, .run) }.keyboardShortcut(.defaultAction)
                    Button("Type into Terminal") { app.ai.decide(request, .typeIntoTerminal) }
                    Spacer()
                    Button("Reject", role: .destructive) { app.ai.decide(request, .reject) }
                }
                .controlSize(.small)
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
    }

    @ViewBuilder private var stateBadge: some View {
        switch request.state {
        case .pending: Text("Awaiting approval").font(.caption2).foregroundStyle(.orange)
        case .running: ProgressView().controlSize(.mini)
        case .done(let code): Text("exit \(code.map(String.init) ?? "?")").font(.caption2).foregroundStyle(code == 0 ? .green : .red)
        case .sentToTerminal: Text("Typed").font(.caption2).foregroundStyle(.secondary)
        case .rejected: Text("Rejected").font(.caption2).foregroundStyle(.secondary)
        case .failed: Text("Failed").font(.caption2).foregroundStyle(.red)
        }
    }
}

