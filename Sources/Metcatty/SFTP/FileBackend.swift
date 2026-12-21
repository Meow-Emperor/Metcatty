// Metcatty — GPL-3.0-or-later.
// Uniform file-system access for SFTP panes: local disk or a remote SFTP
// server. Transfers stream between any two backends.
import Citadel
import Foundation
import MetcattyCore
import NIOCore

struct FileEntry: Identifiable, Hashable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: UInt64?
    let modified: Date?
    /// Permission bits (lower 12 bits).
    let permissions: UInt32?
    let owner: String?
    var isParentLink = false

    static func parent(of dir: String) -> FileEntry {
        FileEntry(name: "..", path: FilePath.parent(dir), isDirectory: true, isSymlink: false,
                  size: nil, modified: nil, permissions: nil, owner: nil, isParentLink: true)
    }

    // Sort keys (Table sortOrder needs Comparable, non-optional values).
    var sortName: String { name.lowercased() }
    var sortSize: UInt64 { isDirectory ? 0 : size ?? 0 }
    var sortModified: Date { modified ?? .distantPast }
    var kind: String {
        if isParentLink { return "" }
        if isDirectory { return isSymlink ? "link → folder" : "folder" }
        if isSymlink { return "link" }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext.isEmpty ? "file" : ext
    }

    var isHidden: Bool { name.hasPrefix(".") && !isParentLink }

    var permissionString: String {
        guard let p = permissions else { return "" }
        let chars = Array("rwxrwxrwx")
        let bits = (0..<9).map { i in (p >> (8 - UInt32(i))) & 1 == 1 ? String(chars[i]) : "-" }.joined()
        return (isDirectory ? "d" : isSymlink ? "l" : "-") + bits
    }

    var systemImage: String {
        if isParentLink { return "arrow.turn.left.up" }
        if isDirectory { return "folder.fill" }
        switch (name as NSString).pathExtension.lowercased() {
        case "zip", "gz", "tgz", "tar", "bz2", "xz", "7z", "rar": return "doc.zipper"
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "heic", "bmp": return "photo"
        case "mp4", "mov", "mkv", "avi": return "film"
        case "mp3", "wav", "flac", "m4a": return "music.note"
        case "pdf": return "doc.richtext"
        case "sh", "bash", "zsh", "py", "js", "ts", "go", "rs", "swift", "c", "h", "cpp", "java", "rb", "php", "lua":
            return "chevron.left.forwardslash.chevron.right"
        case "json", "yml", "yaml", "toml", "ini", "conf", "cfg", "xml", "env": return "gearshape"
        case "log", "txt", "md": return "doc.text"
        default: return "doc"
        }
    }
}

enum FilePath {
    static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    static func parent(_ path: String) -> String {
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }

    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// "a.txt" → "a (1).txt", "dir" → "dir (1)".
    static func numbered(_ name: String, _ n: Int) -> String {
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        return ext.isEmpty || base.isEmpty ? "\(name) (\(n))" : "\(base) (\(n)).\(ext)"
    }

    /// Single-quoted for POSIX shells.
    static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

protocol FileReader: AnyObject, Sendable {
    /// Returns nil at end of file.
    func read(max: Int) async throws -> Data?
    func close() async
}

protocol FileWriter: AnyObject, Sendable {
    func write(_ data: Data) async throws
    func close() async throws
}

protocol FileBackend: AnyObject, Sendable {
    var id: UUID { get }
    var isLocal: Bool { get }
    func home() async throws -> String
    func realPath(_ path: String) async throws -> String
    func list(_ path: String) async throws -> [FileEntry]
    /// nil when the path does not exist. Follows a final symlink.
    func stat(_ path: String) async throws -> FileEntry?
    /// nil when the path does not exist. Does NOT follow a final symlink:
    /// the returned entry describes the link itself (isSymlink == true).
    func lstat(_ path: String) async throws -> FileEntry?
    func makeDirectory(_ path: String) async throws
    func createEmptyFile(_ path: String) async throws
    func rename(_ from: String, to: String) async throws
    func remove(_ path: String, isDirectory: Bool) async throws
    func setPermissions(_ path: String, mode: UInt32) async throws
    func reader(_ path: String) async throws -> FileReader
    func writer(_ path: String) async throws -> FileWriter
    func close() async
}

// MARK: - Local

final class LocalFileBackend: FileBackend, @unchecked Sendable {
    static let shared = LocalFileBackend()
    let id = UUID()
    let isLocal = true

    func home() async throws -> String { NSHomeDirectory() }

