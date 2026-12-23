import Foundation

/// Opening an archive for browsing: its table of contents, and private storage
/// holding only its folders and symbolic links (D92).
extension ArchiveBrowsingSession {
    /// Mounts on a worker and completes on the main queue.
    @discardableResult
    static func prepare(archive: URL, logicalArchiveURL: URL? = nil, runner: @escaping ArchiveTool.Runner = ArchiveTool.runner,
                        cancellation: ArchiveCancellation = ArchiveCancellation(),
                        completion: @escaping (Result<ArchiveBrowsingSession, Error>) -> Void) -> ArchiveCancellation {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try mount(archive, as: logicalArchiveURL ?? archive, runner: runner, cancellation: cancellation) }
            DispatchQueue.main.async { completion(result) }
        }
        return cancellation
    }

    /// `logical` is where the archive appears to be, which is not where it is
    /// read from when it is itself inside another one.
    private static func mount(_ requested: URL, as logical: URL, runner: @escaping ArchiveTool.Runner,
                              cancellation: ArchiveCancellation) throws -> ArchiveBrowsingSession {
        try cancellation.checkCancellation()
        // Before a byte is staged: refuse an archive we cannot read and
        // one that is password-protected.
        try FileOperations.checkArchive(requested)
        // Everything below reads the file a symbolic link leads to:
        // cloning a link clones the link. Its own name was checked
        // first, since that is the one the user opened as a ZIP.
        let archive = requested.resolvingSymlinksInPath()
        try cancellation.checkCancellation()
        let storage = try OwnedTemporaryDirectory(for: .archiveSession)
        do {
            return try mount(archive, as: logical, in: storage, runner: runner, cancellation: cancellation)
        } catch {
            storage.discard()
            throw error
        }
    }

    private static func mount(_ archive: URL, as logical: URL, in storage: OwnedTemporaryDirectory,
                              runner: @escaping ArchiveTool.Runner,
                              cancellation: ArchiveCancellation) throws -> ArchiveBrowsingSession {
        try cancellation.checkpoint(.storageCreated(storage.url))
        // Everything reads a private clone, so moving, renaming or
        // replacing the original cannot break a mounted session, and the
        // tree and the bytes bsdtar reads always come from one file. A
        // clone on APFS shares blocks and costs next to nothing, and it
        // carries the quarantine over. On another volume it cannot be
        // made; the original is read then, and checked before every run
        // against the identity it had at mount (D96).
        let clone = storage.url.appendingPathComponent("source.zip")
        let cloned = cloneArchive(archive, clone)
        let source = cloned ? clone : archive
        let identity = cloned ? nil : ArchiveMaterializer.SourceIdentity(of: archive)
        let tree = try readTree(of: source, extractedInto: storage.url)
        // Mounting writes only the skeleton and the symbolic links, so
        // the whole archive's size is not what has to fit; each batch
        // is checked against free space as it runs.
        if let refusal = ArchiveMaterializer.spaceRefusal(forExtracting: Int64(tree.directoryPaths.count) * 4096, into: storage.url) {
            throw refusal
        }
        // The table of contents becomes a directory skeleton, the symbolic
        // links are written so containment can be judged from the real links,
        // and not one file's bytes are read (D92).
        try cancellation.checkpoint(.beforeExtraction)
        let root = storage.url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try writeSkeleton(of: tree, from: source, into: root, scratch: storage.url, cancellation: cancellation)
        try? FileOperations.settleExtractedItems(from: archive, in: root, cancellation: cancellation)
        // Kind strings for rows whose bytes are not here yet, asked of
        // the system through empty probes beside the root (D97).
        let catalog = ArchiveTypeCatalog.probing(tree, in: storage.url.appendingPathComponent(".tursora-kind-probes"))
        try cancellation.checkpoint(.beforePublication)
        let materializer = ArchiveMaterializer(tree: tree, source: source, rootURL: root.resolvingSymlinksInPath().standardizedFileURL,
                                               storageURL: storage.url, runner: runner, sourceIdentity: identity)
        let isLocal = cloned || (try? archive.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true
        return ArchiveBrowsingSession(archive: logical, storage: storage, materializer: materializer,
                                      typeCatalog: catalog, sourceIsLocal: isLocal)
    }

    /// Clones the archive into a session's storage. A seam so the suite can
    /// make it fail, which a real volume cannot be asked to do; production
    /// never changes it.
    static var cloneArchive: (URL, URL) -> Bool = { source, clone in
        clonefile(source.path, clone.path, UInt32(CLONE_NOFOLLOW)) == 0
    }

    private static func readTree(of source: URL, extractedInto storage: URL) throws -> ArchiveTree {
        let entries = try BSDTarArchiveListing.entries(of: source)
        // Two names the volume holds as one are one row — `A.txt` and
        // `a.txt` extract to a single file — so the tree folds names
        // exactly when the volume the bytes land on does.
        let caseSensitive = (try? storage.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
        // Dates and per-member encryption come from the central
        // directory, joined by path; the listing stays the tool's own.
        return ArchiveTree(entries: entries, records: ZIPCentralDirectory.records(of: source), caseInsensitive: !caseSensitive)
    }

    /// The directories, and the symbolic links as the tool writes them: an
    /// escaping link must be on disk before any row claims to be readable,
    /// since containment is judged from the real link. `scratch` sits beside
    /// `root`, never inside it: anything written under the root, even briefly
    /// and even hidden, is part of what the user is browsing.
    static func writeSkeleton(of tree: ArchiveTree, from source: URL, into root: URL, scratch: URL,
                              cancellation: ArchiveCancellation = ArchiveCancellation()) throws {
        for path in tree.directoryPaths {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try cancellation.checkCancellation()
        let links = tree.symbolicLinkMembers
        guard !links.isEmpty else { return }
        try FileOperations.withStagingDirectory(in: scratch, named: ".tursora-materialize-") { staging in
            let list = staging.appendingPathComponent("members.lst")
            try ArchiveTool.writeMemberList(links, to: list)
            try ArchiveTool.runOrFail(ArchiveTool.bsdtar,
                                      ArchiveTool.extractionArguments(source: source, output: root, noRecursion: true,
                                                                      memberList: list, verbose: false),
                                      scratch: staging, cancellation: cancellation)
        }
    }
}
