import Foundation

/// The worker of one `ArchiveBrowsingSession`: every byte of its lazily mounted
/// archive arrives through here (D95).
///
/// bsdtar writes into a private staging directory beside the root, never into
/// the tree being browsed. Its log is attributed per member, and only a member
/// the log confirms is quarantined and then published by one exclusive,
/// no-follow rename. A member whose bytes are corrupt, encrypted, refused or
/// merely unconfirmed never reaches the tree — so there is no debris to clean
/// up, and nothing half-written is ever visible to a reader. Called from any
/// thread: every piece of mutable state is behind `condition`.
final class ArchiveMaterializer: @unchecked Sendable {
    enum State: Equatable {
        case absent
        case inFlight
        case published
        /// bsdtar's own reason. Sticky until the folder is reloaded, and only
        /// ever set from an attributed member error: a refusal for space, a
        /// cancellation or a source that could not be read go back to absent.
        case failed(String)
    }

    /// What identifies the archive when it could not be cloned at mount — it is
    /// on another volume — so a replacement is noticed before bsdtar reads a
    /// different file than the tree describes.
    struct SourceIdentity: Equatable {
        let device: Int
        let inode: Int
        let size: Int64
        let modified: Date?

        init?(of url: URL) {
            // Through FileManager: URL.resourceValues caches for the run-loop
            // pass, and a replaced file must be seen as replaced (rule 5).
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let device = (attributes[.systemNumber] as? NSNumber)?.intValue,
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.intValue else { return nil }
            self.device = device
            self.inode = inode
            size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            modified = attributes[.modificationDate] as? Date
        }
    }

    let tree: ArchiveTree
    private let source: URL
    let rootURL: URL
    /// `realpath(3)` of the root. `$TMPDIR` lives under `/var`, which is itself
    /// a symbolic link, so a no-follow rename on the `/var` spelling would
    /// refuse every publication.
    private let rootRealPath: String
    private let storageURL: URL
    private let runner: ArchiveTool.Runner
    /// Read once at mount and stamped on every staged item before it is
    /// published, so an app from a downloaded archive keeps its quarantine.
    private let quarantine: Data?
    /// Decides whether a batch of this many bytes fits. Injectable so the suite
    /// can refuse one batch and then allow the retry, which a real disk cannot
    /// be made to do on demand.
    var spaceCheck: (Int64, URL) -> ArchiveError?

    private let condition = NSCondition()
    private var states: [String: State] = [:] { didSet { stateGeneration &+= 1 } }
    private var stateGeneration = 0
    /// Set by `shutDown`: no new batch starts.
    private var closed = false
    /// Every batch in flight, so `shutDown` can stop its child.
    private var activeRuns: [UUID: ArchiveCancellation] = [:]
    var activeRequestCountForTesting: Int { condition.withLock { activeRuns.count } }
    private let drain = DispatchGroup()
    private let sourceIdentity: SourceIdentity?
    private var changedSource = false
    /// The archive was replaced after mount. The session is discarded and the
    /// archive mounted again, rather than read from a file it no longer is.
    var sourceChanged: Bool { condition.withLock { changedSource } }

    init(tree: ArchiveTree, source: URL, rootURL: URL, storageURL: URL,
         runner: @escaping ArchiveTool.Runner = ArchiveTool.runner,
         sourceIdentity: SourceIdentity? = nil,
         spaceCheck: @escaping (Int64, URL) -> ArchiveError? = { ArchiveMaterializer.spaceRefusal(forExtracting: $0, into: $1) }) {
        self.tree = tree
        self.source = source
        self.sourceIdentity = sourceIdentity
        self.rootURL = rootURL
        self.rootRealPath = rootURL.path.realPath ?? rootURL.path
        self.storageURL = storageURL
        self.runner = runner
        self.quarantine = try? FileOperations.downloadQuarantine(of: source)
        self.spaceCheck = spaceCheck
    }

    func state(of path: String) -> State {
        condition.withLock { states[path] ?? .absent }
    }

