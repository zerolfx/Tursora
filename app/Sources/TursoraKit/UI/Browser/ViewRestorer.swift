import AppKit

/// Puts selection and scroll position back once the rows a pane waits for
/// arrive: its folder listed again, or its search run again. The rules, for
/// every view:
///
/// - The result of an operation waits here rather than in the completion of
///   one listing, so a refresh that takes that listing's place still shows it.
///   The wait ends when a listing has applied it, when the pane navigates, or
///   when the user selects something else.
/// - Otherwise the selection and the scroll position are read when the rows
///   arrive, so what the user did meanwhile stays.
/// - A search that runs again empties the rows first, so what was on screen
///   is kept here until the results are back. The user's next selection or
///   scroll replaces it. An offset among partly refilled rows is never kept.
final class ViewRestorer {
    private struct Request {
        /// Until an archive has been prepared, the pane still shows, and may
        /// refresh, another folder than the one it is navigating to.
        let folder: URL?
        /// nil once the user has selected something else.
        var selection: [URL]?
        /// The result of an operation is scrolled to. Any other selection may be
        /// off screen because the user scrolled away from it.
        var reveals: Bool
        /// nil once the user has scrolled.
        var position: ScrollPosition?
        /// How the pane itself last left the view. A difference is the user's
        /// doing. The rows' own URLs: `standardizedFileURL` answers differently
        /// once a file is gone, and an untouched selection would look like a new one.
        var shownSelection: Set<URL>
        var shownPosition: ScrollPosition
    }
    private struct ShownView {
        var selection: [URL]
        var reveals: Bool
        var position: ScrollPosition
    }

    private unowned let pane: BrowserViewController
    private var request: Request?
    /// What the listing now replacing the rows is to put back; nil when they
    /// belong to the folder the pane has left.
    private var arriving: ShownView?
    private var isReplacingRows = false
    /// Old path → new URL for items the rows on screen still show under their
    /// old names, so the selection follows them instead of being dropped. The
    /// path as it is: `standardizedFileURL` answers differently once the old
    /// name is gone.
    private var renames: [String: URL] = [:]
    /// The new paths among them that the listing now running may have missed.
    private var renamedSinceListing: Set<String> = []
    /// The view a saved session or a reopened window had of `location`.
    private(set) var snapshot: (location: URL, search: Bool, state: WorkspacePaneViewState)?
    private(set) var isRestoringSnapshot = false

    init(pane: BrowserViewController) { self.pane = pane }

    private var liveSelection: Set<URL> { Set(pane.selectedURLs) }

    /// `request`, if it is about the rows on screen. While rows are being
    /// replaced, those on screen are no longer the model's.
    private var liveRequest: Request? {
        guard let request, request.folder?.itemPath == pane.currentURL?.itemPath,
              pane.isSearching || pane.isShowingCurrentListing, !isReplacingRows else { return nil }
        return request
    }

    // MARK: - What to put back

    /// Selects `urls` once `folder`, whose listing or search is under way, shows them.
    func selectWhenListed(_ urls: [URL], in folder: URL?) {
        noteUserChanges()
        request = Request(folder: folder, selection: urls, reveals: true, position: liveRequest?.position,
                          shownSelection: liveSelection, shownPosition: pane.scrollPosition)
    }

    /// Before a search runs again and empties the rows.
    func keepViewForRerun() {
        noteUserChanges()
        // A first search only adds rows; one that runs again took them away.
        let partlyRefilled = pane.searchSession.status.isSearching && liveRequest != nil
        var kept = liveRequest ?? Request(folder: pane.currentURL, reveals: false, shownSelection: [], shownPosition: pane.scrollPosition)
        if kept.selection == nil { kept.selection = followingRenames(pane.selectedURLs) }
        if kept.position == nil {
            // Without a position to return to, the selected result is the place.
            if partlyRefilled { kept.reveals = true } else { kept.position = pane.scrollPosition }
        }
        request = kept
        renames = [:]
        noteShown()
    }

    /// `new` has the new URL for each old path.
    func noteRenames(_ new: [String: URL]) {
        // An item renamed twice before the refresh goes on to its last name.
        renames = renames.mapValues { new[$0.path] ?? $0 }.merging(new) { earlier, _ in earlier }
        if let wanted = request?.selection { request?.selection = wanted.map { new[$0.path] ?? $0 } }
        renamedSinceListing.formUnion(new.values.map(\.path))
    }
    private func followingRenames(_ urls: [URL]) -> [URL] { urls.map { renames[$0.path] ?? $0 } }

