// Metcatty — GPL-3.0-or-later.
// Replaces the running app with a downloaded release:
//
//   prepare   checksum → mount the dmg read-only → check the app inside →
//             copy it into a hidden folder next to the installed app → check
//             the copy. The installed app is not touched.
//   launchHelper  called while the app quits: exchanges both apps in one step,
//             then a shell script waits for the process to end and opens the
//             new one. If that fails, the old app is put back. Volumes that
//             can't exchange two folders get two renames by the script.
//
// The old app stays in the hidden folder until the new version has started and
// removes it (UpdateController.finishPreviousUpdate).
import CryptoKit
import Darwin
import Foundation
import MetcattyCore
import Security

/// Where the checked copy of the new app waits to be moved into place.
struct StagedUpdate: Sendable, Equatable {
    /// Hidden folder next to the installed app: `new/`, later `old/`, `update.log`.
    let folder: URL
    let version: String

    init(version: AppVersion, replacing app: URL) {
        folder = app.deletingLastPathComponent().appendingPathComponent(UpdateInstaller.folderPrefix + UUID().uuidString, isDirectory: true)
        self.version = version.description
    }
}

enum UpdateInstaller {
    static let bundleIdentifier = "app.metcatty.Metcatty"
    static let folderPrefix = ".Metcatty-update-"
    static let workPrefix = "Metcatty-update-"
    private static let mountName = "mount"
    private static let appName = "Metcatty.app"

    /// Why the app can't replace itself (the user has to install by hand).
    enum Obstacle: Equatable {
        case notAnApp, translocated, readOnlyVolume, notWritable
    }

    static func obstacle(replacing app: URL) -> Obstacle? {
        guard app.pathExtension == "app" else { return .notAnApp }
        // Gatekeeper runs quarantined apps from a random read-only location.
        if app.path.contains("/AppTranslocation/") { return .translocated }
        var fs = statfs()
        if statfs(app.path, &fs) == 0, fs.f_flags & UInt32(MNT_RDONLY) != 0 { return .readOnlyVolume }
        guard access(app.deletingLastPathComponent().path, W_OK) == 0, access(app.path, W_OK) == 0 else { return .notWritable }
        return nil
    }

    // MARK: Prepare

    struct Expected: Sendable {
        let sha256: String
        let version: AppVersion
        let architecture: MacArchitecture
    }

    /// Blocking; runs on a background queue. Throws `CancellationError` when
    /// `cancel` is set. On any error nothing is left behind.
    static func prepare(_ update: StagedUpdate, image: URL, expected: Expected, cancel: CancelFlag) throws {
        let fm = FileManager.default
        guard try sha256(of: image) == expected.sha256 else { throw UpdateError.checksumMismatch }
        try checkCancelled(cancel)

        let mount = image.deletingLastPathComponent().appendingPathComponent(mountName, isDirectory: true)
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        guard run("/usr/bin/hdiutil", ["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path]) else {
            // A killed or half-finished attach may still have mounted it.
            _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force"])
            throw UpdateError.badImage
        }
        defer {
            if !run("/usr/bin/hdiutil", ["detach", mount.path]) { _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        }
        let source = mount.appendingPathComponent(appName, isDirectory: true)
        try validate(source, expected: expected)
        try checkCancelled(cancel)

        let folder = update.folder
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for name in ["new", "old"] {
                try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: false)
            }
            let copy = folder.appendingPathComponent("new/" + appName, isDirectory: true)
            try fm.copyItem(at: source, to: copy)
            try validate(copy, expected: expected)
            try checkCancelled(cancel)
        } catch {
            try? fm.removeItem(at: folder)
            if error is CancellationError || error is UpdateError { throw error }
            throw UpdateError.cannotReplace(error.localizedDescription)
        }
    }

    /// Removes the hidden folder of an update; true = it is gone. Refuses any other path.
    @discardableResult
    static func removeFolder(_ folder: URL, of app: URL) -> Bool {
        guard folder.lastPathComponent.hasPrefix(folderPrefix),
              folder.deletingLastPathComponent().standardizedFileURL.path == app.deletingLastPathComponent().standardizedFileURL.path else { return false }
        try? FileManager.default.removeItem(at: folder)
        return !FileManager.default.fileExists(atPath: folder.path)
    }

    /// Ejects the image and removes the download folder of a process that quit too early. Blocking.
    static func removeWorkFolder(_ folder: URL) {
        guard folder.lastPathComponent.hasPrefix(workPrefix), FileManager.default.fileExists(atPath: folder.path) else { return }
        _ = run("/usr/bin/hdiutil", ["detach", folder.appendingPathComponent(mountName).path, "-force"])
        try? FileManager.default.removeItem(at: folder)
    }

