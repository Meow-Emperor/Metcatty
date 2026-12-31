// Metcatty — GPL-3.0-or-later.
// Tool-call group, tool cards and approval cards (docs/ai/spec-appendix-ui.md
// §2.5, §2.6, §6.4). Keyboard rules (D-09): plain Return never approves;
// while a card has focus ⌘↩ approves once (high-risk cards ask again) and
// Esc rejects; a new card never steals focus.
import AppKit
import MetcattyCore
import SwiftUI

struct AIToolCallGroup: View {
    let calls: [AIToolCallState]
    let session: AIChatSessionState
    @ViewState private var expanded: Bool?

    private var unresolved: Bool { calls.contains { !$0.status.isFinished } }

    var body: some View {
        if calls.count == 1, let call = calls.first {
            AIToolCallCard(call: call, session: session)
        } else {
            DisclosureGroup(isExpanded: Binding(get: { expanded ?? unresolved }, set: { expanded = $0 })) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(calls) { AIToolCallCard(call: $0, session: session) }
                }
                .padding(.top, 4)
            } label: {
                Text("Tools used: \(calls.count)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct AIToolCallCard: View {
    let call: AIToolCallState
    let session: AIChatSessionState
    @ViewState private var expanded = false

    var body: some View {
        if call.status == .awaitingApproval {
            AIApprovalCard(call: call, session: session)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.secondary)
                        AIToolStatusIcon(status: call.status)
                        Text(verbatim: headerText).font(.callout.monospaced()).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 4)
                        AIToolStatusBadge(call: call)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: String(headerText.prefix(240))))
                if let target = call.target {
                    Text("Target: \(target)").font(.caption).foregroundStyle(.secondary)
                }
                if let detail = call.detail, !detail.isEmpty, call.status != .completed {
                    Text(verbatim: detail).font(.caption)
                        .foregroundStyle(call.status == .notSent ? Color.orange : Color.red)
                        .textSelection(.enabled)
                }
                if call.status == .blocked {
                    Text("Blocked by the command blocklist. It was not run.").font(.caption).foregroundStyle(.red)
                }
                if call.invisible {
                    Text("Ran in the background (not shown in the terminal).").font(.caption).foregroundStyle(.secondary)
                }
                if expanded {
                    if call.displayCommand == nil {
                        Text(verbatim: call.arguments).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let output = call.output, !output.isEmpty {
                        ScrollView {
                            Text(verbatim: output).font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                        .padding(6)
                        .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
                    } else if let result = toolResult, call.displayCommand == nil {
                        ScrollView {
                            Text(verbatim: result).font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                    }
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(borderColor.opacity(0.5)))
            .accessibilityElement(children: .contain)
        }
    }

    private var headerText: String {
        if let c = call.displayCommand { return "$ " + c }
        return call.name
    }

    /// What the model received (for non-command tools).
    private var toolResult: String? {
        for m in session.messages where m.role == .tool {
            if let r = m.toolResults.first(where: { $0.toolCallId == call.id }) { return r.content }
        }
        return nil
    }

    private var borderColor: Color {
        switch call.status {
        case .failed, .blocked: .red
        case .rejected: .red
        case .completed: .green
        default: .clear
        }
    }
}

struct AIToolStatusIcon: View {
    let status: AIToolRunStatus

    var body: some View {
        switch status {
        case .queued, .running: ProgressView().controlSize(.mini)
        case .awaitingApproval: Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.yellow)
        case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .blocked: Image(systemName: "hand.raised.fill").foregroundStyle(.red)
        case .rejected: Image(systemName: "nosign").foregroundStyle(.red)
        case .cancelled, .interrupted: Image(systemName: "slash.circle").foregroundStyle(.secondary)
        case .notSent: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .typed: Image(systemName: "keyboard").foregroundStyle(.secondary)
        }
    }
}

/// Text badge, so the state never depends on color alone.
struct AIToolStatusBadge: View {
    let call: AIToolCallState

    var body: some View {
        Group {
            switch call.status {
            case .queued: Text("Queued")
            case .awaitingApproval: Text("Awaiting approval")
            case .running: Text("Running")
            case .completed:
                if let code = call.exitCode, call.displayCommand != nil { Text("exit \(code)") } else { Text("Done") }
            case .failed: Text("Failed")
            case .rejected: Text("Rejected")
            case .cancelled: Text("Cancelled")
            case .interrupted: Text("Interrupted")
            case .blocked: Text("Blocked")
            case .notSent: Text("Not sent")
            case .typed: Text("Typed")
            }
        }
        .font(.caption2)
        .foregroundStyle(color)
    }

    private var color: Color {
        switch call.status {
        case .completed: (call.exitCode ?? 0) == 0 ? .green : .orange
        case .failed, .blocked, .rejected: .red
        case .awaitingApproval, .notSent: .orange
        default: .secondary
        }
    }
}

struct AIApprovalCard: View {
    @Environment(AppModel.self) private var app
    let call: AIToolCallState
    let session: AIChatSessionState
    @FocusState private var focused: Bool
    @ViewState private var responded = false
    @ViewState private var confirmDangerous = false
    @ViewState private var commandExpanded = false
    @ViewState private var copied = false

