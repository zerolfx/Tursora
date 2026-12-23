import Foundation

/// What a request for an archive's bytes would cost, roughly.
struct ArchiveMaterializationEstimate {
    var bytes: Int64 = 0
    var seconds: Double = 0
    /// Past a second or 128 MiB a request earns a row in File Operations,
    /// with Cancel; anything smaller only shows the pane busy (D98).
    var warrantsProgressRow: Bool { seconds > 1 || bytes > 128 << 20 }
}

/// What a request for an archive's bytes brought.
struct ArchiveMaterializationResult {
    /// Each requested location now readable, as the physical URL to read it
    /// through, in the order requested.
    var urls: [URL] = []
    /// What could not be brought: a requested entry, or a member of a
    /// requested folder or package.
    var failures: [FileOperations.Failure] = []
}

/// The most a preview extracts without being asked: the preview column's
/// automatic preview, and Quick Look's next item (D99). An explicit
/// request — Open, Copy, Quick Look of the item on show — is limited only by
/// free space. A variable only so the suite can lower it rather than write a
/// 64 MiB fixture.
enum ArchivePreviewLimit {
    static var automaticBytes: Int64 = 64 << 20
}

/// When a folder's files are fetched before anything asks for them (D102).
/// Up to 1,000 files and 64 MiB, one tool run costs less than the
/// second or so of separate runs that opening two of them one by one would;
/// past that, it is the case per-entry extraction exists for. Never a
/// package, never over the network, and never more per archive than
/// min(1 GiB, 10% of free space). Pure, so the rules are checked directly.
enum ArchivePrefetch {
    static let maximumFiles = 1_000
    static let maximumBytes: Int64 = 64 << 20

    static func sessionBudget(freeSpace: Int64) -> Int64 { min(1 << 30, max(0, freeSpace) / 10) }

    static func allows(fileCount: Int, bytes: Int64, alreadyPrefetched: Int64, freeSpace: Int64,
                       sourceIsLocal: Bool) -> Bool {
        sourceIsLocal && fileCount > 0 && fileCount <= maximumFiles && bytes <= maximumBytes
            && alreadyPrefetched + bytes <= sessionBudget(freeSpace: freeSpace)
    }
}

/// Bringing entries' bytes to disk, for locations in any number of ZIPs. The
/// `ArchiveMaterializer` of each one does the work.
extension ArchiveWorkspace {
    /// Roughly what bringing these locations in would cost, from the measured
    /// model of the archive tool: a fixed cost per run that
    /// grows with the archive's entry count, plus the bytes written.
    func estimate(for locations: [URL]) -> ArchiveMaterializationEstimate {
        let entries = locations.compactMap { location in
            locate(location).mounted.flatMap { mounted in mounted.entryPath.map { (mounted.session, $0) } }
        }
        var estimate = ArchiveMaterializationEstimate()
        for (session, paths) in Self.grouped(entries) {
            let plan = session.plan(for: paths)
            estimate.bytes += plan.bytes
            estimate.seconds += Double(plan.runCount) * (0.01 + 3.3e-6 * Double(session.tree.count)) + Double(plan.bytes) / 450e6
        }
        return estimate
    }

    /// Brings every location's bytes to disk — a file, a package whole, a
    /// folder with everything below it — in one batch per archive, through
    /// each session's materializer. Blocks, so it never runs on the main
    /// thread. Returns each location's physical URL where it is now readable,
    /// and whatever could not be brought, down to a member of a folder.
    func materializeBlocking(_ locations: [URL],
                             cancellation: ArchiveCancellation = ArchiveCancellation()) throws -> ArchiveMaterializationResult {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let requests = try requests(for: locations)
        for (session, paths) in Self.grouped(requests.compactMap(\.entry)) {
            try cancellation.checkCancellation()
            guard !session.isClosed else { throw ArchiveError.closed }
            try session.materializer.materialize(session.plan(for: paths), cancellation: cancellation)
        }
        try cancellation.checkCancellation()
        let (result, failedMembers) = outcome(of: requests)
        // A failure is sticky and turns its row unavailable; tell the panes
        // showing its folder so they list it again.
        if !failedMembers.isEmpty {
            let folders = failedMembers.map { logicalURL(for: $0).deletingLastPathComponent() }
            DispatchQueue.main.async { DirectoryChanges.post(folders) }
        }
        return result
    }