    /// Changes whenever any entry's state does, so an answer computed from
    /// many states — whether a folder is complete — can be kept until then.
    var generation: Int {
        condition.withLock { stateGeneration }
    }

    /// Published or failed: nothing a new batch should ask for again.
    var settledPaths: Set<String> {
        condition.withLock {
            Set(states.compactMap { path, state in
                switch state {
                case .published, .failed: return path
                case .absent, .inFlight: return nil
                }
            })
        }
    }

    /// Forget sticky failures under a folder, for Reload.
    func forgetFailures(under directory: String) {
        let prefix = directory.isEmpty ? "" : directory + "/"
        condition.withLock {
            for (path, state) in states where path.hasPrefix(prefix) {
                if case .failed = state { states[path] = nil }
            }
        }
    }

    // MARK: - Materializing

    /// Bring a batch's members to disk. Blocks, so it runs off the main thread.
    /// A member already published or failed is left alone; one another batch
    /// is already writing is waited for rather than written twice — libarchive
    /// writes in place, so two writers on one path is a torn read.
    func materialize(_ plan: ArchiveTree.BatchPlan, cancellation: ArchiveCancellation = ArchiveCancellation()) throws {
        try materialize(plan, cancellation: cancellation, retryingOthers: true)
    }

    private func materialize(_ plan: ArchiveTree.BatchPlan, cancellation: ArchiveCancellation, retryingOthers: Bool) throws {
        try cancellation.checkCancellation()
        guard !plan.isEmpty else { return }
        try registered(cancellation) { try claimAndRun(plan, cancellation: cancellation, retryingOthers: retryingOthers) }
    }

    /// Counts `work` for as long as it runs, so closing can stop its child and
    /// wait for it before storage goes.
    private func registered<T>(_ cancellation: ArchiveCancellation, _ work: () throws -> T) throws -> T {
        let token = UUID()
        try condition.withLock {
            guard !closed else { throw ArchiveError.closed }
            activeRuns[token] = cancellation
            drain.enter()
        }
        defer {
            condition.withLock { activeRuns[token] = nil }
            drain.leave()
        }
        return try work()
    }

    private func claimAndRun(_ plan: ArchiveTree.BatchPlan, cancellation: ArchiveCancellation, retryingOthers: Bool) throws {
        // Claim what nobody else is doing; note what someone else is.
        var mine = Set<String>()
        var others = Set<String>()
        condition.withLock {
            for path in plan.publishes {
                switch states[path] ?? .absent {
                case .published, .failed: continue
                case .inFlight: others.insert(path)
                case .absent: states[path] = .inFlight; mine.insert(path)
                }
            }
        }

        var outcome: [String: State] = [:]
        defer {
            // Anything claimed and not settled goes back to absent, so an
            // error or a cancellation never strands an entry in flight.
            condition.withLock {
                for path in mine { states[path] = outcome[path] ?? .absent }
                condition.broadcast()
            }
        }

        if !mine.isEmpty {
            let owned = plan.restricted(to: mine)
            if let refusal = spaceCheck(owned.bytes, storageURL) { throw refusal }
            outcome = try run(owned, cancellation: cancellation)
        }

        // Wait for another batch's members rather than writing them twice.
        guard !others.isEmpty else { return }
        condition.lock()
        while others.contains(where: { states[$0] == .inFlight }) {
            if cancellation.isCancelled {
                condition.unlock()
                throw ArchiveError.cancelled
            }
            // This subscriber must be able to leave without stopping the
            // owner of the shared bytes or waiting for that owner's tool.
            _ = condition.wait(until: Date().addingTimeInterval(0.05))
        }
        let leftover = others.filter { (states[$0] ?? .absent) == .absent }
        condition.unlock()
        try cancellation.checkCancellation()
        // The other batch did not settle them — refused for space, cancelled —
        // so this caller tries once itself and sees the real outcome, rather
        // than listing a folder that was never filled.
        if retryingOthers, !leftover.isEmpty {
            try materialize(plan.restricted(to: Set(leftover)), cancellation: cancellation, retryingOthers: false)
        }
    }

