// Metcatty — GPL-3.0-or-later.
// Catty Agent panel container (docs/ai/spec-appendix-ui.md §1, §6.1): header →
// history drawer, or (message list / empty state) → setup banner → composer.
// Each terminal tab (scope) has its own draft, chat and view.
import MetcattyCore
import SwiftUI

struct AIAgentPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    @ViewState private var focusToken = 0

    var body: some View {
        let scope = app.ai.panelScope()
        let store = app.aiChats
        let view = store.panelView(for: scope.key)
        let session = store.currentSession(for: scope.key)
        VStack(spacing: 0) {
            AIPanelHeader(scope: scope, session: session)
            Divider()
            Group {
                if store.historyOpen {
                    AIHistoryDrawer(scope: scope, currentId: session?.id)
                } else if let session, session.hasContent {
                    AIMessageList(session: session).id(session.id)
                } else if case .session = view, session == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyState(scope)
                }
            }
            .frame(maxHeight: .infinity)
            if let issue = app.aiSettings.setupIssue { setupBanner(issue) }
            AIComposer(scope: scope, draft: store.draft(for: scope.key), session: session, focusToken: focusToken)
        }
        .task(id: scope.key) {
            await app.ai.open(scope: scope)
            focusToken += 1
        }
    }

    private func emptyState(_ scope: AISessionScope) -> some View {
        let recent = Array(app.aiChats.historyRows(for: scope, aliveTargets: app.ai.aliveTargets).prefix(3))
        return VStack(spacing: 16) {
            Spacer()
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.secondary)
            Text("Ask about your servers, run commands, or get help with configurations.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Text("Commands run in your terminal only after you approve them.")
                .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
            Spacer()
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Recent").font(.caption.bold()).foregroundStyle(.secondary)
                        Spacer()
                        Button("View All") { app.aiChats.historyOpen = true }.buttonStyle(.borderless).font(.caption)
                    }
                    ForEach(recent) { row in
                        Button {
                            Task { await app.ai.select(row.id, scope: scope) }
                        } label: {
                            HStack {
                                Text(verbatim: AIHistoryRow.displayTitle(row.title)).lineLimit(1)
                                Spacer()
                                Text(AIHistoryRow.relative(row.lastMessageAt)).font(.caption).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
    }

    private func setupBanner(_ issue: AISettingsStore.SetupIssue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "key.fill").foregroundStyle(.orange)
            Group {
                switch issue {
                case .noProvider: Text("No AI provider is configured.")
                case .model: Text("Choose a model for the current provider.")
                case .baseURL: Text("Enter the Base URL of your endpoint.")
                case .apiKey: Text("Save an API key for \(app.aiSettings.activeProvider?.name ?? "").")
                }
            }
            .font(.callout)
            Spacer()
            Button("Open Settings") { openSettings() }.controlSize(.small)
        }
        .padding(8)
        .background(Color.orange.opacity(0.08))
    }
}
