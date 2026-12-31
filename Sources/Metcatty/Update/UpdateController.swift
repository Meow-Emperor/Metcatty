// Metcatty — GPL-3.0-or-later.
// State of the in-app updater: automatic and manual checks, download,
// preparation and the restart that installs the new version.
import AppKit
import Foundation
import MetcattyCore
import Observation

@MainActor
@Observable
final class UpdateController {
    enum Phase: Equatable {
        case idle, checking, upToDate, available
        case downloading(Double)
        case preparing, ready, restarting
        case failed(String)
    }

    /// What a restart would interrupt.
    struct Activity: Equatable {
        var sessions = 0
        var transfers = 0
        var portForwards = 0
        var isEmpty: Bool { self == Activity() }
    }

    private(set) var phase: Phase = .idle
    private(set) var release: ReleaseInfo?
    /// Why a restart was not possible just now.
    private(set) var restartNotice: String?

    let build: AppBuild
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored var client: UpdateClient
    @ObservationIgnored let architecture: MacArchitecture
    /// `open`, or a stand-in in the self test.
    @ObservationIgnored var opener = "/usr/bin/open"
    @ObservationIgnored var activity: () -> Activity = { Activity() }
    /// Opens the update window (does nothing while the app is locked).
    @ObservationIgnored var showWindow: () -> Void = {}
    @ObservationIgnored var windowVisible = false

    @ObservationIgnored private var schedule: Task<Void, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Identifies the running `task`; a cancelled one must not change the state any more.
    @ObservationIgnored private var generation = 0
    /// Set while the new version is being prepared and once it is ready.
    @ObservationIgnored private(set) var staged: StagedUpdate?
    /// What `.failed` is about: a check, or a download.
    @ObservationIgnored private var checking = false
    /// Temporary folder of the running download.
    @ObservationIgnored private var workFolder: URL?
    @ObservationIgnored private let preparing = DispatchGroup()
    @ObservationIgnored var installOnExit = false
    @ObservationIgnored private let defaults: UserDefaults

    private static let checkInterval: TimeInterval = 24 * 3600
    private static let recordKey = "update.pending"

    init(settings: AppSettings, build: AppBuild = .current, source: ReleaseSource = .github,
         architecture: MacArchitecture = AppBuild.architecture, defaults: UserDefaults = .standard) {
        self.settings = settings
        self.defaults = defaults
        self.build = build
        self.architecture = architecture
        client = UpdateClient(source: source)
    }

    var pageURL: URL { release?.pageURL ?? client.source.pageURL }
    var obstacle: UpdateInstaller.Obstacle? { UpdateInstaller.obstacle(replacing: build.app) }
    var package: ReleasePackage? { try? release?.package(for: architecture) }

    // MARK: Checking

