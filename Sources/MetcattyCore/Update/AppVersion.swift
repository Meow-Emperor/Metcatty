// Metcatty — GPL-3.0-or-later.
import Foundation

/// A release version such as `1.2.3` or `1.2.3-beta.1` (a leading `v` is
/// accepted, as in release tags). Ordered like SemVer; missing components
/// count as zero, so `1.2 == 1.2.0`.
public struct AppVersion: Sendable, Comparable, CustomStringConvertible {
    public let components: [Int]
    public let prerelease: [String]
    /// The version as written, without the leading `v`.
    public let description: String

    public init?(_ text: String) {
        var body = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if body.first == "v" || body.first == "V" { body = body.dropFirst() }
        guard body.count <= 64 else { return nil }
        let parts = body.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)

        var numbers: [Int] = []
        for piece in parts[0].split(separator: ".", omittingEmptySubsequences: false) {
            guard Self.isNumber(piece), let n = Int(piece) else { return nil }
            numbers.append(n)
        }

        var identifiers: [String] = []
        if parts.count == 2 {
            for piece in parts[1].split(separator: ".", omittingEmptySubsequences: false) {
                guard !piece.isEmpty, piece.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
                identifiers.append(String(piece))
            }
        }
        components = numbers
        prerelease = identifiers
        description = String(body)
    }

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public static func == (a: Self, b: Self) -> Bool { compare(a, b) == .orderedSame }
    public static func < (a: Self, b: Self) -> Bool { compare(a, b) == .orderedAscending }

    private static func isNumber(_ s: some StringProtocol) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func compare(_ a: Self, _ b: Self) -> ComparisonResult {
        for i in 0..<max(a.components.count, b.components.count) {
            let x = i < a.components.count ? a.components[i] : 0
            let y = i < b.components.count ? b.components[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        // A final version is newer than its own pre-releases.
        if a.isPrerelease != b.isPrerelease { return a.isPrerelease ? .orderedAscending : .orderedDescending }
        for (x, y) in zip(a.prerelease, b.prerelease) {
            let result: ComparisonResult
            switch (isNumber(x), isNumber(y)) {
            case (true, true): result = x.compare(y, options: .numeric)
            case (true, false): result = .orderedAscending
            case (false, true): result = .orderedDescending
            case (false, false): result = x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
            }
            if result != .orderedSame { return result }
        }
        if a.prerelease.count == b.prerelease.count { return .orderedSame }
        return a.prerelease.count < b.prerelease.count ? .orderedAscending : .orderedDescending
    }
}
