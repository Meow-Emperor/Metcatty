// Stage 5 core checks: quick messages, slash commands, export, compaction
// replay and the user-rule / disabled-rule blocklist paths.
import Foundation
import MetcattyCore

func aiStage5QuickMessagesAndSlash() {
    check(AIQuickMessages.normalizeSlug("  Deploy Prod!  ") == "deploy-prod")
    check(AIQuickMessages.normalizeSlug("a__b 12") == "a-b-12")
    check(AIQuickMessages.isValidSlug("deploy-prod"))
    check(!AIQuickMessages.isValidSlug("Deploy"))
    check(!AIQuickMessages.isValidSlug("-bad"))
    check(!AIQuickMessages.isValidSlug(""))
    let items = AIQuickMessages.sanitize([
        AIQuickMessage(id: "", name: "Deploy", slug: "Deploy Prod", content: "make deploy"),
        AIQuickMessage(id: "x", name: "Dup", slug: "deploy-prod", content: "other"),
        AIQuickMessage(id: "y", name: "", slug: "empty", content: "x"),
        AIQuickMessage(id: "z", name: "Empty content", slug: "empty2", content: "   "),
    ])
    check(items.count == 1)
    check(items.first?.slug == "deploy-prod" && items.first?.name == "Deploy")
    check(!(items.first?.id.isEmpty ?? true))
    let filtered = AIQuickMessages.filter(items + [AIQuickMessage(id: "q", name: "Logs", slug: "tail-logs", content: "tail")],
                                          query: "log")
    check(filtered.map(\.slug) == ["tail-logs"])

    check(AISlashCommand.parse("/compact") == .compact)
    check(AISlashCommand.parse("  /STOP ") == .stop)
    check(AISlashCommand.parse("/compact now") == nil)
    check(AISlashCommand.parse("/rename new title") == .rename("new title"))
    check(AISlashCommand.parse("/rename") == .rename(""))
    check(AISlashCommand.parse("/renamefoo") == nil)
    check(AISlashCommand.parse("hello /stop") == nil)
}

