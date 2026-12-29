import AppKit
import Quartz

/// What the Quick Look panel shows for a pane: the readable items of its selection.
final class QuickLookSource: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private unowned let pane: BrowserViewController
    /// The entries whose bytes were asked for; nil once they are here.
    private(set) var request: (locations: Set<URL>, token: ArchiveCancellation)?
    /// How many times such bytes arrived and the panel was refreshed.
    private(set) var refreshes = 0

    init(pane: BrowserViewController) { self.pane = pane }

    private var items: [FileItem] { pane.fileView.selectedItems.filter(\.canAccess) }
    private var visiblePanel: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return nil }
        return panel
    }

    func toggle() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.orderOut(nil); return }
        // The panel opens at once; an entry not yet extracted shows as a
        // placeholder until its bytes arrive (D99).
        requestBytes(for: Array(items.prefix(1)))
        panel.makeKeyAndOrderFront(nil)
    }

    func selectionChanged() {
        guard let panel = visiblePanel else { return }
        // The new item on show, and the one after it, are asked for now, so
        // arrowing through a ZIP rarely waits (D99).
        let items = items, index = panel.currentPreviewItemIndex
        requestBytes(for: items.indices.contains(index) ? [items[index]] : Array(items.prefix(1)))
        panel.reloadData()
    }

    func cancelRequest() {
        request?.token.cancel()
        request = nil
    }

    /// The items asked for, plus the item after the selection when it is small
    /// enough to fetch unasked, in one request. A request that already covers
    /// them is left alone; anything else replaces it. On arrival the panel
    /// reloads its list and redraws the item on show — `reloadData` alone is
    /// not documented to redraw it.
    private func requestBytes(for items: [FileItem]) {
        var wanted = items.filter { $0.isArchiveEntry && $0.canAccess && $0.previewContentURL == nil }
        if let next = pane.fileView.itemAfterSelection(), next.isArchiveEntry, next.canAccess, !next.isNavigable,
           next.size <= ArchivePreviewLimit.automaticBytes, next.previewContentURL == nil,
           !wanted.contains(where: { $0.url == next.url }) {
            wanted.append(next)
        }
        let locations = Set(wanted.map(\.url))
        guard !locations.isEmpty else { return }
        if let request, request.locations.isSuperset(of: locations) { return }
        request?.token.cancel()
        let token = ArchiveWorkspace.shared.materialize(wanted.map(\.url)) { [weak self] result in
            guard let self, self.request?.locations == locations else { return }
            self.request = nil
            // Nothing brought, nothing to redraw: the panel would only ask for
            // the same entry again, without end.
            guard case .success(let brought) = result, !brought.urls.isEmpty else { return }
            self.refreshes += 1
            self.visiblePanel?.reloadData()
            self.visiblePanel?.refreshCurrentPreviewItem()
        }
        request = (locations, token)
    }

    // MARK: - Panel

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }

    /// Computed on demand, and never waits: bytes that are here are the file
    /// itself, and an entry not yet extracted is a placeholder whose bytes are
    /// asked for now.
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let items = items
        guard items.indices.contains(index) else { return nil }
        let item = items[index]
        guard item.isArchiveEntry else { return item.previewContentURL.map { $0 as NSURL } }
        let placeholder = ArchivePendingPreviewItem(logicalURL: item.url, title: item.name)
        // The panel can hand what it shows to other applications, so it is
        // shown a hand-off copy; a folder, which would be only partly there,
        // shows as its name (D103).
        if item.isNavigable { return placeholder }
        if let url = item.publishedContentURL { return pane.archiveReader.handOff(url).map { $0 as NSURL } ?? placeholder }
        requestBytes(for: [item])
        return placeholder
    }

    /// Arrow keys in the panel move the selection, so ↑/↓ browse previews.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, [123, 124, 125, 126].contains(event.keyCode) else { return false }
        pane.fileView.forwardKey(event)
        return true
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        guard let shown = (item as? ArchivePendingPreviewItem)?.logicalURL ?? item.previewItemURL else { return .zero }
        return pane.fileView.frameOnScreen(for: ArchiveHandoffStore.shared.logicalURL(forHandOff: shown) ?? shown)
    }
}

/// What Quick Look is handed for a ZIP entry whose bytes are still on their
/// way: its name, and no file yet. The source hands over the file itself once
/// it is here and tells the panel to refresh the item on show (D99), so the
/// panel opens at once instead of waiting for the archive tool.
final class ArchivePendingPreviewItem: NSObject, QLPreviewItem {
    /// Where the entry is in the pane, for the zoom animation's source frame.
    let logicalURL: URL
    private let title: String

    init(logicalURL: URL, title: String) {
        self.logicalURL = logicalURL
        self.title = title
    }

    var previewItemURL: URL! { nil }
    var previewItemTitle: String! { title }
}
