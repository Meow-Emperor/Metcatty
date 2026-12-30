// Metcatty — GPL-3.0-or-later.
import Foundation

/// Permission bits of copied files.
public enum FileMode {
    /// Mode for an item that was just created on the target, like `scp`
    /// without `-p`: the source's rwx bits limited by the target's umask.
    /// `created` is the mode the target gave the new item (files are created
    /// without x bits, so x is allowed wherever r is).
    /// Directories stay accessible to their owner so they can be filled.
    public static func copied(source: UInt32, created: UInt32, isDirectory: Bool) -> UInt32 {
        if isDirectory { return (source | 0o700) & created & 0o777 }
        return source & (created | (created & 0o444) >> 2) & 0o777
    }
}
