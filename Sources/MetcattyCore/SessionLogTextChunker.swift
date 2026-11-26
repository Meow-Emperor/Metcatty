// Metcatty — GPL-3.0-or-later.
//
// Terminal output reaches the emulator in arbitrary byte chunks, so a chunk can
// end in the middle of a multi-byte UTF-8 character. ``SessionLogWriter`` takes
// `String`s, and decoding a partial sequence would write U+FFFD into the log, so
// the caller keeps the incomplete tail here and prepends it to the next chunk.
import Foundation

/// Splits a byte stream into decodable UTF-8 text without ever splitting a
/// multi-byte character across two returned strings.
public struct SessionLogTextChunker: Sendable {
    /// Bytes of a character that has not been completed yet (at most 3).
    public private(set) var pending: [UInt8] = []

    public init() {}

    /// Takes the next chunk and returns the text that is complete after it; an
    /// incomplete trailing character stays in ``pending``.
    public mutating func consume(_ bytes: [UInt8]) -> String {
        guard !bytes.isEmpty else { return "" }
        var buffer = pending
        pending = []
        buffer.append(contentsOf: bytes)
        let cut = Self.completePrefixLength(buffer)
        if cut < buffer.count { pending = Array(buffer[cut...]) } else { pending = [] }
        guard cut > 0 else { return "" }
        return String(decoding: buffer[0..<cut], as: UTF8.self)
    }

    /// Returns whatever is still buffered — used when recording stops, so a
    /// dangling broken sequence does not vanish silently.
    public mutating func flush() -> String {
        guard !pending.isEmpty else { return "" }
        defer { pending = [] }
        return String(decoding: pending, as: UTF8.self)
    }

    /// Length of the longest prefix of `bytes` that does not end in the middle
    /// of a UTF-8 sequence.
    public static func completePrefixLength(_ bytes: [UInt8]) -> Int {
        var index = bytes.count - 1
        var continuations = 0
        while index >= 0, continuations < 3 {
            let byte = bytes[index]
            if byte & 0xC0 == 0x80 {
                continuations += 1
                index -= 1
                continue
            }
            let needed: Int
            switch byte {
            case 0x00...0x7F: needed = 1
            case 0xC0...0xDF: needed = 2
            case 0xE0...0xEF: needed = 3
            case 0xF0...0xF7: needed = 4
            default: return bytes.count // stray continuation byte: decode as-is
            }
            return bytes.count - index < needed ? index : bytes.count
        }
        return bytes.count
    }
}