    func realPath(_ path: String) async throws -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    private func entry(at url: URL) -> FileEntry? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        var isDir = v.isDirectory ?? false
        if v.isSymbolicLink == true {
            var d: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &d) { isDir = d.boolValue }
        }
        return FileEntry(
            name: url.lastPathComponent, path: url.path, isDirectory: isDir, isSymlink: v.isSymbolicLink ?? false,
            size: v.fileSize.map(UInt64.init), modified: v.contentModificationDate,
            permissions: (attrs?[.posixPermissions] as? NSNumber)?.uint32Value,
            owner: attrs?[.ownerAccountName] as? String
        )
    }

    func list(_ path: String) async throws -> [FileEntry] {
        let url = URL(fileURLWithPath: path)
        let urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
        return urls.compactMap(entry(at:))
    }

    func stat(_ path: String) async throws -> FileEntry? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return entry(at: URL(fileURLWithPath: path))
    }

    /// `attributesOfItem` uses lstat: a symlink is reported as a link, and
    /// `isDirectory` is false for links (they are unlinked, never walked).
    func lstat(_ path: String) async throws -> FileEntry? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let type = attrs[.type] as? FileAttributeType
        let isLink = type == .typeSymbolicLink
        let isDir = type == .typeDirectory
        let size = (attrs[.size] as? NSNumber)?.uint64Value
        let modified = attrs[.modificationDate] as? Date
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint32Value
        return FileEntry(name: FilePath.name(path), path: path, isDirectory: isDir && !isLink,
                         isSymlink: isLink, size: size, modified: modified,
                         permissions: perms, owner: attrs[.ownerAccountName] as? String)
    }

    func makeDirectory(_ path: String) async throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    }

    func createEmptyFile(_ path: String) async throws {
        guard FileManager.default.createFile(atPath: path, contents: Data()) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func rename(_ from: String, to: String) async throws {
        try FileManager.default.moveItem(atPath: from, toPath: to)
    }

    /// Local deletes go to the Trash (recoverable).
    func remove(_ path: String, isDirectory: Bool) async throws {
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    func setPermissions(_ path: String, mode: UInt32) async throws {
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: path)
    }

    func reader(_ path: String) async throws -> FileReader { try LocalReader(url: URL(fileURLWithPath: path)) }

    func writer(_ path: String) async throws -> FileWriter {
        FileManager.default.createFile(atPath: path, contents: nil)
        return try LocalWriter(url: URL(fileURLWithPath: path))
    }

    func close() async {}

    private final class LocalReader: FileReader, @unchecked Sendable {
        let handle: FileHandle
        init(url: URL) throws { handle = try FileHandle(forReadingFrom: url) }
        func read(max: Int) async throws -> Data? {
            let d = try handle.read(upToCount: max)
            return (d?.isEmpty ?? true) ? nil : d
        }
        func close() async { try? handle.close() }
    }

    private final class LocalWriter: FileWriter, @unchecked Sendable {
        let handle: FileHandle
        init(url: URL) throws {
            handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 0)
        }
        func write(_ data: Data) async throws { try handle.write(contentsOf: data) }
        func close() async throws { try handle.close() }
    }
}

// MARK: - SFTP

final class SFTPFileBackend: FileBackend, @unchecked Sendable {
    let id = UUID()
    let isLocal = false
    let sftp: SFTPClient
    /// Closed together with the backend when the backend owns it (dedicated
    /// connection); nil when borrowing a terminal session's connection.
    private let ownedConnection: SSHConnection?
    /// SSH client used for `exec` (archives). Owned or borrowed.
    let execClient: SSHClient?

    init(sftp: SFTPClient, ownedConnection: SSHConnection?, execClient: SSHClient? = nil) {
        self.sftp = sftp
        self.ownedConnection = ownedConnection
        self.execClient = execClient ?? ownedConnection?.client
    }

    struct ExecResult: Sendable {
        let exitCode: Int
        let stdout: String
        let stderr: String
    }

