import AppKit
import Darwin

/// Filesystem mutations. Trash and rename remain synchronous system operations;
/// copy/move use controlled background tasks and report back on main.
/// Conflicts are resolved by a handler the UI supplies, called on the main
/// thread so it can show a sheet.
enum FileOperations {

    /// `extract` never runs through `TransferEngine` — it drives an external
    /// tool — but it is a first-class task kind so it appears in File
    /// Operations with the others, and so the wording in a row is its own.
    enum Kind { case copy, move, extract, compress }
    enum ConflictResolution { case replace, keepBoth, skip, merge, cancel }

    /// What the UI learned when it asked: the choice, and whether it should
    /// silently apply to the remaining conflicts of this batch (Finder's
    /// "Apply to all" checkbox).
    struct ConflictDecision {
        var resolution: ConflictResolution
        var applyToAll = false
    }

    struct Conflict {
        struct Info {
            let date: Date?
            let size: Int64
            let isDirectory: Bool
        }
        let source: URL
        let destination: URL
        let kind: Kind
        let remaining: Int
        let sourceInfo: Info
        let destinationInfo: Info
        var bothFolders: Bool { sourceInfo.isDirectory && destinationInfo.isDirectory }
        init(source: URL, destination: URL, kind: Kind, remaining: Int) {
            self.source = source; self.destination = destination; self.kind = kind; self.remaining = remaining
            func info(_ url: URL) -> Info {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey])
                return Info(date: values?.contentModificationDate, size: Int64(values?.fileSize ?? 0),
                            isDirectory: values?.isDirectory == true && values?.isPackage != true && values?.isSymbolicLink != true)
            }
            sourceInfo = info(source); destinationInfo = info(destination)
        }
    }

    typealias ConflictHandler = (Conflict) -> ConflictDecision
    typealias AsyncConflictHandler = (Conflict, @escaping (ConflictDecision) -> Void) -> Void

    struct Failure {
        let url: URL
        let error: Error
    }

    /// A batch can make useful progress before another item fails. Keep the
    /// successful destinations so callers can always record Put Back and undo.
    struct TrashResult {
        var moved: [(original: URL, trashed: URL)] = []
        var failures: [Failure] = []
    }

    struct TransferResult {
        var created: [URL] = []
        /// (original, new) pairs for moves — what undo needs.
        var moved: [(from: URL, to: URL)] = []
        var failures: [Failure] = []
        var cancelled = false
        var journal: TransferJournal?
    }

    // MARK: - Naming

    /// "Report.pdf" → "Report 2.pdf", "Report 3.pdf", … until free.
    static func uniqueURL(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !itemExists(candidate) { return candidate }
            n += 1
        }
    }

    /// Finder's duplicate naming: "Report.pdf" → "Report copy.pdf" → "Report copy 2.pdf".
    static func duplicateURL(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let first = dir.appendingPathComponent(ext.isEmpty ? "\(base) copy" : "\(base) copy.\(ext)")
        return itemExists(first) ? uniqueURL(for: first) : first
    }

    // MARK: - Instant operations

    /// Creates "untitled folder" (or "untitled folder 2", …) inside `directory`.
    static func createFolder(in directory: URL, name: String = "untitled folder") throws -> URL {
        let base = directory.appendingPathComponent(name)
        let url = itemExists(base) ? uniqueURL(for: base) : base
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// Moves one item to an exact destination path (undoing a move or trash).
    static func moveItem(at url: URL, to destination: URL) throws {
        try FileManager.default.moveItem(at: url, to: destination)
    }

    /// A selected directory covers descendants only through actual directories.
    /// An intervening symlink leaves its explicitly selected target child outside
    /// the copied/removed tree, even when the link itself was not selected.
    /// FileManager attributes inspect each path's leaf without following a link.
    static func mutationSources(_ urls: [URL]) -> [URL] {
        let paths = urls.map { $0.standardizedFileURL.path }
        let selectedPaths = Set(paths)
        var directoryCache: [String: Bool] = [:]
        func isActualDirectory(_ path: String) -> Bool {
            if let cached = directoryCache[path] { return cached }
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            let isDirectory = attributes?[.type] as? FileAttributeType == .typeDirectory
            directoryCache[path] = isDirectory
            return isDirectory
        }
        var emitted = Set<String>()
        return zip(urls, paths).compactMap { url, path in
            guard emitted.insert(path).inserted else { return nil }
            var intermediates: [String] = []
            var parent = (path as NSString).deletingLastPathComponent
            while parent != path, !parent.isEmpty {
                intermediates.append(parent)
                if selectedPaths.contains(parent) {
                    // A barrier below the nearest selected ancestor also prevents
                    // any higher selected ancestor from covering this source.
                    return intermediates.allSatisfy(isActualDirectory) ? nil : url
                }
                let next = (parent as NSString).deletingLastPathComponent
                if next == parent { break }
                parent = next
            }
            return url
        }
    }

    /// Exclusive publication prevents both an existing sibling and one created
    /// concurrently from being overwritten. Unlike Foundation's moveItem, the
    /// native rename also accepts a case-only change on case-insensitive APFS.
    /// URLResourceValues.name must not be used here: it overwrites a sibling.
    /// Undo passes `restoring`, because the name an item had need not be one
    /// that can be typed (`BatchRename.isValidName`).
    @discardableResult
    static func rename(_ url: URL, to name: String, restoring: Bool = false) throws -> URL {
        guard url.isFileURL, BatchRename.isValidName(name, restoring: restoring), !name.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSFilePathErrorKey: url.path])
        }
        let target = url.deletingLastPathComponent().appendingPathComponent(name)
        try ExclusiveRename.perform(url, to: target)
        return target
    }

    /// Finder-visible trash with Put Back. Every successful move is returned,
    /// even when another source cannot be trashed; failures do not stop the batch.
    /// While `TrashLocation.userTrashOverride` is set the items move into that
    /// fixture directory instead, so a check can never write into the real
    /// `~/.Trash`; with no override this is `FileManager.trashItem` unchanged.
    static func trash(_ urls: [URL]) -> TrashResult {
        var result = TrashResult()
        for url in mutationSources(urls) {
            do {
                if let fixture = TrashLocation.userTrashOverride {
                    let base = fixture.appendingPathComponent(url.lastPathComponent)
                    let destination = itemExists(base) ? uniqueURL(for: base) : base
                    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: url, to: destination)
                    result.moved.append((url, destination))
                    continue
                }
                var trashed: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                if let destination = trashed as URL? { result.moved.append((url, destination)) }
            } catch {
                result.failures.append(Failure(url: url, error: error))
            }
        }
        return result
    }

    /// Erases every item it can and returns the ones it could not, as `trash`
    /// does: the user confirmed all of them.
    static func delete(_ urls: [URL]) -> [Failure] {
        var failures: [Failure] = []
        for url in mutationSources(urls) {
            do { try FileManager.default.removeItem(at: url) }
            catch { failures.append(Failure(url: url, error: error)) }
        }
        return failures
    }

    /// Finder's drop rule, shared by the list, grid, sidebar, folder tree, tab
    /// strip and breadcrumb: ⌥ forces a copy, ⌘ forces a move even across
    /// volumes, otherwise the same volume moves and another volume copies; a
    /// drop onto an item's own folder or onto itself does nothing. A plain drop
    /// on the Trash moves there from any volume.
    ///
    /// AppKit narrows the drag source's mask by the held modifier, so the
    /// modifiers arrive here as the mask itself: `.copy` for ⌥ and `.generic`
    /// for ⌘ (see `DragAndDrop.sourceMask(readOnly:local:)`).
    static func dropOperation(for urls: [URL], into destination: URL, sourceMask: NSDragOperation,
                              merge: FolderMerge = .finder) -> NSDragOperation {
        guard !urls.isEmpty else { return [] }
        if urls.contains(where: { $0.standardizedFileURL == destination.standardizedFileURL }) { return [] }
        // An app merged into Applications from the system volume is already
        // "there": dropping it back on the same pane must not copy it (D117).
        let alreadyThere = urls.allSatisfy { merge.lists($0, in: destination) }
        if sourceMask == .copy { return .copy }
        if alreadyThere { return [] }
        if sourceMask == .generic { return .move }      // ⌘ moves, whatever the volumes
        // Move to Trash, which copies nothing across volumes either.
        if TrashLocation.isTrashDirectory(destination, roots: [TrashLocation.userTrashPath()]) { return .move }
        return sameVolume(urls[0], destination) ? .move : .copy
    }

    /// `destination` may be a link to a folder on another volume, and that folder
    /// receives the files. A dragged link is itself the item, so it is not followed.
    static func sameVolume(_ item: URL, _ destination: URL) -> Bool {
        let ka: Set<URLResourceKey> = [.volumeIdentifierKey]
        guard let va = try? item.resourceValues(forKeys: ka).volumeIdentifier,
              let vb = try? destination.resolvingSymlinksInPath().resourceValues(forKeys: ka).volumeIdentifier else { return false }
        return va.isEqual(vb)
    }

    // MARK: - Copy / move

    /// Starts a task with fixed URLs; the worker owns mutation until completion.
    /// Existing synchronous conflict handlers remain available for model callers;
    /// the application supplies asyncConflict to keep its controls responsive.
    @discardableResult
    static func transfer(_ urls: [URL], to directory: URL, kind: Kind,
                         conflict: @escaping ConflictHandler,
                         task suppliedTask: TransferTask? = nil,
                         options: TransferOptions = .init(),
                         asyncConflict: AsyncConflictHandler? = nil,
                         completion: @escaping (TransferResult) -> Void) -> TransferTask {
        let task = suppliedTask ?? TransferTask(sources: urls, destination: directory, kind: kind)
        let engine = TransferEngine(task: task, options: options, conflict: conflict, asyncConflict: asyncConflict)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = engine.run()
            DispatchQueue.main.async { completion(result) }
        }
        return task
    }

    /// Replay uses exclusive same-volume renames only, so NSUndoManager can
    /// register its inverse while isUndoing/isRedoing is still true.
    static func replay(_ journal: TransferJournal) throws -> TransferJournal { try journal.replay() }

    /// fileExists follows links and misses a dangling symlink conflict.
    static func itemExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    static func report(_ failures: [Failure], in window: NSWindow?) {
        guard !failures.isEmpty else { return }
        if SmokeTest.isRequested {
            failures.forEach { print("File operation failed: \($0.url.lastPathComponent): \($0.error.localizedDescription)") }
            return
        }
        let alert = NSAlert()
        alert.messageText = failures.count == 1
            ? "“\(failures[0].url.lastPathComponent)” couldn’t be processed."
            : "\(failures.count) items couldn’t be processed."
        alert.informativeText = failures.map { "\($0.url.lastPathComponent): \($0.error.localizedDescription)" }
            .prefix(5).joined(separator: "\n")
        alert.alertStyle = .warning
        alert.runModal()
    }
}
