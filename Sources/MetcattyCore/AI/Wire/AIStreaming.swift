// Metcatty — GPL-3.0-or-later.
// Streaming transport for all wire codecs (docs/ai/spec-appendix-protocols.md
// §0, §7, §8.1–§8.3): SSE over URLSession.bytes, non-SSE detection, retries
// before output, idle/total timeouts, skipTLSVerify, and the "model does not
// support tools" fallback.
import Foundation

public struct AITimeouts: Sendable, Equatable {
    /// No data at all for this long (thinking tokens count) → error. Netcatty default 120 s.
    public var idle: TimeInterval
    /// Hard limit for one HTTP stream. Netcatty default 30 min.
    public var total: TimeInterval

    public init(idle: TimeInterval = 120, total: TimeInterval = 30 * 60) {
        self.idle = idle; self.total = total
    }
}

/// A stream failed after output was already produced; `partial` holds what arrived.
public struct AIStreamFailure: Error, LocalizedError, Sendable {
    public var partial: AICompletion
    public var error: AIProviderError
    /// Set when the connection itself broke mid-stream (keeps the "network" classification).
    public var network: URLError? = nil
    public var errorDescription: String? { error.errorDescription }

    public init(partial: AICompletion, error: AIProviderError, network: URLError? = nil) {
        self.partial = partial; self.error = error; self.network = network
    }
}

extension AIClient {
    public typealias EventSink = @Sendable (AIStreamEvent) async -> Void

    /// Streams one model step. `onEvent` receives every event in order.
    /// Retries (2 s, 4 s, honoring Retry-After ≤ 60 s) only before any output;
    /// falls back to a request without tools once when the model rejects them.
    public func complete(messages: [AIMessage], onEvent: EventSink? = nil) async throws -> AICompletion {
        let filtered = AIReplay.filter(messages, source: target.replaySource)
        let useTools = !tools.isEmpty
        do {
            return try await completeWithRetries(messages: filtered, includeTools: useTools, onEvent: onEvent)
        } catch let error as AIProviderError where useTools && Self.isToolsUnsupported(error) {
            var completion = try await completeWithRetries(
                messages: AIReplay.foldToolHistory(filtered), includeTools: false, onEvent: onEvent)
            completion.toolsWereDisabled = true
            return completion
        }
    }

