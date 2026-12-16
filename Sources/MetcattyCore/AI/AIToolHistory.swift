// Metcatty — GPL-3.0-or-later.
// Tool-call / tool-result integrity for Chat Completions histories
// (docs/ai/netcatty-catty-spec.md §6.4 rule 8; Netcatty toolMessageIntegrity.ts).
// OpenAI-compatible servers reject a history in which an assistant tool call
// has no matching tool message, or a tool message has no matching call.
import Foundation

public enum AIToolHistory {
    /// Result recorded for a tool call that never produced one (Netcatty wording).
    public static let interruptedResult =
        "[Tool call interrupted before a result was recorded. Do not assume it succeeded or repeat a write automatically; verify current state first.]"
    /// Stopped while waiting for approval (docs/ai/spec-appendix-safety.md §6.3).
    public static let cancelledBeforeApproval =
        "Cancelled: the user stopped this turn before approving the command. Do not retry unless asked."
    /// Stopped while the command was running.
    public static let cancelledWhileRunning =
        "Cancelled while running. The command may still be running on the host; output was not captured."

    /// Returns a history in which every assistant tool call is directly
    /// followed by exactly one tool message with its id (in call order).
    /// Missing results get `interruptedResult`; orphan and duplicate tool
    /// messages are dropped.
    public static func repair(_ messages: [AIMessage]) -> [AIMessage] {
        var out: [AIMessage] = []
        out.reserveCapacity(messages.count)
        var i = 0
        while i < messages.count {
            let m = messages[i]
            i += 1
            if m.role == .tool { continue }  // orphan: not directly after a tool-calling assistant
            out.append(m)
            guard m.role == .assistant, let calls = m.toolCalls, !calls.isEmpty else { continue }
            var results: [String: AIMessage] = [:]
            while i < messages.count, messages[i].role == .tool {
                let t = messages[i]
                if let id = t.toolCallId, results[id] == nil { results[id] = t }
                i += 1
            }
            for call in calls {
                out.append(results[call.id] ?? AIMessage(role: .tool, content: interruptedResult, toolCallId: call.id))
            }
        }
        return out
    }

    /// The first integrity problem, or nil when the history is valid.
    public static func problem(in messages: [AIMessage]) -> String? {
        var open: [String] = []
        for (index, m) in messages.enumerated() {
            switch m.role {
            case .tool:
                guard let id = m.toolCallId, let k = open.firstIndex(of: id) else {
                    return "tool message at index \(index) has no matching tool call"
                }
                open.remove(at: k)
            default:
                if !open.isEmpty { return "\(m.role.rawValue) message at index \(index) follows unanswered tool calls \(open)" }
                if m.role == .assistant { open = (m.toolCalls ?? []).map(\.id) }
            }
        }
        return open.isEmpty ? nil : "unanswered tool calls \(open) at the end"
    }

    /// Ids of tool calls in the last tool-calling assistant message that have
    /// no result yet.
    public static func openToolCallIds(in messages: [AIMessage]) -> [String] {
        guard let index = messages.lastIndex(where: { $0.role == .assistant && $0.hasToolCalls }) else { return [] }
        let answered = Set(messages[(index + 1)...].filter { $0.role == .tool }.compactMap(\.toolCallId))
        return (messages[index].toolCalls ?? []).map(\.id).filter { !answered.contains($0) }
    }
}
