import Foundation

/// Making what the archive tool wrote fit to leave private staging.
extension FileOperations {
    /// Finishes what the tool left under `root` while it is still private: every
    /// item gets the downloaded archive's quarantine, so an application keeps
    /// it, and the access control list a new item gets there.
    static func settleExtractedItems(from archive: URL, in root: URL,
                                     cancellation: ArchiveCancellation = ArchiveCancellation()) throws {
        try cancellation.checkCancellation()
        let quarantine = try downloadQuarantine(of: archive)
        do {
            try settleExtractedItem(root, quarantine: quarantine, access: InheritedAccess(in: root.deletingLastPathComponent()),
                                    cancellation: cancellation)
        } catch where quarantine == nil && !cancellation.isCancelled {
            // Without a quarantine nothing here is a promise. A list that could
            // not be taken off the item itself still shows as a failed publication.
        }
    }

    private static let quarantineAttribute = "com.apple.quarantine"

    /// The mark a browser leaves on what it downloads, or nil when the archive
    /// has none.
    static func downloadQuarantine(of archive: URL) throws -> Data? {
        try archive.extendedAttribute(quarantineAttribute)
    }

    /// One extracted item with everything below it, never following a link. The
    /// archive may have stored any of it without the owner's write permission,
    /// which stamping needs, or a folder without read or search permission.
    /// Those are given for the visit; each recorded mode is put back on the way
    /// out, so children first, whether or not the visit succeeded. The tool
    /// restores archived access control lists even with `--no-acls`, because
    /// `--mac-metadata` keeps them, and "everyone deny delete" would stop the
    /// item leaving staging. They are replaced by `access`, or by nothing.
    static func settleExtractedItem(_ url: URL, quarantine: Data?, access: InheritedAccess? = nil,
                                    cancellation: ArchiveCancellation = ArchiveCancellation()) throws {
        try cancellation.checkCancellation()
        try? clearAccessControlList(url)
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw posixError(url) }
        guard value.st_mode & S_IFMT != S_IFLNK else { return }     // a new link gets no list either
        let isFolder = value.st_mode & S_IFMT == S_IFDIR
        defer { access?.apply(to: url, isFolder: isFolder) }
        let recorded = value.st_mode & 0o7777
        let opened = recorded | (isFolder ? S_IRWXU : quarantine == nil ? 0 : S_IWUSR)
        if opened != recorded, lchmod(url.path, opened) != 0 { throw posixError(url) }
        let visit = Result {
            if let quarantine, quarantine.withUnsafeBytes({
                setxattr(url.path, quarantineAttribute, $0.baseAddress, quarantine.count, 0, XATTR_NOFOLLOW)
            }) != 0 { throw posixError(url) }
            guard isFolder else { return }
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                try settleExtractedItem(url.appendingPathComponent(name), quarantine: quarantine, access: access, cancellation: cancellation)
            }
        }
        if opened != recorded, lchmod(url.path, recorded) != 0, case .success = visit { throw posixError(url) }
        try visit.get()
    }

    /// The access control lists a folder hands down to new items. The kernel
    /// decides which entries those are, so they are read from a new folder and
    /// a new file, made only where there is something to hand down.
    final class InheritedAccess {
        private var folder: acl_t?, file: acl_t?

        init(in parent: URL) {
            guard let list = acl_get_link_np(parent.path, ACL_TYPE_EXTENDED) else { return }
            acl_free(UnsafeMutableRawPointer(list))
            let probe = parent.appendingPathComponent(".tursora-access-" + UUID().uuidString, isDirectory: true)
            guard mkdir(probe.path, 0o700) == 0 else { return }
            defer { discardStaging(probe) }
            let leaf = probe.appendingPathComponent("file")
            FileManager.default.createFile(atPath: leaf.path, contents: nil)
            folder = acl_get_link_np(probe.path, ACL_TYPE_EXTENDED)
            file = acl_get_link_np(leaf.path, ACL_TYPE_EXTENDED)
        }
        deinit { for list in [folder, file].compactMap({ $0 }) { acl_free(UnsafeMutableRawPointer(list)) } }

        func apply(to url: URL, isFolder: Bool) {
            if let list = isFolder ? folder : file { try? setAccessControlList(list, on: url) }
        }
    }
}
