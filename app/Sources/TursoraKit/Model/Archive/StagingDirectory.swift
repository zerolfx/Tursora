import Foundation

/// Private folders that archive work happens in, and the one way out of them.
extension FileOperations {
    /// Runs `work` in a new private folder in `parent`, removed afterwards
    /// whatever happened. In the folder a result is published to, publication
    /// is a single exclusive rename on one volume.
    static func withStagingDirectory<T>(in parent: URL, named prefix: String = ".tursora-archive-",
                                        _ work: (URL) throws -> T) throws -> T {
        let staging = parent.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { discardStaging(staging) }
        return try work(staging)
    }

    /// Removes a private folder and everything in it. One call does it, except
    /// where it holds something locked, protected or read-only: the archive
    /// stored a folder that way, or an original was, and its copy is too.
    static func discardStaging(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) } catch { try? TransferStorage.removeOwnedItem(url) }
    }

    /// `move` takes an item out of staging and returns where it went. Moving a
    /// folder to another parent needs write permission on the folder itself,
    /// which one an archive stores read-only does not give: it is granted for
    /// the move and taken back at the destination. When the move fails the
    /// item stays unlocked in staging, which is thrown away.
    @discardableResult
    static func movingStagedItem(_ staged: URL, _ move: () throws -> URL) rethrows -> URL {
        var value = stat()
        let isLocked = lstat(staged.path, &value) == 0 && value.st_mode & S_IFMT == S_IFDIR && value.st_mode & S_IWUSR == 0
            && chmod(staged.path, value.st_mode & 0o7777 | S_IWUSR) == 0
        let destination = try move()
        if isLocked { chmod(destination.path, value.st_mode & 0o7777) }
        return destination
    }

    /// Moves a finished item into `directory` under `name`, or that name with a
    /// number. An exclusive rename closes the check-then-rename race, including
    /// dangling symlinks.
    static func publishStagedItem(_ staged: URL, named name: String, in directory: URL) throws -> URL {
        let original = directory.appendingPathComponent(name)
        return try movingStagedItem(staged) {
            var candidate = original
            while true {
                do {
                    try ExclusiveRename.perform(staged, to: candidate)
                    return candidate
                } catch POSIXError.EEXIST { candidate = uniqueURL(for: original) }
            }
        }
    }
}
