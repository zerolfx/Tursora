import AppKit

/// Where a pane is and where it is going: its history, and the wait for a ZIP
/// to be mounted before a location in it can be shown.
final class PaneNavigator {
    private struct Opening {
        let archive: URL, target: URL
        /// The history entry still on screen, when the cursor has already moved
        /// to `target`. Every way out but success puts the cursor back.
        let returningTo: Int?
        let subscription: ArchivePreparationSubscription
    }

    private enum Phase {
        case settled
        case opening(Opening)
        /// `remounts`: Retry opens the ZIP whatever the ZIP-browsing preference.
        case failed(archive: URL, target: URL, remounts: Bool)
    }

    /// What a closed tab does if it is reopened.
    private enum Suspension {
        /// Goes where it was still on its way to.
        case navigate(URL)
        /// Shows its ZIP location again, mounted again if it was let go.
        case show(URL)
    }

    // Locations are logical here, in the history and in the rows: a path in a
    // ZIP leads through the ZIP itself, never through our private copy of it.
    // `navigate(to:)` and `arrive(at:)` make them so; readers need not.
    let history = NavigationHistory()
    private(set) var currentURL: URL?
    /// Where the pane is, or was last asked to go: what names it before
    /// anything has been listed. File actions use `currentURL`.
    private(set) var requestedURL: URL

    unowned var pane: BrowserViewController!
    private var phase = Phase.settled { didSet { pane.restorer.redrawing { pane.syncFileView() } } }
    private var suspension: Suspension?
    /// Voids a delivery that was overtaken; 0 until the pane first goes anywhere.
    private var generation = 0
    private var workspace: ArchiveWorkspace { .shared }

    init(initialURL: URL) {
        requestedURL = ArchiveWorkspace.shared.logicalURL(for: initialURL)
    }
    deinit { opening?.subscription.cancel() }

    private var opening: Opening? {
        if case .opening(let opening) = phase { return opening }
        return nil
    }
    var isOpeningArchive: Bool { opening != nil }
    /// The location that could not be opened, while the pane says so.
    var failedURL: URL? {
        if case .failed(_, let target, _) = phase { return target }
        return nil
    }

    // MARK: - Going somewhere

    func startIfIdle() {
        if generation == 0 { navigate(to: requestedURL) }
    }

    /// `remounting` opens a ZIP whatever the ZIP-browsing preference: for a
    /// location that was browsable when it was recorded (D103).
    func navigate(to url: URL, remounting: Bool = false) {
        pane.restorer.forgetSnapshot()
        // The history cursor is back on the entry on screen before its view
        // state is saved and the new location is pushed after it.
        endOpening()
        pane.saveViewState()
        pane.leaveSearchContext()
        clearNotice()
        suspension = nil
        let logical = workspace.logicalURL(for: url)
        requestedURL = logical
        generation += 1
        pane.restorer.forgetRequest()
        pane.newItemRenamer.cancel()
        pane.onWorkspaceSessionChanged?()
        switch workspace.locate(logical) {
        case .mounted:
            enter(logical)
        case .unmounted(let archive) where AppPreferences.shared.experimentalZIPBrowsingEnabled || remounting:
            open(archive, target: logical)
        case .outside, .unmounted:
            history.push(logical)
            arrive(at: logical)
        }
    }

    /// Shows a location inside a mounted ZIP. From history (`slot` set) nothing
    /// is added to the history.
    private func enter(_ requested: URL, returningTo slot: Int? = nil) {
        let logical = workspace.logicalURL(for: requested)
        do {
            _ = try workspace.physicalURL(for: logical)
            // Judged from the table of contents: entering a folder never
            // extracts anything here, on the main thread.
            guard workspace.locate(logical).mounted?.isNavigableFolder == true else { throw ArchiveError.notDirectory }
            if slot == nil { history.push(logical) }
            arrive(at: logical)
        } catch {
            if let slot { history.go(to: slot) }
            fail(error, archive: workspace.locate(logical).archiveURL ?? logical, target: logical, remounts: false)
        }
    }