    private func run(_ plan: ArchiveTree.BatchPlan,
                     cancellation: ArchiveCancellation) throws -> [String: State] {
        try checkSource()
        return try FileOperations.withStagingDirectory(in: storageURL, named: ".tursora-stage-") {
            try run(plan, in: $0, cancellation: cancellation)
        }
    }

    private func run(_ plan: ArchiveTree.BatchPlan, in staging: URL,
                     cancellation: ArchiveCancellation) throws -> [String: State] {
        var outcome: [String: State] = [:]
        var confirmed = Set<String>()
        for request in tree.toolRequests(for: plan) {
            let verdict = try perform(request, into: staging, cancellation: cancellation)
            confirmed.formUnion(verdict.extracted.intersection(request.brings))
            for (path, reason) in verdict.failed where request.brings.contains(path) {
                outcome[path] = .failed(reason)
                confirmed.remove(path)
            }
            if !verdict.unrecognized.isEmpty {
                RunMode.log("NOTE materialize: unplaced tool lines \(verdict.unrecognized.prefix(3))")
            }
        }

        // Publish only what the log confirmed, one exclusive rename each.
        // Both spellings go through realpath: no-follow refuses a link in
        // *either* path, and staging sits under `$TMPDIR`, which is under
        // `/var` — itself a symbolic link.
        let stagingRealPath = staging.path.realPath ?? staging.path
        var openedFolders = Set<String>()
        for path in confirmed.sorted() {
            try cancellation.checkCancellation()
            outcome[path] = publish(path, fromStaging: stagingRealPath, openedFolders: &openedFolders)
        }
        return outcome
    }

    /// One run of bsdtar, and what its log says about each member.
    private func perform(_ request: ArchiveToolRequest, into output: URL, cancellation: ArchiveCancellation) throws -> ArchiveToolVerdict {
        var list: URL?
        defer { if let list { try? FileManager.default.removeItem(at: list) } }
        if !request.members.isEmpty {
            let file = storageURL.appendingPathComponent(".tursora-members-\(UUID().uuidString)")
            list = file
            try ArchiveTool.writeMemberList(request.members, to: file)
        }
        let result = try runner(ArchiveTool.extractionArguments(source: source, output: output, noRecursion: request.noRecursion,
                                                                memberList: list, excludes: request.excludes,
                                                                includes: request.includes), storageURL, cancellation)
        try cancellation.checkCancellation()
        let verdict = ArchiveToolVerdict.attribute(log: result.log, members: request.announces, packages: request.packages)
        if let failure = verdict.sourceFailure { throw ArchiveError.sourceUnreadable(failure) }
        return verdict
    }

    /// Quarantine, then one `renamex_np(RENAME_EXCL | RENAME_NOFOLLOW_ANY)` on
    /// `realpath` spellings. No-follow is what stops a staged file being
    /// published through a symbolic link into somewhere outside the root —
    /// extracting into empty staging bypassed bsdtar's own check (measured).
    private func publish(_ path: String, fromStaging stagingRealPath: String, openedFolders: inout Set<String>) -> State {
        guard tree.isReachable(path) else { return .failed("It sits under a link or inside a package.") }
        Self.openFolders(above: path, in: stagingRealPath, opened: &openedFolders)
        let staged = URL(fileURLWithPath: stagingRealPath).appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: staged.path) else { return .absent }
        do { try FileOperations.settleExtractedItem(staged, quarantine: quarantine) }
        catch where quarantine != nil {
            // An app from a downloaded archive that cannot carry the
            // quarantine is not published at all.
            return .failed("Its download quarantine could not be applied.")
        } catch {}
        // Not through a URL, which would respell an accented name.
        let destination = rootRealPath + "/" + path
        do {
            try FileOperations.movingStagedItem(staged) {
                guard renamex_np(staged.path, destination, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 else {
                    throw posixError(staged)
                }
                return URL(fileURLWithPath: destination)
            }
            return .published
        } catch POSIXError.EEXIST {
            return .published       // another batch got there first
        } catch POSIXError.ELOOP {
            return .failed("It would be written through a symbolic link.")
        } catch { return .absent }
    }

