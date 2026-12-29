import Foundation
import UniformTypeIdentifiers

/// A mounted archive: its table of contents, and private storage its entries'
/// bytes are extracted into as they are needed. Its URLs never replace the
/// original archive, and every directory read or file launch rechecks the
/// resolved containment. Used from listing queues and workers as well as the
/// main thread: its own state is behind `stateLock`, the materializer's behind
/// its condition, and the tree never changes after mount.
final class ArchiveBrowsingSession: @unchecked Sendable {
    /// One row, built from the table of contents: nothing about it is read
    /// from disk except where a symbolic link leads (D97).
    struct Entry {
        let url: URL
        let name: String
        /// The tree path whose bytes this row reads: its own, or for a link
        /// the entry the link leads to. Nil for a link that leads nowhere this
        /// session can read.
        let contentPath: String?
        let isDirectory: Bool
        let isPackage: Bool
        let isSymbolicLink: Bool
        let canAccess: Bool
        let size: Int64
        /// The archive's own date for this entry (D93).
        var modificationDate: Date? = nil
        var contentType: UTType? = nil
        /// The Kind string, as the extracted item would show it.
        var kind: String? = nil
        var isNavigable: Bool { isDirectory && !isPackage && canAccess }
    }

    let archiveURL: URL
    private let storage: OwnedTemporaryDirectory
    var storageURL: URL { storage.url }
    /// Where the entries' bytes go, inside the storage.
    var rootURL: URL { materializer.rootURL }

    /// The archive's shape, read at mount from its table of contents. Every
    /// row comes from here.
    var tree: ArchiveTree { materializer.tree }
    /// Kind strings and content types for rows whose bytes are not here yet.
    let typeCatalog: ArchiveTypeCatalog
    /// Every byte arrives through this: staging, per-member attribution and
    /// one exclusive, no-follow rename per member (D95). It also coalesces:
    /// two panes asking for one folder cause one run, and a member one batch is
    /// writing is waited for by another rather than written twice.
    let materializer: ArchiveMaterializer
    /// Whether the archive is read from this Mac's own disk: always for the
    /// private clone, and for an original that could not be cloned only when
    /// its volume is local. A prefetch never reads over the network.
    let sourceIsLocal: Bool

    /// Guards everything below.
    private let stateLock = NSLock()
    private enum Lifecycle {
        case open
        /// Closed, with children that may still be writing; what waits for them.
        case draining([() -> Void])
        case drained
    }
    private var lifecycle = Lifecycle.open
    private var prefetched: Int64 = 0
    private var completeFolders: [String: (generation: Int, complete: Bool)] = [:]

    init(archive: URL, storage: OwnedTemporaryDirectory, materializer: ArchiveMaterializer, typeCatalog: ArchiveTypeCatalog,
         sourceIsLocal: Bool) {
        archiveURL = archive.standardizedFileURL
        self.storage = storage
        self.materializer = materializer
        self.typeCatalog = typeCatalog
        self.sourceIsLocal = sourceIsLocal
    }

    var isClosed: Bool {
        stateLock.withLock { if case .open = lifecycle { return false } else { return true } }
    }

    /// Bytes this session has prefetched, against its budget.
    var prefetchedBytes: Int64 { stateLock.withLock { prefetched } }
    func notePrefetch(_ bytes: Int64) { stateLock.withLock { prefetched += bytes } }

    // MARK: - Where an entry is

    static func containsPath(root: URL, candidate: URL) -> Bool {
        candidate.isFileURL && candidate.standardizedFileURL.pathComponents
            .starts(with: root.standardizedFileURL.pathComponents)
    }

    func validatedURL(_ url: URL) throws -> URL {
        guard !isClosed else { throw ArchiveError.closed }
        guard Self.containsPath(root: rootURL, candidate: url),
              Self.containsPath(root: rootURL, candidate: url.resolvingSymlinksInPath()) else {
            throw ArchiveError.outsideArchive
        }
        return url.standardizedFileURL
    }

    /// The archive-relative path of a URL inside this session's root, as
    /// spelled: a link along it is not followed. Empty for the root, nil
    /// outside it.
    func archivePath(of url: URL) -> String? {
        guard Self.containsPath(root: rootURL, candidate: url) else { return nil }
        return url.standardizedFileURL.pathComponents.dropFirst(rootURL.standardizedFileURL.pathComponents.count)
            .joined(separator: "/")
    }

    /// The entry a URL inside the root stands for, with every link along it
    /// followed through the tree. Nil when it leaves the archive, dangles or
    /// loops.
    func resolvedArchivePath(of url: URL) -> String? {
        guard let spelled = archivePath(of: url),
              case .inside(let path) = tree.resolve(spelled, readLink: readLink) else { return nil }
        return path
    }