    /// Lists `location`: the pane is there now. One from history can lead into
    /// its ZIP by another path than the one it has been mounted under since.
    func arrive(at location: URL) {
        let url = workspace.logicalURL(for: location)
        pane.leaveSearchContext()
        generation += 1
        endOpening()
        clearNotice()
        suspension = nil
        let previous = currentURL
        currentURL = url
        requestedURL = url
        // Before the listing starts: a ZIP on screen is never let go (D103).
        workspace.setDisplayed(url, by: ObjectIdentifier(pane))
        pane.list(url, after: previous)
    }

    /// A search takes over the pane; it cannot start while a ZIP is opened.
    func searchWillStart() {
        generation += 1
        clearNotice()
    }

    private func isShowing(_ location: URL) -> Bool {
        location.isSameItem(as: currentURL)
    }

    // MARK: - Opening a ZIP

    private func open(_ archive: URL, target: URL, returningTo slot: Int? = nil) {
        let generation = generation
        let subscription = workspace.prepare(archive: archive) { [weak self] result in
            if let self, self.generation == generation { self.finishOpening(result) }
        }
        phase = .opening(Opening(archive: archive, target: target, returningTo: slot, subscription: subscription))
        pane.statusBar.beginBusy()
        pane.notices.archive.showOpening(archive)
        pane.notices.show(pane.notices.archive)
        pane.updateStatus()
    }

    private func finishOpening(_ result: Result<ArchiveBrowsingSession, Error>) {
        guard let opening else { return }
        switch result {
        case .success:
            endOpening(restoringCursor: false)
            enter(opening.target, returningTo: opening.returningTo)
        case .failure(let error):
            endOpening()
            let remounts = opening.returningTo != nil
            // The location on screen could not be mounted again — a reopened
            // tab whose ZIP is gone: its rows belong to a closed session, so
            // list it afresh, which says what is wrong.
            if remounts, isShowing(opening.target) { arrive(at: opening.target) }
            else { fail(error, archive: opening.archive, target: opening.target, remounts: remounts) }
        }
    }

    private func endOpening(restoringCursor: Bool = true) {
        guard let opening else { return }
        opening.subscription.cancel()
        if restoringCursor, let slot = opening.returningTo { history.go(to: slot) }
        pane.statusBar.endBusy()
        phase = .settled
    }

    /// The listing on screen stays, and is what a saved session returns to.
    /// With none (at startup) the requested ZIP is kept, to be tried again.
    private func fail(_ error: Error, archive: URL, target: URL, remounts: Bool) {
        if let currentURL { requestedURL = currentURL }
        phase = .failed(archive: archive, target: target, remounts: remounts)
        pane.notices.archive.showFailure(archive, error: error)
        pane.notices.show(pane.notices.archive)
        pane.updateStatus()
        pane.onWorkspaceSessionChanged?()
    }

    private func clearNotice() {
        if case .failed = phase { phase = .settled }
        pane.notices.clearNotice()
    }

    func cancelOpening() {
        guard let opening else { return }
        generation += 1
        endOpening()
        clearNotice()
        if opening.returningTo != nil, isShowing(opening.target) {
            // The rows on screen belong to a session let go: list afresh.
            arrive(at: opening.target)
        } else if let currentURL {
            requestedURL = currentURL
            pane.onWorkspaceSessionChanged?()
            pane.updateStatus()
        } else {
            navigate(to: opening.archive.deletingLastPathComponent())
        }
        pane.view.window?.makeFirstResponder(pane.focusView)
    }

    func retry() {
        if case .failed(_, let target, let remounts) = phase { navigate(to: target, remounting: remounts) }
    }

    func openEnclosingFolder() {
        if case .failed(let archive, _, _) = phase { navigate(to: archive.deletingLastPathComponent()) }
    }