    /// Called once the main window is up: cleans up after the last update, then
    /// checks now and every 24 hours (hourly after a failure).
    func start() {
        guard schedule == nil else { return }
        schedule = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.finishPreviousUpdate()
            var lastSuccess: Date?
            while !Task.isCancelled {
                guard let self else { return }
                if lastSuccess.map({ Date().timeIntervalSince($0) >= Self.checkInterval }) ?? true, await self.checkQuietly() {
                    lastSuccess = Date()
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Automatic check: only a new version changes anything on screen.
    /// Returns whether GitHub answered.
    @discardableResult
    func checkQuietly() async -> Bool {
        guard settings.autoCheckUpdates, build.isOfficial, canCheckQuietly, let current = build.version,
              let found = try? await client.latestRelease() else { return false }
        settings.lastUpdateCheck = Date()
        // The user may have started something meanwhile.
        guard canCheckQuietly else { return true }
        if found.isOffered(current: current, skipped: settings.skippedUpdate, manual: false),
           (try? found.package(for: architecture)) != nil {
            release = found
            phase = .available
        }
        return true
    }

    private var canCheckQuietly: Bool {
        switch phase {
        case .idle, .upToDate, .available: true
        default: false
        }
    }

    /// “Check for Updates…”: always opens the window and shows the result.
    func check() {
        switch phase {
        case .downloading, .preparing, .ready, .restarting, .checking: break
        default:
            // An update found earlier stays known until GitHub has answered.
            checking = true
            phase = .checking
            begin { [self] in
                let found = try await client.latestRelease()
                try Task.checkCancellation()
                settings.lastUpdateCheck = Date()
                if found.isOffered(current: build.version ?? AppVersion("0")!, skipped: nil, manual: true) {
                    _ = try found.package(for: architecture)
                    release = found
                    phase = .available
                } else {
                    release = nil
                    phase = .upToDate
                }
            }
        }
        showWindow()
    }

    /// Runs one operation; its error becomes `.failed`, unless it was cancelled.
    private func begin(_ body: @escaping @MainActor () async throws -> Void) {
        task?.cancel()
        generation += 1
        let mine = generation
        task = Task { [weak self] in
            do { try await body() } catch {
                guard let self, self.generation == mine else { return }
                self.dropStaged()
                self.phase = .failed(UpdateError(error).localizedDescription)
            }
            if let self, self.generation == mine { self.task = nil }
        }
    }

    // MARK: Download

    /// Downloads and prepares the new version, then restarts, or waits for the
    /// user when a restart would interrupt something.
    func downloadAndInstall() {
        guard phase == .available || isFailed, let release, obstacle == nil else { return }
        checking = false
        phase = .downloading(0)
        begin { [self] in
            let package = try release.package(for: architecture)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UpdateInstaller.workPrefix + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            workFolder = folder
            defer { try? FileManager.default.removeItem(at: folder) }

            let image = folder.appendingPathComponent("update.dmg")
            let sha = try await client.checksum(of: package)
            let mine = generation
            try await client.download(package, to: image) { fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == mine, case .downloading(let shown) = self.phase, fraction > shown else { return }
                    self.phase = .downloading(fraction)
                }
            }
            try Task.checkCancellation()
            phase = .preparing
            let update = StagedUpdate(version: release.version, replacing: build.app)
            staged = update
            // Known before the folder exists, so a crash leaves nothing behind for good.
            saveRecord(update, installing: false)
            try await prepare(update, image, UpdateInstaller.Expected(sha256: sha, version: release.version, architecture: architecture))
            if Task.isCancelled {
                UpdateInstaller.removeFolder(update.folder, of: build.app)
                throw CancellationError()
            }
            phase = .ready
            // With the window closed, the sidebar button offers the restart.
            if windowVisible, activity().isEmpty { restart() }
        }
    }

    private func prepare(_ update: StagedUpdate, _ image: URL, _ expected: UpdateInstaller.Expected) async throws {
        let flag = CancelFlag()
        let group = preparing
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                DispatchQueue.global(qos: .userInitiated).async(group: group) {
                    c.resume(with: Result { try UpdateInstaller.prepare(update, image: image, expected: expected, cancel: flag) })
                }
            }
        } onCancel: {
            flag.set()
        }
    }

    func cancel() {
        switch phase {
        case .checking: phase = release == nil ? .idle : .available
        case .downloading, .preparing: phase = .available
        default: return
        }
        generation += 1
        task?.cancel()
        task = nil
        dropStaged()
    }

    /// Forgets an update that failed or was cancelled; `prepare` removes its folder itself.
    private func dropStaged() {
        guard let update = staged else { return }
        staged = nil
        removeRecord(of: update)
    }

    func skip() {
        guard phase == .available, let release else { return }
        settings.skippedUpdate = release.version.description
        self.release = nil
        phase = .idle
    }

    /// The window was closed: results without a follow-up are done with.
    func windowClosed() {
        windowVisible = false
        restartNotice = nil
        switch phase {
        case .checking: cancel()
        case .upToDate: phase = .idle
        case .failed: phase = release == nil ? .idle : .available
        default: break
        }
    }

    var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    /// After a failure: install again, or check again if there is nothing to install.
    func retry() {
        if checking || release == nil {
            check()
        } else if obstacle != nil {
            phase = .available // explains what to do instead
        } else {
            downloadAndInstall()
        }
    }

    // MARK: Restart

