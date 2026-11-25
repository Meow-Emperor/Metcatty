// Metcatty — GPL-3.0-or-later.
// Transfer queue shared by all SFTP views (Netcatty SftpTransferQueue +
// SftpConflictDialog semantics).
import Foundation
import Observation

enum ConflictAction: Equatable { case stop, skip, keepBoth, replace, merge }

@MainActor
@Observable
final class TransferItem: Identifiable {
    enum State: Equatable { case queued, scanning, running, done, failed(String), cancelled, skipped }

    let id = UUID()
    let name: String
    let targetDir: String
    let isUpload: Bool
    var total: UInt64 = 0
    var transferred: UInt64 = 0
    var speed: Double = 0
    var state: State = .queued
    var currentFile: String?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var restart: (() -> Void)?
    @ObservationIgnored private var sampleTime = Date()
    @ObservationIgnored private var sampleBytes: UInt64 = 0

    init(name: String, targetDir: String, isUpload: Bool) {
        self.name = name
        self.targetDir = targetDir
        self.isUpload = isUpload
    }

    var fraction: Double { total == 0 ? (state == .done ? 1 : 0) : min(1, Double(transferred) / Double(total)) }
    var isActive: Bool { [.queued, .scanning, .running].contains(state) }

    fileprivate func add(_ bytes: Int) {
        transferred += UInt64(bytes)
        let now = Date()
        let dt = now.timeIntervalSince(sampleTime)
        if dt >= 0.5 {
            speed = Double(transferred - sampleBytes) / dt
            sampleTime = now
            sampleBytes = transferred
        }
    }
}

struct ConflictRequest: Identifiable {
    let id = UUID()
    let name: String
    let targetIsDirectory: Bool
    let sourceIsDirectory: Bool
    let existing: FileEntry
    let incoming: FileEntry
    let remaining: Int
    let resume: (ConflictAction, Bool) -> Void
}

@MainActor
@Observable
final class TransferQueue {
    private(set) var items: [TransferItem] = []
    var conflict: ConflictRequest?
    @ObservationIgnored private var running = 0
    @ObservationIgnored private var waiting: [() -> Void] = []
    @ObservationIgnored var maxConcurrent = 3

    var activeCount: Int { items.filter(\.isActive).count }

    func clearFinished() { items.removeAll { !$0.isActive } }
    func remove(_ item: TransferItem) { item.task?.cancel(); items.removeAll { $0 === item } }

    /// A batch of top-level sources copied into `targetDir` on `target`.
    /// `move` deletes each source after it was copied successfully.
    /// `onFinished` runs after each item (and again after a retry).
    @discardableResult
    func enqueue(
        _ sources: [FileEntry], from source: any FileBackend,
        to targetDir: String, on target: any FileBackend,
        move: Bool = false, onFinished: @escaping @MainActor () -> Void
    ) -> [TransferItem] {
        let batch = Batch(total: sources.count)
        var created: [TransferItem] = []
        for src in sources where !src.isParentLink {
            let item = TransferItem(name: src.name, targetDir: targetDir, isUpload: !target.isLocal)
            items.insert(item, at: 0)
            created.append(item)
            let run = { [weak self, weak item] in
                guard let self, let item else { return }
                item.state = .queued
                item.transferred = 0
                self.schedule {
                    item.task = Task {
                        await self.run(item, src: src, from: source, targetDir: targetDir, on: target, move: move, batch: batch)
                        self.finishedOne()
                        onFinished()
                    }
                }
            }
            item.restart = run
            run()
        }
        return created
    }

    private func schedule(_ start: @escaping () -> Void) {
        if running < maxConcurrent {
            running += 1
            start()
        } else {
            waiting.append(start)
        }
    }

    private func finishedOne() {
        running -= 1
        if !waiting.isEmpty { schedule(waiting.removeFirst()) }
    }

    final class Batch {
        var sticky: (ConflictAction, isDir: Bool)?
        var stopped = false
        var remaining: Int
        init(total: Int) { remaining = total }
    }