    /// A settled result without extracting anything. A folder can be settled
    /// with failed descendants, so external exports still validate its errors
    /// instead of treating its published URL as proof that it is complete.
    func publishedResult(for locations: [URL]) throws -> ArchiveMaterializationResult? {
        guard locations.allSatisfy({ locate($0).mounted?.publishedURL != nil }) else { return nil }
        return outcome(of: try requests(for: locations)).result
    }

    /// `materializeBlocking` off the main thread, delivering on the main
    /// queue. Cancel through the returned token: the running child is stopped
    /// and nothing half-written is published.
    @discardableResult
    func materialize(_ locations: [URL],
                     completion: @escaping (Result<ArchiveMaterializationResult, Error>) -> Void) -> ArchiveCancellation {
        let cancellation = ArchiveCancellation()
        // Held until the completion has used what arrived — opened it, put
        // it on the pasteboard — so the copy is not let go in between (D103).
        let lease = lease(locations)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { try materializeBlocking(locations, cancellation: cancellation) }
            DispatchQueue.main.async {
                completion(cancellation.isCancelled ? .failure(ArchiveError.cancelled) : result)
                lease.release()
            }
        }
        return cancellation
    }

    /// Fetches a folder's own small files in the background, within
    /// `ArchivePrefetch`'s limits and never a package; nil when the folder
    /// does not qualify. The pane asks once its listing is shown, and cancels
    /// when it navigates away (D102).
    func prefetch(_ directory: URL, completion: (() -> Void)? = nil) -> ArchiveCancellation? {
        guard prefetchesFolders, let mounted = locate(directory).mounted, let path = mounted.entryPath else { return nil }
        let session = mounted.session
        let plan = session.tree.prefetchPlan(for: path, skipping: session.materializer.settledPaths)
        let free = ((try? FileManager.default.attributesOfFileSystem(forPath: session.storageURL.path))?[.systemFreeSize]
                    as? NSNumber)?.int64Value ?? 0
        guard ArchivePrefetch.allows(fileCount: plan.publishes.count, bytes: plan.bytes, alreadyPrefetched: session.prefetchedBytes,
                                     freeSpace: free, sourceIsLocal: session.sourceIsLocal) else { return nil }
        session.notePrefetch(plan.bytes)
        let cancellation = ArchiveCancellation()
        DispatchQueue.global(qos: .utility).async {
            try? session.materializer.materialize(plan, cancellation: cancellation)
            DispatchQueue.main.async { completion?() }
        }
        return cancellation
    }

    /// Forget the extraction failures in and below a folder, so the next
    /// request tries them again. For Reload.
    func forgetFailures(in location: URL) {
        guard let mounted = locate(location).mounted, let path = mounted.entryPath else { return }
        mounted.session.materializer.forgetFailures(under: path)
    }

    /// One location asked for, where its bytes are or will be.
    private struct Request {
        let physical: URL
        /// Nil outside a mounted ZIP, where there is nothing to bring.
        let session: ArchiveBrowsingSession?
        /// Nil when it leads nowhere in its ZIP.
        let path: String?
        var entry: (ArchiveBrowsingSession, String)? { session.flatMap { session in path.map { (session, $0) } } }
    }

    private func requests(for locations: [URL]) throws -> [Request] {
        try locations.map { location in
            let physical = try physicalURL(for: location), session = locate(location).mounted?.session
            return Request(physical: physical, session: session, path: session?.resolvedArchivePath(of: physical))
        }
    }

    /// Requests grouped per session, in first-seen order.
    static func grouped<Request>(_ requests: [(ArchiveBrowsingSession, Request)]) -> [(ArchiveBrowsingSession, [Request])] {
        var groups: [(session: ArchiveBrowsingSession, requests: [Request])] = []
        for (session, request) in requests {
            if let index = groups.firstIndex(where: { $0.session === session }) { groups[index].requests.append(request) }
            else { groups.append((session, [request])) }
        }
        return groups
    }

    /// What is readable now, and what is missing. `failedMembers` are the
    /// entries whose own extraction failed, which stays so until Reload.
    private func outcome(of requests: [Request]) -> (result: ArchiveMaterializationResult, failedMembers: [URL]) {
        var result = ArchiveMaterializationResult(), failedMembers: [URL] = []
        func fail(_ url: URL, _ shortfall: ArchiveBrowsingSession.Shortfall) {
            result.failures.append(.init(url: url, error: shortfall.error))
            if case .failed = shortfall { failedMembers.append(url) }
        }
        for request in requests {
            guard let session = request.session else { result.urls.append(request.physical); continue }
            guard let path = request.path else {
                result.failures.append(.init(url: request.physical, error: ArchiveError.outsideArchive))
                continue
            }
            if let shortfall = session.shortfall(of: path) { fail(request.physical, shortfall) }
            else { result.urls.append(request.physical) }
            // What a copy of this folder or package goes without.
            for (member, shortfall) in session.shortfalls(below: path) {
                fail(request.physical.appendingPathComponent(member), shortfall)
            }
        }
        return (result, failedMembers)
    }
}

