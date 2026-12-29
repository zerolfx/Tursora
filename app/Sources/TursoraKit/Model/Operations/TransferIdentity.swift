import Foundation
import Darwin

struct TransferIdentity: Equatable {
    /// The flags that refuse a change to the item, or its removal.
    static let lockingFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let size: off_t
    let flags: UInt32
    let modified: timespec
    let changed: timespec
    let hardLinked: Bool
    init(_ s: stat) {
        device = s.st_dev; inode = s.st_ino; mode = s.st_mode; size = s.st_size; flags = s.st_flags
        modified = s.st_mtimespec; changed = s.st_ctimespec
        hardLinked = s.st_mode & S_IFMT == S_IFREG && s.st_nlink > 1
    }
    static func == (a: Self, b: Self) -> Bool {
        a.device == b.device && a.inode == b.inode && a.mode == b.mode && a.size == b.size && a.flags == b.flags &&
        a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec &&
        // Moving one hard link stamps the change time that every other name of
        // the file shares, so such a file is compared without it.
        ((a.hardLinked && b.hardLinked) || (a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec))
    }
    func sameItem(as other: Self) -> Bool { device == other.device && inode == other.inode }
    var type: mode_t { mode & S_IFMT }
    static func directory(_ url: URL) throws -> Self {
        var value = stat()
        guard stat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { throw TransferError.destinationChanged(url) }
        return Self(value)
    }
    static func read(_ url: URL) throws -> Self {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw posixError(url) }
        return Self(value)
    }
}

extension URL {
    /// With the links in its folder's path resolved but not followed itself: a
    /// link is an item like any other.
    var inResolvedFolder: URL { deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(lastPathComponent) }
}

extension FileOperations {
    /// An inherited or copied entry such as "everyone deny delete" would stop
    /// the app moving or deleting its own private item.
    static func clearAccessControlList(_ url: URL) throws {
        guard let current = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return }
        acl_free(UnsafeMutableRawPointer(current))
        guard let empty = acl_init(1) else { throw posixError(url) }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        try setAccessControlList(empty, on: url)
    }

    /// Never follows a link. acl_set_link_np refuses one with ENOTSUP, so the
    /// link's own list is set through a descriptor of the link itself.
    static func setAccessControlList(_ list: acl_t, on url: URL) throws {
        if acl_set_link_np(url.path, ACL_TYPE_EXTENDED, list) == 0 { return }
        guard errno == ENOTSUP, (try? TransferIdentity.read(url))?.type == S_IFLNK else { throw posixError(url) }
        let link = open(url.path, O_RDONLY | O_SYMLINK)
        guard link >= 0 else { throw posixError(url) }
        defer { close(link) }
        guard acl_set_fd_np(link, list, ACL_TYPE_EXTENDED) == 0 else { throw posixError(url) }
    }
}

/// Lifts, only around the app's own rename, what would refuse it on an item the
/// app published itself: the Locked and append flags, an ACL that denies delete,
/// and the missing write bit without which a folder cannot change its parent.
final class OwnedItemAccess {
    private let flags: UInt32?
    private let mode: mode_t?
    private let acl: acl_t?
    init(_ url: URL, _ item: TransferIdentity) throws {
        flags = item.flags & TransferIdentity.lockingFlags != 0 ? item.flags : nil
        mode = item.type == S_IFDIR && item.mode & 0o200 == 0 ? item.mode & 0o7777 : nil
        acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED)
        do { try lift(url) }
        catch { guard restore(url) else { throw TransferError.recovery([url]) }; throw error }
    }
    deinit { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
    /// Flags go first and come back last: while set they refuse the others.
    func lift(_ url: URL) throws {
        if let flags, lchflags(url.path, flags & ~TransferIdentity.lockingFlags) != 0 { throw posixError(url) }
        if acl != nil { try FileOperations.clearAccessControlList(url) }
        if let mode, chmod(url.path, mode | 0o700) != 0 { throw posixError(url) }
    }
    func restore(_ url: URL) -> Bool {
        if let mode, chmod(url.path, mode) != 0 { return false }
        if let acl, (try? FileOperations.setAccessControlList(acl, on: url)) == nil { return false }
        if let flags, lchflags(url.path, flags) != 0 { return false }
        return true
    }
}
