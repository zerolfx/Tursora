import Foundation
import Darwin

/// Renames that happen together or not at all. Only one runs at a time, so that
/// what one transfer has just checked is not changed by another, or by an Undo.
enum TransferTransaction {
    static let lock = NSLock()

    /// Returns the steps as performed.
    static func perform(_ steps: [TransferRename], storage: TransferStorage) throws -> [TransferRename] {
        var completed: [TransferRename] = []
        do {
            for step in steps { completed.append(try step.perform()) }
            return completed
        } catch {
            if case TransferError.recovery = error { storage.preserveForRecovery = true }
            for step in completed.reversed() {
                do { try step.reversed.perform() }
                catch {
                    // Never remove a backup whose restoration failed. The error
                    // explicitly gives the retained recovery paths.
                    storage.preserveForRecovery = true
                }
            }
            if storage.preserveForRecovery {
                throw NSError(domain: "Tursora.Transfer", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    "The operation could not be rolled back safely. Original data is retained in: " + storage.roots.map(\.path).joined(separator: ", ")])
            }
            throw error
        }
    }
}

/// One rename of a transaction, refused unless the item and both folders still
/// are the ones it was planned for.
struct TransferRename {
    private(set) var from: URL
    private(set) var to: URL
    private var identity: TransferIdentity
    private var fromParent: TransferIdentity?
    private var toParent: TransferIdentity?
    private let adjustsOwnedFlags: Bool
    private let requiresEmptyDirectory: Bool
    /// What the item must still hold for this step to take it away.
    private var contents: TransferContents?
    /// Set for an original a Replace displaces: where it belongs. Its contents
    /// are recorded each time it goes back there, and only until it is taken again.
    private let displacedFrom: URL?

    init(from: URL, to: URL, identity: TransferIdentity, adjustsOwnedFlags: Bool = false, requiresEmptyDirectory: Bool = false,
         contents: TransferContents? = nil, displacedFrom: URL? = nil) {
        self.from = from; self.to = to; self.identity = identity; self.adjustsOwnedFlags = adjustsOwnedFlags
        self.requiresEmptyDirectory = requiresEmptyDirectory; self.contents = contents; self.displacedFrom = displacedFrom
        fromParent = try? TransferIdentity.directory(from.deletingLastPathComponent())
        toParent = try? TransferIdentity.directory(to.deletingLastPathComponent())
    }

    var reversed: Self {
        var inverse = self
        inverse.from = to; inverse.to = from
        inverse.fromParent = toParent; inverse.toParent = fromParent
        return inverse
    }

    /// Where an item at `url` is after this step.
    func relocated(_ url: URL) -> URL {
        if url.path == from.path { return to }
        if url.path.isPath(inside: from.path) { return to.appendingPathComponent(String(url.path.dropFirst(from.path.count + 1))) }
        return url
    }

    /// Returns the step as performed. A volume without RENAME_EXCL may number an
    /// empty file by its place in the folder, so its inverse needs the new one.
    @discardableResult
    func perform() throws -> Self {
        guard let fromParent, let toParent,
              try TransferIdentity.directory(from.deletingLastPathComponent()).sameItem(as: fromParent),
              try TransferIdentity.directory(to.deletingLastPathComponent()).sameItem(as: toParent) else { throw TransferError.destinationChanged(to) }
        let actual = try TransferIdentity.read(from)
        guard actual.sameItem(as: identity) else { throw TransferError.sourceChanged(from) }
        // An edited copy, or an original edited since Undo put it back, holds the
        // only instance of those edits. This step would move them to private
        // storage, which is erased later.
        if let contents, TransferContents(from) != contents { throw TransferError.sourceChanged(from) }
        // Read while the item is still private, so no edit can slip in before it.
        let held = displacedFrom == nil ? contents : displacedFrom?.path == to.path ? TransferContents(from) : nil
        if requiresEmptyDirectory {
            guard actual.type == S_IFDIR, try FileManager.default.contentsOfDirectory(atPath: from.path).isEmpty else { throw TransferError.sourceChanged(from) }
        }
        let access = adjustsOwnedFlags ? try OwnedItemAccess(from, actual) : nil
        do { try ExclusiveRename.perform(from, to: to) }
        catch {
            if let access, !access.restore(from) { throw TransferError.recovery([from]) }
            throw error
        }
        if let access, !access.restore(to) {
            let error = posixError(to)
            guard (try? access.lift(to)) != nil, (try? ExclusiveRename.perform(to, to: from)) != nil,
                  access.restore(from) else { throw TransferError.recovery([from, to]) }
            throw error
        }
        var performed = self
        performed.identity = (try? TransferIdentity.read(to)) ?? identity
        performed.contents = held
        return performed
    }
}

/// What a published copy, or an original that Undo put back, held: every path
/// below it, with each file's size and modification time. The item's own name,
/// tags and other metadata are not contents, and neither is the .DS_Store
/// Finder adds to a folder it shows.
struct TransferContents: Equatable {
    private struct Item: Equatable { let type: mode_t, size: off_t, seconds: Int, nanoseconds: Int }
    private let items: [String: Item]
    init(_ root: URL) {
        var found: [String: Item] = [:]
        // A folder nobody may list moves like any other, so it does not stop
        // the record: it counts by its own modification time instead.
        func visit(_ url: URL, _ path: String) {
            guard let item = try? TransferIdentity.read(url) else {
                found[path] = Item(type: 0, size: 0, seconds: 0, nanoseconds: 0)
                return
            }
            guard item.type == S_IFDIR, let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else {
                found[path] = Item(type: item.type, size: item.size, seconds: item.modified.tv_sec, nanoseconds: item.modified.tv_nsec)
                return
            }
            found[path] = Item(type: item.type, size: 0, seconds: 0, nanoseconds: 0)
            for child in children where child.lastPathComponent != ".DS_Store" { visit(child, path + "/" + child.lastPathComponent) }
        }
        visit(root, "")
        items = found
    }
}
