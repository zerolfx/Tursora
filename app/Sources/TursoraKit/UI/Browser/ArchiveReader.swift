import AppKit

/// Brings bytes out of a ZIP for one pane: opening, copying, previewing and
/// fetching ahead. Closing the pane cancels what it asked for; navigating does
/// not, so an Open already asked for still happens. A transfer owns its own
/// extraction, and external export completeness lives in ArchiveExport.
final class ArchiveReader {
    private unowned let pane: BrowserViewController
    private var requests: [UUID: ArchiveCancellation] = [:]
    /// The background fetch of the ZIP folder on screen.
    private var prefetchRequest: ArchiveCancellation?
    /// Opens asked for in this main-queue pass, sent as one request.
    private var pendingOpens: [URL] = []
    private var opensInFlight = Set<URL>()
    var opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    init(pane: BrowserViewController) { self.pane = pane }
    deinit { cancelAll() }

    var isReading: Bool { !requests.isEmpty }
    var isPrefetching: Bool { prefetchRequest != nil }

    func cancelAll() {
        cancelPrefetch()
        let running = requests.values
        requests.removeAll()
        pendingOpens.removeAll()
        opensInFlight.removeAll()
        running.forEach { $0.cancel() }
    }

    // MARK: - Hand-off

    /// Whether `url` is an entry of a mounted ZIP rather than the ZIP itself or an ordinary file.
    static func isEntry(_ url: URL) -> Bool {
        guard let session = ArchiveWorkspace.shared.locate(url).mounted?.session else { return false }
        return !url.resolvingSymlinksInPath().isSameItem(as: session.archiveURL.resolvingSymlinksInPath())
    }

    /// A file handed to something Tursora cannot watch — another application,
    /// Finder pasting it, the Quick Look panel — goes as a copy outside the
    /// ZIP's private copy, which is let go once no pane shows the ZIP (D103).
    func handOff(_ url: URL) -> URL? {
        guard Self.isEntry(url) else { return url }
        return ArchiveHandoffStore.shared.handOff(url, logical: ArchiveWorkspace.shared.logicalURL(for: url))
    }

    /// The copies that could be made; a shortfall is reported in the pane.
    func handOffAll(_ urls: [URL]) -> [URL] {
        let handed = urls.compactMap(handOff)
        if handed.count < urls.count {
            pane.notices.show(ArchiveError.notExtracted("A copy for another application could not be made."))
        }
        return handed
    }

    // MARK: - Reading

    /// Opens an entry in its application. Opens asked for in one main-queue
    /// pass go out as one request, so three selected files cost one run of the
    /// archive tool, and an entry already on its way is not asked for twice (D98).
    func open(_ item: FileItem) {
        if let copy = item.publishedContentURL { openAll([copy]); return }
        let location = item.url
        guard !opensInFlight.contains(location), !pendingOpens.contains(location) else { return }
        pendingOpens.append(location)
        guard pendingOpens.count == 1 else { return }
        DispatchQueue.main.async { [weak self] in self?.sendPendingOpens() }
    }

    private func sendPendingOpens() {
        let batch = pendingOpens
        pendingOpens.removeAll()
        guard !batch.isEmpty else { return }
        opensInFlight.formUnion(batch)
        read(batch, title: title(batch.map(\.lastPathComponent)),
             finally: { [weak self] in self?.opensInFlight.subtract(batch) }) { [weak self] in self?.openAll($0) }
    }

    private func openAll(_ urls: [URL]) {
        for url in handOffAll(urls) where !opener(url) {
            pane.notices.show(ArchiveError.unavailableItem)
        }
    }

    /// Runs `body` with the readable URLs of the items that can be read.
    /// Anything outside an archive, or already extracted, is handed over at
    /// once, in this turn; otherwise the entries are extracted first.
    func withPublishedURLs(_ items: [FileItem], _ body: @escaping ([URL]) -> Void) {
        let readable = items.filter(\.canAccess)
        let ready = readable.map(\.publishedContentURL)
        guard ready.contains(nil) else { body(ready.compactMap { $0 }); return }
        read(readable.map(\.url), title: title(readable.map(\.name)), completion: body)
    }

    /// Fetches the small files of the ZIP folder now on screen, in the
    /// background, so opening, previewing or copying one of them rarely waits.
    func prefetch(_ folder: URL) {
        cancelPrefetch()
        prefetchRequest = ArchiveWorkspace.shared.prefetch(folder)
    }

    func cancelPrefetch() {
        prefetchRequest?.cancel()
        prefetchRequest = nil
    }

    /// Extracts entries of a mounted archive off the main thread, with the
    /// pane busy meanwhile and, for a request estimated at more than a second
    /// or 128 MiB, a row in File Operations that can cancel it. `completion`
    /// runs on the main thread unless the request was cancelled; a failure is
    /// reported in the pane, and `finally` runs either way.
    private func read(_ locations: [URL], title: String, finally: (() -> Void)? = nil,
                      completion: @escaping ([URL]) -> Void) {
        let workspace = ArchiveWorkspace.shared
        var row: TransferTask?
        if workspace.estimate(for: locations).warrantsProgressRow, let archive = workspace.locate(locations[0]).archiveURL {
            let task = TransferTask(sources: locations, destination: archive, kind: .extract)
            task.setPhase(.running, detail: "Reading from “\(archive.lastPathComponent)”…")
            TransferTasksWindowController.shared.track(task, ownerWindow: pane.view.window, title: title,
                                                       destinationDescription: "From “\(archive.lastPathComponent)”")
            row = task
        }
        let id = UUID()
        pane.statusBar.beginBusy()
        let token = workspace.materialize(locations) { [weak self] result in
            var summary = FileOperations.TransferResult()
            if case .failure(ArchiveError.cancelled) = result { summary.cancelled = true }
            if case .failure(let error) = result, !summary.cancelled { summary.failures = [.init(url: locations[0], error: error)] }
            if case .success(let brought) = result { summary.failures = brought.failures }
            row?.finished(summary)
            finally?()
            guard let self else { return }
            self.pane.statusBar.endBusy()
            self.requests[id] = nil
            if case .success(let brought) = result { completion(brought.urls) }
            if let failure = summary.failures.first { self.pane.notices.show(failure.error) }
        }
        requests[id] = token
        row?.onCancel { token.cancel() }
    }

    /// "Reading “notes.txt” from “A.zip”", or a count for several.
    private func title(_ names: [String]) -> String {
        let what = names.count == 1 ? "“\(names[0])”" : "\(names.count) items"
        return "Reading \(what)" + (pane.archiveSourceURL.map { " from “\($0.lastPathComponent)”" } ?? "")
    }
}
