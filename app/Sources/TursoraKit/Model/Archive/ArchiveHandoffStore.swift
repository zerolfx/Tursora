import Foundation

/// Copies of ZIP entries handed to something Tursora cannot see finish with
/// them: an application a file was opened in, Finder pasting or dropping it,
/// a sharing service, the Quick Look panel's own buttons (D103).
///
/// A ZIP's private copy is let go once no pane shows it (ArchiveWorkspace),
/// so a file handed out of it must not live there. Each is an APFS clone in a
/// folder of its own: made instantly, sharing blocks with the extracted file
/// — so it costs no space until the ZIP's copy is let go — and outliving that
/// copy. The folder is removed at quit, as the ZIP's copy always was, and one
/// left by a crash is removed at the next launch under the same advisory lock
/// as session storage.
final class ArchiveHandoffStore {
    static let shared = ArchiveHandoffStore()

    private let root: URL
    private let lock = NSLock()
    private var directory: OwnedTemporaryDirectory?
    /// One copy per extracted item and name, so opening a file twice hands out
    /// one path — while that copy is still what was handed out.
    private var copies: [String: (copy: URL, size: Int64, modified: Date?)] = [:]
    /// Where each copy came from, for the Quick Look zoom's source frame.
    private var origins: [String: URL] = [:]

    init(root: URL = FileManager.default.temporaryDirectory) { self.root = root }

    /// A copy of an extracted item for another application, or nil when none
    /// could be made — the caller then hands out nothing. A link is followed
    /// first, since the copy has to stand on its own away from the archive's
    /// tree, but the copy keeps the entry's own name.
    func handOff(_ physical: URL, logical: URL) -> URL? {
        let source = physical.resolvingSymlinksInPath().standardizedFileURL
        let name = logical.lastPathComponent.isEmpty ? source.lastPathComponent : logical.lastPathComponent
        let key = source.path + "\u{0}" + name
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        // A file handed out before is handed out again only while it is still
        // what it was: an application may have saved changes into it.
        if let existing = copies[key], let stamp = Self.stamp(existing.copy),
           stamp.size == existing.size, stamp.modified == existing.modified {
            return existing.copy
        }
        guard let directory = ensureDirectory() else { return nil }
        let holder = directory.url.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try fm.createDirectory(at: holder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { return nil }
        let copy = holder.appendingPathComponent(name)
        // A clone copies extended attributes, the download quarantine included.
        let cloned = source.withUnsafeFileSystemRepresentation { from in
            copy.withUnsafeFileSystemRepresentation { to in clonefile(from!, to!, UInt32(CLONE_NOFOLLOW)) == 0 }
        }
        if !cloned {
            do { try fm.copyItem(at: source, to: copy) } catch { try? fm.removeItem(at: holder); return nil }
        }
        if let stamp = Self.stamp(copy) { copies[key] = (copy, stamp.size, stamp.modified) }
        origins[copy.itemPath] = logical
        return copy
    }

    /// Nil for a folder, which may fill in after it was handed out: each
    /// request gets a fresh clone of it.
    private static func stamp(_ url: URL) -> (size: Int64, modified: Date?)? {
        // FileManager, not URL resource values, which are cached for the pass.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType != .typeDirectory else { return nil }
        return ((attributes[.size] as? NSNumber)?.int64Value ?? 0, attributes[.modificationDate] as? Date)
    }

    /// The entry a handed-out copy stands for.
    func logicalURL(forHandOff url: URL) -> URL? {
        lock.lock(); defer { lock.unlock() }
        return origins[url.itemPath]
    }

    /// At quit: every copy goes, as the ZIPs' private copies always have.
    func removeAll() {
        let directory = lock.withLock { () -> OwnedTemporaryDirectory? in
            defer { startOver(in: nil) }
            return self.directory
        }
        directory?.discard()
    }

    private func ensureDirectory() -> OwnedTemporaryDirectory? {
        if let directory, directory.exists { return directory }
        guard let made = try? OwnedTemporaryDirectory(for: .archiveHandoff, in: root) else { return nil }
        directory?.discard()
        startOver(in: made)
        return made
    }

    private func startOver(in directory: OwnedTemporaryDirectory?) {
        self.directory = directory
        copies.removeAll()
        origins.removeAll()
    }
}
