// Metcatty — GPL-3.0-or-later.
// Network side of the in-app updater: the release JSON, the checksum file and
// the dmg. Connections to GitHub fail now and then, so everything is retried;
// redirects may only lead to GitHub's own file servers.
import Foundation
import MetcattyCore

enum UpdateError: LocalizedError, Equatable {
    case offline
    case network(String)
    case rateLimited(Date?)
    case http(Int)
    case badRelease
    case noPackage
    case untrustedAddress
    case noChecksum
    case checksumMismatch
    case badImage
    case badPackage(String)
    case cannotReplace(String)
    case file(String)

    var errorDescription: String? {
        switch self {
        case .offline: String(localized: "No internet connection.")
        case .network(let reason): String(localized: "Can't reach GitHub: \(reason)")
        case .rateLimited(let date?):
            String(localized: "GitHub allows no more requests from this network for now. Try again after \(date.formatted(date: .omitted, time: .shortened)).")
        case .rateLimited(nil): String(localized: "GitHub allows no more requests from this network for now. Try again later.")
        case .http(let code): String(localized: "GitHub answered with error \(code).")
        case .badRelease: String(localized: "The release information can't be read.")
        case .noPackage: String(localized: "This release has no installer for this Mac.")
        case .untrustedAddress: String(localized: "The download address of this release is not trusted.")
        case .noChecksum: String(localized: "This release has no checksum, so the download can't be verified.")
        case .checksumMismatch: String(localized: "The downloaded file is damaged: its checksum doesn't match.")
        case .badImage: String(localized: "The downloaded disk image can't be opened.")
        case .badPackage(let reason): String(localized: "The downloaded app was rejected: \(reason)")
        case .file(let reason): String(localized: "The update can't be saved: \(reason)")
        case .cannotReplace(let reason): String(localized: "Metcatty can't be replaced in its folder: \(reason)")
        }
    }

    init(_ error: Error) {
        switch error {
        case let e as UpdateError: self = e
        case let e as ReleaseFeedError:
            switch e {
            case .malformed, .badVersion: self = .badRelease
            case .noPackage: self = .noPackage
            case .untrustedAddress: self = .untrustedAddress
            case .noChecksum: self = .noChecksum
            }
        case let e as URLError where [.notConnectedToInternet, .dataNotAllowed].contains(e.code): self = .offline
        case let e as URLError: self = .network(e.localizedDescription)
        default: self = .file(error.localizedDescription)
        }
    }
}

struct UpdateClient: Sendable {
    let source: ReleaseSource
    var attempts = 3
    /// The user is watching and can cancel, so a download is tried for longer.
    var downloadAttempts = 6
    var retryDelay: Duration = .seconds(2)

    func latestRelease() async throws -> ReleaseInfo {
        var request = URLRequest(url: source.latestURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return try ReleaseInfo(json: await fetch(request), source: source)
    }

    /// The expected hash of `package`: from the release JSON, else from SHA256SUMS.txt.
    func checksum(of package: ReleasePackage) async throws -> String {
        if let sha = package.sha256 { return sha }
        guard let url = package.checksumsURL else { throw UpdateError.noChecksum }
        let text = String(decoding: try await fetch(URLRequest(url: url)), as: UTF8.self)
        guard let sha = ReleaseInfo.sha256(of: package.name, inChecksums: text) else { throw UpdateError.noChecksum }
        return sha
    }

    /// Downloads to `file`; `progress` gets 0…1, at most once per percent.
    func download(_ package: ReleasePackage, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        var resume: Data?
        var fruitless = 0
        try await retrying(downloadAttempts, offline: true) {
            let job = UpdateDownload(source: source, package: package, file: file, progress: progress)
            let resuming = resume != nil
            do { try await job.run(resume: resume) } catch {
                if resuming, case UpdateError.http = error {
                    // The address of the partial download has expired: start over.
                    resume = nil
                    throw URLError(.networkConnectionLost)
                }
                // Continue where the connection broke, but not for ever if that leads nowhere.
                if job.receivedData {
                    fruitless = 0
                    resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                } else {
                    fruitless += 1
                    if fruitless >= 3 { resume = nil }
                }
                throw error
            }
        }
    }

    // MARK: Requests

    private func fetch(_ request: URLRequest) async throws -> Data {
        try await retrying(attempts) {
            let session = URLSession(configuration: Self.configuration)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request, delegate: RedirectGuard(source: source))
            try Self.checkStatus(response)
            guard data.count <= 2 << 20 else { throw UpdateError.badRelease }
            return data
        }
    }