    /// Quits normally (layout, logs and chats are saved); the new version is
    /// put in place by `willTerminate`.
    func restart() {
        guard phase == .ready else { return }
        // AppKit doesn't quit while a sheet is open, and quitting would drop unsaved text.
        if NSApp.windows.contains(where: \.isDocumentEdited) {
            restartNotice = String(localized: "Save or close the files you are editing first.")
        } else if NSApp.modalWindow != nil || NSApp.windows.contains(where: { $0.attachedSheet != nil }) {
            restartNotice = String(localized: "Close the open dialog first.")
        } else {
            restartNotice = nil
            phase = .restarting
            installOnExit = true
            // Not from a main-queue block: chats are saved by a main-actor task
            // while `terminate` waits, which would never get its turn.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    NSApp.terminate(nil)
                    // Still here: something refused to quit.
                    self.installOnExit = false
                    self.phase = .ready
                    self.restartNotice = String(localized: "Metcatty could not quit. Try again.")
                }
            }
        }
    }

    /// Last step of quitting the app.
    func willTerminate() {
        // Never replace a version that was installed by other means meanwhile.
        if installOnExit, let staged, AppBuild.versionOnDisk(build.app) == build.version {
            saveRecord(staged, installing: true)
            if UpdateInstaller.launchHelper(for: staged, replacing: build.app, opener: opener) != nil { return }
        }
        // Let a running preparation eject the disk image and clean up.
        task?.cancel()
        guard preparing.wait(timeout: .now() + 10) == .success else { return }
        if let workFolder { try? FileManager.default.removeItem(at: workFolder) }
        guard let staged else { return }
        if UpdateInstaller.removeFolder(staged.folder, of: build.app) { removeRecord(of: staged) }
    }

    // MARK: After the restart

    /// One record per installed copy: they share the preferences.
    private var record: [String: Any]? {
        get { defaults.dictionary(forKey: Self.recordKey)?[build.app.path] as? [String: Any] }
        set {
            var all = defaults.dictionary(forKey: Self.recordKey) ?? [:]
            all[build.app.path] = newValue
            if all.isEmpty { defaults.removeObject(forKey: Self.recordKey) } else { defaults.set(all, forKey: Self.recordKey) }
        }
    }

    private func saveRecord(_ update: StagedUpdate, installing: Bool) {
        // Leftovers of an earlier update that could not be removed before.
        if let old = record?["folder"] as? String, old != update.folder.path {
            UpdateInstaller.removeFolder(URL(fileURLWithPath: old, isDirectory: true), of: build.app)
        }
        record = ["folder": update.folder.path, "version": update.version, "installing": installing, "work": workFolder?.path ?? ""]
    }

    private func removeRecord(of update: StagedUpdate) {
        if record?["folder"] as? String == update.folder.path { record = nil }
    }

    /// Removes the previous version (or the leftovers of an update that was
    /// not finished) and reports an update that didn't work.
    func finishPreviousUpdate() {
        guard staged == nil, var pending = record,
              let folder = pending["folder"] as? String, let version = pending["version"] as? String else { return }
        // Another running instance may still need the folder.
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        guard !instances.contains(where: { $0 != .current && $0.bundleURL?.resolvingSymlinksInPath().path == build.app.path }) else { return }

        if let work = pending["work"] as? String, !work.isEmpty {
            DispatchQueue.global(qos: .utility).async { UpdateInstaller.removeWorkFolder(URL(fileURLWithPath: work, isDirectory: true)) }
        }
        let failed = pending["installing"] as? Bool == true
            && (build.version.flatMap { current in AppVersion(version).map { current < $0 } } ?? true)
        if UpdateInstaller.removeFolder(URL(fileURLWithPath: folder, isDirectory: true), of: build.app) {
            record = nil
        } else {
            // Tried again at the next start, but reported only once.
            pending["installing"] = false
            record = pending
        }
        if failed, phase == .idle {
            phase = .failed(String(localized: "Version \(version) could not be installed. The previous version is still in place. You can install the new one by hand from the release page."))
            showWindow()
        }
    }
}

extension AppModel {
    func makeUpdateController() -> UpdateController {
        let updates = UpdateController(settings: settings)
        updates.activity = { [weak self] in self?.updateActivity ?? .init() }
        return updates
    }

    var updateActivity: UpdateController.Activity {
        UpdateController.Activity(
            sessions: tabs.reduce(0) { n, tab in
                n + tab.sessions.filter(\.status.isLive).count + (tab.sftp?.status.isLive == true ? 1 : 0)
            },
            transfers: transfers.activeCount,
            portForwards: portForwards.states.values.filter { [.active, .connecting].contains($0.status) }.count)
    }
}