    /// Runs a command over an SSH exec channel and collects its output.
    func exec(_ command: String) async throws -> ExecResult {
        guard let client = execClient else {
            throw NSError(domain: "Metcatty", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Remote commands are not available for this connection.")])
        }
        var out = ByteBuffer()
        var err = ByteBuffer()
        var code = 0
        do {
            let stream = try await client.executeCommandStream(command)
            for try await chunk in stream {
                switch chunk {
                case .stdout(var b): if out.readableBytes < 1_000_000 { out.writeBuffer(&b) }
                case .stderr(var b): if err.readableBytes < 1_000_000 { err.writeBuffer(&b) }
                }
            }
        } catch let failed as SSHClient.CommandFailed {
            code = failed.exitCode
        }
        return ExecResult(exitCode: code, stdout: String(buffer: out), stderr: String(buffer: err))
    }

    func home() async throws -> String { try await sftp.getRealPath(atPath: ".") }
    func realPath(_ path: String) async throws -> String { try await sftp.getRealPath(atPath: path) }

    private static func entry(dir: String, _ c: SFTPPathComponent) -> FileEntry {
        let perm = c.attributes.permissions
        let type = perm.map { $0 & 0o170000 }
        let isLink = type == 0o120000 || c.longname.hasPrefix("l")
        let isDir = type == 0o040000 || (type == nil && c.longname.hasPrefix("d"))
        let cols = c.longname.split(separator: " ", omittingEmptySubsequences: true)
        return FileEntry(
            name: c.filename, path: FilePath.join(dir, c.filename), isDirectory: isDir, isSymlink: isLink,
            size: c.attributes.size, modified: c.attributes.accessModificationTime?.modificationTime,
            permissions: perm.map { $0 & 0o7777 }, owner: cols.count > 3 ? String(cols[2]) : nil
        )
    }

    func list(_ path: String) async throws -> [FileEntry] {
        try await sftp.listDirectory(atPath: path).flatMap(\.components)
            .filter { $0.filename != "." && $0.filename != ".." }
            .map { Self.entry(dir: path, $0) }
    }

    func stat(_ path: String) async throws -> FileEntry? {
        guard let attrs = try? await sftp.getAttributes(at: path) else { return nil }
        let type = attrs.permissions.map { $0 & 0o170000 }
        // A symlink that points at a directory must still be reported as a
        // symlink (metadata only); delete uses lstat() to never follow it.
        return FileEntry(name: FilePath.name(path), path: path, isDirectory: type == 0o040000, isSymlink: type == 0o120000,
                         size: attrs.size, modified: attrs.accessModificationTime?.modificationTime,
                         permissions: attrs.permissions.map { $0 & 0o7777 }, owner: nil)
    }

    /// LSTAT: attributes of the link itself. A symlink is never a directory.
    func lstat(_ path: String) async throws -> FileEntry? {
        guard let attrs = try? await sftp.getLinkAttributes(at: path) else { return nil }
        let type = attrs.permissions.map { $0 & 0o170000 }
        let isLink = type == 0o120000
        return FileEntry(name: FilePath.name(path), path: path,
                         isDirectory: !isLink && type == 0o040000, isSymlink: isLink,
                         size: attrs.size, modified: attrs.accessModificationTime?.modificationTime,
                         permissions: attrs.permissions.map { $0 & 0o7777 }, owner: nil)
    }

    func makeDirectory(_ path: String) async throws { try await sftp.createDirectory(atPath: path) }

    func createEmptyFile(_ path: String) async throws {
        let f = try await sftp.openFile(filePath: path, flags: [.write, .create, .forceCreate])
        try await f.close()
    }

    func rename(_ from: String, to: String) async throws { try await sftp.rename(at: from, to: to) }

    /// Deletes a file or directory recursively. A symlink is ALWAYS unlinked
    /// (never followed), even when it points at a directory.
    func remove(_ path: String, isDirectory: Bool) async throws {
        let link = try await lstat(path)
        if link?.isSymlink == true || !(link?.isDirectory ?? isDirectory) {
            try await sftp.remove(at: path)
            return
        }
        if isDirectory {
            for child in try await list(path) {
                try await remove(child.path, isDirectory: child.isDirectory && !child.isSymlink)
            }
            try await sftp.rmdir(at: path)
        } else {
            try await sftp.remove(at: path)
        }
    }

    func setPermissions(_ path: String, mode: UInt32) async throws {
        var attrs = SFTPFileAttributes()
        attrs.permissions = mode
        try await sftp.setAttributes(at: path, to: attrs)
    }

    func reader(_ path: String) async throws -> FileReader {
        RemoteReader(file: try await sftp.openFile(filePath: path, flags: .read))
    }

    func writer(_ path: String) async throws -> FileWriter {
        RemoteWriter(file: try await sftp.openFile(filePath: path, flags: [.write, .create, .truncate]))
    }

    func close() async {
        try? await sftp.close()
        await ownedConnection?.close()
    }

    private final class RemoteReader: FileReader, @unchecked Sendable {
        let file: SFTPFile
        var offset: UInt64 = 0
        init(file: SFTPFile) { self.file = file }
        func read(max: Int) async throws -> Data? {
            let buffer = try await file.read(from: offset, length: UInt32(max))
            guard buffer.readableBytes > 0 else { return nil }
            offset += UInt64(buffer.readableBytes)
            return Data(buffer.readableBytesView)
        }
        func close() async { try? await file.close() }
    }

    private final class RemoteWriter: FileWriter, @unchecked Sendable {
        let file: SFTPFile
        var offset: UInt64 = 0
        init(file: SFTPFile) { self.file = file }
        func write(_ data: Data) async throws {
            try await file.write(ByteBuffer(bytes: data), at: offset)
            offset += UInt64(data.count)
        }
        func close() async throws { try await file.close() }
    }
}

/// Weak registry so drag payloads (which carry only a backend id) can be
/// resolved back to a live backend.
@MainActor
enum FileBackendRegistry {
    private final class Box { weak var backend: (any FileBackend)?; init(_ b: any FileBackend) { backend = b } }
    private static var items: [UUID: Box] = [LocalFileBackend.shared.id: Box(LocalFileBackend.shared)]

    static func register(_ b: any FileBackend) {
        items = items.filter { $0.value.backend != nil }
        items[b.id] = Box(b)
    }

    static func backend(_ id: UUID) -> (any FileBackend)? { items[id]?.backend }
}