    /// Runs `body` until it succeeds, fails for good or was tried `attempts` times.
    /// `offline`: also when there is no network at all.
    private func retrying<T>(_ attempts: Int, offline: Bool = false, _ body: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do { return try await body() } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                let isOffline = UpdateError(error) == .offline
                guard attempt < attempts, isOffline ? offline : Self.isTemporary(error) else { throw error }
                try await Task.sleep(for: retryDelay * attempt)
                attempt += 1
            }
        }
    }

    private static func isTemporary(_ error: Error) -> Bool {
        switch error {
        case UpdateError.http(let code): code >= 500 || code == 408
        case let e as URLError: ![.cancelled, .unsupportedURL, .badURL].contains(e.code)
        default: false
        }
    }

    /// Nothing is cached or remembered between sessions.
    fileprivate static var configuration: URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 3600
        c.httpAdditionalHeaders = ["User-Agent": "Metcatty"]
        return c
    }

    fileprivate static func checkStatus(_ response: URLResponse?) throws {
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badRelease }
        switch http.statusCode {
        case 200, 206: return
        case 403 where http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" || http.value(forHTTPHeaderField: "Retry-After") != nil, 429:
            let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
            throw UpdateError.rateLimited(reset.flatMap { $0 > Date() ? $0 : nil })
        default: throw UpdateError.http(http.statusCode)
        }
    }
}

private class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let source: ReleaseSource
    init(source: ReleaseSource) { self.source = source }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(source.allowsRedirect(to:)) == true ? request : nil)
    }
}

/// One download attempt. Delegate calls arrive on the session's serial queue.
private final class UpdateDownload: RedirectGuard, URLSessionDownloadDelegate, @unchecked Sendable {
    private let package: ReleasePackage
    private let file: URL
    private let progress: @Sendable (Double) -> Void
    private var failure: Error?
    private var percent = -1
    /// Read after `run` has returned.
    private(set) var receivedData = false
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    init(source: ReleaseSource, package: ReleasePackage, file: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.package = package
        self.file = file
        self.progress = progress
        super.init(source: source)
    }

    func run(resume: Data?) async throws {
        let session = URLSession(configuration: UpdateClient.configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = resume.map(session.downloadTask(withResumeData:)) ?? session.downloadTask(with: package.url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                lock.lock()
                let early = result
                if early == nil { continuation = c }
                lock.unlock()
                if let early { c.resume(with: early) } else { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        receivedData = true
        guard totalBytesWritten <= package.size else {
            failure = UpdateError.checksumMismatch
            downloadTask.cancel()
            return
        }
        let now = Int(totalBytesWritten * 100 / package.size)
        if now != percent {
            percent = now
            progress(Double(now) / 100)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // `location` is deleted as soon as this method returns.
        do {
            try UpdateClient.checkStatus(downloadTask.response)
            let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard size.map(Int64.init) == package.size else { throw UpdateError.checksumMismatch }
            try FileManager.default.moveItem(at: location, to: file)
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: Result<Void, Error> = (failure ?? error).map { .failure($0) } ?? .success(())
        lock.lock()
        let waiting = continuation
        continuation = nil
        result = outcome
        lock.unlock()
        waiting?.resume(with: outcome)
    }
}
