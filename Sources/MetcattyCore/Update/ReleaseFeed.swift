// Metcatty — GPL-3.0-or-later.
// Reads the "latest release" JSON of the GitHub API and picks the dmg for a
// Mac. Everything in it is untrusted input: download addresses must point at
// this repository's release files and every package needs a SHA-256.
import Foundation

public enum MacArchitecture: String, Sendable, CaseIterable {
    case arm64, x86_64
}

/// Where releases come from. Only debug self tests use anything but `github`.
public struct ReleaseSource: Sendable {
    public let latestURL: URL
    /// Release files live at `<downloadBase>/<tag>/<file name>`.
    public let downloadBase: URL
    public let pageURL: URL

    public init(latestURL: URL, downloadBase: URL, pageURL: URL) {
        self.latestURL = latestURL
        self.downloadBase = downloadBase
        self.pageURL = pageURL
    }

    public static let github = ReleaseSource(
        latestURL: URL(string: "https://api.github.com/repos/Meow-Emperor/Metcatty/releases/latest")!,
        downloadBase: URL(string: "https://github.com/Meow-Emperor/Metcatty/releases/download")!,
        pageURL: URL(string: "https://github.com/Meow-Emperor/Metcatty/releases")!)

    /// Whether `url` is exactly the file `name` of release `tag`.
    public func isReleaseFile(_ url: URL, tag: String, name: String) -> Bool {
        Self.sameOrigin(url, downloadBase) && url.user == nil && url.password == nil
            && url.query == nil && url.fragment == nil
            && url.path == "\(downloadBase.path)/\(tag)/\(name)"
    }

    /// GitHub answers a download with a redirect to its file servers.
    public func allowsRedirect(to url: URL) -> Bool {
        if Self.sameOrigin(url, downloadBase) || Self.sameOrigin(url, latestURL) { return true }
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host.hasSuffix(".githubusercontent.com")
    }

    private static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && a.port == b.port
    }
}

public enum ReleaseFeedError: Error, Equatable {
    /// Not a release JSON, or a draft / pre-release.
    case malformed
    case badVersion(String)
    case noPackage(MacArchitecture)
    case untrustedAddress
    case noChecksum
}

/// The dmg for one architecture.
public struct ReleasePackage: Sendable, Equatable {
    public let name: String
    public let url: URL
    public let size: Int64
    /// Lowercase hex; nil = look it up in `checksumsURL`.
    public let sha256: String?
    public let checksumsURL: URL?
}

public struct ReleaseInfo: Sendable {
    public let version: AppVersion
    public let tag: String
    public let pageURL: URL
    public let publishedAt: Date?
    /// Markdown, without the download and install instructions.
    public let notes: String
    private let assets: [Asset]
    private let source: ReleaseSource

    static let checksumsName = "SHA256SUMS.txt"
    static let maxPackageSize: Int64 = 500 * 1024 * 1024
    static let maxNotesLength = 20_000

    private struct Asset: Decodable, Sendable {
        let name: String
        let size: Int64?
        let digest: String?
        let state: String?
        let browser_download_url: String?
    }

    private struct Payload: Decodable {
        let tag_name: String
        let html_url: String?
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let published_at: String?
        let assets: [Asset]?
    }

    public init(json: Data, source: ReleaseSource = .github) throws {
        guard let p = try? JSONDecoder().decode(Payload.self, from: json), p.draft != true, p.prerelease != true else {
            throw ReleaseFeedError.malformed
        }
        guard let version = AppVersion(p.tag_name) else { throw ReleaseFeedError.badVersion(p.tag_name) }
        self.version = version
        tag = p.tag_name
        assets = p.assets ?? []
        self.source = source
        publishedAt = p.published_at.flatMap { ISO8601DateFormatter().date(from: $0) }
        notes = Self.changes(in: p.body ?? "")
        let page = source.pageURL.absoluteString
        pageURL = p.html_url.flatMap { $0.hasPrefix(page + "/") ? URL(string: $0) : nil } ?? source.pageURL
    }

    /// The dmg for `architecture` (exact file name, trusted address, checksum available).
    public func package(for architecture: MacArchitecture) throws -> ReleasePackage {
        let name = "Metcatty-\(version)-\(architecture.rawValue).dmg"
        guard let asset = assets.first(where: { $0.name == name && ($0.state ?? "uploaded") == "uploaded" }),
              let size = asset.size, size > 0, size <= Self.maxPackageSize else {
            throw ReleaseFeedError.noPackage(architecture)
        }
        guard let url = fileURL(asset) else { throw ReleaseFeedError.untrustedAddress }
        let sha = asset.digest.flatMap(Self.sha256(fromDigest:))
        let sums = assets.first { $0.name == Self.checksumsName }.flatMap(fileURL)
        guard sha != nil || sums != nil else { throw ReleaseFeedError.noChecksum }
        return ReleasePackage(name: name, url: url, size: size, sha256: sha, checksumsURL: sums)
    }

    /// Automatic checks stay quiet about a skipped version, manual ones don't.
    public func isOffered(current: AppVersion, skipped: String?, manual: Bool) -> Bool {
        guard version > current else { return false }
        return manual || skipped.flatMap(AppVersion.init) != version
    }

    private func fileURL(_ asset: Asset) -> URL? {
        asset.browser_download_url.flatMap(URL.init(string:)).flatMap {
            source.isReleaseFile($0, tag: tag, name: asset.name) ? $0 : nil
        }
    }

    // MARK: Checksums

    /// `sha256:<hex>` → hex.
    static func sha256(fromDigest digest: String) -> String? {
        let parts = digest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].lowercased() == "sha256" else { return nil }
        return normalizedSHA256(parts[1])
    }

    /// The hash of `name` in `shasum` output (`<hex>  <name>` / `<hex> *<name>`).
    public static func sha256(of name: String, inChecksums text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            var file = parts[1].trimmingCharacters(in: .whitespaces)
            if file.hasPrefix("*") { file.removeFirst() }
            if file == name { return normalizedSHA256(parts[0]) }
        }
        return nil
    }

    private static func normalizedSHA256(_ hex: some StringProtocol) -> String? {
        let h = hex.lowercased()
        return h.count == 64 && h.allSatisfy { $0.isASCII && $0.isHexDigit } ? h : nil
    }

    // MARK: Notes

    /// release.yml starts every description with "which file" and "how to
    /// install" sections; the updater only shows what comes besides them.
    static func changes(in body: String) -> String {
        var kept: [Substring] = []
        var changelog: Substring?
        var skipping = false
        var fenced = false
        for line in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("```") { fenced.toggle() }
            if !fenced {
                if line.hasPrefix("## ") {
                    let title = line.dropFirst(3)
                    skipping = title.hasPrefix("下载哪个") || title.hasPrefix("安装 / Install")
                } else if line.hasPrefix("**Full Changelog**") {
                    changelog = line
                    continue
                }
            }
            if !skipping { kept.append(line) }
        }
        var text = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > maxNotesLength { text = text.prefix(maxNotesLength) + "…" }
        if let changelog { text += (text.isEmpty ? "" : "\n\n") + changelog }
        return text
    }
}
