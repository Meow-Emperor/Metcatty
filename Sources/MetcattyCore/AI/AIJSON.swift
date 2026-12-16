// Metcatty — GPL-3.0-or-later.
// Lenient JSON helpers for provider responses (docs/ai/spec-appendix-protocols.md §8.8.2).
// Responses from gateways and compatible servers vary: fields go missing,
// change type, or arrive as arrays. Decoding must not fail on those.
import Foundation

/// Any JSON value. Used for tool arguments, pass-through fields and request bodies.
public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 9.0e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Strings are returned as-is; everything else as compact JSON.
    public var jsonString: String {
        if case .string(let s) = self { return s }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    /// True for null, "" and empty containers (Netcatty's `compactAssistantFields`).
    public var isEmptyish: Bool {
        switch self {
        case .null: true
        case .string(let s): s.isEmpty
        case .array(let a): a.isEmpty
        case .object(let o): o.isEmpty
        default: false
        }
    }
}

/// String / Int / Double / Bool all become a String; anything else is nil. Never throws.
public struct LenientString: Decodable, Hashable, Sendable {
    public let value: String?
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let i = try? c.decode(Int.self) { value = String(i) }
        else if let d = try? c.decode(Double.self) { value = String(d) }
        else if let b = try? c.decode(Bool.self) { value = String(b) }
        else { value = nil }
    }
}

/// OpenAI-style `content`: String / null / [{type:"text"|"output_text", text}].
public struct FlexibleText: Decodable, Sendable {
    public let text: String?
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { text = nil; return }
        if let s = try? c.decode(String.self) { text = s; return }
        if let parts = try? c.decode([JSONValue].self) {
            let pieces = parts.compactMap { part -> String? in
                switch part {
                case .string(let s): return s
                case .object(let o): return o["text"]?.stringValue
                default: return nil
                }
            }
            text = pieces.isEmpty ? nil : pieces.joined()
            return
        }
        text = nil
    }
}

/// Error bodies: {"error":"…"} / {"error":{message,type,code}} / {"message":…} / {"detail":…}.
public struct ProviderErrorBody: Decodable, Sendable {
    public struct Inner: Decodable, Sendable {
        public let message: String?
        public let type: String?
        public let code: LenientString?
    }
    public let error: Inner?
    public let errorText: String?
    public let message: String?
    public let detail: String?

    enum CodingKeys: String, CodingKey { case error, message, detail }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        error = try? c.decodeIfPresent(Inner.self, forKey: .error)
        errorText = error == nil ? (try? c.decodeIfPresent(String.self, forKey: .error)) : nil
        message = try? c.decodeIfPresent(String.self, forKey: .message)
        detail = (try? c.decodeIfPresent(LenientString.self, forKey: .detail))?.value
    }

    /// error.message → error (string) → message → detail; also error.type / code when nothing else.
    public var displayMessage: String? {
        let candidates = [error?.message, errorText, message, detail, error?.type, error?.code?.value]
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    /// Parses `data` as an error body. Returns nil when there is no recognizable error.
    public static func parse(_ data: Data) -> ProviderErrorBody? {
        guard let body = try? JSONDecoder().decode(ProviderErrorBody.self, from: data) else { return nil }
        return body.displayMessage == nil ? nil : body
    }
}