    /// The pane goes elsewhere, or shows other rows than were asked about.
    func forgetRequest() { request = nil }
    /// The user asked for something else than the saved view.
    func forgetSnapshot() { snapshot = nil }
    func restore(_ state: WorkspacePaneViewState, of location: URL, search: Bool) { snapshot = (location, search, state) }

    // MARK: - Changing the rows

    /// The user's own selection and scrolling since the pane last left the view
    /// alone win over what was to be put back.
    private func noteUserChanges() {
        guard var kept = liveRequest else { return }
        if liveSelection != kept.shownSelection {
            kept.selection = nil
            kept.reveals = false
        }
        if !pane.scrollPosition.isClose(to: kept.shownPosition) {
            kept.position = nil
            // Scrolled away from a result already shown: it is not shown twice.
            let wanted = Set((kept.selection ?? []).map(\.itemPath))
            if !wanted.isDisjoint(with: kept.shownSelection.map(\.itemPath)) { kept.reveals = false }
        }
        request = kept
    }

    /// Call after the pane itself has changed the rows, the selection or the
    /// scroll position, so that this is not taken for the user's doing.
    private func noteShown() {
        guard request != nil else { return }
        request?.shownSelection = liveSelection
        request?.shownPosition = pane.scrollPosition
    }

    /// Runs a change of the pane's own that leaves the items as they are. The
    /// view keeps what is selected in it.
    func redrawing(keepingPosition: Bool = true, _ redraw: () -> Void) {
        noteUserChanges()
        let position = pane.scrollPosition
        redraw()
        if keepingPosition { pane.scrollPosition = position }
        noteShown()
    }

    /// The same for a change of how the items look. Rows of another height
    /// leave the offset at other items, so a selected one in sight stays there.
    func restyling(_ restyle: () -> Void) {
        let view = pane.fileView, iconSize = view.iconSize, showedSelection = view.isSelectionInSight
        redrawing(restyle)
        guard showedSelection, view.iconSize != iconSize else { return }
        view.scrollToSelection()
        noteShown()
    }

    /// Replaces the rows with others of the same search.
    func replacingRows(_ replace: () -> Void) {
        let view = viewToKeep()
        isReplacingRows = true
        replace()
        isReplacingRows = false
        show(view)
    }

    /// What to show again after the rows are replaced. Read before that.
    private func viewToKeep() -> ShownView {
        noteUserChanges()
        let kept = liveRequest
        return ShownView(selection: kept?.selection ?? pane.selectedURLs,
                         reveals: kept?.reveals ?? false, position: kept?.position ?? pane.scrollPosition)
    }

    /// Selecting scrolls only when the first item is out of sight, so what is to
    /// be revealed is selected last; otherwise the position has the last word.
    private func show(_ view: ShownView) {
        if view.reveals { pane.scrollPosition = view.position }
        pane.fileView.select(urls: view.selection)
        if !view.reveals { pane.scrollPosition = view.position }
        noteShown()
    }

    // MARK: - Listings

    /// A listing starts; `elsewhere` when it is of another folder than the last.
    func listingWillStart(elsewhere: Bool = false) {
        if elsewhere { renames = [:] }
        renamedSinceListing = []
    }

    /// The rows of the folder on screen are about to be replaced. After a
    /// navigation they are another folder's and there is nothing to keep.
    func listingWillArrive() {
        defer { isReplacingRows = true }
        guard pane.isShowingCurrentListing else { arriving = nil; return }
        var view = viewToKeep()
        if liveRequest?.selection == nil { view.selection = followingRenames(view.selection) }
        arriving = view
    }

    /// Every listing of a folder ends here, whatever asked for it, so that one
    /// which takes another's place puts back the same things.
    func listingDidArrive() {
        let view = arriving, asked = request?.folder?.itemPath == pane.currentURL?.itemPath ? request : nil
        isReplacingRows = false
        arriving = nil
        renames = [:]
        // Nothing was listed; what was asked for waits for a retry.
        if pane.hasListingError { noteShown(); return }
        // An item renamed while it was being listed may be here under either
        // name, and its new name may still be another file's. Select nothing
        // until the refresh that follows every rename tells.
        if var view, view.selection.contains(where: { renamedSinceListing.contains($0.path) }) {
            request = Request(folder: pane.currentURL, selection: view.selection, reveals: view.reveals,
                              position: view.position, shownSelection: [], shownPosition: view.position)
            view.selection = []
            view.reveals = false
            show(view)
            return
        }
        let restored = restoreSnapshot()
        if let view {
            if !restored || view.reveals { show(view) }
        } else if let selection = asked?.selection {
            pane.fileView.select(urls: selection)
        } else if !restored {
            restoreHistoryView()
        }
        if asked != nil { request = nil }
        pane.newItemRenamer.listingDidArrive()
    }

