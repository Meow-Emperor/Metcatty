// Metcatty — GPL-3.0-or-later.
import Foundation

/// Placeholder parser for codecs that are not implemented yet.
struct UnimplementedParser: AIStreamParser {
    mutating func consume(_ payload: String) throws -> [AIStreamEvent] { [] }
    mutating func finish() -> [AIStreamEvent] { [.finish(.other, raw: nil)] }
}
