// Metcatty — GPL-3.0-or-later.
// Small helpers for intercepting terminal output for the AI command runner.
import Foundation
import MetcattyCore

/// UTF-8 chunking for the intercept path; the incomplete tail can be handed
/// back as bytes when interception stops.
struct InterceptChunker {
    private var chunker = SessionLogTextChunker()

    mutating func consume(_ bytes: [UInt8]) -> String { chunker.consume(bytes) }

    mutating func flushBytes() -> [UInt8] {
        let pending = chunker.pending
        _ = chunker.flush()
        return pending
    }
}

/// Finds OSC 133 (shell integration) markers `ESC ] 133 ; X` in decoded output.
enum Osc133Scanner {
    private static let prefix: [UInt8] = [0x1B, 0x5D, 0x31, 0x33, 0x33, 0x3B] // ESC ] 1 3 3 ;

    /// The marker letters (A/B/C/D) in order of appearance.
    static func markers(in data: [UInt8]) -> [UInt8] {
        guard data.count > prefix.count, data.contains(0x1B) else { return [] }
        var out: [UInt8] = []
        var i = 0
        let end = data.count - prefix.count
        while i < end {
            if data[i] == 0x1B, data[i + 1] == 0x5D, data[i + 2] == 0x31, data[i + 3] == 0x33,
               data[i + 4] == 0x33, data[i + 5] == 0x3B {
                out.append(data[i + 6])
                i += 7
            } else {
                i += 1
            }
        }
        return out
    }
}

/// Hands a non-Sendable reference (Citadel's `SSHClient`, which is safe to use
/// from any task) into a child task.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}
