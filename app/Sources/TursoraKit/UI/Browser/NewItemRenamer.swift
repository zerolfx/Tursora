import Foundation

/// Opens the name of an item just created for editing.
///
/// Creating a folder provokes three listings inside ~0.5 s: the explicit
/// reload, the `DirectoryChanges` broadcast coming back to the pane, and the
/// pane's own FSEvents watcher. Each one aborts an open editor, so the attempt
/// is pushed back until they stop arriving — but only so far, or a folder under
/// continuous external change would never be editable.
final class NewItemRenamer {
    private static let delay: TimeInterval = 0.3
    private static let attemptLimit = 5

    private unowned let pane: BrowserViewController
    /// A full URL rather than a name — the pane may move meanwhile.
    private var url: URL?
    private var attempts = 0
    private var work: DispatchWorkItem?

    init(pane: BrowserViewController) { self.pane = pane }

    var isPending: Bool { url != nil }

    /// Waits for the listing that shows `url`, however long that takes.
    func rename(_ url: URL) {
        self.url = url.standardizedFileURL
        attempts = 0
    }

    func cancel() {
        work?.cancel()
        work = nil
        url = nil
    }

    /// A listing that does not show the item ends the wait. A listing costs no
    /// attempt — only a try that failed to open an editor does.
    func listingDidArrive() {
        guard let url else { return }
        if pane.model.node(for: url) == nil { cancel() } else { schedule() }
    }

    private func schedule() {
        work?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.start() }
        self.work = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: work)
    }

    private func start() {
        work = nil
        guard let url else { return }
        // With something else selected, the user has moved on.
        guard pane.canModifyCurrentLocation, pane.view.window != nil,
              pane.isAt(url.deletingLastPathComponent()),
              pane.fileView.selectedItems.map(\.url.itemPath) == [url.itemPath],
              let node = pane.model.node(for: url) else { cancel(); return }
        pane.fileView.beginRename(item: node.item)
        if pane.fileView.isRenaming { cancel(); return }
        // Without a key window `editColumn` opens no editor at all. Try again
        // rather than leave the folder silently un-editable — but not forever.
        attempts += 1
        if attempts >= Self.attemptLimit { cancel() } else { schedule() }
    }
}
