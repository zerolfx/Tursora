import Foundation

/// Holds a ZIP's private copy while work reads from it (D103).
final class ArchiveSessionLease: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    init(_ action: @escaping () -> Void) { self.action = action }
    func release() {
        let action = lock.withLock { () -> (() -> Void)? in
            defer { self.action = nil }
            return self.action
        }
        action?()
    }
    deinit { release() }
}

/// A pane cancels its own request without cancelling another pane's request
/// for the same ZIP. Cancellation suppresses even an already queued delivery.
final class ArchivePreparationSubscription {
    typealias Completion = (Result<ArchiveBrowsingSession, Error>) -> Void
    private enum State {
        case waiting(Completion, onCancel: (() -> Void)?)
        case delivered
        case cancelled
    }
    private let lock = NSLock()
    private var state: State

    init(_ completion: @escaping Completion) { state = .waiting(completion, onCancel: nil) }

    func cancel() {
        let action = lock.withLock { () -> (() -> Void)? in
            guard case .waiting(_, let onCancel) = state else { return nil }
            state = .cancelled
            return onCancel
        }
        action?()
    }

    /// Runs `action` if the subscription is cancelled, at once if it already was.
    func onCancel(_ action: @escaping () -> Void) {
        let isCancelled = lock.withLock { () -> Bool in
            if case .waiting(let completion, _) = state { state = .waiting(completion, onCancel: action) }
            if case .cancelled = state { return true }
            return false
        }
        if isCancelled { action() }
    }

    func deliver(_ result: Result<ArchiveBrowsingSession, Error>) {
        let completion = lock.withLock { () -> Completion? in
            guard case .waiting(let completion, _) = state else { return nil }
            state = .delivered
            return completion
        }
        completion?(result)
    }
}

/// Keeps read-only snapshots alive while navigation uses paths under the
/// original ZIP. The registry is safe to query from directory-loading queues.
/// One lock guards all of it; callbacks, cancellations and the closing of a
/// session run outside it.
final class ArchiveWorkspace {
    typealias Preparer = (URL, URL, @escaping (Result<ArchiveBrowsingSession, Error>) -> Void) -> ArchiveCancellation
    static let shared = ArchiveWorkspace()
    private let lock = NSLock()
    private var sessions: [URL: ArchiveBrowsingSession] = [:]
    /// One mount, shared by everyone who asks for its ZIP meanwhile.
    private final class Job {
        let archive: URL
        var waiters: [ArchivePreparationSubscription] = []
        var cancellation: ArchiveCancellation?
        var finished = false
        init(archive: URL) { self.archive = archive }
    }
    /// The job each ZIP is waited for through. One that is no longer here was
    /// cancelled, and its result is discarded.
    private var pending: [URL: Job] = [:]
    /// Every job whose worker is still running, cancelled ones included.
    private var inFlight: [ObjectIdentifier: Job] = [:]
    private var shutdownCompletions: [() -> Void] = []
    /// Sessions out of the registry that are still stopping their children.
    /// Quitting waits for these as well as for preparations (D96).
    private var pendingDrains = 0
    /// Each pane's ZIP, by pane (D103).
    private var displayers: [ObjectIdentifier: URL] = [:]
    /// Work holding each ZIP's private copy.
    private var leases: [URL: Int] = [:]
    /// Main thread only.
    private var evictionTimers: [URL: DispatchWorkItem] = [:]
    private let preparer: Preparer
    private var closed = false
    private var prefetching: Bool
    /// Whether a folder a pane is showing has its small files fetched in the
    /// background, within `ArchivePrefetch`'s limits. Off only in the suite,
    /// to prove that a listing needs no extraction at all (D102).
    var prefetchesFolders: Bool {
        get { lock.withLock { prefetching } }
        set { lock.withLock { prefetching = newValue } }
    }

    init(prefetchesFolders: Bool = true, preparer: @escaping Preparer = { source, logical, completion in
        ArchiveBrowsingSession.prepare(archive: source, logicalArchiveURL: logical, completion: completion)
    }) {
        prefetching = prefetchesFolders
        self.preparer = preparer
    }

    // MARK: - Locations

