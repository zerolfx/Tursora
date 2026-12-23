import Foundation
import Darwin

private struct TransferIdentity: Equatable {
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

private func posixError(_ url: URL) -> Error {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
}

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
private final class OwnedItemAccess {
    private static let locked = UInt32(UF_IMMUTABLE | UF_APPEND)
    private let flags: UInt32?
    private let mode: mode_t?
    private let acl: acl_t?
    init(_ url: URL, _ item: TransferIdentity) throws {
        flags = item.flags & Self.locked != 0 ? item.flags : nil
        mode = item.type == S_IFDIR && item.mode & 0o200 == 0 ? item.mode & 0o7777 : nil
        acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED)
        do { try lift(url) }
        catch { guard restore(url) else { throw TransferError.recovery([url]) }; throw error }
    }
    deinit { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
    /// Flags go first and come back last: while set they refuse the others.
    func lift(_ url: URL) throws {
        if let flags, lchflags(url.path, flags & ~Self.locked) != 0 { throw posixError(url) }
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

/// Owns only private replacement directories this transfer created. Backups live
/// on their original volumes so undo/redo always use same-volume renames.
private final class TransferStorage {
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
        // Compare canonical parents while keeping the leaf itself undereferenced.
        func key(_ url: URL) -> String { url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path }
        let retained = Set(paths.map { key(URL(fileURLWithPath: $0)) })
        var failures: [FileOperations.Failure] = []
        for root in roots {
            guard let expected = rootIdentities[root.path], let actual = try? TransferIdentity.read(root), actual.sameItem(as: expected) else { continue }
            do {
                for child in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where !retained.contains(key(child)) {
                    try Self.removeOwnedItem(child)
                }
                if !retained.contains(where: { $0.hasPrefix(root.resolvingSymlinksInPath().path + "/") }) {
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

    /// Only private, disposable staging/backups come here. Symlinks are never
    /// followed, and originals keep their flags while undo can still restore them.
    static func removeOwnedItem(_ url: URL) throws {
        func prepare(_ item: URL) throws {
            let identity = try TransferIdentity.read(item)
            if identity.flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 {
                guard lchflags(item.path, identity.flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)) == 0 else { throw posixError(item) }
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

/// What a published copy, or an original that Undo put back, held: every path
/// below it, with each file's size and modification time. The item's own name,
/// tags and other metadata are not contents, and neither is the .DS_Store
/// Finder adds to a folder it shows.
private struct TransferContents: Equatable {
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

private struct TransferRename {
    let from: URL
    let to: URL
    let identity: TransferIdentity
    let fromParent: TransferIdentity?
    let toParent: TransferIdentity?
    let adjustsOwnedFlags: Bool
    let requiresEmptyDirectory: Bool
    /// What the item must still hold for this step to take it away.
    let contents: TransferContents?
    /// Set for an original a Replace displaces: where it belongs. Its contents
    /// are recorded each time it goes back there, and only until it is taken again.
    let displacedFrom: URL?
    init(from: URL, to: URL, identity: TransferIdentity, adjustsOwnedFlags: Bool = false, requiresEmptyDirectory: Bool = false, contents: TransferContents? = nil, displacedFrom: URL? = nil) {
        self.from = from; self.to = to; self.identity = identity; self.adjustsOwnedFlags = adjustsOwnedFlags; self.requiresEmptyDirectory = requiresEmptyDirectory
        self.contents = contents; self.displacedFrom = displacedFrom
        fromParent = try? TransferIdentity.directory(from.deletingLastPathComponent())
        toParent = try? TransferIdentity.directory(to.deletingLastPathComponent())
    }
    private init(from: URL, to: URL, identity: TransferIdentity, fromParent: TransferIdentity?, toParent: TransferIdentity?, adjustsOwnedFlags: Bool, requiresEmptyDirectory: Bool, contents: TransferContents?, displacedFrom: URL?) {
        self.from = from; self.to = to; self.identity = identity; self.fromParent = fromParent; self.toParent = toParent; self.adjustsOwnedFlags = adjustsOwnedFlags; self.requiresEmptyDirectory = requiresEmptyDirectory
        self.contents = contents; self.displacedFrom = displacedFrom
    }
    var reversed: Self { Self(from: to, to: from, identity: identity, fromParent: toParent, toParent: fromParent, adjustsOwnedFlags: adjustsOwnedFlags, requiresEmptyDirectory: requiresEmptyDirectory, contents: contents, displacedFrom: displacedFrom) }
    func relocated(_ url: URL) -> URL {
        if url.path == from.path { return to }
        if url.path.hasPrefix(from.path + "/") { return to.appendingPathComponent(String(url.path.dropFirst(from.path.count + 1))) }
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
        return Self(from: from, to: to, identity: (try? TransferIdentity.read(to)) ?? identity, fromParent: fromParent, toParent: toParent,
                    adjustsOwnedFlags: adjustsOwnedFlags, requiresEmptyDirectory: requiresEmptyDirectory, contents: held, displacedFrom: displacedFrom)
    }
}

private struct TransferTreeFingerprint: Equatable {
    let entries: [String: TransferIdentity]
    init(_ root: URL) throws {
        var items: [String: TransferIdentity] = [:]
        func visit(_ url: URL) throws {
            let identity = try TransferIdentity.read(url)
            items[url.path] = identity
            if identity.type == S_IFDIR {
                for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) { try visit(child) }
            }
        }
        try visit(root)
        entries = items
    }
}

struct TransferReplayError: LocalizedError {
    let underlyingError: Error
    let recoveryDirectories: [URL]
    var errorDescription: String? {
        "The transfer could not be undone or redone: \(underlyingError.localizedDescription)" +
        (recoveryDirectories.isEmpty ? "" : " Recovery data is retained at: " + recoveryDirectories.map(\.path).joined(separator: ", "))
    }
}

final class TransferJournal {
    fileprivate let storage: TransferStorage
    fileprivate let steps: [TransferRename]
    fileprivate let strictRoots: [URL]
    fileprivate let fingerprints: [TransferTreeFingerprint?]
    var affectedDirectories: [URL] { steps.flatMap { [$0.from.deletingLastPathComponent(), $0.to.deletingLastPathComponent()] } }
    fileprivate init(storage: TransferStorage, steps: [TransferRename], strictRoots: [URL] = [], capturedFingerprints: [TransferTreeFingerprint?]? = nil) {
        self.storage = storage; self.steps = steps; self.strictRoots = strictRoots
        fingerprints = capturedFingerprints ?? strictRoots.map { try? TransferTreeFingerprint($0) }
    }
    func replay() throws -> TransferJournal {
        TransferEngine.commitLock.lock(); defer { TransferEngine.commitLock.unlock() }
        do {
            // Cross-volume moves keep two replicas for atomic undo. If either was
            // edited, refuse rather than restoring stale bytes over those edits.
            for (root, expected) in zip(strictRoots, fingerprints) {
                guard let expected, try TransferTreeFingerprint(root) == expected else { throw TransferError.sourceChanged(root) }
            }
            let performed = try TransferEngine.performTransaction(steps, storage: storage)
            var relocatedRoots = strictRoots
            for step in steps { relocatedRoots = relocatedRoots.map(step.relocated) }
            return TransferJournal(storage: storage, steps: performed.reversed().map(\.reversed), strictRoots: relocatedRoots)
        } catch {
            // NSUndoManager consumes a failed action too. Preserve its backups
            // independently of the journal's lifetime and expose their locations
            // before the last reference can disappear from the undo stack.
            // A plain copy displaced nothing, so its storage may be empty.
            let holding = storage.roots.filter { (try? FileManager.default.contentsOfDirectory(atPath: $0.path))?.isEmpty != true }
            if !holding.isEmpty { storage.preserveForRecovery = true }
            throw TransferReplayError(underlyingError: error, recoveryDirectories: holding)
        }
    }
}

extension FileOperations {
    /// The move and the newly created destination form one atomic undo group.
    /// The directory is moved into private storage only after its children have
    /// returned. Unexpected new contents fail the transaction and roll it back.
    static func journalIncludingCreatedDirectory(_ directory: URL, after journal: TransferJournal?) throws -> TransferJournal {
        let storage = journal?.storage ?? TransferStorage()
        let backup = try storage.location(beside: directory)
        let step = TransferRename(from: directory, to: backup,
                                  identity: try TransferIdentity.read(directory), requiresEmptyDirectory: true)
        return TransferJournal(storage: storage, steps: (journal?.steps ?? []) + [step],
                               strictRoots: journal?.strictRoots ?? [], capturedFingerprints: journal?.fingerprints)
    }
}

/// FileOperations owns this worker. Individual files/directories are copied to
/// a private same-volume directory and become successful only after exclusive publication.
final class TransferEngine {
    fileprivate static let commitLock = NSLock()
    let task: TransferTask
    let options: TransferOptions
    private let handler: FileOperations.ConflictHandler
    private let asyncHandler: FileOperations.AsyncConflictHandler?
    private let storage: TransferStorage
    private var undoSteps: [TransferRename] = []
    private var strictUndoRoots: [URL] = []
    private var strictUndoFingerprints: [TransferTreeFingerprint?] = []
    private var result = FileOperations.TransferResult()
    private var remaining = 0
    private var applyAll: FileOperations.ConflictResolution?
    private var fingerprints: [String: TransferIdentity] = [:]
    private var sizes: [String: Int64] = [:]
    private var directoryPins: [String: TransferIdentity] = [:]

    init(task: TransferTask, options: TransferOptions, conflict: @escaping FileOperations.ConflictHandler,
         asyncConflict: FileOperations.AsyncConflictHandler?) {
        self.task = task; self.options = options; handler = conflict; asyncHandler = asyncConflict
        storage = TransferStorage(replacementDirectory: options.replacementDirectory)
    }
    func run() -> FileOperations.TransferResult {
        var total: Int64 = 0
        var scanFailed = Set<String>()
        if let prepare = options.prepareSources {
            do {
                let failures = try prepare(task)
                result.failures += failures
                // A source that could not be brought is reported once, here,
                // rather than again as missing when it is scanned.
                let sources = Set(task.sources.map(\.standardizedFileURL.path))
                scanFailed.formUnion(failures.map(\.url.standardizedFileURL.path).filter(sources.contains))
            } catch TransferError.cancelled {
                result.cancelled = true
                task.finished(result)
                return result
            } catch {
                result.failures.append(.init(url: task.sources.first ?? task.destination, error: error))
                task.finished(result)
                return result
            }
        }
        do {
            if !options.duplicateInPlace { try pinDirectory(task.destination) }
        } catch {
            result.failures.append(.init(url: task.destination, error: error))
            task.finished(result)
            return result
        }
        // A source folder that is gone fails only its own items, like a missing
        // item: the scan below reports each one and the others still transfer.
        for source in task.sources { try? pinDirectory(source.deletingLastPathComponent()) }
        for source in task.sources where !scanFailed.contains(source.path) {
            do {
                try boundary(.preparing, source)
                let amount = try scan(source, recursively: !canMoveAtomically(source, to: task.destination))
                total += streamContribution(source, size: amount)
            } catch TransferError.cancelled { result.cancelled = true; break }
            catch { result.failures.append(.init(url: source, error: error)); scanFailed.insert(source.path) }
        }
        task.setTotal(result.cancelled ? nil : total)
        remaining = task.sources.filter { FileOperations.itemExists(task.destination.appendingPathComponent($0.lastPathComponent)) }.count
        if !result.cancelled {
            for source in task.sources where !scanFailed.contains(source.path) {
                let destination = options.duplicateInPlace ? FileOperations.duplicateURL(for: source) : task.destination.appendingPathComponent(source.lastPathComponent)
                transferOne(source, to: destination)
                if result.cancelled { break }
            }
        }
        if !undoSteps.isEmpty { result.journal = TransferJournal(storage: storage, steps: undoSteps.reversed(), strictRoots: strictUndoRoots, capturedFingerprints: strictUndoFingerprints) }
        if !storage.preserveForRecovery {
            let retainedPaths = Set(undoSteps.flatMap { [$0.from.path, $0.to.path] })
            result.failures.append(contentsOf: storage.cleanUnretained(keeping: retainedPaths))
        }
        task.finished(result)
        return result
    }

    private func streamContribution(_ source: URL, size: Int64) -> Int64 {
        let destination = options.duplicateInPlace ? source.deletingLastPathComponent() : task.destination
        return canMoveAtomically(source, to: destination) ? 0 : size
    }

    private func canMoveAtomically(_ source: URL, to directory: URL) -> Bool {
        guard task.kind == .move, !options.forceCrossVolumeMove,
              let sourceIdentity = try? TransferIdentity.read(source),
              let destinationIdentity = try? TransferIdentity.directory(directory) else { return false }
        return sourceIdentity.device == destinationIdentity.device
    }

    private func boundary(_ stage: TransferCheckpoint, _ source: URL) throws {
        try task.checkpoint()
        try options.checkpoint?(stage, source, task.snapshot.completedBytes)
        try task.checkpoint()
    }

    private func pinDirectory(_ url: URL, expected: TransferIdentity? = nil) throws {
        let actual = try TransferIdentity.directory(url)
        if let previous = directoryPins[url.path] {
            guard actual.sameItem(as: previous) else { throw TransferError.destinationChanged(url) }
        }
        if let expected {
            guard actual.sameItem(as: expected) else { throw TransferError.destinationChanged(url) }
        }
        directoryPins[url.path] = actual
    }

    private func scan(_ url: URL, recursively: Bool = true) throws -> Int64 {
        task.setPhase(.preparing, item: url, detail: "Calculating transfer size…")
        try boundary(.preparing, url)
        let identity = try TransferIdentity.read(url)
        fingerprints[url.path] = identity
        // A same-volume rename preserves every descendant without reading it.
        // FIFOs, sockets and unreadable directories are valid move operands.
        if !recursively {
            sizes[url.path] = 0
            return 0
        }
        var amount: Int64 = 0
        switch identity.type {
        case S_IFDIR:
            try pinDirectory(url, expected: identity)
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                amount += try scan(child)
            }
        case S_IFREG: amount = identity.size
        case S_IFLNK: break
        default: throw TransferError.unsupported(url)
        }
        sizes[url.path] = amount
        return amount
    }

    private func validateSource(_ url: URL, recursively: Bool = false, controllable: Bool = true) throws {
        if controllable { try task.checkpoint() }
        else if task.isCancellationRequested { throw TransferError.cancelled }
        guard let expected = fingerprints[url.path], try TransferIdentity.read(url) == expected else { throw TransferError.sourceChanged(url) }
        if recursively && expected.type == S_IFDIR {
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try validateSource(child, recursively: true, controllable: controllable)
            }
        }
    }

    private func transferOne(_ source: URL, to requested: URL) {
        var destination = requested
        do {
            try task.checkpoint()
            try pinDirectory(source.deletingLastPathComponent())
            try pinDirectory(destination.deletingLastPathComponent())
            // Atomic moves are scanned only at their root. Merge enumerates
            // children on demand and each child gets its own fixed identity.
            if fingerprints[source.path] == nil {
                _ = try scan(source, recursively: !canMoveAtomically(source, to: destination.deletingLastPathComponent()))
            }
            task.setPhase(.running, item: source, detail: "Preparing item…")
            if source.standardizedFileURL == destination.standardizedFileURL {
                if task.kind == .move { return }
                destination = FileOperations.duplicateURL(for: source)
            }
            // Resolve the parent, never the leaf: symlinks themselves are files.
            let realSource = source.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(source.lastPathComponent)
            let realDestination = destination.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(destination.lastPathComponent)
            if fingerprints[source.path]?.type == S_IFDIR && (realDestination.path == realSource.path || realDestination.path.hasPrefix(realSource.path + "/")) {
                throw TransferError.nestedDestination
            }
            var existing = try? TransferIdentity.read(destination)
            if existing != nil {
                let conflict = FileOperations.Conflict(source: source, destination: destination, kind: task.kind, remaining: max(1, remaining))
                remaining = max(0, remaining - 1)
                switch try decide(conflict) {
                case .cancel: throw TransferError.cancelled
                case .skip: task.skip(bytes: streamContribution(source, size: sizes[source.path] ?? 0)); return
                case .keepBoth: destination = FileOperations.uniqueURL(for: destination); existing = nil
                case .replace: break
                case .merge:
                    if conflict.bothFolders {
                        try merge(source, into: destination, expectedDestination: existing!)
                        return
                    }
                    destination = FileOperations.uniqueURL(for: destination); existing = nil
                }
            }
            try transferItem(source, to: destination, replacing: existing)
        } catch TransferError.cancelled { result.cancelled = true }
        catch { result.failures.append(.init(url: source, error: error)) }
    }

    private final class DecisionBox {
        let condition = NSCondition()
        var value: FileOperations.ConflictDecision?
        func resolve(_ decision: FileOperations.ConflictDecision) {
            condition.lock(); defer { condition.unlock() }
            if value == nil { value = decision }; condition.broadcast()
        }
    }
    private func decide(_ conflict: FileOperations.Conflict) throws -> FileOperations.ConflictResolution {
        if let applyAll { return applyAll }
        task.setPhase(.waitingForConflict, item: conflict.source, detail: "Waiting for a conflict decision")
        let box = DecisionBox()
        DispatchQueue.main.async { [task, handler, asyncHandler] in
            guard !task.isCancellationRequested else { box.resolve(.init(resolution: .cancel)); return }
            if let asyncHandler { asyncHandler(conflict, box.resolve) }
            else { box.resolve(handler(conflict)) }
        }
        while true {
            try task.checkpoint()
            box.condition.lock()
            if let decision = box.value {
                box.condition.unlock()
                if decision.applyToAll { applyAll = decision.resolution }
                task.setPhase(.running, item: conflict.source, detail: "Preparing item…")
                return decision.resolution
            }
            _ = box.condition.wait(until: Date(timeIntervalSinceNow: 0.05))
            box.condition.unlock()
        }
    }

    private func transferItem(_ source: URL, to destination: URL, replacing existing: TransferIdentity?) throws {
        try validateSource(source)
        let parent = destination.deletingLastPathComponent()
        try pinDirectory(source.deletingLastPathComponent())
        try pinDirectory(parent)
        let parentIdentity = try TransferIdentity.directory(parent)
        let atomicMove = canMoveAtomically(source, to: parent)
        let staged = try storage.location(beside: destination)
        if !atomicMove {
            try boundary(.beforeCopy, source)
            do { try copyTree(source, to: staged); try validateSource(source, recursively: true) }
            catch { try? TransferStorage.removeOwnedItem(staged); throw error }
        }
        defer { if FileOperations.itemExists(staged) && !storage.preserveForRecovery { try? TransferStorage.removeOwnedItem(staged) } }
        try boundary(.beforePublish, source)
        if task.kind == .move { try boundary(.beforeSourceRemoval, source) }
        try validateSource(source, recursively: !atomicMove)
        let stagedIdentity = atomicMove ? try TransferIdentity.read(source) : try TransferIdentity.read(staged)
        var changes: [TransferRename] = []
        var retiredSource: URL?
        if let existing {
            let backup = try storage.location(beside: destination)
            changes.append(TransferRename(from: destination, to: backup, identity: existing, displacedFrom: destination))
        }
        changes.append(TransferRename(from: atomicMove ? source : staged, to: destination, identity: stagedIdentity, adjustsOwnedFlags: !atomicMove,
                                      contents: task.kind == .copy ? TransferContents(staged) : nil))
        if task.kind == .move && !atomicMove {
            let retirementRoot = task.sources.first { source.path == $0.path || source.path.hasPrefix($0.path + "/") } ?? source
            let retired = try storage.location(beside: retirementRoot)
            changes.append(TransferRename(from: source, to: retired, identity: try TransferIdentity.read(source)))
            retiredSource = retired
        }
        try task.checkpoint()
        task.setPhase(.finishing, item: source, detail: atomicMove ? "Moving atomically on the same volume…" : "Publishing the completed item…")
        Self.commitLock.lock()
        do {
            guard try TransferIdentity.directory(parent).sameItem(as: parentIdentity) else { throw TransferError.destinationChanged(parent) }
            if let existing {
                guard try TransferIdentity.read(destination) == existing else { throw TransferError.destinationChanged(destination) }
            }
            // Recheck after acquiring the publication lock: another task or an
            // external editor may have changed source data while we waited.
            try validateSource(source, recursively: !atomicMove, controllable: false)
            if task.isCancellationRequested { throw TransferError.cancelled }
            prepareStrictRelocation(changes)
            let performed = try Self.performTransaction(changes, storage: storage)
            // Append inverses in forward commit order; the completed batch reverses them.
            undoSteps.append(contentsOf: performed.map(\.reversed))
            relocateStrictRoots(changes)
            if let retiredSource {
                let roots = [destination, retiredSource]
                strictUndoRoots += roots
                // Capture at this commit, before afterPublish can pause or later
                // batch items run; subsequent external edits must stay detectable.
                strictUndoFingerprints += roots.map { try? TransferTreeFingerprint($0) }
            }
            Self.commitLock.unlock()
        } catch { Self.commitLock.unlock(); throw error }
        if task.kind == .copy { result.created.append(destination) }
        else { result.moved.append((source, destination)) }
        try boundary(.afterPublish, source)
    }

    private func prepareStrictRelocation(_ changes: [TransferRename]) {
        for index in strictUndoRoots.indices {
            let root = strictUndoRoots[index]
            if changes.contains(where: { $0.relocated(root).path != root.path }) {
                guard let expected = strictUndoFingerprints[index],
                      let actual = try? TransferTreeFingerprint(root), actual == expected else {
                    strictUndoFingerprints[index] = nil
                    continue
                }
            }
        }
    }
    private func relocateStrictRoots(_ changes: [TransferRename]) {
        for index in strictUndoRoots.indices {
            let old = strictUndoRoots[index]
            var relocated = old
            for change in changes { relocated = change.relocated(relocated) }
            if relocated.path != old.path {
                strictUndoRoots[index] = relocated
                if strictUndoFingerprints[index] != nil { strictUndoFingerprints[index] = try? TransferTreeFingerprint(relocated) }
            }
        }
    }

    fileprivate static func performTransaction(_ changes: [TransferRename], storage: TransferStorage) throws -> [TransferRename] {
        var completed: [TransferRename] = []
        do {
            for change in changes { completed.append(try change.perform()) }
            return completed
        } catch {
            if case TransferError.recovery = error { storage.preserveForRecovery = true }
            for change in completed.reversed() {
                do { try change.reversed.perform() }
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

    private func merge(_ source: URL, into destination: URL, expectedDestination: TransferIdentity) throws {
        guard let expectedSource = fingerprints[source.path] else { throw TransferError.sourceChanged(source) }
        try pinDirectory(source, expected: expectedSource)
        try pinDirectory(destination, expected: expectedDestination)
        let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path })
        remaining += children.filter { FileOperations.itemExists(destination.appendingPathComponent($0.lastPathComponent)) }.count
        for child in children {
            try pinDirectory(source, expected: expectedSource)
            try pinDirectory(destination, expected: expectedDestination)
            transferOne(child, to: destination.appendingPathComponent(child.lastPathComponent))
            if result.cancelled { return }
        }
        try task.checkpoint()
        try pinDirectory(source, expected: expectedSource)
        try pinDirectory(destination, expected: expectedDestination)
        if task.kind == .move, try FileManager.default.contentsOfDirectory(atPath: source.path).isEmpty {
            let retirementRoot = task.sources.first { source.path == $0.path || source.path.hasPrefix($0.path + "/") } ?? source
            let retired = try storage.location(beside: retirementRoot)
            let change = TransferRename(from: source, to: retired, identity: try TransferIdentity.read(source), requiresEmptyDirectory: true)
            Self.commitLock.lock(); defer { Self.commitLock.unlock() }
            prepareStrictRelocation([change])
            let performed = try Self.performTransaction([change], storage: storage)
            // Restore the empty source directory before restoring its children.
            undoSteps.append(contentsOf: performed.map(\.reversed))
            relocateStrictRoots([change])
        }
    }

    private func copyTree(_ source: URL, to destination: URL) throws {
        try validateSource(source)
        guard let identity = fingerprints[source.path] else { throw TransferError.sourceChanged(source) }
        switch identity.type {
        case S_IFDIR:
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                try task.checkpoint()
                try copyTree(child, to: destination.appendingPathComponent(child.lastPathComponent))
            }
            try metadata(source, to: destination)
        case S_IFREG: try copyRegular(source, to: destination)
        case S_IFLNK:
            let link = try FileManager.default.destinationOfSymbolicLink(atPath: source.path)
            try FileManager.default.createSymbolicLink(atPath: destination.path, withDestinationPath: link)
            try metadata(source, to: destination)
        default: throw TransferError.unsupported(source)
        }
    }

    private func copyRegular(_ source: URL, to destination: URL) throws {
        task.setPhase(.running, item: source, detail: "Transferring file data…")
        let input = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { throw posixError(source) }
        defer { close(input) }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw posixError(destination) }
        defer { close(output) }
        var initial = stat()
        guard fstat(input, &initial) == 0 else { throw posixError(source) }
        guard TransferIdentity(initial) == fingerprints[source.path] else { throw TransferError.sourceChanged(source) }
        var buffer = [UInt8](repeating: 0, count: max(4096, min(options.blockSize, 4 * 1024 * 1024)))
        while true {
            try task.checkpoint()
            let count = read(input, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw posixError(source) }
            try buffer.withUnsafeBytes { raw in
                var offset = 0
                while offset < count {
                    try task.checkpoint()
                    let written = write(output, raw.baseAddress!.advanced(by: offset), count - offset)
                    if written < 0 { if errno == EINTR { continue }; throw posixError(destination) }
                    guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                    offset += written
                    task.addBytes(Int64(written))
                }
            }
            try boundary(.chunk, source)
            if options.chunkDelay > 0 {
                let end = ProcessInfo.processInfo.systemUptime + options.chunkDelay
                while ProcessInfo.processInfo.systemUptime < end {
                    try task.checkpoint()
                    Thread.sleep(forTimeInterval: min(0.01, max(0, end - ProcessInfo.processInfo.systemUptime)))
                }
            }
        }
        task.setPhase(.finishing, item: source, detail: "Preserving permissions and extended metadata…")
        try task.checkpoint()
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw posixError(destination) }
        try preserveQuarantine(source, to: destination, input: input, output: output)
        guard fsync(output) == 0 else { throw posixError(destination) }
        try task.checkpoint()
        var final = stat()
        guard fstat(input, &final) == 0, TransferIdentity(initial) == TransferIdentity(final) else { throw TransferError.sourceChanged(source) }
    }
    private func metadata(_ source: URL, to destination: URL) throws {
        try task.checkpoint()
        task.setPhase(.finishing, item: source, detail: "Preserving permissions and extended metadata…")
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else { throw posixError(destination) }
        try preserveQuarantine(source, to: destination)
        try task.checkpoint()
    }

    /// copyfile preserves quarantine enforcement but synthesizes a new origin
    /// and timestamp. Retain the source's complete quarantine record as well.
    private func preserveQuarantine(_ source: URL, to destination: URL, input: Int32? = nil, output: Int32? = nil) throws {
        let name = "com.apple.quarantine"
        func readAttribute(_ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int {
            if let input { return fgetxattr(input, name, buffer, size, 0, 0) }
            return getxattr(source.path, name, buffer, size, 0, XATTR_NOFOLLOW)
        }
        let size = readAttribute(nil, 0)
        if size < 0 {
            if errno == ENOATTR || errno == ENOTSUP { return }
            throw posixError(source)
        }
        var bytes = [UInt8](repeating: 0, count: max(1, size))
        let count = bytes.withUnsafeMutableBytes { readAttribute($0.baseAddress, size) }
        guard count == size else { throw TransferError.sourceChanged(source) }
        let flags: UInt32, mode: mode_t
        if let output {
            var info = stat()
            guard fstat(output, &info) == 0 else { throw posixError(destination) }
            flags = info.st_flags; mode = info.st_mode & 0o7777
        } else {
            let item = try TransferIdentity.read(destination)
            flags = item.flags; mode = item.mode & 0o7777
        }
        func setFlags(_ value: UInt32) -> Int32 {
            if let output { return fchflags(output, value) }
            return lchflags(destination.path, value)
        }
        func setMode(_ value: mode_t) -> Int32 {
            if let output { return fchmod(output, value) }
            return lchmod(destination.path, value)
        }
        let adjusted = flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0
        if adjusted && setFlags(flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)) != 0 { throw posixError(destination) }
        // A read-only item refuses the attribute just as a locked one does.
        let readOnly = mode & 0o200 == 0
        if readOnly && setMode(mode | 0o200) != 0 { throw posixError(destination) }
        let status = bytes.withUnsafeBytes { raw -> Int32 in
            if let output { return fsetxattr(output, name, raw.baseAddress, size, 0, 0) }
            return setxattr(destination.path, name, raw.baseAddress, size, 0, XATTR_NOFOLLOW)
        }
        let error = status == 0 ? nil : posixError(destination)
        if readOnly && setMode(mode) != 0 { throw posixError(destination) }
        if adjusted && setFlags(flags) != 0 { throw posixError(destination) }
        if let error { throw error }
    }
}
