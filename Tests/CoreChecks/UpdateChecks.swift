// Metcatty — GPL-3.0-or-later.
// Version comparison and release parsing of the in-app updater.
import Foundation
import MetcattyCore

@MainActor
func runUpdateChecks() {
    run("updateVersionOrder", updateVersionOrder)
    run("updateVersionInvalid", updateVersionInvalid)
    run("updateReleaseParsing", updateReleaseParsing)
    run("updateReleaseRejected", updateReleaseRejected)
    run("updateReleaseAddresses", updateReleaseAddresses)
    run("updateReleaseChecksums", updateReleaseChecksums)
    run("updateSkippedVersion", updateSkippedVersion)
    run("updateReleaseNotes", updateReleaseNotes)
}

private let base = "https://github.com/Meow-Emperor/Metcatty/releases/download"
private let hashA = String(repeating: "a1", count: 32)
private let hashB = String(repeating: "b2", count: 32)

private func asset(_ name: String, tag: String = "v0.2.0", url: String? = nil, digest: String? = "sha256:" + hashA, size: Int = 1000) -> [String: Any] {
    var a: [String: Any] = ["name": name, "size": size, "state": "uploaded", "browser_download_url": url ?? "\(base)/\(tag)/\(name)"]
    a["digest"] = digest ?? NSNull()
    return a
}

private func release(tag: String = "v0.2.0", assets: [[String: Any]], extra: [String: Any] = [:]) throws -> ReleaseInfo {
    var json: [String: Any] = ["tag_name": tag, "draft": false, "prerelease": false, "assets": assets,
                               "html_url": "https://github.com/Meow-Emperor/Metcatty/releases/tag/\(tag)"]
    json.merge(extra) { $1 }
    return try ReleaseInfo(json: JSONSerialization.data(withJSONObject: json))
}

private func error(_ body: () throws -> Void) -> ReleaseFeedError? {
    do { try body(); return nil } catch { return error as? ReleaseFeedError }
}

func updateVersionOrder() throws {
    func v(_ s: String) throws -> AppVersion {
        guard let v = AppVersion(s) else { throw CocoaError(.formatting) }
        return v
    }
    let ascending = ["0.1.0", "0.1.9", "0.1.10", "0.2.0-alpha", "0.2.0-alpha.1", "0.2.0-beta.2", "0.2.0-beta.10", "0.2.0-beta.rc", "0.2.0", "0.2.0.1", "1.0"]
    for (i, a) in ascending.enumerated() {
        for (j, b) in ascending.enumerated() {
            try check((v(a) < v(b)) == (i < j))
            try check((v(a) == v(b)) == (i == j))
        }
    }
    try check(v("v1.2") == v("1.2.0"))
    try check(v("v1.2.3-beta.1").description == "1.2.3-beta.1")
}

func updateVersionInvalid() {
    for bad in ["", "v", "1..2", "1.x", "1.2.", "-beta", "1.2-", "1.2-a..b", "1.2-a b", "latest", "1.2+3", "٣.1", "99999999999999999999", "1.-2"] {
        check(AppVersion(bad) == nil)
    }
}

func updateReleaseParsing() throws {
    let r = try release(assets: [
        asset("Metcatty-0.2.0-arm64.dmg"), asset("Metcatty-0.2.0-x86_64.dmg", digest: "sha256:" + hashB.uppercased()), asset("SHA256SUMS.txt"),
    ], extra: ["published_at": "2026-12-31T01:13:23Z"])
    check(r.version == AppVersion("0.2.0"))
    check(r.publishedAt == Date(timeIntervalSince1970: 1_798_679_603))
    check(r.pageURL.absoluteString == "https://github.com/Meow-Emperor/Metcatty/releases/tag/v0.2.0")
    let arm = try r.package(for: .arm64)
    check(arm.name == "Metcatty-0.2.0-arm64.dmg" && arm.sha256 == hashA && arm.size == 1000)
    try check(r.package(for: .x86_64).sha256 == hashB)
}

func updateReleaseRejected() throws {
    check(error { _ = try ReleaseInfo(json: Data("[]".utf8)) } == .malformed)
    check(error { _ = try ReleaseInfo(json: Data("{\"message\":\"Not Found\"}".utf8)) } == .malformed)
    check(error { _ = try release(assets: [], extra: ["draft": true]) } == .malformed)
    check(error { _ = try release(assets: [], extra: ["prerelease": true]) } == .malformed)
    check(error { _ = try release(tag: "nightly", assets: []) } == .badVersion("nightly"))
    // Other architecture only, other version, empty or oversized file.
    let intel = try release(assets: [asset("Metcatty-0.2.0-x86_64.dmg")])
    check(error { _ = try intel.package(for: .arm64) } == .noPackage(.arm64))
    let stale = try release(assets: [asset("Metcatty-0.1.9-arm64.dmg")])
    check(error { _ = try stale.package(for: .arm64) } == .noPackage(.arm64))
    let empty = try release(assets: [asset("Metcatty-0.2.0-arm64.dmg", size: 0)])
    check(error { _ = try empty.package(for: .arm64) } == .noPackage(.arm64))
    let huge = try release(assets: [asset("Metcatty-0.2.0-arm64.dmg", size: 2_000_000_000)])
    check(error { _ = try huge.package(for: .arm64) } == .noPackage(.arm64))
    // Missing optional fields.
    let bare = try ReleaseInfo(json: Data("{\"tag_name\":\"v0.2.0\"}".utf8))
    check(bare.notes.isEmpty && bare.pageURL == ReleaseSource.github.pageURL)
    check(error { _ = try bare.package(for: .arm64) } == .noPackage(.arm64))
}

