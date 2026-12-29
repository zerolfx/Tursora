import AppKit

/// The preview at the window's trailing edge, built like the terminal: the
/// controller is retained across hides so its scroll position and Quick Look
/// survive, while only the split item comes and goes. It joins the split of the
/// sidebar and the tabs, never the one the terminal divides, whose divider index
/// the terminal hard-codes; and never a tab, whose split assumes exactly two
/// arranged subviews.
final class PreviewPane {
    private unowned let owner: MainWindowController
    private let splitController: NSSplitViewController
    private(set) var panel: PreviewPanelController?
    private var item: NSSplitViewItem?
    private var rememberedWidth: CGFloat?
    private var changes: NotificationToken?
    private var watcher: DirectoryWatcher?
    private var watchedURL: URL?

    init(window: MainWindowController, in splitController: NSSplitViewController) {
        owner = window
        self.splitController = splitController
    }

    var isVisible: Bool { item != nil }

    /// Set before the pane is shown, it is the width the pane opens at.
    var width: CGFloat {
        get { panel?.view.bounds.width ?? rememberedWidth ?? AdjustableSize.previewWidth.standard }
        set { rememberedWidth = newValue }
    }

    func toggle() { if isVisible { hide() } else { show() } }

    private func show() {
        let panel = panel ?? PreviewPanelController()
        panel.onClose = { [weak self] in self?.hide() }
        self.panel = panel
        // A file can change while it stays selected — an editor saves over it,
        // a build rewrites it. Without this the pane keeps showing the old
        // render for as long as the selection does not move, because `show`
        // short-circuits on an unchanged URL.
        if changes == nil { changes = DirectoryChanges.observe { [weak self] _ in self?.refresh(force: true) } }
        let item = NSSplitViewItem(viewController: panel)
        let widths = AdjustableSize.previewWidth
        item.minimumThickness = widths.range.lowerBound
        item.maximumThickness = widths.range.upperBound
        item.canCollapse = true
        item.holdingPriority = NSLayoutConstraint.Priority(259)
        self.item = item
        splitController.addSplitViewItem(item)
        splitController.view.layoutSubtreeIfNeeded()
        let total = splitController.view.bounds.width
        let desired = rememberedWidth ?? CGFloat(min(widths.standard, widths.clamped(total * 0.28)))
        if total > 0 {
            splitController.splitView.setPosition(total - desired, ofDividerAt: splitController.splitViewItems.count - 2)
        }
        refresh()
    }

    func hide() {
        stopWatching()
        guard let item else { return }
        rememberedWidth = panel?.view.bounds.width
        panel?.paneHidden()
        splitController.removeSplitViewItem(item)
        self.item = nil
        owner.focusBrowser()
    }

    /// `QLPreviewView` can keep playing media after its window goes away, so
    /// the pane is torn down explicitly rather than left to ARC.
    func shutdown() {
        stopWatching()
        changes = nil
        panel?.shutdown()
        panel = nil
        item = nil
    }

    /// The pane follows the same targets Get Info uses, so a selection, a
    /// navigation with nothing selected, and a search all behave the same way
    /// they already do elsewhere.
    func refresh(force: Bool = false) {
        guard let panel, isVisible else { return }
        let targets = owner.browser.infoTargets
        let target = targets.count == 1 ? targets.first : nil
        watch(owner.browser.isBrowsingArchive ? nil : target?.standardizedFileURL)
        panel.show(target, force: force)
    }

    /// Search results have no directory watcher. Watch just the selected
    /// file's parent so an external save refreshes its preview without
    /// rerunning an entire recursive search.
    private func watch(_ url: URL?) {
        guard url != watchedURL else { return }
        watchedURL = url
        watcher = url.map { url in
            let path = url.resolvingSymlinksInPath().path
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            return DirectoryWatcher(directory: url.deletingLastPathComponent()) { [weak self] paths in
                guard let self, self.watchedURL == url,
                      paths.contains(where: {
                          // FSEvents reports /private/var while Foundation
                          // may spell the same watched item /var. Resolve
                          // both sides, as the browser listing watcher does.
                          let changed = URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
                          return changed == path || changed == parent
                      }) else { return }
                self.refresh(force: true)
            }
        }
    }

    private func stopWatching() {
        watcher = nil
        watchedURL = nil
    }
}
