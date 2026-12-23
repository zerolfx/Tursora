import Foundation
import Darwin

/// Cancels only one private browsing extraction. The worker still waits for
/// its child to exit before removing any directory the child could write to.
final class ArchivePreparationCancellation: @unchecked Sendable {
    enum Checkpoint { case storageCreated(URL), beforeExtraction, beforePublication }
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?
    private let checkpointHandler: (@Sendable (Checkpoint) -> Void)?

    init(checkpoint: (@Sendable (Checkpoint) -> Void)? = nil) { checkpointHandler = checkpoint }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        // terminate sends a signal; it never waits for process completion.
        if let running, running.isRunning { running.terminate() }
    }

    func checkCancellation() throws {
        if isCancelled { throw ArchiveBrowsingSession.SessionError.cancelled }
    }

    /// SIGKILL, for a child that ignored the SIGTERM `cancel` sent. Only ever a
    /// last resort before storage it may be writing into is removed.
    func kill() {
        lock.lock()
        let running = process
        lock.unlock()
        if let running, running.isRunning { Darwin.kill(running.processIdentifier, SIGKILL) }
    }

    func checkpoint(_ point: Checkpoint) throws {
        try checkCancellation()
        checkpointHandler?(point)
        try checkCancellation()
    }

    func runProcess(_ child: Process) throws {
        try checkCancellation()
        try child.run()
        lock.lock()
        process = child
        let shouldStop = cancelled
        lock.unlock()
        // Cancellation may arrive while Process.run is starting the child.
        if shouldStop, child.isRunning { child.terminate() }
    }

    func finishProcess(_ child: Process) {
        lock.lock(); defer { lock.unlock() }
        if process === child { process = nil }
    }
}

/// Determinate progress for an extraction in flight. The tool's own verbose
/// stream drives it, so there is no second source of truth to disagree with
/// what is actually being written (D90).
struct ArchiveToolProgress {
    let listing: [ArchiveEntrySummary]
    /// Where the tool writes; the entry being extracted is measured under it.
    let outputRoot: URL
    var pollInterval: TimeInterval = 0.05
    /// Called on the worker thread, not the main queue.
    let onProgress: (_ completedBytes: Int64, _ totalBytes: Int64?, _ entry: ArchiveEntrySummary?) -> Void
    /// False asks the tool to stop.
    let isCancelled: () -> Bool
}

/// Internal seams use the real staging and publication path while making
/// cancellation at each boundary deterministic in the smoke suite.
struct ArchiveCompressionOptions {
    enum Phase { case staging, compressing, publishing }
    var staging = TransferOptions()
    var checkpoint: ((Phase, TransferTask) throws -> Void)?
    var tool: (_ input: URL, _ output: URL) -> (String, [String]) = { input, output in
        ("/usr/bin/ditto", ["-c", "-k", "--rsrc", "--sequesterRsrc", input.path, output.path])
    }
}

