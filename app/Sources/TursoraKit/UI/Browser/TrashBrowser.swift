import AppKit

/// Browsing the Trash: the pane's trash-specific state, the access banner,
/// Put Back and Empty Trash. The Trash is an ordinary directory listing — both
/// file views, tabs, split panes, filtering and grouping work unchanged — with
/// Finder's restrictions on what may be created or transformed inside it.
extension BrowserViewController {

    // MARK: - Where we are

    /// True while this pane shows the user's trash or a folder inside it.
    var isBrowsingTrash: Bool {
        guard !isSearching, !isBrowsingArchive, let currentURL else { return false }
        return TrashLocation.isInTrash(currentURL)
    }

    func goTrash() {
        guard let trash = TrashLocation.userTrash() else {
            Alerts.report(CocoaError(.fileNoSuchFile), context: "trash")
            return
        }
        navigate(to: trash)
    }

    // MARK: - The access banner

    /// Called from `DirectoryModel.onError`. A refused listing gets a banner
    /// with Open Privacy Settings / Try Again in place of the centred error
    /// text, which any other failure leaves there.
    func handleListingFailure(_ error: Error) {
        guard TrashLocation.isPermissionDenied(error), let url = currentURL else { return }
        let notice = LocationNotice(accessDeniedTo: url, error: error)
        notice.settingsButton.target = self
        notice.settingsButton.action = #selector(openPrivacySettings(_:))
        notice.retryButton.target = self
        notice.retryButton.action = #selector(retryListing(_:))
        notices.show(notice)
        updateStatus()
    }

    @objc func openPrivacySettings(_ sender: Any?) {
        guard !RunMode.isHeadless else { return }
        NSWorkspace.shared.open(TrashLocation.privacySettingsURL)
    }

    @objc func retryListing(_ sender: Any?) {
        guard let url = notices.location?.url ?? currentURL else { return }
        dismissLocationNotice()
        navigate(to: url)
    }

    func dismissLocationNotice() {
        if notices.location != nil { notices.clearNotice() }
    }

    // MARK: - Put Back

    /// Finder's contextual row (Localizable N153.1). Enabled only for items
    /// whose origin Tursora recorded, whose original parent still exists, and
    /// where nothing has taken the name back.
    func putBackVerdicts(for urls: [URL]) -> [(url: URL, verdict: TrashOrigins.PutBack)] {
        urls.map { ($0, TrashOrigins.shared.putBack(for: $0)) }
    }

    /// Enabled when at least one of the targets can go back; the tooltip
    /// explains the first blocked one otherwise.
    func putBackEnablement(for urls: [URL]) -> (enabled: Bool, tooltip: String?) {
        guard isBrowsingTrash, !urls.isEmpty else { return (false, nil) }
        let verdicts = putBackVerdicts(for: urls)
        if verdicts.contains(where: { $0.verdict.isAvailable }) { return (true, nil) }
        return (false, verdicts.first?.verdict.reason)
    }

    func putBack(_ urls: [URL]) {
        guard isBrowsingTrash, !urls.isEmpty else { return }
        let items = putBackVerdicts(for: urls).compactMap { url, verdict in verdict.destination.map { (original: $0, trashed: url) } }
        guard !items.isEmpty else { return }
        var outcome = FileOperations.restore(items)
        outcome.selection = []
        finish(outcome, actionName: TrashLocation.putBackTitle)
    }

    // MARK: - Empty Trash

    /// Finder dims the row when the Trash is empty; an unreadable Trash keeps
    /// it enabled so the failure is reported rather than hidden.
    var canEmptyTrash: Bool {
        guard let trash = TrashLocation.userTrash() else { return false }
        guard let items = try? TrashLocation.topLevelItems(in: trash) else { return true }
        return !items.isEmpty
    }

    /// Injected by checks so a headless run never opens the modal. Returning
    /// false is Cancel.
    static var emptyTrashConfirmation: ((BrowserViewController) -> Bool)?

    private func confirmEmptyTrash() -> Bool {
        Self.emptyTrashConfirmation?(self) ?? Alerts.confirm(
            Alerts.make(TrashLocation.emptyTrashMessageText, TrashLocation.emptyTrashInformativeText,
                        buttons: [TrashLocation.emptyTrashButtonTitle, "Cancel"]),
            headless: true)
    }

    /// Removes every top-level item of the user's trash on a background queue.
    /// Per-volume trashes are untouched. Not undoable, like Finder.
    func emptyTrash(completion: (() -> Void)?) {
        guard let trash = TrashLocation.userTrash() else { completion?(); return }
        guard confirmEmptyTrash() else { completion?(); return }
        let items: [URL]
        do {
            items = try TrashLocation.topLevelItems(in: trash)
        } catch {
            handleListingFailure(error)
            Alerts.report([.init(url: trash, error: error)])
            completion?()
            return
        }
        guard !items.isEmpty else { completion?(); return }
        statusBar.beginBusy()
        // Holds the pane, so that closing it does not keep the others from hearing.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let outcome = FileOperations.emptyTrash(items, of: trash)
            DispatchQueue.main.async { [self] in
                statusBar.endBusy()
                finish(outcome, actionName: TrashLocation.emptyTrashButtonTitle)
                completion?()
            }
        }
    }
}
