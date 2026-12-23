import AppKit

/// What a pane is to put back on screen once the rows it waits for arrive: its
/// folder listed again, or its search run again. The rules, for every view:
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
struct ViewRestoration {
    /// Until an archive has been prepared, the pane still shows, and may
    /// refresh, another folder than the one it is navigating to.
    let folder: URL?
    /// nil once the user has selected something else.
    var selection: [URL]?
    /// The result of an operation is scrolled to. Any other selection may be
    /// off screen because the user scrolled away from it.
    var reveals: Bool
    /// nil once the user has scrolled.
    var position: BrowserViewController.ScrollPosition?
    /// How the pane itself last left the view. A difference is the user's
    /// doing. The rows' own URLs: `standardizedFileURL` answers differently
    /// once a file is gone, and an untouched selection would look like a new one.
    var shownSelection: Set<URL>
    var shownPosition: BrowserViewController.ScrollPosition
}

extension BrowserViewController {
    typealias ArrivingView = (selection: [URL], reveals: Bool, position: ScrollPosition)

    private var liveSelection: Set<URL> { Set(fileView.selectedItems.map(\.url)) }

    /// `restoration`, if it is about the rows on screen. While rows are being
    /// replaced, those on screen are no longer the model's.
    private var liveRestoration: ViewRestoration? {
        guard let restoration, restoration.folder?.itemPath == currentURL?.itemPath,
              isSearching || isShowingCurrentListing, !isReplacingRows else { return nil }
        return restoration
    }

    // MARK: - Asking for a selection

    /// Lists the folder, or runs the search, again and selects `urls` in it.
    /// They are the items' names as of now: announce a rename before this.
    func reloadSelectingURLs(_ urls: [URL]) {
        // The pane is on its way to an archive and selects something there.
        if !isPreparingArchive { selectWhenListed(urls, in: currentURL) }
        relist()
    }

    /// Selects `urls` once `folder`, whose listing or search is under way, shows them.
    func selectWhenListed(_ urls: [URL], in folder: URL?) {
        noteUserChanges()
        restoration = ViewRestoration(folder: folder, selection: urls, reveals: true, position: liveRestoration?.position,
                                      shownSelection: liveSelection, shownPosition: scrollPosition)
    }

    /// Before a search runs again and empties the rows.
    func keepViewForRerun() {
        noteUserChanges()
        // A first search only adds rows; one that runs again took them away.
        let partlyRefilled = searchSession.status.isSearching && liveRestoration != nil
        var kept = liveRestoration ?? ViewRestoration(folder: currentURL, reveals: false, shownSelection: [], shownPosition: scrollPosition)
        if kept.selection == nil { kept.selection = followingRenames(fileView.selectedItems.map(\.url)) }
        if kept.position == nil {
            // Without a position to return to, the selected result is the place.
            if partlyRefilled { kept.reveals = true } else { kept.position = scrollPosition }
        }
        restoration = kept
        pendingRenames = [:]
        noteShown()
    }

    func followingRenames(_ urls: [URL]) -> [URL] { urls.map { pendingRenames[$0.path] ?? $0 } }

    // MARK: - Replacing rows

    /// The user's own selection and scrolling since the pane last left the view
    /// alone win over what was to be put back.
    func noteUserChanges() {
        guard var kept = liveRestoration else { return }
        if liveSelection != kept.shownSelection {
            kept.selection = nil
            kept.reveals = false
        }
        if !scrollPosition.isClose(to: kept.shownPosition) {
            kept.position = nil
            // Scrolled away from a result already shown: it is not shown twice.
            let wanted = Set((kept.selection ?? []).map(\.itemPath))
            if !wanted.isDisjoint(with: kept.shownSelection.map(\.itemPath)) { kept.reveals = false }
        }
        restoration = kept
    }

    /// Call after the pane itself has changed the rows, the selection or the
    /// scroll position, so that this is not taken for the user's doing.
    func noteShown() {
        guard restoration != nil else { return }
        restoration?.shownSelection = liveSelection
        restoration?.shownPosition = scrollPosition
    }

    /// Runs a change of the pane's own that leaves the items as they are.
    func redrawing(keepingPosition: Bool = true, _ redraw: () -> Void) {
        noteUserChanges()
        let selected = fileView.selectedItems.map(\.url), position = scrollPosition
        redraw()
        fileView.select(urls: selected)
        if keepingPosition { scrollPosition = position }
        noteShown()
    }

    /// What to show again after the rows are replaced. Read before that.
    func viewToKeep() -> ArrivingView {
        noteUserChanges()
        let kept = liveRestoration
        return (kept?.selection ?? fileView.selectedItems.map(\.url), kept?.reveals ?? false, kept?.position ?? scrollPosition)
    }

    /// Selecting scrolls only when the first item is out of sight, so what is to
    /// be revealed is selected last; otherwise the position has the last word.
    func show(_ view: ArrivingView) {
        if view.reveals { scrollPosition = view.position }
        fileView.select(urls: view.selection)
        if !view.reveals { scrollPosition = view.position }
        noteShown()
    }

    // MARK: - Listings

    /// Lists the folder, or runs the search, again. What is on screen when the
    /// rows arrive, or what an operation asked for, is put back.
    func relist() {
        renamedSinceListing = []
        model.reload()
    }

    /// The rows of the folder on screen are about to be replaced. After a
    /// navigation they are another folder's and there is nothing to keep.
    func listingWillArrive() {
        defer { isReplacingRows = true }
        guard isShowingCurrentListing else { arrivingView = nil; return }
        var view = viewToKeep()
        if liveRestoration?.selection == nil { view.selection = followingRenames(view.selection) }
        arrivingView = view
    }

    /// Every listing of a folder ends here, whatever asked for it, so that one
    /// which takes another's place puts back the same things.
    func listingDidArrive() {
        let view = arrivingView, asked = restoration?.folder?.itemPath == currentURL?.itemPath ? restoration : nil
        isReplacingRows = false
        arrivingView = nil
        pendingRenames = [:]
        // Nothing was listed; what was asked for waits for a retry.
        if hasListingError { noteShown(); return }
        // An item renamed while it was being listed may be here under either
        // name, and its new name may still be another file's. Select nothing
        // until the refresh that follows every rename tells.
        if var view, view.selection.contains(where: { renamedSinceListing.contains($0.path) }) {
            restoration = ViewRestoration(folder: currentURL, selection: view.selection, reveals: view.reveals,
                                          position: view.position, shownSelection: [], shownPosition: view.position)
            view.selection = []
            view.reveals = false
            show(view)
            return
        }
        let restored = restorePendingWorkspaceView()
        if let view {
            if !restored || view.reveals { show(view) }
        } else if let selection = asked?.selection {
            fileView.select(urls: selection)
        } else if !restored {
            restoreHistoryView()
        }
        if asked != nil { restoration = nil }
        settlePendingRename()
    }
}