    private var dangerous: Bool { call.warning != nil }
    private var command: String { call.command ?? call.displayCommand ?? "" }
    private var summary: String? {
        guard command.isEmpty, let s = call.summary, !s.isEmpty else { return nil }
        return s
    }
    private var hasCommand: Bool { !command.isEmpty }
    private var isLong: Bool { command.count > 180 || command.contains("\n") }
    private var activeTargetDiffers: Bool {
        guard let active = app.activeSession, let target = call.target else { return false }
        let activeName = (active as? SSHSession)?.host.displayName ?? active.title
        return activeName != target
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: dangerous ? "exclamationmark.octagon.fill" : "exclamationmark.shield.fill")
                    .foregroundStyle(dangerous ? .red : .yellow)
                Text(hasCommand ? "Run command?" : "Allow this action?").font(.callout.bold())
                Spacer()
                Text("Awaiting approval").font(.caption2).foregroundStyle(.orange)
            }
            if let target = call.target {
                Label {
                    Text("Target: \(target)").font(.callout.bold())
                } icon: {
                    Image(systemName: "server.rack")
                }
                .foregroundStyle(activeTargetDiffers ? Color.orange : Color.primary)
                .help(activeTargetDiffers ? Text("Not the terminal you are looking at") : Text(verbatim: target))
            }
            if hasCommand {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Command").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if isLong {
                            Button(commandExpanded ? "Collapse" : "Expand") { commandExpanded.toggle() }
                                .buttonStyle(.borderless).font(.caption)
                        }
                        Button(copied ? "Copied" : "Copy Command") { copy() }
                            .buttonStyle(.borderless).font(.caption)
                    }
                    ScrollView {
                        Text(verbatim: command)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: commandExpanded ? 384 : 144)
                    .fixedSize(horizontal: false, vertical: !isLong)
                    .padding(6)
                    .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                }
            } else if let summary {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Action").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: summary)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(6)
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
            } else {
                Text(verbatim: call.name).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if let warning = call.warning {
                Label("High-risk command: \(warning). Check it carefully before running.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Reject", role: .destructive) { decide(.reject) }
                Spacer()
                if hasCommand, app.ai.supportsTypeIntoTerminal(call) {
                    Button("Type into Terminal") { decide(.typeIntoTerminal) }
                        .help("Type the command into the terminal without pressing Return")
                }
                if call.canAlwaysAllow {
                    Menu {
                        if call.hasApprovalHost {
                            Button("Always allow on this host") { decide(.always(hostOnly: true)) }
                        }
                        Button("Always allow on all hosts") { decide(.always(hostOnly: false)) }
                    } label: {
                        Text("Always…")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Remember this permission in Settings → Security → Permission memory")
                }
                Button("Approve Once") { approveOnce() }
            }
            .controlSize(.small)
            .disabled(responded)
            if focused {
                Text(hasCommand && !dangerous ? "⌘↩ approve once · Esc reject" : "Click Approve Once · Esc reject")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background((dangerous ? Color.red : Color.yellow).opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(dangerous ? Color.red : (focused ? Color.accentColor : Color.yellow.opacity(0.4)),
                              lineWidth: focused || dangerous ? 2 : 1)
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        // The user is reading / interacting with the card: restart its idle clock.
        .onHover { inside in if inside { touch() } }
        .onTapGesture { touch() }
        // ⌘↩ approves once; plain Return is swallowed so it can never approve (D-09).
        // A confirm-tier (red) card ignores ⌘↩ and needs a click plus confirmation.
        .onKeyPress(keys: [.return], phases: .down) { press in
            touch()
            if press.modifiers.contains(.command), !dangerous { approveOnce() }
            return .handled
        }
        .onKeyPress { _ in
            touch()
            return .ignored
        }
        .onKeyPress(.escape) {
            decide(.reject)
            return .handled
        }
        .sheet(isPresented: $confirmDangerous) {
            AIDangerousCommandSheet(command: hasCommand ? command : (summary ?? call.name),
                                    target: call.target, warning: call.warning, touch: touch) {
                decide(.run)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Waiting for approval: \(hasCommand ? command : (summary ?? call.name))"))
        .accessibilityAction(named: Text("Approve Once")) { approveOnce() }
        .accessibilityAction(named: Text("Reject")) { decide(.reject) }
    }

    private func approveOnce() {
        guard !responded else { return }
        if dangerous { confirmDangerous = true } else { decide(.run) }
    }

    private func touch() {
        guard !responded, call.approvalId != nil else { return }
        app.ai.touchApproval(call, in: session)
    }

    private func decide(_ approval: AIAgentRuntime.Approval) {
        guard !responded else { return }
        responded = true
        app.ai.decide(call, in: session, approval)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}

/// Second confirmation for a high-risk command. A system dialog grows with its
/// message and pushes the buttons off screen for long scripts, so the command
/// scrolls here and the buttons stay visible.
private struct AIDangerousCommandSheet: View {
    @Environment(\.dismiss) private var dismiss
    let command: String
    let target: String?
    let warning: String?
    /// Restarts the approval's idle clock while the user reads the command.
    let touch: () -> Void
    let run: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run a high-risk command?").font(.headline)
            if let target {
                Label("Target: \(target)", systemImage: "server.rack").font(.callout.bold())
            }
            ScrollView {
                Text(verbatim: command)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .onScrollGeometryChange(for: Int.self) { Int($0.contentOffset.y / 40) } action: { _, _ in touch() }
            // Short commands shrink the sheet; long ones scroll.
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
            if let warning {
                Label("High-risk command: \(warning). Check it carefully before running.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // No default action: Return must never approve (D-09).
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Run", role: .destructive) {
                    dismiss()
                    run()
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { touch() }
        .onHover { inside in if inside { touch() } }
    }
}