    /// What a location is: outside every ZIP, in one nobody has opened, or in
    /// a mounted one. A mounted snapshot remains usable even if its source was
    /// moved.
    func locate(_ location: URL) -> ArchiveLocation {
        if let mounted = mounted(location) { return .mounted(mounted) }
        return ArchiveLocation.archiveFile(above: location).map { .unmounted(archive: $0) } ?? .outside
    }

    private func mounted(_ location: URL) -> ArchiveLocation.Mounted? {
        ArchiveLocation.Mounted(location, in: lock.withLock { sessions.filter { !$0.value.isClosed } })
    }

    /// Where a location is shown to be: under the ZIP's own path, for one in a
    /// session's storage.
    func logicalURL(for url: URL) -> URL { mounted(url)?.logicalURL ?? url }

    /// The physical URL a location stands for, contained and validated, and
    /// without bringing any bytes: inside a mounted archive, where its bytes
    /// are or will be; anywhere else, the location itself.
    func physicalURL(for location: URL) throws -> URL {
        guard !lock.withLock({ closed }) else { throw ArchiveError.closed }
        switch locate(location) {
        case .mounted(let mounted): return try mounted.session.validatedURL(mounted.physical)
        case .unmounted(let archive) where !archive.isSameItem(as: location):
            throw ArchiveError.unavailableItem
        case .unmounted, .outside: return location.standardizedFileURL
        }
    }

    /// How the registry names a ZIP.
    private func key(for archive: URL) -> URL {
        URL(fileURLWithPath: logicalURL(for: archive).itemPath, isDirectory: false)
    }

    /// The registry key for a location: the ZIP it is inside.
    private func key(containing location: URL) -> URL? {
        switch locate(location) {
        case .outside: return nil
        case .unmounted(let archive): return key(for: archive)
        case .mounted(let mounted): return mounted.archive
        }
    }

    // MARK: - Mounting

    @discardableResult
    func prepare(archive: URL, completion: @escaping ArchivePreparationSubscription.Completion) -> ArchivePreparationSubscription {
        let archive = key(for: archive)
        let subscription = ArchivePreparationSubscription(completion)
        enum Found { case closed, mounted(ArchiveBrowsingSession), job(Job, isNew: Bool) }
        let found = lock.withLock { () -> Found in
            guard !closed else { return .closed }
            // The archive was replaced after mount: retire that session and
            // mount the archive again below.
            if sessions[archive]?.materializer.sourceChanged == true, let replaced = withdraw(archive) { retire(replaced) }
            if let existing = sessions[archive], !existing.isClosed { return .mounted(existing) }
            let shared = pending[archive]
            let job = shared ?? Job(archive: archive)
            job.waiters.append(subscription)
            pending[archive] = job
            inFlight[ObjectIdentifier(job)] = job
            return .job(job, isNew: shared == nil)
        }
        switch found {
        case .closed:
            DispatchQueue.main.async { subscription.deliver(.failure(ArchiveError.closed)) }
        case .mounted(let session):
            DispatchQueue.main.async { [self] in deliver(.success(session), to: [subscription]) }
        case .job(let job, let isNew):
            subscription.onCancel { [weak self, weak job, weak subscription] in
                guard let self, let job, let subscription else { return }
                self.remove(subscription, from: job)
            }
            if isNew { start(job) }
        }
        return subscription
    }

    private func start(_ job: Job) {
        // A nested ZIP can itself live in an already prepared snapshot; it is
        // read only once its bytes are there, never extracted from here, which
        // is the main thread.
        let source: URL
        do {
            if let mounted = mounted(job.archive) {
                guard let published = mounted.publishedURL else { throw ArchiveError.unavailableItem }
                source = published
            } else {
                source = try physicalURL(for: job.archive)
            }
        } catch { finish(job, result: .failure(error)); return }
        let cancellation = preparer(source, job.archive) { [self] in finish(job, result: $0) }
        let isUnwanted = lock.withLock {
            job.cancellation = cancellation
            return pending[job.archive] !== job && !job.finished
        }
        if isUnwanted { cancellation.cancel() }
    }