extension ArchiveBrowsingSession {
    /// What brings these entries in, less what is already here or has failed.
    fileprivate func plan(for paths: [String]) -> ArchiveTree.BatchPlan {
        tree.batchPlan(for: paths, skipping: materializer.settledPaths)
    }

    /// Why an entry that was asked for is not readable.
    fileprivate enum Shortfall {
        case inert(ArchiveTree.InertReason)
        /// The tool named it in an error.
        case failed(String)
        case missing
        case unconfirmed

        var error: ArchiveError {
            switch self {
            case .inert(let reason): return .notExtracted(reason.explanation)
            case .failed(let reason): return .notExtracted(reason)
            case .missing: return .unavailableItem
            case .unconfirmed: return .notExtracted("Its extraction has not been confirmed.")
            }
        }
    }

    /// Why a file or package is not readable, or nil when it is. A folder is
    /// always there, whatever became of its contents.
    fileprivate func shortfall(of path: String) -> Shortfall? {
        guard let node = tree.node(at: path), !node.isDirectory || node.isPackage else { return nil }
        switch materializer.state(of: node.path) {
        case .published: return nil
        case .failed(let reason): return .failed(reason)
        case .absent, .inFlight: return node.inertReason.map { .inert($0) } ?? .missing
        }
    }

    /// What is missing below a folder or package, by path relative to it.
    fileprivate func shortfalls(below path: String) -> [(member: String, shortfall: Shortfall)] {
        guard tree.node(at: path)?.isDirectory ?? true else { return [] }
        let prefix = path.isEmpty ? 0 : path.count + 1
        return tree.descendants(of: path).compactMap { member in
            let relative = String(member.path.dropFirst(prefix))
            if let reason = member.inertReason { return (relative, .inert(reason)) }
            if case .failed(let reason) = materializer.state(of: member.path) { return (relative, .failed(reason)) }
            // A truncated/unrecognized tool log can leave a member
            // absent without an attributed error. That still makes a
            // folder incomplete; it must never look like a successful
            // external export merely because its skeleton exists.
            if !member.insidePackage, member.kind == .file || member.isPackage,
               tree.isReachable(member.path), materializer.state(of: member.path) != .published {
                return (relative, .unconfirmed)
            }
            return nil
        }
    }
}
