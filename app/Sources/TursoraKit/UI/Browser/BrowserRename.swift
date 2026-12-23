import AppKit

/// Renaming in a pane: one item in place, several through Finder's sheet. A
/// batch is applied, announced and undone as one.
extension BrowserViewController {
    func rename(_ item: FileItem, to name: String) {
        guard !isBrowsingTrash, !item.isArchiveEntry else { return }
        applyRename([.init(url: item.url, newName: name)])
    }

    /// Presents the sheet on the pane's own window. Renames are addressed by
    /// URL, so search results in different folders work like a plain listing.
    @discardableResult
    func presentBatchRename(for items: [FileItem]) -> BatchRenameSheetController? {
        let entries = items.filter { !$0.isArchiveEntry && $0.canAccess }
            .map { BatchRename.Entry(url: $0.url, date: $0.modificationDate ?? $0.creationDate ?? Date()) }
        guard canModifySelectedItems, entries.count > 1, let window = view.window else { return nil }
        return BatchRenameSheetController.present(entries, siblings: FileOperations.siblingNames(of: entries), in: window) { [weak self] in
            self?.applyRename($0)
        }
    }

    /// The sheet this pane is showing, if any.
    var batchRenameSheet: BatchRenameSheetController? {
        view.window.flatMap { BatchRenameSheetController.presented(in: $0) }
    }

    func applyRename(_ plan: [FileOperations.RenameRequest]) {
        guard canModifySelectedItems, !plan.isEmpty else { return }
        do {
            let pairs = try FileOperations.renameBatch(plan)
            guard !pairs.isEmpty else { return }
            // Everything that was in the batch stays selected: renamed items at
            // their new URL, unchanged ones where they are.
            let moved = Dictionary(pairs.map { ($0.from.itemPath, $0.to) }, uniquingKeysWith: { _, last in last })
            finish(FileOutcome(change: .renamed(pairs), selection: plan.map { moved[$0.url.itemPath] ?? $0.url }),
                   actionName: "Rename")
        } catch {
            Alerts.report(error, context: "rename")
            reload()
        }
    }
}