extension FileOperations {
    enum ArchiveError: LocalizedError {
        case noSelection, duplicateNames, destinationInsideSelection, unsupportedArchive, invalidArchive, emptyArchive
        case encryptedArchive
        case cancelled
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .noSelection: return "Select at least one item to compress."
            case .duplicateNames: return "Items with the same name cannot be added to one archive."
            case .destinationInsideSelection: return "Choose a destination outside the folders being compressed."
            case .unsupportedArchive: return "Only ZIP archives can be extracted here."
            case .invalidArchive: return "This file does not appear to be a valid ZIP archive."
            case .emptyArchive: return "The archive contains no files."
            case .encryptedArchive: return "This ZIP is password-protected and cannot be opened here."
            case .cancelled: return "The extraction was cancelled."
            case .commandFailed(let message): return message
            }
        }
    }

    /// Keep the original extension: Finder compresses report.txt as report.txt.zip.
    static func archiveName(for urls: [URL]) -> String {
        urls.count == 1 ? urls[0].lastPathComponent + ".zip" : "Archive.zip"
    }

    static func canExtractArchive(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "zip"
    }

    /// Work is isolated from user files; only the completed ZIP is published.
    static func compress(urls: [URL], to directory: URL,
                         completion: @escaping (Result<URL, Error>) -> Void) {
        compress(urls: urls, to: directory,
                 task: TransferTask(sources: urls, destination: directory, kind: .compress), completion: completion)
    }

    /// Staging reports bytes copied by the existing transfer engine. ditto
    /// has no verified completion stream, so writing the ZIP is a separate,
    /// indeterminate phase rather than a misleading overall percentage.
    static func compress(urls: [URL], to directory: URL, task: TransferTask,
                         options: ArchiveCompressionOptions = ArchiveCompressionOptions(),
                         completion: @escaping (Result<URL, Error>) -> Void) {
        let cancellation = ArchivePreparationCancellation()
        task.setPausable(false)
        task.onCancel { cancellation.cancel() }
        archiveOperation(completion: { result in
            var outcome = TransferResult()
            switch result {
            case .success(let url): outcome.created = [url]
            case .failure(ArchiveBrowsingSession.SessionError.cancelled), .failure(TransferError.cancelled):
                outcome.cancelled = true
            case .failure(let error): outcome.failures = [.init(url: urls.first ?? directory, error: error)]
            }
            task.finished(outcome)
            completion(result)
        }) {
            try cancellation.checkCancellation()
            guard !urls.isEmpty else { throw ArchiveError.noSelection }
            let names = urls.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased() }
            guard Set(names).count == urls.count else { throw ArchiveError.duplicateNames }
            let destination = directory.resolvingSymlinksInPath().standardizedFileURL
            for source in urls {
                // A selected link is stored as itself, so only its folder is
                // resolved: where it leads is never compressed.
                let sourceComponents = source.deletingLastPathComponent().resolvingSymlinksInPath()
                    .appendingPathComponent(source.lastPathComponent).standardizedFileURL.pathComponents
                guard !destination.pathComponents.starts(with: sourceComponents) else {
                    throw ArchiveError.destinationInsideSelection
                }
            }
            return try withArchiveWorkspace(in: directory) { workspace in
                let input = workspace.appendingPathComponent("input", isDirectory: true)
                try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
                let stagingTask = TransferTask(sources: urls, destination: input, kind: .copy)
                stagingTask.setPausable(false)
                task.onCancel { [weak stagingTask] in stagingTask?.cancel() }
                var staging = options.staging
                staging.duplicateInPlace = false
                staging.prepareSources = nil
                let originalCheckpoint = staging.checkpoint
                staging.checkpoint = { point, source, bytes in
                    let progress = stagingTask.snapshot
                    task.setTotal(progress.totalBytes)
                    task.setCompleted(progress.completedBytes)
                    task.setPhase(progress.totalBytes == nil ? .preparing : .running, item: source,
                                  detail: progress.totalBytes == nil ? "Calculating size…" : "Preparing files…")
                    try originalCheckpoint?(point, source, bytes)
                    try options.checkpoint?(.staging, task)
                }
                let staged = TransferEngine(task: stagingTask, options: staging,
                                           conflict: { _ in .init(resolution: .cancel) }, asyncConflict: nil).run()
                if staged.cancelled { throw ArchiveBrowsingSession.SessionError.cancelled }
                if let failure = staged.failures.first { throw failure.error }
                try cancellation.checkCancellation()
                guard staged.created.count == stagingTask.sources.count else { throw ArchiveError.commandFailed("The inputs could not be staged completely.") }
                let output = workspace.appendingPathComponent("result.zip")
                task.resetProgress()
                task.setPhase(.running, detail: "Creating ZIP…")
                try options.checkpoint?(.compressing, task)
                try cancellation.checkCancellation()
                let tool = options.tool(input, output)
                try runArchiveTool(tool.0, arguments: tool.1, workspace: workspace, cancellation: cancellation)
                task.setPhase(.finishing, detail: "Publishing ZIP…")
                try options.checkpoint?(.publishing, task)
                try cancellation.checkCancellation()
                return try publishArchiveItem(output, named: archiveName(for: urls), in: directory)
            }
        }
    }

    /// libarchive's default traversal protection stays enabled (never -P or -U).
    /// No existing destination is used as an extraction root or replaced.
    static func extract(archive: URL, to directory: URL,
                        completion: @escaping (Result<URL, Error>) -> Void) {
        extract(archive: archive, to: directory, cancellation: nil, completion: completion)
    }

    /// Extract with determinate progress and cancellation, for the explicit
    /// Extract command. The three-argument `extract` above is unchanged and
    /// still used where no progress is wanted.
    static func extract(archive: URL, to directory: URL,
                        listing: ArchiveListing,
                        onProgress: @escaping (_ completedBytes: Int64, _ totalBytes: Int64?, _ entry: String?) -> Void,
                        isCancelled: @escaping () -> Bool,
                        pollInterval: TimeInterval = 0.05,
                        completion: @escaping (Result<URL, Error>) -> Void) {
        archiveOperation(completion: completion) {
            guard canExtractArchive(archive) else { throw ArchiveError.unsupportedArchive }
            try checkExtractionSignature(archive)
            if isCancelled() { throw ArchiveError.cancelled }
            // The listing is the tool's own, so it agrees by construction with
            // what the tool will write. A failure here is not fatal: extraction
            // still runs, it just cannot report a percentage.
            let entries = (try? listing.entries(of: archive)) ?? []
            return try withArchiveWorkspace(in: directory) { workspace in
                let output = workspace.appendingPathComponent("contents", isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                let progress = ArchiveToolProgress(
                    listing: entries, outputRoot: output, pollInterval: pollInterval,
                    onProgress: { bytes, total, entry in onProgress(bytes, entries.isEmpty ? nil : total, entry?.name) },
                    isCancelled: isCancelled)
                try runArchiveTool("/usr/bin/tar", arguments: extractionArguments(archive: archive, output: output, verbose: true),
                                   workspace: workspace, progress: progress)
                if isCancelled() { throw ArchiveError.cancelled }
                try settleExtractedItems(from: archive, in: output)
                let items = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                guard !items.isEmpty else { throw ArchiveError.emptyArchive }
                if isCancelled() { throw ArchiveError.cancelled }
                if items.count == 1, let item = items.first {
                    return try publishArchiveItem(item, named: item.lastPathComponent, in: directory)
                }
                let name = archive.deletingPathExtension().lastPathComponent
                return try publishArchiveItem(output, named: name.isEmpty ? "Archive" : name, in: directory)
            }
        }
    }


    private static func extract(archive: URL, to directory: URL,
                                cancellation: ArchivePreparationCancellation?,
                                completion: @escaping (Result<URL, Error>) -> Void) {
        archiveOperation(completion: completion) {
            try cancellation?.checkpoint(.beforeExtraction)
            guard canExtractArchive(archive) else { throw ArchiveError.unsupportedArchive }
            try checkExtractionSignature(archive)
            return try withArchiveWorkspace(in: directory) { workspace in
                let output = workspace.appendingPathComponent("contents", isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                try runArchiveTool("/usr/bin/tar", arguments: extractionArguments(archive: archive, output: output, verbose: false),
                                   workspace: workspace, cancellation: cancellation)
                try cancellation?.checkCancellation()
                try settleExtractedItems(from: archive, in: output, cancellation: cancellation)
                let items = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                try cancellation?.checkpoint(.beforePublication)
                guard !items.isEmpty else { throw ArchiveError.emptyArchive }
                if items.count == 1, let item = items.first {
                    return try publishArchiveItem(item, named: item.lastPathComponent, in: directory)
                }
                let name = archive.deletingPathExtension().lastPathComponent
                return try publishArchiveItem(output, named: name.isEmpty ? "Archive" : name, in: directory)
            }
        }
    }

    /// The first four bytes, plus the local header's general-purpose bit flag
    /// when there is one. Encryption has to be refused here rather than
    /// discovered during extraction, because the tool reports it in a way that
    /// is actively dangerous to trust: `tar -tvf` on an encrypted archive exits
    /// **0** with a complete, correct listing, and `tar -x` then exits 1 while
    /// leaving a correctly-sized, entirely zero-filled file at the right path.
    /// Anything that judged success by `fileExists` would serve those zeros to
    /// Quick Look, drag-out and Copy. Measured; see
    /// docs/research/lazy-zip-browsing.md.
    /// The pre-flight the browsing path runs before it creates any storage:
    /// a ZIP by extension, a real ZIP by signature, and not password-protected.
    static func checkArchiveForBrowsing(_ archive: URL) throws {
        guard canExtractArchive(archive) else { throw ArchiveError.unsupportedArchive }
        try checkExtractionSignature(archive)
    }

    private static func checkExtractionSignature(_ archive: URL) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 8), header.count >= 4 else { throw ArchiveError.invalidArchive }
        let signature = header.prefix(4)
        let localFile = Data([0x50, 0x4b, 0x03, 0x04])
        let emptyArchive = Data([0x50, 0x4b, 0x05, 0x06])
        guard signature == localFile || signature == emptyArchive else { throw ArchiveError.invalidArchive }
        // Only a local file header carries the flag; an empty archive has none.
        guard signature == localFile, header.count >= 8 else { return }
        let bytes = [UInt8](header)
        let flags = UInt16(bytes[6]) | (UInt16(bytes[7]) << 8)
        if flags & 0x0001 != 0 { throw ArchiveError.encryptedArchive }
    }

    /// Supplying a passphrase disables bsdtar's interactive callback entirely.
    /// Encryption is unsupported; a random value makes encrypted archives fail
    /// without opening /dev/tty, which redirecting stdin alone cannot prevent.
    /// `-v` is added only when something is reading the stream: the ZIP
    /// browsing path keeps a clean error log.
    private static func extractionArguments(archive: URL, output: URL, verbose: Bool,
                                            memberList: URL? = nil, noRecursion: Bool = false,
                                            excludes: [String] = []) -> [String] {
        var arguments = ["-x"]
        if verbose { arguments.append("-v") }
        // `-n` stops a leaf's name prefix-matching a deeper entry: a member
        // `clash` otherwise also tries `clash/inside.txt` and reports an error
        // (measured). It must NOT be used for a directory or a package — a ZIP
        // need store no directory record, and with `-n` such a member is
        // "Not found in archive". `-q`/`--fast-read` must never be used at all:
        // it stops at the first match and silently truncates a subtree.
        if noRecursion { arguments.append("-n") }
        arguments += [
            "-f", archive.path, "-C", output.path,
            "--no-same-owner", "--no-same-permissions", "--mac-metadata", "--no-acls", "--no-fflags",
            "--passphrase", UUID().uuidString,
        ]
        // Excludes before the member list, as options: bsdtar stops reading
        // options at the first positional pattern.
        for exclude in excludes { arguments += ["--exclude", exclude] }
        // A member list goes through a file, never argv: ARG_MAX is 1 MiB and a
        // directory can hold more names than that.
        if let memberList { arguments += ["-T", memberList.path] }
        return arguments
    }

    /// Extract exactly the named members of an archive into `output`.
    ///
    /// Two measured properties shape this and must not be softened.
    /// **Exit status is archive-wide**: a batch of two members where one is
    /// missing exits 1 *and* writes the other, so a non-zero status does not
    /// mean nothing happened. And **existence is never evidence of success**:
    /// a member of an encrypted archive exits 1 while leaving a correctly-sized,
    /// entirely zero-filled file at the right path. Callers get the tool's own
    /// stderr so they can tell which members failed and remove their debris.
    /// `scratch` holds the member list and the tool's error log. It must sit
    /// **beside** the extraction root, never inside it: anything written under
    /// the root, even briefly and even hidden, is part of what the user is
    /// browsing.
    static func materializeArchiveMembers(archive: URL, into output: URL, scratch: URL,
                                          members: [String], noRecursion: Bool, excluding excludes: [String] = [],
                                          cancellation: ArchivePreparationCancellation? = nil) throws {
        guard !members.isEmpty else { return }
        let workspace = scratch.appendingPathComponent(".tursora-materialize-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let list = workspace.appendingPathComponent("members.lst")
        try Data((members.joined(separator: "\n") + "\n").utf8).write(to: list)
        try runArchiveTool("/usr/bin/tar",
                           arguments: extractionArguments(archive: archive, output: output, verbose: false,
                                                          memberList: list, noRecursion: noRecursion,
                                                          excludes: excludes),
                           workspace: workspace, cancellation: cancellation)
    }

    private static func archiveOperation(completion: @escaping (Result<URL, Error>) -> Void,
                                         work: @escaping () throws -> URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work() }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Finishes what the tool left under `root` while it is still private: every
    /// item gets the downloaded archive's quarantine, so an application keeps
    /// it, and the access control list a new item gets there.
    static func settleExtractedItems(from archive: URL, in root: URL,
                                     cancellation: ArchivePreparationCancellation? = nil) throws {
        try cancellation?.checkCancellation()
        var quarantine: Data?
        let length = getxattr(archive.path, "com.apple.quarantine", nil, 0, 0, 0)
        if length < 0, errno != ENOATTR, errno != ENOTSUP { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if length > 0 {
            var data = Data(count: length)
            let read = data.withUnsafeMutableBytes { getxattr(archive.path, "com.apple.quarantine", $0.baseAddress, length, 0, 0) }
            guard read == length else { throw POSIXError(.EIO) }
            quarantine = data
        }
        do {
            try settleExtractedItem(root, quarantine: quarantine, access: InheritedAccess(in: root.deletingLastPathComponent()),
                                    cancellation: cancellation)
        } catch where quarantine == nil && cancellation?.isCancelled != true {
            // Without a quarantine nothing here is a promise. A list that could
            // not be taken off the item itself still shows as a failed publication.
        }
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
                                    cancellation: ArchivePreparationCancellation? = nil) throws {
        func failure() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try cancellation?.checkCancellation()
        try? clearAccessControlList(url)
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw failure() }
        guard value.st_mode & S_IFMT != S_IFLNK else { return }     // a new link gets no list either
        let isFolder = value.st_mode & S_IFMT == S_IFDIR
        defer { access?.apply(to: url, isFolder: isFolder) }
        let recorded = value.st_mode & 0o7777
        let opened = recorded | (isFolder ? S_IRWXU : quarantine == nil ? 0 : S_IWUSR)
        if opened != recorded, lchmod(url.path, opened) != 0 { throw failure() }
        let visit = Result {
            if let quarantine, quarantine.withUnsafeBytes({
                setxattr(url.path, "com.apple.quarantine", $0.baseAddress, quarantine.count, 0, XATTR_NOFOLLOW)
            }) != 0 { throw failure() }
            guard isFolder else { return }
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                try settleExtractedItem(url.appendingPathComponent(name), quarantine: quarantine, access: access, cancellation: cancellation)
            }
        }
        if opened != recorded, lchmod(url.path, recorded) != 0, case .success = visit { throw failure() }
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
            defer { discardArchiveStorage(probe) }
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

    /// Moving a folder to another parent needs write permission on the folder
    /// itself, which one an archive stores read-only does not give. Grants it
    /// and returns the mode to restore once moved, or nil if nothing changed.
    /// Only for private staging, which is thrown away if the move fails.
    static func unlockStagedFolder(_ path: String) -> mode_t? {
        var value = stat()
        guard lstat(path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR, value.st_mode & S_IWUSR == 0,
              chmod(path, value.st_mode & 0o7777 | S_IWUSR) == 0 else { return nil }
        return value.st_mode & 0o7777
    }

    /// Removes a private folder of extracted contents. One call does it,
    /// except where the archive stored a folder read-only.
    static func discardArchiveStorage(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) } catch { try? removeArchiveWorkspace(url) }
    }

    private static func withArchiveWorkspace(in directory: URL, work: (URL) throws -> URL) throws -> URL {
        let workspace = directory.appendingPathComponent(".tursora-archive-" + UUID().uuidString, isDirectory: true)
        // Same volume as the destination: publication is a single exclusive rename.
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? removeArchiveWorkspace(workspace) }
        return try work(workspace)
    }

    /// The input staging copy can contain locked or read-only originals.
    /// Only this disposable private tree has its flags, ACLs and permissions relaxed;
    /// links are removed themselves and never traversed.
    private static func removeArchiveWorkspace(_ root: URL) throws {
        var value = stat()
        guard lstat(root.path, &value) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if value.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 {
            guard lchflags(root.path, value.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)) == 0 else { throw POSIXError(.EACCES) }
        }
        try clearAccessControlList(root)
        if value.st_mode & S_IFMT == S_IFDIR {
            guard chmod(root.path, value.st_mode | 0o700) == 0 else { throw POSIXError(.EACCES) }
            for child in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                try removeArchiveWorkspace(child)
            }
        }
        try FileManager.default.removeItem(at: root)
    }

    private static func runArchiveTool(_ executable: String, arguments: [String], workspace: URL,
                                        cancellation: ArchivePreparationCancellation? = nil,
                                        progress: ArchiveToolProgress? = nil) throws {
        let log = workspace.appendingPathComponent("tool-errors.txt")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let errors = try FileHandle(forWritingTo: log)
        defer { try? errors.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        // A regular file cannot fill a pipe and deadlock waitUntilExit().
        process.standardError = errors
        // Ignore inherited tool-specific switches such as TAR_READER_OPTIONS.
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        if let cancellation { try cancellation.runProcess(process) }
        else { try process.run() }
        defer { cancellation?.finishProcess(process) }
        var cancelledByReporter = false
        var complaints = ""
        if let progress {
            // The tool's `-v` output goes to stderr, which is already a regular
            // file here — deliberately, so a full pipe can never deadlock
            // waitUntilExit(). Polling that file adds no pipe and keeps that
            // property. The loop always falls through to waitUntilExit() below,
            // so the child is reaped whichever way it ends.
            cancelledByReporter = followProgress(progress, log: log, process: process, complaints: &complaints)
        }
        if let cancellation {
            var cancelledAt: Date?
            while process.isRunning {
                if cancellation.isCancelled {
                    if cancelledAt == nil { cancelledAt = Date(); cancellation.cancel() }
                    if Date().timeIntervalSince(cancelledAt!) >= 0.5 { cancellation.kill() }
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        process.waitUntilExit()
        if cancelledByReporter { throw ArchiveError.cancelled }
        try cancellation?.checkCancellation()
        guard process.terminationReason == .exit && process.terminationStatus == 0 else {
            // With `-v` the log also carries one line per extracted entry, so
            // its head can be nothing else: the complaints were collected as
            // the stream was read. Only whole known names are dropped from
            // them: a traversal refusal is reported as
            // "x ../../outside.txt: Path contains '..'", which also starts "x ".
            let detail: String?
            if let progress {
                detail = ArchiveExtractionProgress.errorDetail(from: complaints, knownEntries: Set(progress.listing.map(\.name)))
            } else {
                let reader = try FileHandle(forReadingFrom: log)
                defer { try? reader.close() }
                // The limit can fall inside a character, so not a strict decode.
                detail = String(decoding: (try? reader.read(upToCount: maximumComplaintBytes)) ?? Data(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            throw ArchiveError.commandFailed(detail.flatMap { $0.isEmpty ? nil : $0 } ?? "The archive could not be processed.")
        }
    }

    /// How much of the tool's error output is kept for the user.
    private static let maximumComplaintBytes = 64 * 1024

    /// Returns true when the reporter asked to stop. Reads only the new tail of
    /// the log each pass, so a long extraction does not re-scan its own output.
    /// `complaints` receives the lines that announce no entry.
    private static func followProgress(_ progress: ArchiveToolProgress, log: URL, process: Process,
                                       complaints: inout String) -> Bool {
        var tracker = ArchiveExtractionProgress(entries: progress.listing)
        var offset: UInt64 = 0
        var partial = Data()
        progress.onProgress(0, tracker.totalBytes, nil)

        func drain() {
            guard let reader = try? FileHandle(forReadingFrom: log) else { return }
            defer { try? reader.close() }
            try? reader.seek(toOffset: offset)
            guard let data = try? reader.readToEnd(), !data.isEmpty else { return }
            offset += UInt64(data.count)
            partial.append(data)
            // Keep the last fragment, as bytes: the tool may be mid-line, and
            // the read may end inside a character of a name.
            guard let end = partial.lastIndex(of: 0x0a) else { return }
            let lines = String(decoding: partial[..<end], as: UTF8.self).components(separatedBy: "\n")
            partial.removeSubrange(...end)
            for line in lines {
                let entry = tracker.consume(verboseLine: line)
                if entry == nil, complaints.utf8.count < maximumComplaintBytes { complaints += line + "\n" }
            }
        }

        func report() {
            // Read-after-write of a file being appended to goes through
            // FileManager; URL.resourceValues caches for the run-loop pass and
            // the reported size would stop moving (AGENTS.md rule 5).
            var current: Int64 = 0
            if let url = tracker.currentEntryURL(in: progress.outputRoot),
               let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber {
                current = size.int64Value
            }
            progress.onProgress(tracker.completedBytes(currentFileSize: current), tracker.totalBytes, tracker.currentEntry)
        }

        while process.isRunning {
            if progress.isCancelled() {
                if process.isRunning { process.terminate() }
                return true
            }
            drain()
            report()
            Thread.sleep(forTimeInterval: max(0.01, progress.pollInterval))
        }
        drain()
        complaints += String(decoding: partial, as: UTF8.self)
        report()
        return false
    }

    /// An exclusive rename closes the check-then-rename race, including dangling symlinks.
    private static func publishArchiveItem(_ source: URL, named name: String, in directory: URL) throws -> URL {
        let original = directory.appendingPathComponent(name)
        var candidate = original
        var number = 2
        let lockedMode = unlockStagedFolder(source.path)
        // Once the folder has left staging, `candidate` is where it went.
        defer { if let lockedMode, access(source.path, F_OK) != 0 { chmod(candidate.path, lockedMode) } }
        while true {
            do {
                try ExclusiveRename.perform(source, to: candidate)
                return candidate
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) {}
            let ext = original.pathExtension
            let base = original.deletingPathExtension().lastPathComponent
            candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
    }
}
