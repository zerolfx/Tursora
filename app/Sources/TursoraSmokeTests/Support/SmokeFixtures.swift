import AppKit
@testable import TursoraKit

/// Shared smoke fixtures that several suites used to declare privately.
enum SmokeFixtures {
    /// A `FileProvider` whose every directory is empty; `listingDelay` reproduces
    /// a slow initial listing.
    final class EmptyProvider: FileProvider {
        let homeURL: URL
        let listingDelay: TimeInterval
        init(homeURL: URL = FileManager.default.temporaryDirectory, listingDelay: TimeInterval = 0) {
            self.homeURL = homeURL
            self.listingDelay = listingDelay
        }
        func displayName(for url: URL) -> String { url.lastPathComponent }
        func listDirectory(_ url: URL) throws -> [FileItem] {
            if listingDelay > 0 { Thread.sleep(forTimeInterval: listingDelay) }
            return []
        }
    }

    /// Real listings, each of which can be held until the suite releases it.
    final class HeldProvider: FileProvider {
        private let base = LocalFileProvider()
        private let lock = NSLock()
        private var gates: [String: (gate: WorkerGate, listsFirst: Bool)] = [:]
        let homeURL: URL
        init(root: URL) { homeURL = root }
        /// With `listsFirst` the folder is read before the wait, so the
        /// listing misses what changes meanwhile.
        func hold(_ url: URL, listsFirst: Bool = false) -> WorkerGate {
            let gate = WorkerGate()
            lock.lock(); gates[url.standardizedFileURL.path] = (gate, listsFirst); lock.unlock()
            return gate
        }
        func displayName(for url: URL) -> String { base.displayName(for: url) }
        func listDirectory(_ url: URL) throws -> [FileItem] {
            lock.lock(); let held = gates[url.standardizedFileURL.path]; lock.unlock()
            let early = held?.listsFirst == true ? try base.listDirectory(url) : nil
            held?.gate.arriveAndWait()
            return try early ?? base.listDirectory(url)
        }
    }

    /// Creates `$TMPDIR/tursora-<suite>-<UUID>` for a suite's files; callers
    /// remove it when done (the AGENTS.md cleanup command matches the prefix).
    static func temporaryDirectory(_ suite: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tursora-\(suite)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Build a ZIP one member at a time with Info-ZIP's `/usr/bin/zip`, in the
    /// order given, encrypting a member with ZipCrypto when it has a password.
    /// Real encryption, not a flag set on plaintext.
    static func infoZip(_ members: [(path: String, contents: String, password: String?)],
                        in directory: URL) throws -> URL {
        let fm = FileManager.default
        let staging = directory.appendingPathComponent("zip-source-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        for member in members {
            let file = staging.appendingPathComponent(member.path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(member.contents.utf8).write(to: file)
        }
        let archive = directory.appendingPathComponent("infozip-\(UUID().uuidString).zip")
        for member in members {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.currentDirectoryURL = staging
            process.arguments = ["-q"] + (member.password.map { ["-P", $0] } ?? []) + [archive.path, member.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw SmokeFailure("zip failed on \(member.path)") }
        }
        return archive
    }

    /// A stored ZIP written byte by byte, for shapes a real archiver will not produce.
    static func zip(_ entries: [ZIPEntry]) -> Data {
        func bytes<T: FixedWidthInteger>(_ values: [T]) -> Data {
            values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        }
        func words(_ values: UInt16...) -> Data { bytes(values) }
        func longs(_ values: UInt32...) -> Data { bytes(values) }
        var data = Data(), directory = Data()
        for entry in entries {
            let name = Data(entry.name.utf8), size = UInt32(entry.data.count), offset = UInt32(data.count)
            // What the local header and the central directory's record both carry:
            // version needed, flags, stored, no date, checksum, sizes, name length.
            let shared = words(20, entry.flags | (entry.marksUTF8 ? 0x0800 : 0), 0, 0, 0) + longs(entry.checksum, size, size) + words(UInt16(name.count), 0)
            for part in [longs(0x04034b50), shared, name, entry.data] { data.append(part) }
            for part in [longs(0x02014b50), words(0x0314), shared, words(0, 0, 0), longs(entry.mode << 16, offset), name] {
                directory.append(part)
            }
        }
        let count = UInt16(entries.count), offset = UInt32(data.count)
        let end = [longs(0x06054b50), words(0, 0, count, count), longs(UInt32(directory.count), offset), words(0)]
        for part in [directory] + end { data.append(part) }
        return data
    }

    /// The same, written as `name` in `directory`.
    @discardableResult
    static func writeZip(_ name: String, in directory: URL, _ entries: [ZIPEntry]) throws -> URL {
        let archive = directory.appendingPathComponent(name)
        try zip(entries).write(to: archive)
        return archive
    }

    /// `FileOperations.compress` as an async call for fixture construction.
    static func compress(_ urls: [URL], to directory: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let task = TransferTask(sources: urls, destination: directory, kind: .compress)
            FileOperations.compress(urls: urls, to: directory, task: task) { continuation.resume(with: $0) }
        }
    }
}

/// One entry of a ZIP that `SmokeFixtures.zip` writes.
struct ZIPEntry {
    let name: String
    let data: Data
    let mode: UInt32
    let flags: UInt16
    /// Says that its name is UTF-8. Some archivers do not, and bsdtar then
    /// leaves an accented name as it is instead of decomposing it.
    let marksUTF8: Bool
    /// Records a checksum its bytes do not have.
    let damaged: Bool
    init(_ name: String, _ contents: String = "", mode: UInt32 = 0o100644, flags: UInt16 = 0, marksUTF8: Bool = true,
         damaged: Bool = false) {
        self.name = name; data = Data(contents.utf8); self.mode = mode; self.flags = flags
        self.marksUTF8 = marksUTF8; self.damaged = damaged
    }