    /// The results of a search are all there.
    func searchDidEnd(completely: Bool) {
        request = nil
        if completely { restoreSnapshot() }
    }

    private func restoreHistoryView() {
        guard let entry = pane.history.current else { return }
        // Offset first, then the selection. The selection alone would scroll
        // its row barely into view, not to where the user left the folder. The
        // offset alone could be of another listing: leaving a filtered folder
        // records one of ~0, while the selected row is thousands of rows down
        // without the filter. Selecting scrolls only when the row is not
        // visible yet, so a row the user left in view keeps the offset.
        pane.fileView.scrollOffset = entry.scrollOffset
        pane.fileView.select(urls: entry.selectedURL.map { [$0] } ?? [])
    }

    // MARK: - Saved view

    /// Waits for the real listing (or final search results), and abandons the
    /// snapshot if navigation has superseded its location. No file is opened.
    @discardableResult
    private func restoreSnapshot() -> Bool {
        guard let wanted = snapshot else { return false }
        guard wanted.location.isSameItem(as: pane.navigator.requestedURL) else {
            snapshot = nil
            return false
        }
        guard wanted.search == pane.isSearching, !pane.isPreparingArchive, !pane.hasListingError,
              pane.model.generation > 0, !pane.searchSession.status.isSearching else { return false }
        if wanted.search {
            // A failed/offline search has no complete result set to restore
            // into. Retain its snapshot for a successful retry.
            guard case .finished = pane.searchSession.status else { return false }
        }
        snapshot = nil
        isRestoringSnapshot = true
        defer { isRestoringSnapshot = false }
        let state = wanted.state
        if pane.viewMode == .details, !pane.isSearching, let root = pane.model.url {
            // Re-open ancestors of selected descendants in an expanded list.
            // Missing ancestors stop this branch without changing location.
            for url in state.selectedURLs {
                for ancestor in Self.ancestors(of: url, under: root) {
                    guard let node = pane.model.node(for: ancestor), node.item.isNavigable else { break }
                    pane.fileList.tableView.expandItem(node)
                }
            }
        }
        pane.fileView.select(urls: state.selectedURLs)
        pane.view.window?.contentView?.layoutSubtreeIfNeeded()
        if state.mode == pane.viewMode { pane.scrollPosition = ScrollPosition(state) }
        return true
    }

    /// Parent folders inside the listing, in the order the outline must load them.
    static func ancestors(of url: URL, under root: URL) -> [URL] {
        var parent = url.deletingLastPathComponent()
        var ancestors: [URL] = []
        while parent.path.isPath(inside: root.path) {
            ancestors.append(parent)
            parent.deleteLastPathComponent()
        }
        return ancestors.reversed()
    }
}

extension ScrollPosition {
    init(_ state: WorkspacePaneViewState) {
        offset = CGFloat(state.scrollOffset)
        listHorizontal = state.mode == .details ? CGFloat(state.listHorizontalScrollOffset ?? 0) : nil
        columns = state.mode == .columns ? state.columnScrollOffsets : [:]
    }
}

extension BrowserViewController {
    /// Of the view on screen: `viewMode` is already the next one while a view is replaced.
    var scrollPosition: ScrollPosition {
        get { fileView.scrollPosition }
        set { fileView.scrollPosition = newValue }
    }

    var capturedWorkspaceViewState: WorkspacePaneViewState {
        let position = scrollPosition
        return WorkspacePaneViewState(mode: viewMode,
            selectedURLs: fileView.selectedItems.map(\.url),
            scrollOffset: Double(position.offset), columnScrollOffsets: position.columns,
            listHorizontalScrollOffset: position.listHorizontal.map(Double.init)).sanitized()
    }

    /// Lists the folder, or runs the search, again and selects `urls` in it.
    /// They are the items' names as of now: announce a rename before this.
    func reloadSelectingURLs(_ urls: [URL]) {
        // The pane is on its way to an archive and selects something there.
        if !isPreparingArchive { restorer.selectWhenListed(urls, in: currentURL) }
        relist()
    }

    /// Lists the folder, or runs the search, again. What is on screen when the
    /// rows arrive, or what an operation asked for, is put back.
    func relist() {
        restorer.listingWillStart()
        model.reload()
    }
}
