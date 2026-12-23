import Foundation
import Darwin

/// Filesystem mutations. Trash and rename remain synchronous system operations;
/// copy/move use controlled background tasks and report back on main.
/// Conflicts are resolved by a handler the UI supplies, called on the main
/// thread so it can show a sheet.
enum FileOperations {

    /// `extract` never runs through `TransferEngine` — it drives an external
    /// tool — but it is a first-class task kind so it appears in File
    /// Operations with the others, and so the wording in a row is its own.
    enum Kind {
        case copy, move, extract, compress

        /// What it is called in a task's title and in Edit ▸ Undo.
        var verb: String {
            switch self {
            case .copy: return "Copy"
            case .move: return "Move"
            case .extract: return "Extract"
            case .compress: return "Compress"
            }
        }

        /// An archive is handled by an external tool, and a paused one would hold
        /// its whole staging tree open inside the user's folder (D90).
        var supportsPause: Bool { self == .copy || self == .move }
    }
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

    /// Called on main. The answer may come later, so that one task's question
    /// does not hold up the controls of the others.
    typealias ConflictHandler = (Conflict, @escaping (ConflictDecision) -> Void) -> Void

    struct Failure {
        let url: URL
        let error: Error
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
    static func createFolder(in directory: URL) throws -> URL {
        let base = directory.appendingPathComponent("untitled folder")
        let url = itemExists(base) ? uniqueURL(for: base) : base
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// A selected directory covers descendants only through actual directories.
    /// An intervening symlink leaves its explicitly selected target child outside
    /// the copied/removed tree, even when the link itself was not selected.
    /// FileManager attributes inspect each path's leaf without following a link.
    static func mutationSources(_ urls: [URL]) -> [URL] {
        let paths = urls.map(\.itemPath)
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

    /// Finder-visible trash with Put Back, whose origins it records. Every
    /// successful move is returned, even when another source cannot be trashed;
    /// failures do not stop the batch.
    /// While `TrashLocation.userTrashOverride` is set the items move into that
    /// fixture directory instead, so a check can never write into the real
    /// `~/.Trash`; with no override this is `FileManager.trashItem` unchanged.
    static func trash(_ urls: [URL]) -> FileOutcome {
        var moved: [FileChange.TrashedItem] = []
        var failures: [Failure] = []
        for url in mutationSources(urls) {
            do {
                if let fixture = TrashLocation.userTrashOverride {
                    let base = fixture.appendingPathComponent(url.lastPathComponent)
                    let destination = itemExists(base) ? uniqueURL(for: base) : base
                    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: url, to: destination)
                    moved.append((url, destination))
                    continue
                }
                var trashed: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                if let destination = trashed as URL? { moved.append((url, destination)) }
            } catch {
                failures.append(Failure(url: url, error: error))
            }
        }
        TrashOrigins.shared.record(moved)
        return FileOutcome(change: moved.isEmpty ? nil : .trashed(moved), failures: failures)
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

    /// Erases `items`, the contents of `trash`. What could not be erased, or was
    /// trashed meanwhile, is still there and keeps its origin.
    static func emptyTrash(_ items: [URL], of trash: URL) -> FileOutcome {
        let failures = delete(items)
        TrashOrigins.shared.pruneMissing(under: trash)
        return FileOutcome(failures: failures, otherDirectories: [trash])
    }

    // MARK: - Copy / move

    /// Runs `task` in the background, which owns the files until `completion`,
    /// called on main.
    static func transfer(_ task: TransferTask, options: TransferOptions = .init(), conflict: @escaping ConflictHandler,
                         completion: @escaping (TransferResult) -> Void) {
        let engine = TransferEngine(task: task, options: options, conflict: conflict)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = engine.run()
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// fileExists follows links and misses a dangling symlink conflict.
    static func itemExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
}
