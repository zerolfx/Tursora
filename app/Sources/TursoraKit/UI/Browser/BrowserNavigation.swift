import AppKit

/// Where a pane goes and when it lists. `PaneNavigator` keeps the way; here is
/// what the pane does with it.
extension BrowserViewController {
    // MARK: - Going somewhere

    var canGoBack: Bool { navigator.canGoBack }
    var canGoForward: Bool { history.canGoForward }
    var canGoUp: Bool { navigator.canGoUp }
    func navigate(to url: URL) { navigator.navigate(to: url) }
    func goBack() { navigator.goBack() }
    func goForward() { navigator.goForward() }
    func goUp() { navigator.goUp() }
    func goHome() { navigate(to: provider.homeURL) }

    @objc func cancelArchiveOpening(_ sender: Any?) { navigator.cancelOpening() }
    @objc func retryArchiveOpening(_ sender: Any?) { navigator.retry() }
    @objc func openArchiveEnclosingFolder(_ sender: Any?) { navigator.openEnclosingFolder() }

    func open(_ item: FileItem) {
        guard !isPreparingArchive else { return }
        guard item.canAccess else { notices.show(ArchiveError.unavailableItem); return }
        if item.isNavigable {
            navigate(to: item.url)
        } else if item.isArchiveEntry {
            archiveReader.open(item)
        } else if !FileOperations.canExtractArchive(item.url) {
            _ = fileOpener(item.url)
        } else if AppPreferences.shared.experimentalZIPBrowsingEnabled {
            navigate(to: item.url)
        } else {
            if isSearching { navigate(to: item.url.deletingLastPathComponent()) }
            extract([item.url])
        }
    }

    /// Shows `items` selected in `directory` once it is listed — Show in
    /// Finder from another application, or a file dropped on the Dock icon.
    /// Navigates at once, so a new pane's deferred initial navigation cannot
    /// replace the destination and clear the selection with it.
    func reveal(_ items: [URL], in directory: URL) {
        navigate(to: directory)
        guard !items.isEmpty else { return }
        restorer.selectWhenListed(items, in: directory)
    }

    /// Entries behind (back) or ahead (forward) of the current one, nearest first.
    func historyMenu(back: Bool) -> NSMenu {
        let menu = NSMenu()
        for (slot, entry) in back ? history.backEntries() : history.forwardEntries() {
            let row = menu.addRow(provider.displayName(for: entry.url)) { [weak self] in self?.navigator.go(toHistorySlot: slot) }
            row.toolTip = (entry.url.path as NSString).abbreviatingWithTildeInPath
            row.image = .fileIcon(entry.url, size: 16)
        }
        return menu
    }

    // MARK: - Listing

    /// Whether another folder has taken the address on screen, such as another
    /// volume mounted at the same path.
    private func hasNewIdentity(_ url: URL) -> Bool { PaneViewSettings.key(for: url) != viewSettings.key }

    /// Whether the rows on screen are the current location's. They are still
    /// the previous folder's while a listing is in flight.
    var isShowingCurrentListing: Bool {
        model.listedURL.map(isAt) ?? false
    }

    /// Lists the folder the navigator has arrived at.
    func list(_ url: URL, after previous: URL?) {
        let isSameAddress = url.isSameItem(as: previous)
        let replaced = isSameAddress && hasNewIdentity(url)
        if replaced {
            history.recordViewState(selectedURL: nil, scrollOffset: 0)
            model.disownListing()
            restorer.forgetRequest()
            newItemRenamer.cancel()
        }
        let elsewhere = !isSameAddress || replaced
        restorer.listingWillStart(elsewhere: elsewhere)
        addressBar.url = url
        viewSettings.follow(url)
        notices.clearError()
        if elsewhere, isFiltering { nameFilter = "" }     // Dolphin: clear on directory change
        refresher.watch(isBrowsingArchive ? nil : url)
        // Leaving a folder stops fetching its files; the new one's start once
        // it is on screen (D102).
        archiveReader.cancelPrefetch()
        model.load(url) { [weak self] in
            guard let self, self.isBrowsingArchive, self.isAt(url) else { return }
            self.archiveReader.prefetch(url)
        }
        onLocationChanged?(url)
        NotificationCenter.default.post(name: .tursoraSelectionChanged, object: self)
    }

    /// Remembers what is selected and scrolled to, for coming back to this folder.
    func saveViewState() {
        guard !isSearching, !model.isSearchResults, isShowingCurrentListing else { return }
        history.recordViewState(selectedURL: fileView.selectedItems.first?.url, scrollOffset: fileView.scrollOffset)
    }

    /// Reload asked for by the user: inside an archive it also forgets the
    /// folder's extraction failures, so they are tried again.
    func reloadForgettingArchiveFailures() {
        if let currentURL, isBrowsingArchive { ArchiveWorkspace.shared.forgetFailures(in: currentURL) }
        reload()
    }

    func reload() {
        if navigator.reload() { return }
        if !isSearching, let currentURL, hasNewIdentity(currentURL) { navigator.arrive(at: currentURL) } else { relist() }
    }

    /// Lists again after a change *around* the user, not one they asked for.
    func refreshPreservingSelection() {
        if !isSearching, !model.isSearchResults, let currentURL {
            if hasNewIdentity(currentURL) { navigator.arrive(at: currentURL); return }
            // Another listing now would replace the navigation's own, whose
            // completion restores the view and selects what was asked for.
            if !isShowingCurrentListing { refresher.schedule(); return }
        }
        relist()
    }
}