    /// A folder selection leaves staged folders with the modes and access
    /// control lists the archive records, and nothing can be moved out of a
    /// read-only one, or one that denies it. They are scaffolding here: the
    /// folder shown is the skeleton's own. Stops at anything but a real folder,
    /// so nothing is changed through a link.
    private static func openFolders(above path: String, in staging: String, opened: inout Set<String>) {
        var folder = staging
        for component in path.split(separator: "/").dropLast() {
            folder += "/" + component
            guard !opened.contains(folder) else { continue }
            try? FileOperations.clearAccessControlList(URL(fileURLWithPath: folder))
            var value = stat()
            guard lstat(folder, &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { return }
            if value.st_mode & S_IRWXU != S_IRWXU { chmod(folder, S_IRWXU) }
            opened.insert(folder)
        }
    }

    // MARK: - Transient extraction

    struct TransientExtraction {
        /// Holds the extracted members under their paths. The caller removes it.
        let directory: URL
        let extracted: Set<String>
        /// A member bsdtar named in an error, with its reason.
        let failed: [String: String]
    }

    /// Extracts files into a fresh directory beside the root, to be read once
    /// — for a thumbnail — and removed, never published: thumbnails for a
    /// folder of photos must not leave the folder's bytes behind (D100). Only
    /// what the log confirms counts as extracted. Registered like any batch,
    /// so closing the session stops it and waits for it.
    func extractTransient(_ members: [ArchiveMemberSpelling]) throws -> TransientExtraction {
        let cancellation = ArchiveCancellation()
        return try registered(cancellation) {
            try checkSource()
            let bytes = members.reduce(Int64(0)) { $0 + (tree.node(at: $1.path)?.uncompressedSize ?? 0) }
            if let refusal = spaceCheck(bytes, storageURL) { throw refusal }
            let directory = storageURL.appendingPathComponent(".tursora-thumbs-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            do {
                let verdict = try perform(.naming(members), into: directory, cancellation: cancellation)
                return TransientExtraction(directory: directory, extracted: verdict.extracted.subtracting(verdict.failed.keys),
                                           failed: verdict.failed)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
    }

    // MARK: - Lifecycle

    /// Stop accepting batches and ask every running child to stop. Returns
    /// whether anything was in flight, so the caller knows whether to wait.
    @discardableResult
    func shutDown() -> Bool {
        let running = condition.withLock {
            closed = true
            return Array(activeRuns.values)
        }
        running.forEach { $0.cancel() }
        return !running.isEmpty
    }

    func waitForDrain(timeout: TimeInterval) -> Bool {
        drain.wait(timeout: .now() + timeout) == .success
    }

    /// The last resort before storage a child may be writing into is removed.
    func killActiveRuns() {
        condition.withLock { Array(activeRuns.values) }.forEach { $0.kill() }
    }

    private func checkSource() throws {
        guard let sourceIdentity else { return }
        guard SourceIdentity(of: source) == sourceIdentity else {
            condition.withLock { changedSource = true }
            throw ArchiveError.sourceChanged
        }
    }

    // MARK: - Helpers

    /// Staging happens in the user's own temporary directory, so a large
    /// archive can fill the volume the whole system is running from. The
    /// listing gives the uncompressed total for the price of one central
    /// directory read (measured at 0.05 s for 4 000 entries, against 0.57 s to
    /// extract the same archive), so the cost of asking is small enough to
    /// always ask.
    static func spaceRefusal(forExtracting bytes: Int64, into directory: URL) -> ArchiveError? {
        guard bytes > 0 else { return nil }
        // Capacity goes through FileManager rather than URL.resourceValues,
        // which caches for the run-loop pass (AGENTS.md rule 5).
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path),
              let free = (attributes[.systemFreeSize] as? NSNumber)?.int64Value else { return nil }
        // `Double(Int64.max)` is 2^63, one past the largest Int64.
        let wanted = Double(bytes) * 1.15
        let needed = wanted < Double(Int64.max) ? Int64(wanted) : .max
        return needed > free ? .insufficientSpace(needed: needed, available: free) : nil
    }
}
