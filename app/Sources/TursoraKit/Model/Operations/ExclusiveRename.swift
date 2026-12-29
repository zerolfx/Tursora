import Foundation
import Darwin

/// Publishes without ever overwriting: a concurrent task or external process
/// may create the target after its absence was checked.
enum ExclusiveRename {
    /// Replaceable so checks can stand in for a volume without RENAME_EXCL.
    static var native: (String, String) -> Int32 = { renamex_np($0, $1, UInt32(RENAME_EXCL)) }

    static func perform(_ source: URL, to target: URL) throws {
        if native(source.path, target.path) == 0 { return }
        // FAT, exFAT and some network volumes refuse the flag itself. A check
        // followed by a plain rename is all they offer, so only there a target
        // created between the two calls could still be replaced.
        guard errno == ENOTSUP else { throw posixError(target) }
        var from = stat(), to = stat()
        guard lstat(source.path, &from) == 0 else { throw posixError(source) }
        if lstat(target.path, &to) == 0 {
            // Only a case-only change may find the item itself at the target;
            // another hard link to it is an occupied name like any other.
            guard from.st_dev == to.st_dev, from.st_ino == to.st_ino,
                  source.path.caseInsensitiveCompare(target.path) == .orderedSame else { errno = EEXIST; throw posixError(target) }
        } else if errno != ENOENT { throw posixError(target) }
        guard Darwin.rename(source.path, target.path) == 0 else { throw posixError(target) }
    }
}
