// Metcatty — GPL-3.0-or-later.
// Whole-file helpers, path resolution and remote archive commands
// (Netcatty domain/sftpArchive.ts + sftpArchiveCreation.ts).
import Foundation

extension FileBackend {
    /// Reads a whole file; throws `FileTooLarge` past `limit` bytes.
    func readAll(_ path: String, limit: Int) async throws -> Data {
        let reader = try await reader(path)
        var data = Data()
        do {
            while let chunk = try await reader.read(max: 256 * 1024) {
                data.append(chunk)
                if data.count > limit { throw FileTooLarge(limit: limit) }
            }
        } catch {
            await reader.close()
            throw error
        }
        await reader.close()
        return data
    }

    /// Replaces a file's content.
    func writeAll(_ path: String, data: Data) async throws {
        let writer = try await writer(path)
        do {
            var offset = 0
            while offset < data.count {
                let end = min(offset + 256 * 1024, data.count)
                try await writer.write(data.subdata(in: offset..<end))
                offset = end
            }
        } catch {
            try? await writer.close()
            throw error
        }
        try await writer.close()
    }
}

struct FileTooLarge: LocalizedError {
    let limit: Int
    var errorDescription: String? {
        String(localized: "The file is larger than \(ByteCountFormatter.file(UInt64(limit))).")
    }
}

extension FilePath {
    /// Absolute paths stay; relative ones are joined onto `base`; local "~" expands.
    static func resolve(_ input: String, relativeTo base: String, local: Bool) -> String {
        var p = input.trimmingCharacters(in: .whitespaces)
        if local { p = (p as NSString).expandingTildeInPath }
        if p.isEmpty { return base }
        if p.hasPrefix("/") || (!local && p.hasPrefix("~")) { return p }
        return join(base, p)
    }

    /// Names are relative to the working directory: guard against a leading "-".
    static func shellRelative(_ name: String) -> String {
        shellQuoted(name.hasPrefix("-") ? "./" + name : name)
    }
}

enum ArchiveFormat: String, CaseIterable, Identifiable {
    case tarGz = ".tar.gz"
    case zip = ".zip"
    var id: String { rawValue }

    /// `cd <dir> && <create> <archive> <names…>`
    func createCommand(in dir: String, archive: String, names: [String]) -> String {
        let list = names.map(FilePath.shellRelative).joined(separator: " ")
        let target = FilePath.shellRelative(archive)
        switch self {
        case .tarGz: return "cd \(FilePath.shellQuoted(dir)) && tar -czf \(target) \(list)"
        case .zip: return "cd \(FilePath.shellQuoted(dir)) && zip -r -q \(target) \(list)"
        }
    }
}

enum ArchiveKind {
    case tar, tarGz, tarBz2, tarXz, zip

    static func of(_ name: String) -> ArchiveKind? {
        let n = name.lowercased()
        func ends(_ suffixes: String...) -> Bool { suffixes.contains { n.hasSuffix($0) && n.count > $0.count } }
        if ends(".tar.gz", ".tgz") { return .tarGz }
        if ends(".tar.bz2", ".tbz2", ".tbz") { return .tarBz2 }
        if ends(".tar.xz", ".txz") { return .tarXz }
        if ends(".tar") { return .tar }
        if ends(".zip") { return .zip }
        return nil
    }

    /// Extracts into `dir` (the archive's folder).
    func extractCommand(in dir: String, archive: String) -> String {
        let a = FilePath.shellQuoted("./" + archive)
        let cd = "cd \(FilePath.shellQuoted(dir)) && "
        switch self {
        case .tar: return cd + "tar -xf \(a)"
        case .tarGz: return cd + "tar -xzf \(a)"
        case .tarBz2: return cd + "tar -xjf \(a)"
        case .tarXz: return cd + "tar -xJf \(a)"
        case .zip: return cd + "unzip -o -q \(a)"
        }
    }
}