    /// `does not support tools` & co. with HTTP 400 / 422 (§1.10).
    public static func isToolsUnsupported(_ error: AIProviderError) -> Bool {
        guard error.status == 400 || error.status == 422 || error.status == nil else { return false }
        let text = (error.message + " " + (error.body ?? "")).lowercased()
        let pattern = #"does not support tools|tools? (is|are) not supported|tool[_ ]?calling (is )?not supported|function calling (is )?not supported|unsupported parameter.*tools"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private func completeWithRetries(messages: [AIMessage], includeTools: Bool, onEvent: EventSink?) async throws -> AICompletion {
        var attempt = 0
        while true {
            do {
                return try await streamOnce(messages: messages, includeTools: includeTools, onEvent: onEvent)
            } catch {
                guard attempt < maxRetries, let delay = Self.retryDelay(for: error, attempt: attempt) else { throw error }
                attempt += 1
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// Delay before retry `attempt + 1`, or nil when the error is not retryable.
    static func retryDelay(for error: Error, attempt: Int) -> TimeInterval? {
        let backoff = 2.0 * pow(2.0, Double(attempt))
        if let e = error as? AIProviderError {
            guard e.isRetryable else { return nil }
            if let after = e.retryAfter, after >= 0, after <= 60 { return after }
            return backoff
        }
        if let url = error as? URLError, isRetryableNetworkError(url) { return backoff }
        return nil
    }

    static func isRetryableNetworkError(_ error: URLError) -> Bool {
        switch error.code {
        case .cancelled, .userCancelledAuthentication, .badURL, .unsupportedURL,
             .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed:
            return false
        default:
            return true
        }
    }

    // MARK: One HTTP stream

    func makeRequest(messages: [AIMessage], includeTools: Bool) throws -> URLRequest {
        let codec = target.codec
        let opts = options(stream: true, includeTools: includeTools)
        guard let url = codec.url(baseURL: target.baseURL, options: opts), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            throw AIClientError.badURL
        }
        var request = URLRequest(url: url, timeoutInterval: timeouts.idle)
        request.httpMethod = "POST"
        for (k, v) in target.headers { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = try codec.body(messages: messages, options: opts)
        return request
    }

    private func streamOnce(messages: [AIMessage], includeTools: Bool, onEvent: EventSink?) async throws -> AICompletion {
        let request = try makeRequest(messages: messages, includeTools: includeTools)
        let delegate: InsecureTrustDelegate? = target.skipTLSVerify ? InsecureTrustDelegate() : nil
        let timeouts = self.timeouts
        let codec = target.codec
        let source = target.replaySource

        return try await withThrowingTaskGroup(of: AICompletion?.self) { group in
            group.addTask {
                try await Task.sleep(for: .seconds(timeouts.total))
                throw AIProviderError(status: 504, message: "AI stream total deadline exceeded after \(Int(timeouts.total * 1000)) ms")
            }
            group.addTask {
                let (bytes, response) = try await AIHTTPTransport.stream.bytes(for: request, delegate: delegate)
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                guard (200..<300).contains(status) else {
                    throw await Self.httpError(status: status, bytes: bytes, response: http)
                }
                var parser = codec.makeParser()
                var accumulator = AIStreamAccumulator()
                var mode: Bool?  // true = SSE, false = plain body
                var plainBody = ""
                func deliver(_ events: [AIStreamEvent]) async throws {
                    for event in events {
                        accumulator.apply(event)
                        await onEvent?(event)
                        if case .error(let e) = event {
                            throw AIStreamFailure(partial: accumulator.completion(replaySource: source), error: e)
                        }
                    }
                }
                do {
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        if mode == nil {
                            let t = line.trimmingCharacters(in: .whitespaces)
                            if t.isEmpty { continue }
                            mode = t.hasPrefix("data:") || t.hasPrefix("event:") || t.hasPrefix(":") || t.hasPrefix("id:")
                                || (http?.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("event-stream") ?? false)
                        }
                        if mode == true {
                            guard let payload = extractSSEDataPayload(line) else { continue }
                            if payload.trimmingCharacters(in: .whitespaces) == "[DONE]" { continue }
                            try await deliver(try parser.consume(payload))
                        } else {
                            plainBody += line + "\n"
                            if plainBody.utf8.count > 10 * 1024 * 1024 {
                                throw AIProviderError(status: 502, message: "Response body exceeded maximum size (10MB)")
                            }
                        }
                    }
                } catch where accumulator.didOutput {
                    // Failures after output never retry (a retry would replay the
                    // deltas already shown); surface them with the partial reply.
                    throw Self.failureAfterOutput(error, partial: accumulator.completion(replaySource: source))
                }
                if mode == false {
                    try await deliver(try Self.parsePlainBody(plainBody, status: status, parser: &parser))
                }
                try await deliver(parser.finish())
                return accumulator.completion(replaySource: source)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next(), let completion = result else {
                throw AIClientError.emptyResponse
            }
            return completion
        }
    }

    /// Error raised while reading a stream that already produced output.
    /// Provider errors and broken connections become `AIStreamFailure` (never
    /// retried); cancellation and everything else pass through unchanged.
    static func failureAfterOutput(_ error: Error, partial: AICompletion) -> Error {
        if error is AIStreamFailure || AIClient.isCancellation(error) { return error }
        if let e = error as? AIProviderError { return AIStreamFailure(partial: partial, error: e) }
        if let url = error as? URLError {
            return AIStreamFailure(partial: partial, error: AIProviderError(status: nil, message: url.localizedDescription),
                                   network: url)
        }
        return error
    }

    /// A 2xx body that is not SSE: an error object, a non-streaming JSON reply
    /// (servers that ignore `stream: true`), or something else (HTML …).
    static func parsePlainBody(_ body: String, status: Int, parser: inout any AIStreamParser) throws -> [AIStreamEvent] {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let object = parseJSONObject(trimmed) else {
            throw AIProviderError(status: status, message: Self.notJSONMessage(trimmed), body: String(trimmed.prefix(2000)))
        }
        let hasPayload = ["choices", "candidates", "content", "output"].contains { object[$0] != nil }
        if !hasPayload, let error = object["error"], error != .null {
            throw AIProviderError.fromErrorValue(error, body: String(trimmed.prefix(2000)))
        }
        if !hasPayload, object["type"]?.stringValue == "error" {
            throw AIProviderError.fromErrorValue(object["error"] ?? .object(object), body: String(trimmed.prefix(2000)))
        }
        if !hasPayload, let message = ProviderErrorBody.parse(Data(trimmed.utf8))?.displayMessage {
            throw AIProviderError(status: 500, message: message, body: String(trimmed.prefix(2000)))
        }
        return try parser.consume(trimmed)
    }

    static func notJSONMessage(_ body: String) -> String {
        let snippet = String(body.replacingOccurrences(of: "\n", with: " ").prefix(300))
        return "The response is neither SSE nor JSON: \(snippet)"
    }

    /// Non-2xx: read ≤ 64 KB, extract error.message / message / detail / first 500 chars.
    static func httpError(status: Int, bytes: URLSession.AsyncBytes, response: HTTPURLResponse?) async -> AIProviderError {
        var data = Data()
        do {
            for try await b in bytes {
                data.append(b)
                if data.count >= 64 * 1024 { break }
            }
        } catch {}
        let text = String(decoding: data, as: UTF8.self)
        let detail = ProviderErrorBody.parse(data)?.displayMessage
            ?? (text.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: status) : String(text.prefix(500)))
        return AIProviderError(status: status, message: detail, body: String(text.prefix(4000)),
                               retryAfter: retryAfter(response))
    }

    static func retryAfter(_ response: HTTPURLResponse?) -> TimeInterval? {
        guard let response else { return nil }
        if let ms = response.value(forHTTPHeaderField: "retry-after-ms").flatMap(Double.init) { return ms / 1000 }
        guard let value = response.value(forHTTPHeaderField: "retry-after") else { return nil }
        if let seconds = Double(value.trimmingCharacters(in: .whitespaces)) { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { $0.timeIntervalSinceNow }
    }
}

/// skipTLSVerify: trust the AI server's certificate (proxy TLS untouched).
final class InsecureTrustDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              !challenge.protectionSpace.isProxy(), let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

// MARK: - Error classification (§7.1)

public struct AIErrorInfo: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable { case requestTooLarge, gateway, html, parse, auth, rateLimit, network, timeout, unknown }
    public var kind: Kind
    public var message: String
    public var retryable: Bool

    public init(kind: Kind, message: String, retryable: Bool) {
        self.kind = kind; self.message = message; self.retryable = retryable
    }
}

public enum AIErrorClassifier {
    public static func classify(_ error: Error) -> AIErrorInfo {
        let (status, raw, body) = details(error)
        let combined = raw + "\n" + (body ?? "")
        let sanitized = sanitize(raw)
        if status == 413 || combined.range(of: #"\brequest entity too large\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return AIErrorInfo(kind: .requestTooLarge, message: String(localized: "Request too large (HTTP 413). The AI gateway rejected the payload — usually the request body exceeded a proxy's size limit (for example nginx client_max_body_size). Try a shorter message or raise the proxy limit.\n\nRaw: \(sanitized)"), retryable: false)
        }
        if let status, [502, 503, 504].contains(status) {
            return AIErrorInfo(kind: .gateway, message: String(localized: "AI gateway error (HTTP \(status)). The proxy in front of the provider returned an error — the upstream AI service may be unreachable or timing out.\n\nRaw: \(sanitized)"), retryable: true)
        }
        if looksLikeHTML(raw) || looksLikeHTML(body ?? "") {
            return AIErrorInfo(kind: .html, message: String(localized: "The server returned an HTML page instead of a JSON response. A proxy (nginx / CDN / gateway) between you and the AI provider probably intercepted the request — commonly a size limit, an auth failure or the upstream service being down.\n\nRaw: \(sanitized)"), retryable: false)
        }
        if error is DecodingError || (error as? AIClientError).map({ if case .decoding = $0 { true } else { false } }) == true
            || raw.contains("neither SSE nor JSON") {
            return AIErrorInfo(kind: .parse, message: String(localized: "The AI response could not be parsed. A proxy may have replaced or truncated the response body, or the provider returned a non-standard format.\n\nRaw: \(sanitized)"), retryable: false)
        }
        if status == 401 || status == 403 {
            return AIErrorInfo(kind: .auth, message: String(localized: "The provider rejected the credentials (HTTP \(status ?? 401)). Check the API key and the base URL in Settings → Catty Agent.\n\nRaw: \(sanitized)"), retryable: false)
        }
        if status == 429 {
            return AIErrorInfo(kind: .rateLimit, message: String(localized: "Rate limited or out of quota (HTTP 429). Wait a moment or check your plan.\n\nRaw: \(sanitized)"), retryable: true)
        }
        if let url = (error as? URLError) ?? (error as? AIStreamFailure)?.network {
            if url.code == .timedOut {
                return AIErrorInfo(kind: .timeout, message: String(localized: "The AI provider did not respond in time.\n\nRaw: \(sanitized)"), retryable: true)
            }
            return AIErrorInfo(kind: .network, message: String(localized: "Could not reach the AI provider: \(sanitized)"), retryable: true)
        }
        return AIErrorInfo(kind: .unknown, message: sanitized, retryable: false)
    }

    static func details(_ error: Error) -> (Int?, String, String?) {
        switch error {
        case let e as AIStreamFailure: return (e.error.status, e.error.errorDescription ?? e.error.message, e.error.body)
        case let e as AIProviderError: return (e.status, e.errorDescription ?? e.message, e.body)
        case let e as AIClientError:
            if case .http(let code, let body) = e { return (code, e.errorDescription ?? "", body) }
            return (nil, e.errorDescription ?? "\(e)", nil)
        default:
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return (extractStatus(text), text.isEmpty ? "Unknown error" : text, nil)
        }
    }

    static func extractStatus(_ text: String) -> Int? {
        let patterns = [#"\bHTTP\s*(4\d{2}|5\d{2})\b"#, #"\bstatus(?:Code)?\s*[:=]?\s*(4\d{2}|5\d{2})\b"#, #"\bcode\s*[:=]\s*(4\d{2}|5\d{2})\b"#]
        for p in patterns {
            guard let regex = try? NSRegularExpression(pattern: p, options: .caseInsensitive),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { continue }
            return Int(text[r])
        }
        return nil
    }

    public static func looksLikeHTML(_ text: String) -> Bool {
        let lower = text.lowercased()
        let head = lower.drop(while: { $0.isWhitespace }).prefix(200)
        if ["<!doctype html", "<html", "<head", "<body"].contains(where: { head.hasPrefix($0) }) { return true }
        if lower.contains("<!doctype html") || lower.contains("<html>") || lower.contains("<html ") { return true }
        return lower.range(of: #"<center>\s*<h1>"#, options: .regularExpression) != nil
    }

    /// Paths → <path>, credential query URLs → <url-redacted>, ≤ 500 chars.
    public static func sanitize(_ text: String) -> String {
        var s = text.replacingOccurrences(
            of: #"https?://[^\s"']*[?&](key|token|api_key|apikey|secret|access_token|auth)=[^\s"'&]*"#,
            with: "<url-redacted>", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(
            of: #"(?:/Users/|/home/|/tmp/|/var/)[^\s"'`,;)}\]>]*"#, with: "<path>", options: .regularExpression)
        if s.count > 500 { s = String(s.prefix(500)) + "..." }
        return s
    }
}
