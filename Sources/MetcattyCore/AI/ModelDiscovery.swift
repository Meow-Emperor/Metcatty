// Metcatty — GPL-3.0-or-later.
// Model discovery and the settings "Test connection" probe
// (docs/ai/spec-appendix-providers.md §6–§7).
import Foundation

public struct DiscoveredModel: Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var contextWindow: Int?
    public init(id: String, name: String? = nil, contextWindow: Int? = nil) {
        self.id = id; self.name = name ?? id; self.contextWindow = contextWindow
    }
}

public enum AIModelDiscovery {
    /// Default context window when neither the user nor discovery provides one.
    public static let defaultContextWindow = 128_000

    /// `resolveModelsDiscoveryEndpoint`: openai /models, anthropic /v1/models, google none.
    public static func endpoint(style: ProviderStyle, presetEndpoint: String?) -> String? {
        switch style {
        case .openai: "/models"
        case .anthropic: "/v1/models"
        case .google: presetEndpoint
        }
    }

    /// Base URL used for discovery: no protocol prefixes, no Anthropic /v1 normalization.
    public static func baseURL(_ config: ProviderConfig) -> String {
        var base = BaseURLNormalizer.cleanUserInput(config.baseURL ?? "")
        if base.isEmpty { base = config.providerId.preset.defaultBaseURL }
        if config.providerId == .ollama { base = BaseURLNormalizer.normalizeOllama(base.isEmpty ? "http://localhost:11434/v1" : base) }
        return base
    }

