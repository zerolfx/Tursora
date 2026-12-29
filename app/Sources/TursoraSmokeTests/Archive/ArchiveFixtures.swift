import Foundation
@testable import TursoraKit

/// What several archive suites share: `FileOperations` as async calls and the
/// download quarantine.
enum ArchiveFixtures: SmokeChecks {
    static func compress(_ urls: [URL], to directory: URL) async -> Result<URL, Error> {
        await withCheckedContinuation { continuation in
            let task = TransferTask(sources: urls, destination: directory, kind: .compress)
            FileOperations.compress(urls: urls, to: directory, task: task) { result in
                if !Thread.isMainThread { fail("archive: compression completion is on main") }
                continuation.resume(returning: result)
            }
        }
    }

    static func extract(_ archive: URL, to directory: URL) async -> Result<URL, Error> {
        await withCheckedContinuation { continuation in
            let task = TransferTask(sources: [archive], destination: directory, kind: .extract)
            var options = ArchiveExtractionOptions()
            options.pollInterval = 0.01
            FileOperations.extract(archive: archive, to: directory, task: task, options: options) { result in
                if !Thread.isMainThread { fail("archive: extraction completion is on main") }
                continuation.resume(returning: result)
            }
        }
    }

    private static let quarantine = "com.apple.quarantine"
    private static let downloadMark = Data("0083;65000000;TursoraSmokeTest;".utf8)

    /// Stamps the item as a browser does with what it downloads.
    static func markDownloaded(_ url: URL) throws {
        let status = downloadMark.withUnsafeBytes { setxattr(url.path, quarantine, $0.baseAddress, downloadMark.count, 0, 0) }
        guard status == 0 else { throw SmokeFailure("\(url.path) cannot be quarantined") }
    }

    /// Whether the item itself carries that same stamp.
    static func isMarkedDownloaded(_ url: URL) -> Bool {
        var value = Data(count: downloadMark.count)
        let read = value.withUnsafeMutableBytes { getxattr(url.path, quarantine, $0.baseAddress, downloadMark.count, 0, XATTR_NOFOLLOW) }
        return read == downloadMark.count && value == downloadMark
    }
}

/// Counts runs of the archive tool, and can hold the first until released, so
/// concurrent callers really do arrive while it is in flight.
final class GatedRunner {
    private let lock = NSLock()
    private var runs = 0
    private let gate: WorkerGate?
    init(holdFirst: Bool = false) { gate = holdFirst ? WorkerGate() : nil }
    var count: Int { lock.lock(); defer { lock.unlock() }; return runs }
    func release() { gate?.release() }
    func run(_ arguments: [String], scratch: URL, cancellation: ArchiveCancellation) throws -> ArchiveToolRun {
        lock.lock(); runs += 1; let isFirst = runs == 1; lock.unlock()
        if isFirst { gate?.arriveAndWait() }
        return try ArchiveTool.runner(arguments, scratch, cancellation)
    }
}

/// A materializer over a real archive, mounted the way a session mounts: the
/// skeleton and the links, nothing else. Used off the main thread only, where
/// the archive tool never runs (D102).
struct MountedArchive {
    let materializer: ArchiveMaterializer
    let root: URL
    let storage: URL
    var tree: ArchiveTree { materializer.tree }

    init(_ archive: URL, in parent: URL, runner: @escaping ArchiveTool.Runner = ArchiveTool.runner,
         caseInsensitive: Bool = false) throws {
        let fm = FileManager.default
        storage = parent.appendingPathComponent("storage-\(UUID().uuidString)", isDirectory: true)
        let contents = storage.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let tree = ArchiveTree(entries: try BSDTarArchiveListing.entries(of: archive),
                               records: ZIPCentralDirectory.records(of: archive), caseInsensitive: caseInsensitive)
        try ArchiveBrowsingSession.writeSkeleton(of: tree, from: archive, into: contents, scratch: storage)
        root = contents.resolvingSymlinksInPath()
        materializer = ArchiveMaterializer(tree: tree, source: archive, rootURL: root, storageURL: storage, runner: runner,
                                           spaceCheck: { _, _ in nil })
    }

    /// Asks for these entries, as Open and Copy do.
    func request(_ paths: String...) throws { try materializer.materialize(tree.batchPlan(for: paths)) }
    /// Asks for a folder's own files, as showing it does.
    func prefetch(_ folder: String) throws {
        try materializer.materialize(tree.prefetchPlan(for: folder, skipping: materializer.settledPaths))
    }
    func state(of path: String) -> ArchiveMaterializer.State { materializer.state(of: path) }
    func file(_ path: String) -> URL { root.appendingPathComponent(path) }
    /// What the materializer hands out for an entry, as text.
    func published(_ path: String) -> String? { materializer.publishedURL(for: path)?.fileText }
    /// Staging folders that are still there.
    var staging: [String] { (storage.childNames ?? []).filter { $0.hasPrefix(".tursora-stage-") } }
}

extension ArchiveMaterializer {
    /// Everything that is here, judged from the state alone.
    var publishedPaths: Set<String> { settledPaths.filter { state(of: $0) == .published } }
    /// Where a published entry's bytes are, or nil.
    func publishedURL(for path: String) -> URL? {
        state(of: path) == .published ? rootURL.appendingPathComponent(path) : nil
    }
}

extension ArchiveWorkspace {
    /// A registry of its own whose sessions extract through `runner`.
    convenience init(prefetchesFolders: Bool = true, runner: @escaping ArchiveTool.Runner) {
        self.init(prefetchesFolders: prefetchesFolders, preparer: { source, logical, completion in
            ArchiveBrowsingSession.prepare(archive: source, logicalArchiveURL: logical, runner: runner, completion: completion)
        })
    }

    /// The mounted session a location is in.
    func session(for location: URL) -> ArchiveBrowsingSession? { locate(location).mounted?.session }
}

extension SmokeWorkspace {
    /// `remove()`, and then every ZIP its windows showed is let go. Not
    /// `shutdownAll`, which closes the shared workspace for the suites to come.
    func removeWithArchives() {
        remove()
        ArchiveWorkspace.shared.runEvictionsForTesting()
    }
}

extension URL {
    /// The file's text, or nil when it cannot be read.
    var fileText: String? { try? String(contentsOf: self, encoding: .utf8) }
    /// The names in the folder, sorted, or nil when it cannot be read.
    var childNames: [String]? { (try? FileManager.default.contentsOfDirectory(atPath: path))?.sorted() }
}
