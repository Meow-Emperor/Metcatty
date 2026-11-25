// swift-tools-version: 5.10
// Metcatty — native macOS SSH / terminal workspace, derived from Netcatty (GPL-3.0-or-later).
import PackageDescription

let package = Package(
    name: "Metcatty",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Metcatty", targets: ["Metcatty"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.2.0"),
        // Vendored Citadel 0.12.1 (MIT): configurable login timeout + channel
        // hook, built against the vendored swift-nio-ssh below.
        .package(path: "Vendor/Citadel"),
        // Vendored copy of the swift-nio-ssh fork Citadel uses (Wellz26 0.3.4,
        // Apache-2.0), extended with keyboard-interactive auth, async (agent)
        // signatures, rsa-sha2 user-auth names and a keepalive hook. A local path
        // dependency with the same identity overrides Citadel's transitive one.
        .package(path: "Vendor/swift-nio-ssh"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
    ],
    targets: [
        // Pure models + persistence + import logic, no UI. Unit-testable.
        .target(
            name: "MetcattyCore",
            dependencies: [],
            path: "Sources/MetcattyCore",
            linkerSettings: [.linkedLibrary("iconv")]
        ),
        .executableTarget(
            name: "Metcatty",
            dependencies: [
                "MetcattyCore",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ],
            path: "Sources/Metcatty"
        ),
        // Core logic checks. Command Line Tools ship neither XCTest nor the
        // Swift Testing macro plugin, so this is a plain executable:
        //   swift run core-checks
        .executableTarget(
            name: "core-checks",
            dependencies: ["MetcattyCore"],
            path: "Tests/CoreChecks"
        ),
    ]
)
