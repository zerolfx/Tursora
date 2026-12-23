import AppKit

/// The pane's file commands. They change files through `FileOperations` and hand
/// what it did to `finish`.
extension BrowserViewController {
    // MARK: - New folders

    /// Creates "untitled folder" (or "untitled folder 2", …), selects it and
    /// opens its name for editing once the listing settles — Finder's
    /// behaviour (`setPendingNodesToSelect:startEditing:runNewFolderAnimation:`,
    /// see docs/research/finder-new-folder-rename.md).
    @discardableResult
    func newFolder() -> URL? {
        guard canModifyCurrentLocation, let currentURL else { return nil }
        let url: URL
        do {
            url = try FileOperations.createFolder(in: currentURL)
        } catch {
            Alerts.report(error, context: "new folder")
            return nil
        }
        willShowNewFolder(url)
        finish(FileOutcome(change: .created([url]), selection: [url]), actionName: "New Folder")
        return url
    }

    /// The folder appears at once; its items arrive as any other move does.
    func createFolder(containing urls: [URL]) {
        guard canModifyCurrentLocation, let parent = currentURL, !urls.isEmpty,
              !urls.contains(where: ArchiveReader.isEntry) else { return }
        do {
            let folder = try FileOperations.createFolder(in: parent)
            transfer(urls, to: folder, kind: .move, actionName: "New Folder with Selection", intoNewFolder: true)
            DirectoryChanges.post([parent])
        } catch { Alerts.report(error, context: "new folder with selection") }
    }

    /// Opens the folder's name for editing when the pane next lists it.
    func willShowNewFolder(_ url: URL) {
        if isFiltering { nameFilter = "" }
        newItemRenamer.rename(url)
    }

    // MARK: - Pasteboard

    func copyItems(_ items: [FileItem]) {
        if isBrowsingArchive { copyArchiveItems(items) } else { putOnPasteboard(items.map(\.url), cut: false) }
    }

    func putOnPasteboard(_ urls: [URL], cut: Bool) {
        guard !urls.isEmpty, !isPreparingArchive, !urls.contains(where: ArchiveReader.isEntry) else { return }
        if cut, !canModifySelectedItems || isBrowsingTrash { return }
        FileClipboard.write(urls, cut: cut)
    }

    /// A paste may be read by Finder long after this pane has moved on, so the
    /// clipboard holds hand-off copies (D103).
    private func copyArchiveItems(_ items: [FileItem]) {
        let write = FileClipboard.claim()
        archiveReader.withPublishedURLs(items) { [weak self] urls in
            if let self { write { self.archiveReader.handOffAll(urls) } }
        }
    }

    /// The cut is app-wide, so every pane follows it, not only the one it was
    /// made in; those others must not lose their place.
    func cutDidChange() {
        // Nothing is drawn differently in most of them.
        guard model.lists(anyOf: FileClipboard.cutURLs.symmetricDifference(fileView.cutURLs)) else { syncFileView(); return }
        restorer.redrawing { syncFileView() }
    }

    func copyPaths(of urls: [URL]) { FileClipboard.write(urls.map(\.path).joined(separator: "\n")) }

    func pasteFiles(forceMove: Bool) {
        guard canModifyCurrentLocation, let currentURL else { return }
        let clipboard = FileClipboard.contents
        let moves = forceMove || clipboard.isCut
        guard !moves || !clipboard.urls.contains(where: ArchiveReader.isEntry) else { return }
        transfer(clipboard.urls, to: currentURL, kind: moves ? .move : .copy) { result in
            // Without a journal nothing was moved, so the items can still be pasted.
            if moves, result.journal != nil { FileClipboard.clear(clipboard) }
        }
    }

    // MARK: - Changing items

    func duplicateInPlace(_ urls: [URL]) {
        guard canModifySelectedItems, !isBrowsingTrash, let destination = currentURL else { return }
        transfer(urls, to: destination, kind: .copy, actionName: "Duplicate", duplicateInPlace: true)
    }

    func trash(_ urls: [URL]) {
        guard canModifySelectedItems, !isBrowsingTrash, !urls.isEmpty,
              !urls.contains(where: ArchiveReader.isEntry) else { return }
        // Dolphin selects the next item after deleting; Finder selects nothing. Dolphin wins here.
        let next = fileView.itemAfterSelection().map { [$0.url] } ?? []
        var outcome = FileOperations.trash(urls)
        outcome.selection = next
        finish(outcome, actionName: "Move to Trash")
    }

    /// Injected by checks so a headless run never opens the modal. Returning
    /// false is Cancel.
    static var deleteConfirmation: (([URL]) -> Bool)?

    func deleteImmediately(_ urls: [URL]) {
        guard canModifySelectedItems, !urls.isEmpty else { return }
        let confirmed = Self.deleteConfirmation?(urls) ?? Alerts.confirm(
            Alerts.make(urls.count == 1 ? "Are you sure you want to delete “\(urls[0].lastPathComponent)”?"
                                        : "Are you sure you want to delete the \(urls.count) selected items?",
                        "This item will be deleted immediately. You can’t undo this action.",
                        buttons: ["Delete", "Cancel"]),
            headless: false)
        guard confirmed else { return }
        finish(FileOutcome(failures: FileOperations.delete(urls), otherDirectories: urls.map { $0.deletingLastPathComponent() }),
               actionName: "Delete Immediately")
    }

    func open(_ item: FileItem, with app: URL) {
        archiveReader.withPublishedURLs([item]) { [weak self] found in
            guard let self else { return }
            let urls = self.archiveReader.handOffAll(found)
            guard !urls.isEmpty else { return }
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Drop or sidebar-drop: op is .copy or .move.
    func dropFiles(_ urls: [URL], to destination: URL, op: NSDragOperation) {
        var urls = urls
        if op != .copy, TrashLocation.isTrashDirectory(destination) {
            // Moving something here is Move to Trash, with its origin for Put
            // Back. What is already inside the Trash is only being rearranged.
            let trashed = urls.filter {
                !ArchiveReader.isEntry($0) && !TrashLocation.isInTrash($0.deletingLastPathComponent())
            }
            if !trashed.isEmpty {
                var outcome = FileOperations.trash(trashed)
                // Not during the drop: an alert would hold up its source.
                DispatchQueue.main.async { [failures = outcome.failures] in Alerts.report(failures) }
                outcome.failures = []
                finish(outcome, actionName: "Move to Trash")
                urls.removeAll(where: trashed.contains)
            }
        }
        transfer(urls, to: destination, kind: op == .copy ? .copy : .move)
    }
}