func updateReleaseAddresses() throws {
    let name = "Metcatty-0.2.0-arm64.dmg"
    for bad in [
        "http://github.com/Meow-Emperor/Metcatty/releases/download/v0.2.0/\(name)",
        "https://github.com.evil.test/Meow-Emperor/Metcatty/releases/download/v0.2.0/\(name)",
        "https://github.com/Someone/Metcatty/releases/download/v0.2.0/\(name)",
        "https://user@github.com/Meow-Emperor/Metcatty/releases/download/v0.2.0/\(name)",
        "https://github.com:8443/Meow-Emperor/Metcatty/releases/download/v0.2.0/\(name)",
        "\(base)/v0.1.0/\(name)", "\(base)/v0.2.0/../../x/\(name)", "\(base)/v0.2.0/\(name)?x=1", "file:///tmp/\(name)", "",
    ] {
        let r = try release(assets: [asset(name, url: bad)])
        check(error { _ = try r.package(for: .arm64) } == .untrustedAddress)
    }
    let page = try release(assets: [], extra: ["html_url": "https://evil.test/"])
    check(page.pageURL == ReleaseSource.github.pageURL)

    let github = ReleaseSource.github
    check(github.allowsRedirect(to: URL(string: "https://release-assets.githubusercontent.com/x?sig=1")!))
    check(github.allowsRedirect(to: URL(string: "https://github.com/x")!))
    check(!github.allowsRedirect(to: URL(string: "http://release-assets.githubusercontent.com/x")!))
    check(!github.allowsRedirect(to: URL(string: "https://evilgithubusercontent.com/x")!))
    check(!github.allowsRedirect(to: URL(string: "https://example.com/x")!))
}

func updateReleaseChecksums() throws {
    let name = "Metcatty-0.2.0-arm64.dmg"
    // No (usable) digest: fall back to the checksum file, refuse without one.
    for digest in [nil, "md5:123", "sha256:zz", "sha256:" + hashA.dropLast()] as [String?] {
        let with = try release(assets: [asset(name, digest: digest), asset("SHA256SUMS.txt")])
        let p = try with.package(for: .arm64)
        check(p.sha256 == nil && p.checksumsURL?.lastPathComponent == "SHA256SUMS.txt")
        let without = try release(assets: [asset(name, digest: digest)])
        check(error { _ = try without.package(for: .arm64) } == .noChecksum)
        let foreign = try release(assets: [asset(name, digest: digest), asset("SHA256SUMS.txt", url: "https://evil.test/SHA256SUMS.txt")])
        check(error { _ = try foreign.package(for: .arm64) } == .noChecksum)
    }
    let sums = "\(hashB)  Metcatty-0.2.0-x86_64.dmg\r\n\(hashA.uppercased()) *\(name)\nnot a line\n"
    check(ReleaseInfo.sha256(of: name, inChecksums: sums) == hashA)
    check(ReleaseInfo.sha256(of: "Metcatty-0.2.0-x86_64.dmg", inChecksums: sums) == hashB)
    check(ReleaseInfo.sha256(of: "arm64.dmg", inChecksums: sums) == nil)
    check(ReleaseInfo.sha256(of: name, inChecksums: "abc  \(name)") == nil)
}

func updateSkippedVersion() throws {
    let r = try release(assets: [])
    let old = AppVersion("0.1.5")!
    check(r.isOffered(current: old, skipped: nil, manual: false))
    check(!r.isOffered(current: old, skipped: "0.2.0", manual: false))
    check(r.isOffered(current: old, skipped: "0.2.0", manual: true))
    check(r.isOffered(current: old, skipped: "0.1.9", manual: false))
    check(r.isOffered(current: AppVersion("0.2.0-beta.1")!, skipped: nil, manual: false))
    for current in ["0.2.0", "0.2.1", "0.3.0-beta.1"] {
        check(!r.isOffered(current: AppVersion(current)!, skipped: nil, manual: true))
    }
}

func updateReleaseNotes() throws {
    let boilerplate = "## 下载哪个？/ Which one?\n\n| a | b |\n\n## 安装 / Install\n\n1. x\n\n```sh\n## not a heading\nxattr\n```\n\n校验：`shasum`\n"
    let link = "**Full Changelog**: https://github.com/Meow-Emperor/Metcatty/compare/v0.1.4...v0.1.5"
    func notes(_ body: String) throws -> String { try release(assets: [], extra: ["body": body]).notes }
    try check(notes(boilerplate) == "")
    try check(notes(boilerplate + "\n\n" + link) == link)
    try check(notes("Intro\r\n\r\n" + boilerplate + "\n## What's Changed\n* fix\n\n" + link) == "Intro\n\n## What's Changed\n* fix\n\n" + link)
    try check(notes(String(repeating: "x", count: 50_000)).count == 20_001)
}