    private func ask(_ existing: FileEntry, _ incoming: FileEntry, batch: Batch) async -> ConflictAction {
        if let sticky = batch.sticky, sticky.isDir == existing.isDirectory { return sticky.0 }
        return await withCheckedContinuation { cont in
            let req = ConflictRequest(
                name: incoming.name, targetIsDirectory: existing.isDirectory, sourceIsDirectory: incoming.isDirectory,
                existing: existing, incoming: incoming, remaining: max(0, batch.remaining - 1)
            ) { [weak self] action, applyAll in
                if applyAll { batch.sticky = (action, existing.isDirectory) }
                self?.conflict = nil
                cont.resume(returning: action)
            }
            if conflict == nil { conflict = req } else {
                // Another item is already asking; wait for it, then retry.
                Task { @MainActor [weak self] in
                    while self?.conflict != nil { try? await Task.sleep(for: .milliseconds(150)) }
                    if let sticky = batch.sticky, sticky.isDir == existing.isDirectory { cont.resume(returning: sticky.0); return }
                    self?.conflict = req
                }
            }
        }
    }

    private struct Job { let src: String; let dst: String; let isDir: Bool; let size: UInt64 }

    private func run(_ item: TransferItem, src: FileEntry, from source: any FileBackend,
                     targetDir: String, on target: any FileBackend, move: Bool, batch: Batch) async {
        defer { batch.remaining -= 1 }
        if batch.stopped { item.state = .cancelled; return }
        do {
            var dstName = src.name
            var merge = false
            if source.id == target.id, FilePath.parent(src.path) == targetDir, !move {
                // Copy onto itself → keep both.
                dstName = try await uniqueName(src.name, in: targetDir, on: target)
            } else if let existing = try await target.stat(FilePath.join(targetDir, src.name)) {
                switch await ask(existing, src, batch: batch) {
                case .stop:
                    batch.stopped = true
                    item.state = .cancelled
                    return
                case .skip:
                    item.state = .skipped
                    return
                case .keepBoth:
                    dstName = try await uniqueName(src.name, in: targetDir, on: target)
                case .replace:
                    try await target.remove(existing.path, isDirectory: existing.isDirectory)
                case .merge:
                    merge = existing.isDirectory && src.isDirectory
                    if !merge { try await target.remove(existing.path, isDirectory: existing.isDirectory) }
                }
            }
            let dstPath = FilePath.join(targetDir, dstName)

            // Same backend + move → plain rename (no data copy).
            if move, source.id == target.id, !merge {
                try await source.rename(src.path, to: dstPath)
                item.total = src.sortSize
                item.transferred = item.total
                item.state = .done
                return
            }

            item.state = .scanning
            var jobs: [Job] = []
            try await scan(src, from: source, to: dstPath, into: &jobs)
            item.total = jobs.reduce(0) { $0 + $1.size }
            item.state = .running
            for job in jobs {
                try Task.checkCancellation()
                if job.isDir {
                    if (try? await target.stat(job.dst)) == nil { try await target.makeDirectory(job.dst) }
                    continue
                }
                item.currentFile = FilePath.name(job.src)
                try await copy(job.src, from: source, to: job.dst, on: target, item: item)
            }
            if move { try await source.remove(src.path, isDirectory: src.isDirectory && !src.isSymlink) }
            item.state = .done
            item.currentFile = nil
        } catch is CancellationError {
            item.state = .cancelled
        } catch {
            item.state = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
        }
    }

    private func scan(_ entry: FileEntry, from source: any FileBackend, to dst: String, into jobs: inout [Job]) async throws {
        try Task.checkCancellation()
        if entry.isDirectory {
            jobs.append(Job(src: entry.path, dst: dst, isDir: true, size: 0))
            for child in try await source.list(entry.path) {
                try await scan(child, from: source, to: FilePath.join(dst, child.name), into: &jobs)
            }
        } else {
            jobs.append(Job(src: entry.path, dst: dst, isDir: false, size: entry.size ?? 0))
        }
    }

    private func copy(_ src: String, from source: any FileBackend, to dst: String, on target: any FileBackend, item: TransferItem) async throws {
        let reader = try await source.reader(src)
        let writer: FileWriter
        do { writer = try await target.writer(dst) } catch { await reader.close(); throw error }
        do {
            while let chunk = try await reader.read(max: 256 * 1024) {
                try Task.checkCancellation()
                try await writer.write(chunk)
                item.add(chunk.count)
            }
            await reader.close()
            try await writer.close()
        } catch {
            await reader.close()
            try? await writer.close()
            throw error
        }
    }

    private func uniqueName(_ name: String, in dir: String, on backend: any FileBackend) async throws -> String {
        var n = 1
        while try await backend.stat(FilePath.join(dir, FilePath.numbered(name, n))) != nil { n += 1 }
        return FilePath.numbered(name, n)
    }
}

extension ByteCountFormatter {
    static func file(_ bytes: UInt64) -> String {
        string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