func aiStage5Export() {
    var session = AIChatSession(title: "Deploy Check", scope: AISessionScope(type: .terminal, targetId: "tab-1"))
    var user = AIChatMessage(id: "u1", role: .user, content: "Check `uptime`")
    user.timestamp = Date(timeIntervalSince1970: 1_700_000_000)
    var call = AIChatMessage(id: "a1", role: .assistant, content: "Running it.")
    call.toolCalls = [AIChatToolCall(id: "c1", name: "terminal_execute", arguments: #"{"command":"uptime"}"#)]
    call.model = "fake-model"
    var tool = AIChatMessage(id: "t1", role: .tool)
    tool.toolResults = [AIToolResult(toolCallId: "c1", content: "load average: 0.1")]
    session.messages = [user, call, tool]

    let md = AIConversationExport.string(for: session, format: .markdown)
    check(md.hasPrefix("# Deploy Check"))
    check(md.contains("- **Agent:** catty"))
    check(md.contains("- **Scope:** terminal (tab-1)"))
    check(md.contains("## User ["))
    check(md.contains("## Assistant [") && md.contains("(fake-model)"))
    check(md.contains("### Tool Call: `terminal_execute`"))
    check(md.contains("### Tool Result"))
    check(md.contains("load average: 0.1"))

    let plain = AIConversationExport.string(for: session, format: .plainText)
    check(plain.contains("Chat: Deploy Check"))
    check(plain.contains("You:\nCheck `uptime`"))
    check(plain.contains("> Tool: terminal_execute("))
    check(plain.contains("> Result: terminal_execute"))

    let json = AIConversationExport.string(for: session, format: .json)
    check(json.contains("\"title\" : \"Deploy Check\""))
    let name = AIConversationExport.filename(for: session, format: .markdown)
    check(name.hasPrefix("metcatty-deploy-check-"))
    check(name.hasSuffix(".md"))

    var untitled = AIChatSession(title: "", scope: AISessionScope(type: .global))
    untitled.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    check(AIConversationExport.filename(for: untitled, format: .plainText).hasPrefix("metcatty-chat-"))
}

func aiStage5CompactionReplay() {
    var messages: [AIChatMessage] = []
    for i in 0..<14 {
        messages.append(AIChatMessage(id: "m\(i)", role: i % 2 == 0 ? .user : .assistant, content: "message \(i)"))
    }
    // Protect last 10: head = messages 0..<4.
    let split = AIChatReplay.compactionSplitIndex(messages, protectRecent: 10)
    check(split == 4)
    let headIds = messages[..<(split ?? 0)].map(\.id)
    let record = AIContextCompactionRecord(summary: "SUMMARY", compactedMessageIds: headIds)
    let wire = AIChatReplay.wireHistory(messages, compaction: record)
    check(wire.count == 2 + 10)
    check(wire[0].role == .user && (wire[0].content ?? "").contains("SUMMARY"))
    check(wire[1].role == .assistant)
    check(wire[2].content == "message 4")
    check(!wire.contains { ($0.content ?? "").contains("message 0") })

    // Splitting never starts the tail on a tool result.
    var withTool = messages
    withTool.insert(AIChatMessage(id: "tool", role: .tool, content: ""), at: 4)
    let split2 = AIChatReplay.compactionSplitIndex(withTool, protectRecent: 10)
    check(split2 != nil)
    if let s = split2 { check(withTool[s].role != .tool) }
    check(AIChatReplay.compactionSplitIndex(Array(messages.prefix(5)), protectRecent: 10) == nil)
}

func aiStage5BlocklistRules() {
    let userConfirm = BlockRule(id: "U.1", pattern: #"\bterraform\s+destroy\b"#, tier: .confirm,
                                summary: "destroys infrastructure", builtIn: false)
    check(CommandBlocklist.check("terraform destroy -auto-approve", userRules: [userConfirm])?.id == "U.1")
    check(CommandBlocklist.check("terraform plan", userRules: [userConfirm]) == nil)
    let userHard = BlockRule(id: "U.2", pattern: #"\bformat\s+c:"#, tier: .hardDeny,
                             summary: "formats a Windows drive", builtIn: false)
    check(CommandBlocklist.check("format c:", includeConfirm: false, userRules: [userHard])?.tier == .hardDeny)
    // Disabling a built-in confirm rule makes it pass.
    check(CommandBlocklist.check("sudo ls")?.id == "C6.sudo")
    check(CommandBlocklist.check("sudo ls", disabled: ["C6.sudo"]) == nil)
    // Hard-deny rules cannot be disabled by id.
    check(CommandBlocklist.check("mkfs /dev/sdb", disabled: ["B2.mkfs"])?.id == "B2.mkfs")
}

func runAIStage5Checks() {
    aiStage5QuickMessagesAndSlash()
    aiStage5Export()
    aiStage5CompactionReplay()
    aiStage5BlocklistRules()
    aiStage5SecondReviewFixes()
}


// MARK: - Second review fixes

func aiStage5SecondReviewFixes() {
    // Blocklist matching after de-quoting (quotes / escapes must not bypass).
    check(CommandBlocklist.check("\"rm\" -rf ~")?.id == "B5.rm-root")
    check(CommandBlocklist.check("r''m -rf /*")?.id == "B5.rm-root")
    check(CommandBlocklist.check("dd if=/dev/zero of=\"/dev/sda\"")?.id == "B3.dd-device")
    check(CommandBlocklist.check("diskutil \"eraseDisk\" APFS X disk2")?.id == "B7.diskutil-erase")
    check(CommandBlocklist.check("s''udo id")?.id == "C6.sudo")
    // User rules reject ReDoS-prone patterns.
    check(!CommandBlocklist.isUsablePattern("^(a+)+$"))
    check(!CommandBlocklist.isUsablePattern("(a|aa)+"))
    check(CommandBlocklist.isUsablePattern(#"\bterraform\s+destroy\b"#))

    // Suspicious shell syntax is never auto-approved.
    check(ShellCommandSplitter.hasSuspiciousSyntax("ls () ( touch x )"))
    check(ShellCommandSplitter.hasSuspiciousSyntax("ls =(touch x)"))
    check(ShellCommandSplitter.hasSuspiciousSyntax("ls $'\\'' ; touch x"))
    check(ShellCommandSplitter.hasSuspiciousSyntax("ls -la \\ #; touch x"))
    check(!ShellCommandSplitter.hasSuspiciousSyntax("ls -la && echo ok"))
    check(!ShellCommandSplitter.hasSuspiciousSyntax("cat <<'EOF'\nhello\nEOF"))
    check(ShellCommandSplitter.hasRedirection("echo x >> ~/.zshrc"))
    check(!ShellCommandSplitter.hasRedirection("cat <<EOF"))

    // Reasoning effort is resolved against the current model.
    let openAI = ProviderConfig(providerId: .openai)
    check(CattyReasoning.levels(provider: openAI, model: "gpt-4o").isEmpty)
    check(CattyReasoning.effectiveEffort(provider: openAI, model: "gpt-4o", chip: "high") == nil)
    check(CattyReasoning.effectiveEffort(provider: openAI, model: "gpt-5", chip: "high") == "high")
    check(CattyReasoning.effectiveEffort(provider: openAI, model: "gpt-5", chip: "xhigh") != nil)
    check(CattyReasoning.levels(provider: openAI, model: "gpt-5").contains("high"))
    let anthropic = ProviderConfig(providerId: .anthropic)
    check(CattyReasoning.levels(provider: anthropic, model: "claude-3-5-sonnet-20241022").isEmpty)
    check(CattyReasoning.effectiveEffort(provider: anthropic, model: "claude-3-5-sonnet-20241022", chip: "high") == nil)
    check(CattyReasoning.effectiveEffort(provider: anthropic, model: "claude-sonnet-4-6", chip: "high") == "high")
    let google = ProviderConfig(providerId: .google)
    check(CattyReasoning.levels(provider: google, model: "gemini-2.0-flash").isEmpty)
    check(CattyReasoning.effectiveEffort(provider: google, model: "gemini-2.5-pro", chip: "medium") == "medium")

    // Snippet variables: placeholders, defaults, and object values rejected.
    check(SnippetVariables.parse("echo {{name}} {{ port:8080 }}").map(\.name) == ["name", "port"])
    let applied = SnippetVariables.apply("ssh {{user:root}}@{{host}} -p {{port:22}}",
                                        values: ["host": "example.com"])
    check(applied.command == "ssh root@example.com -p 22")
    let missing = SnippetVariables.apply("curl {{url}}", values: [:])
    check(missing.command == nil && missing.missing == ["url"])
    check(SnippetVariables.parse("{{ if .Name }}x{{ end }}").isEmpty)

    // Quick-message slugs cannot shadow system slash commands.
    check(!AIQuickMessages.isValidSlug("stop"))
    check(!AIQuickMessages.isValidSlug("compact"))
    check(AIQuickMessages.isValidSlug("deploy-prod"))
}