    /// `data[]` or `models[]`; entries need a non-empty string `id`; sorted by name.
    public static func parseModels(_ data: Data) -> [DiscoveredModel]? {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue else { return nil }
        guard let list = root["data"]?.arrayValue ?? root["models"]?.arrayValue else { return nil }
        let models = list.compactMap { item -> DiscoveredModel? in
            guard let o = item.objectValue, let id = o["id"]?.stringValue, !id.isEmpty else { return nil }
            let name = o["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            return DiscoveredModel(id: id, name: name, contextWindow: contextWindow(o))
        }
        return models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `readDiscoveredModelContextWindow`: the first present field wins even when invalid.
    public static func contextWindow(_ o: [String: JSONValue]) -> Int? {
        let keys = ["context_length", "context_window", "contextWindow", "context", "max_context_tokens"]
        let raw = keys.lazy.compactMap { o[$0] }.first(where: { $0 != .null }) ?? o["limit"]?["context"]
        guard let value = raw else { return nil }
        let number: Double?
        switch value {
        case .number(let n): number = n
        case .string(let s): number = Double(s)
        default: number = nil
        }
        guard let n = number, n.isFinite, n > 0 else { return nil }
        return max(1, Int(n.rounded()))
    }

    /// `resolveContextWindow`: user value > discovered value > 128 000.
    public static func effectiveContextWindow(_ config: ProviderConfig, model: String) -> Int {
        if let w = config.contextWindow, w > 0 { return w }
        if let w = config.modelContextWindows?[model], w > 0 { return w }
        return defaultContextWindow
    }

    public struct Result: Sendable {
        public var models: [DiscoveredModel]
        public var error: String?
    }

    /// Discovered models merged after the seeds (defaultModel + preset defaultModels).
    /// Never throws: failures return the seeds plus an error text.
    public static func fetch(_ config: ProviderConfig, apiKey: String?, customHeaders: [String: String] = [:]) async -> Result {
        var seeds: [DiscoveredModel] = []
        for id in [config.defaultModel].compactMap({ $0 }) + config.providerId.preset.defaultModels
        where !id.isEmpty && !seeds.contains(where: { $0.id == id }) {
            seeds.append(DiscoveredModel(id: id))
        }
        let style = config.discoveryStyle
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = endpoint(style: style, presetEndpoint: config.providerId.preset.modelsEndpoint) else {
            return Result(models: seeds, error: nil)
        }
        if config.providerId.requiresAPIKey, key?.isEmpty ?? true { return Result(models: seeds, error: nil) }
        let base = baseURL(config)
        let response = await AIHTTPProbe.get(
            BaseURLNormalizer.probeURL(base, endpoint: endpoint),
            headers: AIHeaders.discoveryHeaders(style: style, apiKey: key, baseURL: base, customHeaders: customHeaders),
            skipTLSVerify: config.skipTLSVerify ?? false)
        guard let status = response.status, (200..<300).contains(status), let data = response.data else {
            let detail = response.error ?? response.status.map { "HTTP \($0)" } ?? "unknown error"
            return Result(models: seeds, error: String(localized: "Failed to fetch models (\(detail))"))
        }
        guard let found = parseModels(data) else {
            return Result(models: seeds, error: String(localized: "Failed to parse response"))
        }
        var merged = seeds
        for m in found {
            if let i = merged.firstIndex(where: { $0.id == m.id }) { merged[i] = m } else { merged.append(m) }
        }
        return Result(models: merged, error: nil)
    }
}

public enum AIConnectionProbe {
    public enum Health: String, Sendable { case ok, warn, error }

    public struct Result: Sendable, Equatable {
        public var health: Health
        public var modelCount: Int?
        public var latencyMs: Int
        public var error: String?

        /// Settings text (spec-appendix-providers.md §7.4).
        public var message: String {
            switch health {
            case .ok: return String(localized: "Connected (\(latencyMs) ms)")
            case .warn:
                if modelCount == 0 || error != nil {
                    return String(localized: "Reached endpoint, but response looks incomplete (\(latencyMs) ms)")
                }
                return String(localized: "Connected, but slow (\(latencyMs) ms)")
            case .error: return String(localized: "Failed (\(error ?? "error"))")
            }
        }
    }

    public enum InputError: Error, LocalizedError, Equatable {
        case missingBaseURL, missingAPIKey
        public var errorDescription: String? {
            switch self {
            case .missingBaseURL: String(localized: "Enter a Base URL first")
            case .missingAPIKey: String(localized: "Enter an API key first")
            }
        }
    }

    /// `classifyProviderProbeResponse`.
    public static func classify(status: Int?, body: Data?, latencyMs: Int, error: String? = nil,
                                slowThresholdMs: Int = 3000) -> Result {
        let s = status ?? 0
        if s == 404 { return Result(health: .warn, modelCount: nil, latencyMs: latencyMs, error: error ?? "Model list not available (HTTP 404)") }
        guard (200..<300).contains(s) else {
            return Result(health: .error, modelCount: nil, latencyMs: latencyMs, error: error ?? (s != 0 ? "HTTP \(s)" : "Request failed"))
        }
        guard let body, let root = try? JSONDecoder().decode(JSONValue.self, from: body).objectValue,
              let list = root["data"]?.arrayValue ?? root["models"]?.arrayValue else {
            return Result(health: .warn, modelCount: nil, latencyMs: latencyMs, error: "Unexpected response body")
        }
        let count = list.filter { item in
            let id = item["id"]?.stringValue ?? "", name = item["name"]?.stringValue ?? ""
            return !id.isEmpty || !name.isEmpty
        }.count
        let health: Health = (count == 0 || latencyMs >= slowThresholdMs) ? .warn : .ok
        return Result(health: health, modelCount: count, latencyMs: latencyMs, error: nil)
    }

    /// Runs the probe: GET {base}{models endpoint} with discovery headers.
    public static func run(_ config: ProviderConfig, apiKey: String?, customHeaders: [String: String] = [:]) async throws -> Result {
        let base = AIModelDiscovery.baseURL(config)
        guard !base.isEmpty else { throw InputError.missingBaseURL }
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if config.providerId.requiresAPIKey, key.isEmpty { throw InputError.missingAPIKey }
        let style = config.discoveryStyle
        let endpoint = style == .google ? "/models" : (AIModelDiscovery.endpoint(style: style, presetEndpoint: nil) ?? "/models")
        let start = Date()
        let response = await AIHTTPProbe.get(
            BaseURLNormalizer.probeURL(base, endpoint: endpoint),
            headers: AIHeaders.discoveryHeaders(style: style, apiKey: key.isEmpty ? nil : key, baseURL: base, customHeaders: customHeaders),
            skipTLSVerify: config.skipTLSVerify ?? false)
        let latency = Int(Date().timeIntervalSince(start) * 1000)
        return classify(status: response.status, body: response.data, latencyMs: latency, error: response.error)
    }
}

/// Small non-streaming GET used by discovery and the probe: 30 s timeout, ≤ 10 MB, no redirects.
enum AIHTTPProbe {
    struct Response: Sendable {
        var status: Int?
        var data: Data?
        var error: String?
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    static func get(_ urlString: String, headers: [String: String], skipTLSVerify: Bool) async -> Response {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return Response(status: nil, data: nil, error: "Only HTTP(S) URLs are allowed")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        do {
            let delegate = ProbeDelegate(skipTLSVerify: skipTLSVerify)
            let (data, response) = try await session.data(for: request, delegate: delegate)
            if data.count > 10 * 1024 * 1024 { return Response(status: nil, data: nil, error: "Response body exceeded maximum size (10MB)") }
            return Response(status: (response as? HTTPURLResponse)?.statusCode, data: data, error: nil)
        } catch {
            return Response(status: 0, data: nil, error: error.localizedDescription)
        }
    }
}

private final class ProbeDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let skipTLSVerify: Bool
    init(skipTLSVerify: Bool) { self.skipTLSVerify = skipTLSVerify }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard skipTLSVerify, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              !challenge.protectionSpace.isProxy(), let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// Non-streaming requests do not follow redirects (Netcatty followRedirects = false).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
