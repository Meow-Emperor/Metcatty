// Metcatty — GPL-3.0-or-later.
// URLSession pair used for every AI HTTP request (chat streams, model lists).
//
// Why: providers behind Cloudflare publish an HTTPS DNS record with
// `alpn="h3,h2"`, so URLSession talks HTTP/3 (QUIC over UDP 443) from the very
// first request. On networks that throttle UDP 443 the QUIC handshake
// succeeds and the request stream then stalls: after ~7 s URLSession reports
// NSURLErrorNetworkConnectionLost (-1005) or a timeout, and a POST is never
// retried over TCP. Capping TLS at 1.2 makes QUIC impossible (it requires
// TLS 1.3), so requests use HTTP/2 or HTTP/1.1 over TCP. A host that refuses
// TLS 1.2 is retried once on the default session and remembered.
import Foundation
import Security

final class AIHTTPTransport: @unchecked Sendable {
    /// Streaming chat requests (per-request idle timeout is set on the URLRequest).
    static let stream = AIHTTPTransport(requestTimeout: 120, resourceTimeout: 30 * 60)
    /// Short GET probes (model discovery, connection checks).
    static let probe = AIHTTPTransport(requestTimeout: 30, resourceTimeout: 30)

    private let tcp: URLSession
    private let standard: URLSession
    private let lock = NSLock()
    private var tls13OnlyHosts: Set<String> = []

    init(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) {
        func make(capTLS: Bool) -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = requestTimeout
            config.timeoutIntervalForResource = resourceTimeout
            config.httpCookieStorage = nil
            config.urlCache = nil
            if capTLS { config.tlsMaximumSupportedProtocolVersion = .TLSv12 }
            return URLSession(configuration: config)
        }
        tcp = make(capTLS: true)
        standard = make(capTLS: false)
    }

    func bytes(for request: URLRequest, delegate: URLSessionTaskDelegate?) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try await perform(request) { session in try await session.bytes(for: request, delegate: delegate) }
    }

    func data(for request: URLRequest, delegate: URLSessionTaskDelegate?) async throws -> (Data, URLResponse) {
        try await perform(request) { session in try await session.data(for: request, delegate: delegate) }
    }

    private func perform<T>(_ request: URLRequest, _ operation: (URLSession) async throws -> T) async throws -> T {
        let host = request.url?.host?.lowercased() ?? ""
        if isTLS13Only(host) { return try await operation(standard) }
        do {
            return try await operation(tcp)
        } catch let error as URLError where Self.isTLSVersionFailure(error) {
            markTLS13Only(host)
            return try await operation(standard)
        }
    }

    /// The TLS handshake itself failed (e.g. protocol_version alert from a TLS 1.3-only server).
    static func isTLSVersionFailure(_ error: URLError) -> Bool {
        error.code == .secureConnectionFailed
    }

    func isTLS13Only(_ host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tls13OnlyHosts.contains(host)
    }

    private func markTLS13Only(_ host: String) {
        guard !host.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        tls13OnlyHosts.insert(host)
    }

    /// Test hook: the configured TLS ceiling of the preferred session.
    var preferredMaxTLS: tls_protocol_version_t { tcp.configuration.tlsMaximumSupportedProtocolVersion }
}
