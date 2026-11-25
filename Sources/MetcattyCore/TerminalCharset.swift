// Metcatty — GPL-3.0-or-later.
// Terminal charset conversion (Netcatty host `charset`, e.g. GBK on legacy
// servers) via iconv. Output from the server is converted to UTF-8 before it
// reaches the emulator; keyboard input is converted back.
import Darwin
import Foundation

public enum TerminalCharset {
    /// Common choices offered in the UI (iconv names).
    public static let common: [String] = [
        "UTF-8", "GBK", "GB18030", "BIG5", "BIG5-HKSCS", "SHIFT_JIS", "EUC-JP", "EUC-KR",
        "ISO-8859-1", "ISO-8859-15", "WINDOWS-1251", "WINDOWS-1252", "KOI8-R",
    ]

    public static func isUTF8(_ name: String?) -> Bool {
        guard let n = name?.trimmingCharacters(in: .whitespaces).uppercased(), !n.isEmpty else { return true }
        return n == "UTF-8" || n == "UTF8"
    }

    /// One-shot conversion; nil when the charset is unknown.
    public static func convert(_ bytes: [UInt8], from: String, to: String) -> [UInt8]? {
        guard let c = IconvStream(from: from, to: to) else { return nil }
        return c.convert(bytes[...], flush: true)
    }
}

/// Stateful converter: keeps an incomplete multibyte sequence for the next chunk.
public final class IconvStream {
    private let cd: iconv_t
    private var pending: [UInt8] = []

    public init?(from: String, to: String) {
        let handle = iconv_open(to, from)
        guard let handle, Int(bitPattern: handle) != -1 else { return nil }
        cd = handle
    }

    deinit { iconv_close(cd) }

    public func convert(_ input: ArraySlice<UInt8>, flush: Bool = false) -> [UInt8] {
        var source = pending + input
        pending = []
        guard !source.isEmpty else { return [] }
        var output: [UInt8] = []
        output.reserveCapacity(source.count * 2)
        var buffer = [UInt8](repeating: 0, count: max(64, source.count * 4))
        var offset = 0
        while offset < source.count {
            var inLeft = source.count - offset
            var outLeft = buffer.count
            let result: Int = source.withUnsafeMutableBufferPointer { src in
                buffer.withUnsafeMutableBufferPointer { dst in
                    var inPtr: UnsafeMutablePointer<CChar>? = UnsafeMutableRawPointer(src.baseAddress! + offset).assumingMemoryBound(to: CChar.self)
                    var outPtr: UnsafeMutablePointer<CChar>? = UnsafeMutableRawPointer(dst.baseAddress!).assumingMemoryBound(to: CChar.self)
                    return iconv(cd, &inPtr, &inLeft, &outPtr, &outLeft)
                }
            }
            let consumed = (source.count - offset) - inLeft
            output += buffer[0..<(buffer.count - outLeft)]
            offset += consumed
            if result != -1 { break }
            switch errno {
            case E2BIG:
                continue
            case EINVAL:
                // Incomplete sequence at the end of the chunk.
                if flush {
                    output.append(UInt8(ascii: "?"))
                    offset = source.count
                } else {
                    pending = Array(source[offset...])
                    offset = source.count
                }
            default:
                // EILSEQ: invalid byte — emit a replacement and skip it.
                output.append(UInt8(ascii: "?"))
                offset += 1
            }
        }
        source.removeAll()
        return output
    }
}