    /// Includes cancelled workers until their child and private storage have
    /// finished cleanup, which makes cancellation observable without sleeps.
    func hasPendingPreparation(for archive: URL) -> Bool {
        let path = logicalURL(for: archive).itemPath
        return lock.withLock { inFlight.values.contains { $0.archive.path == path } }
    }

    /// The last one to leave stops the mount.
    private func remove(_ waiter: ArchivePreparationSubscription, from job: Job) {
        let cancellation = lock.withLock { () -> ArchiveCancellation? in
            guard pending[job.archive] === job else { return nil }
            job.waiters.removeAll { $0 === waiter }
            guard job.waiters.isEmpty else { return nil }
            pending[job.archive] = nil
            return job.cancellation
        }
        cancellation?.cancel()
    }

    private func finish(_ job: Job, result: Result<ArchiveBrowsingSession, Error>) {
        let isFirst = lock.withLock {
            defer { job.finished = true }
            return !job.finished
        }
        guard isFirst else { return }
        // Keep the subscriptions pending until the main-thread delivery. A
        // final cancellation after extraction but before this turn still owns
        // the new snapshot and must discard it instead of leaving it cached.
        DispatchQueue.main.async { [self] in settle(job, result: result) }
    }

    private func settle(_ job: Job, result: Result<ArchiveBrowsingSession, Error>) {
        let mounted = try? result.get()
        let waiters = lock.withLock { () -> [ArchivePreparationSubscription]? in
            guard pending[job.archive] === job else { return nil }
            pending[job.archive] = nil
            if let mounted { sessions[job.archive] = mounted }
            return job.waiters
        }
        // A cancelled old job can finish after a same-URL retry. Its private
        // result must be cleaned without touching the new pending job/session.
        guard let waiters else {
            if let mounted { mounted.close(onDrained: { [self] in complete(job) }) } else { complete(job) }
            return
        }
        complete(job)
        // A session nobody ends up showing is let go like any other (D103);
        // a pane given it below registers before the check runs.
        if mounted != nil { scheduleEviction(job.archive) }
        // Publish and deliver in the same main-thread turn, so a pane cannot
        // cancel between registration and receiving its prepared session.
        deliver(result, to: waiters)
    }

    private func deliver(_ result: Result<ArchiveBrowsingSession, Error>, to waiters: [ArchivePreparationSubscription]) {
        for waiter in waiters {
            waiter.deliver(lock.withLock { closed } ? .failure(ArchiveError.closed) : result)
        }
    }

    private func complete(_ job: Job) {
        lock.withLock { inFlight[ObjectIdentifier(job)] = nil }
        fireShutdownCompletionsIfSettled()
    }

    // MARK: - Letting a ZIP's private copy go (D103)

    /// When a ZIP nobody shows is let go: after a delay, so leaving and coming
    /// straight back keeps what was extracted, or only when the suite says.
    enum EvictionSchedule: Equatable {
        case after(TimeInterval)
        case manual
    }

    /// Main thread only.
    var evictionSchedule: EvictionSchedule = .after(60)

    /// What a pane shows, by pane: the ZIP a location is inside, or nothing.
    /// A ZIP some pane shows is never let go; the last pane leaving starts the
    /// delay. Main thread only. Takes the pane's identity, because a pane says
    /// that it shows nothing as it goes.
    func setDisplayed(_ location: URL?, by pane: ObjectIdentifier) {
        dispatchPrecondition(condition: .onQueue(.main))
        let archive = location.flatMap(key(containing:))
        let previous = lock.withLock {
            defer { displayers[pane] = archive }
            return displayers[pane]
        }
        if let previous, previous != archive { scheduleEviction(previous) }
    }