    private static func checkCancelled(_ flag: CancelFlag) throws {
        if flag.isSet { throw CancellationError() }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
            hash.update(data: chunk)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Checks

    /// Bundle id, version, system requirement, architecture and an intact signature.
    static func validate(_ app: URL, expected: Expected) throws {
        // A link would lead out of the checked disk image.
        for item in ["", "/Contents", "/Contents/MacOS", "/Contents/MacOS/Metcatty", "/Contents/Info.plist"] {
            var info = stat()
            guard lstat(app.path + item, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else {
                throw UpdateError.badPackage(String(localized: "it is incomplete."))
            }
        }
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              info["CFBundleExecutable"] as? String == "Metcatty" else {
            throw UpdateError.badPackage(String(localized: "it is incomplete."))
        }
        guard info["CFBundleIdentifier"] as? String == bundleIdentifier else {
            throw UpdateError.badPackage(String(localized: "it is a different app."))
        }
        guard AppBuild.version(info: info) == expected.version else {
            throw UpdateError.badPackage(String(localized: "it has a different version."))
        }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        if let text = info["LSMinimumSystemVersion"] as? String {
            guard let minimum = AppVersion(text),
                  let current = AppVersion("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"), minimum <= current else {
                throw UpdateError.badPackage(String(localized: "it needs macOS \(text) or later."))
            }
        }
        let executable = app.appendingPathComponent("Contents/MacOS/Metcatty")
        let wanted = expected.architecture == .arm64 ? NSBundleExecutableArchitectureARM64 : NSBundleExecutableArchitectureX86_64
        let found = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [Int] ?? []
        guard found.contains(wanted) else {
            throw UpdateError.badPackage(String(localized: "it is not made for this Mac's processor."))
        }
        guard signatureIsIntact(app) else {
            throw UpdateError.badPackage(String(localized: "its code signature is broken."))
        }
    }

    /// Same as `codesign --verify --deep --strict`. Releases are signed ad hoc,
    /// so this proves that the app is complete, not who made it.
    private static func signatureIsIntact(_ app: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess else { return false }
        return (info as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String == bundleIdentifier
    }

    /// Runs a system tool without input or output; false = failed or took over two minutes.
    private static func run(_ tool: String, _ arguments: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return false }
        if done.wait(timeout: .now() + 120) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            done.wait()
        }
        return p.terminationStatus == 0
    }

    // MARK: Replace

    /// $1 process to wait for, $2 installed app, $3 hidden folder, $4 `open`,
    /// $5 1 = the apps were already exchanged. All on one volume, so every
    /// `mv` is a single rename.
    static let helperScript = #"""
    trap '' HUP INT TERM
    cd /
    pid=$1; app=$2; folder=$3; opener=$4; replaced=$5
    new="$folder/new/Metcatty.app"; old="$folder/old/Metcatty.app"
    if [ "$replaced" = 1 ]; then old="$folder/new/Metcatty.app"; new="$folder/old/Metcatty.app"; fi

    launch() { "$opener" -n "$app" || { /bin/sleep 1; "$opener" -n "$app"; }; }

    n=0
    while kill -0 "$pid" 2>/dev/null; do
      n=$((n + 1))
      if [ "$n" -gt 600 ]; then echo "Metcatty is still running"; exit 1; fi
      /bin/sleep 0.1
    done

    if [ "$replaced" != 1 ] && [ -d "$new" ] && [ -d "$app" ] && [ ! -e "$old" ] && /bin/mv "$app" "$old"; then
      if [ ! -e "$app" ] && /bin/mv "$new" "$app"; then replaced=1; fi
    fi
    if [ "$replaced" = 1 ]; then
      if launch; then echo "updated"; exit 0; fi
      echo "the new version does not open"
      /bin/mv "$app" "$new"
    fi
    if [ ! -e "$app" ] && [ -d "$old" ] && /bin/mv "$old" "$app"; then echo "previous version restored"; fi
    echo "update failed"
    launch
    exit 1
    """#

    /// Exchanges the installed and the new app atomically (also undoes it).
    private static func exchange(_ update: StagedUpdate, _ app: URL) -> Bool {
        renamex_np(update.folder.appendingPathComponent("new/" + appName).path, app.path, UInt32(RENAME_SWAP)) == 0
    }

    /// Replaces the app and starts the script in its own session, so it
    /// outlives this process. `exchanging` is only turned off by the self test.
    @discardableResult
    static func launchHelper(for update: StagedUpdate, replacing app: URL, waitingFor pid: pid_t = getpid(),
                             opener: String = "/usr/bin/open", exchanging: Bool = true) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, update.folder.appendingPathComponent("update.log").path,
                                         O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let exchanged = exchanging && exchange(update, app)
        let arguments = ["/bin/sh", "-c", helperScript, "metcatty-update", String(pid), app.path, update.folder.path, opener, exchanged ? "1" : "0"]
        let argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        if posix_spawn(&child, "/bin/sh", &actions, &attributes, argv, environ) == 0 { return child }
        if exchanged { _ = exchange(update, app) }
        return nil
    }
}

/// What this copy of the app is: version, and whether CI built it for a release.
struct AppBuild: Sendable {
    let app: URL
    /// nil when run without an app bundle (`swift run`).
    let version: AppVersion?
    /// Local builds (scripts/bundle.sh) are never checked automatically.
    let isOfficial: Bool

    static let current = AppBuild(app: Bundle.main.bundleURL.resolvingSymlinksInPath(), info: Bundle.main.infoDictionary ?? [:])

    init(app: URL, info: [String: Any]) {
        self.app = app
        version = Self.version(info: info)
        isOfficial = info["MetcattyOfficialBuild"] as? Bool == true
    }

    /// The version in the app's folder right now (Bundle caches the one at launch).
    static func versionOnDisk(_ app: URL) -> AppVersion? {
        (try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            .flatMap(version(info:))
    }

    /// `MetcattyVersion` keeps the pre-release part that CFBundleShortVersionString must not have.
    static func version(info: [String: Any]) -> AppVersion? {
        ((info["MetcattyVersion"] ?? info["CFBundleShortVersionString"]) as? String).flatMap(AppVersion.init)
    }

    /// The architecture of this Mac (also when the Intel build runs in Rosetta).
    static var architecture: MacArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1 ? .arm64 : .x86_64
        #endif
    }
}