    var checksum: UInt32 {
        let crc = data.reduce(UInt32.max) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { crc, _ in (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320) }
        }
        return damaged ? crc : ~crc
    }
}

/// Holds a worker thread at a point the suite chooses until it is released,
/// giving up after ten seconds so a failed check cannot hang the run.
final class WorkerGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var count = 0
    private var released = false
    /// How many workers have come this far, those let go included.
    var arrivals: Int { condition.lock(); defer { condition.unlock() }; return count }
    var arrived: Bool { arrivals > 0 }
    func arriveAndWait() {
        condition.lock()
        count += 1
        while !released {
            if !condition.wait(until: Date().addingTimeInterval(10)) { break }
        }
        condition.unlock()
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}

/// A drag in progress, as a drop target sees it, carrying a pasteboard the
/// suite filled — for asking a view's validate-drop without a real drag.
final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSourceOperationMask: NSDragOperation
    init(pasteboard: NSPasteboard, mask: NSDragOperation = .copy) {
        draggingPasteboard = pasteboard
        draggingSourceOperationMask = mask
    }
    var draggingDestinationWindow: NSWindow? { nil }
    /// In window coordinates, for a destination that hit-tests the pointer.
    var draggingLocation: NSPoint = .zero
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

// MARK: - Permissions

extension SmokeFixtures {
    /// The item's own permission bits.
    static func mode(_ url: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue
    }

    /// Makes a fixture's folders writable again, so its suite can remove them.
    static func unlock(_ root: URL) {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in walker where mode(url).map({ $0 & 0o200 == 0 }) == true
            && (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil {
            chmod(url.path, 0o755)
        }
    }

    /// Adds an access control entry to the item, a link itself rather than what
    /// it leads to. macOS puts the default one on Documents and the other home folders.
    static func protect(_ url: URL, _ entry: String = "group:everyone deny delete") throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/bin/chmod")
        tool.arguments = ["-h", "+a", entry, url.path]
        try tool.run()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw SmokeFailure("chmod +a failed on \(url.path)") }
    }

    /// Clears every access control list in `root`, so its suite can remove it.
    static func unprotect(_ root: URL) {
        try? FileOperations.clearAccessControlList(root)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in walker { try? FileOperations.clearAccessControlList(url) }
    }
}

// MARK: - Archive sessions

extension ArchiveWorkspace {
    /// The archive's session, once it is mounted.
    func prepared(_ archive: URL) async throws -> ArchiveBrowsingSession {
        try await withCheckedThrowingContinuation { continuation in
            prepare(archive: archive) { result in
                guard Thread.isMainThread else {
                    continuation.resume(throwing: SmokeFailure("a session was delivered off the main thread")); return
                }
                continuation.resume(with: result)
            }
        }
    }
}

extension SmokeFixtures {
    /// Brings archive entries to disk off the main thread, as every caller in
    /// the app does: the suite must not run the archive tool on the main
    /// thread either, or its main-thread count means nothing (D102).
    static func materialize(_ session: ArchiveBrowsingSession, _ paths: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try session.materializer.materialize(session.tree.batchPlan(for: paths, skipping: session.materializer.settledPaths))
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

extension NSPasteboard {
    /// The file URLs another application reads — for a ZIP entry, its hand-off
    /// copy — where `fileURLs` gives Tursora's own view (D103).
    var externalFileURLs: [URL] {
        (readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}