    /// Keeps a ZIP's private copy while work reads from it — a transfer
    /// copying out of it, an extraction whose result is about to be used, a
    /// promise not yet kept. Release it when done; releasing twice is
    /// harmless, and a lease released by nobody is released when it goes.
    func lease(_ locations: [URL]) -> ArchiveSessionLease {
        let archives = Set(locations.compactMap(key(containing:)))
        lock.withLock { archives.forEach { leases[$0, default: 0] += 1 } }
        return ArchiveSessionLease { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                for archive in archives {
                    let count = (self.leases[archive] ?? 1) - 1
                    self.leases[archive] = count > 0 ? count : nil
                }
            }
            DispatchQueue.main.async { archives.forEach(self.scheduleEviction) }
        }
    }

    /// Lets go now of every ZIP nobody shows or holds, whatever the delay.
    func runEvictionsForTesting() {
        lock.withLock { Array(sessions.keys) }.forEach(evictIfIdle)
    }

    func retentionForTesting(_ archive: URL) -> (displayers: Int, leases: Int) {
        guard let archive = key(containing: archive) else { return (0, 0) }
        return lock.withLock { (displayers.values.filter { $0 == archive }.count, leases[archive] ?? 0) }
    }

    private func scheduleEviction(_ archive: URL) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard case .after(let delay) = evictionSchedule else { return }
        evictionTimers[archive]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.evictionTimers[archive] = nil
            self?.evictIfIdle(archive)
        }
        evictionTimers[archive] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Everything is decided afresh when the delay ends: a pane may have
    /// come back, and the session under the key may be a newer one.
    private func evictIfIdle(_ archive: URL) {
        dispatchPrecondition(condition: .onQueue(.main))
        let idle = lock.withLock { () -> ArchiveBrowsingSession? in
            guard !closed, !displayers.values.contains(archive), leases[archive] == nil else { return nil }
            return withdraw(archive)
        }
        if let idle { retire(idle) }
    }

    /// Takes a session out of the registry, and counts it until `retire` has
    /// drained it. Call with the lock held.
    private func withdraw(_ archive: URL) -> ArchiveBrowsingSession? {
        guard let session = sessions.removeValue(forKey: archive) else { return nil }
        pendingDrains += 1
        return session
    }

    /// The one way a session leaves before quit: closed off the main thread —
    /// removing a large copy takes time — with quit waiting for it to drain.
    /// Only dispatches, so it is safe under the lock.
    private func retire(_ session: ArchiveBrowsingSession) {
        DispatchQueue.global(qos: .utility).async { [self] in
            session.close(onDrained: { [self] in DispatchQueue.main.async { [self] in drained() } })
        }
    }

    private func drained() {
        lock.withLock { pendingDrains -= 1 }
        fireShutdownCompletionsIfSettled()
    }

    // MARK: - Quitting

    /// Called at app exit. Late preparation callbacks discard their snapshots;
    /// test-owned registries can also close without affecting the shared one.
    func shutdownAll(completion: (() -> Void)? = nil) {
        precondition(Thread.isMainThread, "Archive workspace shutdown must run on the main thread")
        lock.lock()
        closed = true
        let retained = Array(sessions.values)
        sessions.removeAll()
        pendingDrains += retained.count
        let waiters = pending.values.flatMap(\.waiters)
        pending.removeAll()
        let cancellations = inFlight.values.compactMap(\.cancellation)
        if let completion { shutdownCompletions.append(completion) }
        lock.unlock()
        cancellations.forEach { $0.cancel() }
        evictionTimers.values.forEach { $0.cancel() }
        evictionTimers.removeAll()
        // Copies handed to other applications go at quit, as the ZIPs'
        // private copies always have (D103).
        if self === Self.shared { ArchiveHandoffStore.shared.removeAll() }
        // Waiters hear that the workspace closed before any quit completion
        // runs; queued first, so they are delivered first.
        DispatchQueue.main.async { waiters.forEach { $0.deliver(.failure(ArchiveError.closed)) } }
        // Each session stops its own children before its storage goes; a
        // session with nothing in flight reports drained at once.
        for session in retained { session.close(onDrained: { [self] in drained() }) }
        fireShutdownCompletionsIfSettled()
    }

    /// Quitting may proceed once no preparation is running and every closed
    /// session has stopped its children and removed its storage.
    private func fireShutdownCompletionsIfSettled() {
        let completions = lock.withLock { () -> [() -> Void] in
            guard closed, inFlight.isEmpty, pendingDrains == 0 else { return [] }
            defer { shutdownCompletions.removeAll() }
            return shutdownCompletions
        }
        if !completions.isEmpty { DispatchQueue.main.async { completions.forEach { $0() } } }
    }
}