    /// What Reload means here when it is not to list the same rows again.
    func reload() -> Bool {
        switch phase {
        case .failed: retry()
        case .opening: break
        case .settled:
            // The ZIP on screen was let go (a reopened tab whose remount
            // failed): Reload mounts it again.
            guard let currentURL, case .unmounted = workspace.locate(currentURL) else { return false }
            showRecorded(currentURL, returningTo: history.index)
        }
        return true
    }

    // MARK: - History

    var canGoBack: Bool { isOpeningArchive || pane.isSearching || history.canGoBack }

    func goBack() {
        if isOpeningArchive { cancelOpening() }
        else if pane.isSearching { pane.closeSearch() }
        else { moveInHistory { $0.goBack() } }
    }
    func goForward() { moveInHistory { $0.goForward() } }
    func go(toHistorySlot slot: Int) { moveInHistory { $0.go(to: slot) } }

    private func moveInHistory(_ move: (NavigationHistory) -> URL?) {
        // The move starts from the entry actually on screen.
        cancelOpening()
        pane.saveViewState()
        let slot = history.index
        if let url = move(history) { showRecorded(url, returningTo: slot) }
    }

    /// A location from history, or the one a reopened tab shows. Inside a ZIP
    /// whose private copy was let go (D103), it is mounted again first —
    /// whatever the ZIP-browsing preference, since it was browsable when it
    /// was recorded — and shown without adding to history.
    private func showRecorded(_ url: URL, returningTo slot: Int) {
        pane.restorer.forgetSnapshot()
        // Left by a navigation whose listing never arrived.
        pane.restorer.forgetRequest()
        guard case .unmounted(let archive) = workspace.locate(url) else { arrive(at: url); return }
        clearNotice()
        suspension = nil
        generation += 1
        open(archive, target: url, returningTo: slot)
    }

    // MARK: - Up

    private var upOrigin: URL? {
        if let currentURL { return currentURL }
        if case .failed(let archive, _, _) = phase { return archive }
        return opening?.archive
    }
    var canGoUp: Bool { upOrigin.map { $0.path != "/" } ?? false }

    func goUp() {
        guard let origin = upOrigin, canGoUp else { return }
        let parent = origin.deletingLastPathComponent()
        navigate(to: parent)
        // Coming up out of a folder, the folder we left is the natural selection.
        pane.restorer.selectWhenListed([origin], in: parent)
    }

    // MARK: - Closed tabs

    /// Closed tabs keep their panes for Reopen Closed Tab. Stop the worker now,
    /// and go on to the requested location only if the tab is reopened.
    func suspend() {
        if let opening, opening.returningTo == nil { suspension = .navigate(opening.target) }
        else if generation == 0 { suspension = .navigate(requestedURL) }
        else if case .navigate = suspension {}
        // A remount from history is dropped with its cursor put back: the tab
        // reopens on the location it was showing.
        else if pane.isBrowsingArchive || isOpeningArchive { suspension = currentURL.map(Suspension.show) }
        else { suspension = nil }
        generation += 1
        endOpening()
        if case .navigate = suspension { clearNotice() }
        // A closed tab no longer shows its ZIP, so the ZIP may be let go;
        // reopening mounts it again (D103).
        workspace.setDisplayed(nil, by: ObjectIdentifier(pane))
    }

    func resume() {
        switch suspension {
        case .navigate(let url): navigate(to: url)
        case .show(let url):
            suspension = nil
            // Its ZIP still mounted: the tab is simply shown again, selection
            // and scroll intact. Let go meanwhile: mounted again and listed —
            // or, if the ZIP has moved since, listed as missing rather than
            // left showing a closed session's rows.
            if workspace.locate(url).isMounted { workspace.setDisplayed(url, by: ObjectIdentifier(pane)) }
            else { showRecorded(url, returningTo: history.index) }
        case nil: break
        }
    }
}
