import AppKit

/// A search belongs to a pane. Its directory origin remains a normal navigation
/// location; only DirectoryModel's destinationless results enter search mode.
extension BrowserViewController {
    func configureSearch() {
        searchPanel.onSearch = { [weak self] request in self?.startSearch(request) }
        searchPanel.onShowOptions = { [weak self] in self?.showSearch() }
        searchPanel.onFocusName = { [weak self] in self?.focusSearchField() }
        searchPanel.onClear = { [weak self] in
            guard let self else { return }
            self.restorer.forgetSnapshot()
            self.nameFilter = ""
            self.restorer.forgetRequest()
            self.searchSession.clear()
            if let currentURL = self.currentURL { self.onLocationChanged?(currentURL) }
        }
        searchPanel.onCancel = { [weak self] in
            self?.restorer.forgetSnapshot()
            self?.searchSession.cancel()
        }
        searchPanel.onClose = { [weak self] in self?.closeSearch() }
        searchSession.onChange = { [weak self] in self?.searchDidChange() }
        model.onReloadResults = { [weak self] in self?.restartSearch() }
    }

    private func searchDidChange() {
        guard isSearching else { return }
        restorer.replacingRows { model.replaceSearchResults(searchSession.results) }
        let status = searchSession.status
        var failed = false, finished = false
        if case .failed = status { failed = true }
        if case .finished = status { finished = true }
        searchPanel.update(status: status.message, resultCount: model.items.count, isRunning: status.isSearching,
                           usesIndex: searchSession.request?.usesSpotlight == true, isError: failed)
        if !status.isSearching { restorer.searchDidEnd(completely: finished) }
        if finished { host?.contentsDidChange(in: self) }
    }

    /// Filter-bar text for this pane; empty = unfiltered. Per pane, like Dolphin.
    var nameFilter: String {
        get { model.nameFilter }
        set { model.nameFilter = newValue }
    }
    var isFiltering: Bool { !model.nameFilter.isEmpty }

    /// The toolbar is window-owned; its value always comes from this pane.
    var searchFieldText: String {
        searchPanel.isShowingOptions ? searchPanel.nameQuery : nameFilter
    }

    func applySearchFieldText(_ text: String, scheduleSearch: Bool = true) {
        if searchPanel.isShowingOptions {
            searchPanel.setNameQuery(text, scheduleSearch: scheduleSearch)
        } else {
            nameFilter = text
            updateFilterSearchHint()
        }
    }

    func updateFilterSearchHint() {
        guard !searchPanel.isShowingOptions else { return }
        _ = view
        let show = !nameFilter.isEmpty && currentURL != nil && !isReadOnlyLocation
        if show, let currentURL {
            searchPanel.configure(rootURL: currentURL)
            searchPanel.setNameQuery(nameFilter, scheduleSearch: false)
        }
        searchPanel.view.isHidden = !show
        searchPanelHeight?.isActive = !show
    }

    /// Explicit entry into recursive search. Automatic query updates never
    /// call this focus-changing method.
    func showSearch() {
        guard let currentURL, !isReadOnlyLocation else { return }
        _ = view
        let entering = !searchPanel.isShowingOptions
        if entering {
            let query = nameFilter
            searchPanel.configure(rootURL: currentURL)
            searchPanel.present(request: SearchRequest(rootURL: currentURL, name: query))
            searchPanel.setShowsOptions(true)
        }
        searchPanel.view.isHidden = false
        searchPanelHeight?.isActive = false
        onLocationChanged?(currentURL)
        focusSearchField()
        if entering, !searchPanel.currentRequest.trimmedName.isEmpty { searchPanel.scheduleSearch() }
    }

    private func focusSearchField() {
        onFocus?()
        host?.focusSearch(in: self)
    }

    func startSearch(_ request: SearchRequest) {
        guard !isReadOnlyLocation else { return }
        // A query the user started supersedes a still-restoring query even
        // when both originate from the same pane location. Session restore
        // assigns its own pending snapshot after calling this method.
        restorer.forgetSnapshot()
        _ = view
        searchPanel.setShowsOptions(true)
        searchPanel.view.isHidden = false
        searchPanelHeight?.isActive = false
        guard ArchiveWorkspace.shared.locate(request.effectiveRootURL).archiveURL == nil else {
            searchSession.cancel()
            searchPanel.update(status: "ZIP contents cannot be searched. Choose an ordinary folder.",
                               resultCount: 0, isRunning: false, isError: true)
            return
        }
        saveViewState()
        navigator.searchWillStart()
        refresher.watch(nil)
        notices.clearError()
        restorer.forgetRequest()
        newItemRenamer.cancel()
        nameFilter = ""
        isSearching = true
        model.beginSearchResults()
        searchPanel.present(request: request)
        searchSession.start(request)
        if let currentURL { onLocationChanged?(currentURL) }
    }

    func restartSearch() {
        guard isSearching, let request = searchSession.request else { return }
        restorer.keepViewForRerun()
        searchSession.start(request)
    }

    func leaveSearchContext() {
        guard isSearching || (isViewLoaded && !searchPanel.view.isHidden) else { return }
        isSearching = false
        searchSession.clear()
        searchPanel.cancelPendingSearch()
        searchPanel.setShowsOptions(false)
        searchPanel.update(status: "", resultCount: 0, isRunning: false)
        restorer.forgetRequest()
        searchPanel.view.isHidden = true
        searchPanelHeight?.isActive = true
    }

    func closeSearch() {
        guard let currentURL else { return }
        leaveSearchContext()
        nameFilter = ""
        navigate(to: currentURL)
        view.window?.makeFirstResponder(focusView)
    }

    func revealSearchResult(_ url: URL) {
        guard isSearching else { return }
        reveal([url], in: url.deletingLastPathComponent())
    }
}
