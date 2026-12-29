import Foundation
import Darwin

/// Owns only private replacement directories this transfer created. Backups live
/// on their original volumes so undo/redo always use same-volume renames.
final class TransferStorage {
    private(set) var roots: [URL] = []
    private var rootIdentities: [String: TransferIdentity] = [:]
    var preserveForRecovery = false
    private let replacementDirectory: (URL) throws -> URL
    init(replacementDirectory: @escaping (URL) throws -> URL = TransferOptions().replacementDirectory) {
        self.replacementDirectory = replacementDirectory
    }
    func location(beside url: URL) throws -> URL {
        let parent = url.deletingLastPathComponent()
        let volume = try TransferIdentity.directory(parent).device
        let root: URL
        if let existing = roots.first(where: { rootIdentities[$0.path]?.device == volume }) { root = existing }
        else {
            // Foundation provides a private directory on the appropriate volume.
            // Keeping staging outside the displayed source/destination also avoids
            // polluting Show Hidden and survives a renamed parent during copying.
            // It takes the volume of the URL itself, so a destination opened
            // through a link must name the linked folder.
            root = try replacementDirectory(parent.resolvingSymlinksInPath()).resolvingSymlinksInPath()
            let identity = try TransferIdentity.read(root)
            guard identity.device == volume else {
                try? FileManager.default.removeItem(at: root)
                throw TransferError.destinationChanged(parent)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            roots.append(root)
            rootIdentities[root.path] = identity
        }
        return root.appendingPathComponent(UUID().uuidString)
    }
    func cleanUnretained(keeping paths: Set<String>) -> [FileOperations.Failure] {
        // Foundation may enumerate a /var replacement directory using /private/var.
        let retained = Set(paths.map { URL(fileURLWithPath: $0).inResolvedFolder.path })
        var failures: [FileOperations.Failure] = []
        for root in roots {
            guard let expected = rootIdentities[root.path], let actual = try? TransferIdentity.read(root), actual.sameItem(as: expected) else { continue }
            do {
                for child in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where !retained.contains(child.inResolvedFolder.path) {
                    try Self.removeOwnedItem(child)
                }
                if !retained.contains(where: { $0.isPath(inside: root.resolvingSymlinksInPath().path) }) {
                    try FileManager.default.removeItem(at: root)
                    rootIdentities.removeValue(forKey: root.path)
                }
            } catch {
                preserveForRecovery = true
                failures.append(.init(url: root, error: NSError(domain: "Tursora.Transfer", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Temporary data could not be removed and is retained at \(root.path): \(error.localizedDescription)"])))
            }
        }
        roots.removeAll { rootIdentities[$0.path] == nil }
        return failures
    }
    deinit {
        guard !preserveForRecovery else { return }
        for root in roots {
            guard let expected = rootIdentities[root.path], let actual = try? TransferIdentity.read(root), actual.sameItem(as: expected) else { continue }
            try? Self.removeOwnedItem(root)
        }
    }

    /// Removes an item whatever locks or protects it or what is in it. Only
    /// private, disposable staging/backups come here, those of archive work
    /// included. Symlinks are never followed, and originals keep their flags
    /// while undo can still restore them.
    static func removeOwnedItem(_ url: URL) throws {
        func prepare(_ item: URL) throws {
            let identity = try TransferIdentity.read(item)
            if identity.flags & TransferIdentity.lockingFlags != 0 {
                guard lchflags(item.path, identity.flags & ~TransferIdentity.lockingFlags) == 0 else { throw posixError(item) }
            }
            try FileOperations.clearAccessControlList(item)
            if identity.type == S_IFDIR {
                guard chmod(item.path, identity.mode | 0o700) == 0 else { throw posixError(item) }
                for child in try FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: nil) { try prepare(child) }
            }
        }
        try prepare(url)
        try FileManager.default.removeItem(at: url)
    }
}