    /// A link's target, from the link bsdtar wrote at mount. Every component
    /// before it is a real directory — the tree resolves as it goes — so
    /// reading it never follows another link.
    private func readLink(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: rootURL.appendingPathComponent(path).path)
    }

    /// Whether an entry's bytes are all on disk, judged from its state and
    /// never from the disk, where a file's existence says nothing about
    /// whether it is sound. A file or package is once it is published. A
    /// folder is once nothing below it is left to bring — everything that
    /// can be extracted is published or has failed — so it is never handed
    /// out half-filled; that answer is kept until some state changes.
    func isPublished(_ path: String) -> Bool {
        if let node = tree.node(at: path), !node.isDirectory || node.isPackage {
            return materializer.state(of: node.path) == .published
        }
        let generation = materializer.generation
        if let cached = stateLock.withLock({ completeFolders[path] }), cached.generation == generation { return cached.complete }
        let complete = tree.subtreePlan(for: path, skipping: materializer.settledPaths).isEmpty
        stateLock.withLock { completeFolders[path] = (generation, complete) }
        return complete
    }

    // MARK: - Rows

    /// A folder's rows, from the table of contents alone. Listing never
    /// extracts anything (D102): bytes arrive when something asks for them,
    /// or through the pane's background prefetch. Nothing about a row is read
    /// from disk save where a symbolic link leads.
    func entries(in directory: URL) throws -> [Entry] {
        let directory = try validatedURL(directory)
        guard let path = resolvedArchivePath(of: directory), let children = tree.listedChildren(of: path) else {
            throw ArchiveError.notDirectory
        }
        return children.map { entry(for: $0, at: directory.appendingPathComponent($0.name)) }.sorted {
            if $0.isNavigable != $1.isNavigable { return $0.isNavigable }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// What `entries(in:)` lists for a directory, counted from the tree rather
    /// than the disk: an unentered directory holds only its skeleton, so a
    /// count read from disk would say "0 items" for a folder full of files.
    /// Matches the listing exactly — the rows it shows, less dotfiles, which
    /// is also what Finder's "N items" counts. A folder reached through a link
    /// is counted where the link leads.
    func listedChildCount(of url: URL) -> Int? {
        guard let path = resolvedArchivePath(of: url), let children = tree.listedChildren(of: path) else { return nil }
        return children.filter { !$0.name.hasPrefix(".") }.count
    }

    private func entry(for node: ArchiveTree.Node, at url: URL) -> Entry {
        let description = typeCatalog.describe(node)
        guard node.kind == .symbolicLink else {
            return Entry(url: url, name: node.name, contentPath: node.path, isDirectory: node.isDirectory,
                         isPackage: node.isPackage, isSymbolicLink: false, canAccess: !hasFailed(node.path),
                         size: size(of: node), modificationDate: node.modificationDate,
                         contentType: description.contentType, kind: description.kind)
        }
        // A link shows the shape, size and readability of where it leads, and
        // its own date and Kind — as a link in an ordinary folder does.
        var target: ArchiveTree.Node?
        var readable = false
        var contentPath: String?
        if case .inside(let path) = tree.resolve(node.path, readLink: readLink) {
            if path.isEmpty {
                readable = true
            } else if let reached = tree.node(at: path) {
                target = reached
                // Inside a package, bytes arrive only with the package whole.
                readable = reached.isExtractable && !reached.insidePackage && !hasFailed(reached.path)
            }
            if readable { contentPath = target?.path ?? "" }
        }
        return Entry(url: url, name: node.name, contentPath: contentPath,
                     isDirectory: readable && (target?.isDirectory ?? true), isPackage: target?.isPackage == true,
                     isSymbolicLink: true, canAccess: readable, size: readable ? target.map(size(of:)) ?? 0 : 0,
                     modificationDate: node.modificationDate,
                     contentType: description.contentType, kind: description.kind)
    }

    /// A file's own size; a package's is everything it holds, as Finder
    /// shows a package's size.
    private func size(of node: ArchiveTree.Node) -> Int64 {
        if node.isPackage { return tree.packageBytes(node.path) }
        return node.kind == .file ? node.uncompressedSize : 0
    }

    /// An attributed extraction failure is sticky until Reload, and the row
    /// reads as unavailable until then.
    private func hasFailed(_ path: String) -> Bool {
        if case .failed = materializer.state(of: path) { return true }
        return false
    }

    // MARK: - Closing

    /// Never removes storage a child may still be writing into (D96). With
    /// nothing in flight it is immediate. Otherwise it stops every run, waits
    /// for the children off the caller's thread — SIGKILL after 3 s, giving up
    /// at 10 s — and only then removes storage and calls `onDrained`, once, on
    /// the main queue.
    func close(onDrained: (() -> Void)? = nil) {
        let waiter = onDrained.map { [$0] } ?? []
        let previous = stateLock.withLock { () -> Lifecycle in
            defer {
                switch lifecycle {
                case .open: lifecycle = .draining(waiter)
                case .draining(let waiters): lifecycle = .draining(waiters + waiter)
                case .drained: break
                }
            }
            return lifecycle
        }
        switch previous {
        case .open: break
        // A second close while the first is still draining waits for that
        // drain rather than reporting drained at once: quit counts on it.
        case .draining: return
        case .drained: onDrained?(); return
        }
        guard materializer.shutDown() else {
            removeStorage().forEach { $0() }
            return
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            if !materializer.waitForDrain(timeout: 3) {
                materializer.killActiveRuns()
                _ = materializer.waitForDrain(timeout: 7)
            }
            let waiters = removeStorage()
            DispatchQueue.main.async { waiters.forEach { $0() } }
        }
    }

    /// Returns whoever waited for it.
    private func removeStorage() -> [() -> Void] {
        storage.discard()
        return stateLock.withLock {
            defer { lifecycle = .drained }
            guard case .draining(let waiters) = lifecycle else { return [] }
            return waiters
        }
    }
}
