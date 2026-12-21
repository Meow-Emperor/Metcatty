// Metcatty — GPL-3.0-or-later.
// Message list and rows (docs/ai/spec-appendix-ui.md §2.3, §3.1–§3.4; fixes
// D-12, D-21, D-22). Auto-scroll follows content HEIGHT (last message
// revision, message count, running state, pending approvals), not the number
// of rows; scrolling up detaches and shows a ↓ button. Only the last 50
// visible messages are rendered; "Load earlier" adds 50 more.
import AppKit
import MetcattyCore
import SwiftUI

struct AIMessageList: View {
    let session: AIChatSessionState
    @ViewState private var pinned = true
    @ViewState private var window = 50
    private let bottomID = "ai-bottom"

    /// Changes whenever the content height may have changed.
    private var followKey: [Int] {
        let last = session.messages.last
        return [session.messages.count, last?.revision ?? 0, last?.text.count ?? 0, last?.toolCalls.count ?? 0,
                session.isRunning ? 1 : 0, session.pendingApprovals]
    }

    var body: some View {
        let visible = session.visibleMessages
        let shown = Array(visible.suffix(window))
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if visible.count > shown.count {
                        Button("Load earlier messages (\(visible.count - shown.count) more)") { window += 50 }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(shown) { message in
                        AIMessageRow(message: message, session: session)
                    }
                    if session.isRunning, showTypingIndicator(shown) {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Generating…").font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Color.clear.frame(height: 1).id(bottomID)
                }
                .padding(12)
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 24
            } action: { _, atBottom in
                pinned = atBottom
            }
            .onAppear { proxy.scrollTo(bottomID, anchor: .bottom) }
            .onChange(of: followKey) { old, new in
                // A new approval card is always scrolled into view (R6).
                let newApproval = new.last ?? 0 > old.last ?? 0
                if pinned || newApproval { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if !pinned {
                    Button {
                        pinned = true
                        withAnimation { proxy.scrollTo(bottomID, anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.callout.bold())
                            .frame(width: 28, height: 28)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(.separator))
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
                    .help("Scroll to Bottom")
                    .accessibilityLabel("Scroll to Bottom")
                }
            }
        }
    }

    /// Three-dot state: running and the newest assistant message has nothing to show yet.
    private func showTypingIndicator(_ shown: [AIChatMessageState]) -> Bool {
        guard let last = session.messages.last else { return true }
        if last.role == .user || last.role == .tool { return session.pendingApprovals == 0 }
        return last.isStreaming && last.text.isEmpty && last.thinking.isEmpty
    }
}

struct AIMessageRow: View {
    let message: AIChatMessageState
    let session: AIChatSessionState

    var body: some View {
        switch message.role {
        case .user: AIUserBubble(message: message)
        default: AIAssistantMessage(message: message, session: session)
        }
    }
}

struct AIUserBubble: View {
    let message: AIChatMessageState

    var body: some View {
        HStack {
            Spacer(minLength: 24)
            Text(verbatim: message.text)
                .textSelection(.enabled)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.25)))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("You: \(message.text)"))
    }
}

struct AIAssistantMessage: View {
    @Environment(AppModel.self) private var app
    let message: AIChatMessageState
    let session: AIChatSessionState
    @ViewState private var parser = MarkdownStreamingParser()
    @ViewState private var thinkingExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !message.thinking.isEmpty { thinkingBlock }
            if !message.text.isEmpty {
                MarkdownView(blocks: message.isStreaming ? parser.blocks(for: message.text)
                                                         : MarkdownBlockParser.parse(message.text))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contextMenu {
                        Button("Copy Message") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.text, forType: .string)
                        }
                    }
            }
            if !message.toolCalls.isEmpty {
                AIToolCallGroup(calls: message.toolCalls, session: session)
            }
            ForEach(message.notices, id: \.self) { notice in
                AINoticeView(notice: notice)
            }
            if let limit = message.iterationLimit {
                HStack {
                    Text("Tool-loop limit (\(limit) iterations) reached. You can continue in this chat. Running terminal jobs are not stopped.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Continue") { _ = app.ai.send(String(localized: "Continue"), scope: session.scope) }
                        .controlSize(.small)
                        .disabled(session.isRunning)
                }
            }
            if let error = message.errorInfo { AIErrorBox(error: error) }
            if let usage = message.usage, !message.isStreaming { usageLine(usage) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Catty Agent:"))
    }

    private var thinkingBlock: some View {
        let streaming = message.isStreaming && message.text.isEmpty
        return DisclosureGroup(isExpanded: Binding(get: { streaming || thinkingExpanded }, set: { thinkingExpanded = $0 })) {
            ScrollView {
                Text(verbatim: message.thinking).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 144)
        } label: {
            if streaming {
                Text("Thinking").font(.caption).foregroundStyle(.secondary)
            } else if let ms = message.thinkingDurationMs {
                Text("Thought for \(Self.duration(ms))").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Thought").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    static func duration(_ ms: Int) -> String {
        let seconds = max(1, Int((Double(ms) / 1000).rounded()))
        return Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
    }

    private func usageLine(_ usage: AIUsage) -> some View {
        var parts: [String] = []
        if let total = usage.totalTokens { parts.append((usage.estimated ? "~" : "") + Self.tokens(total)) }
        if let i = usage.inputTokens { parts.append(String(localized: "in \(Self.tokens(i))")) }
        if let o = usage.outputTokens { parts.append(String(localized: "out \(Self.tokens(o))")) }
        if let c = usage.cachedInputTokens, c > 0 { parts.append(String(localized: "cached \(Self.tokens(c))")) }
        if let r = usage.reasoningTokens, r > 0 { parts.append(String(localized: "reasoning \(Self.tokens(r))")) }
        return Text("Tokens \(parts.joined(separator: " · "))").font(.caption2).foregroundStyle(.tertiary)
    }

    static func tokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }
}

struct AINoticeView: View {
    let notice: AIChatNotice

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: icon)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private var icon: String {
        switch notice {
        case .noProvider, .noModel: "key"
        case .toolsDisabled: "wrench.and.screwdriver"
        default: "info.circle"
        }
    }

    private var text: LocalizedStringKey {
        switch notice {
        case .emptyReply: "The model returned no content."
        case .truncated: "The answer was cut off (length limit)."
        case .contentFiltered: "The answer was blocked by the provider's safety filter."
        case .toolsDisabled: "This model does not support tool calls; switched to plain chat."
        case .noProvider: "No AI provider is configured. Go to **Settings → Catty Agent → Providers** to add and enable a provider."
        case .noModel: "No default model — set one in Settings → Catty Agent → Providers."
        case .compacted: "Earlier messages were summarized to free up context."
        case .undone: "The last turn was removed. Side effects of tools that already ran are not undone."
        }
    }
}

struct AIErrorBox: View {
    let error: AIErrorInfo
    @ViewState private var showDetails = false

    /// Classified errors put the raw detail after a blank line ("Raw: …").
    private var parts: (summary: String, details: String?) {
        guard let r = error.message.range(of: "\n\n") else { return (error.message, nil) }
        return (String(error.message[..<r.lowerBound]), String(error.message[r.upperBound...]))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(verbatim: parts.summary).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
            if let details = parts.details {
                DisclosureGroup("Details", isExpanded: $showDetails) {
                    Text(verbatim: details).font(.caption.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            }
            if error.retryable {
                Text("You can retry by sending your message again.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.6)))
        .accessibilityElement(children: .contain)
    }
}
