import AppKit

/// How the sidebar sits in the window: its width, and whether it is folded away.
/// Its divider is the first of the split it shares with the tabs and the preview.
final class SidebarPane {
    private unowned let owner: MainWindowController
    private let splitController: NSSplitViewController
    let item: NSSplitViewItem
    private var rememberedWidth = AdjustableSize.sidebarWidth.standard
    private var rememberedCollapsed = false

    init(window: MainWindowController, in splitController: NSSplitViewController) {
        owner = window
        self.splitController = splitController
        item = NSSplitViewItem(viewController: window.sidebar)
        item.minimumThickness = AdjustableSize.sidebarWidth.range.lowerBound
        item.maximumThickness = AdjustableSize.sidebarWidth.range.upperBound
        item.canCollapse = true
        item.preferredThicknessFraction = 0.2
        // Keep the sidebar steadier than the content, but below AppKit's
        // divider-drag priority (490), so native dragging and setPosition work.
        item.holdingPriority = NSLayoutConstraint.Priority(260)
        item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
    }

    var isCollapsed: Bool { item.isCollapsed }
    /// The width on screen, or the one it opens at again.
    var width: Double {
        let shown = Double(owner.sidebar.view.frame.width)
        return !isCollapsed && shown > 0 ? AdjustableSize.sidebarWidth.clamped(shown) : rememberedWidth
    }

    func toggle() {
        item.isCollapsed.toggle()
        owner.sidebar.setFoldersActive(!item.isCollapsed)
        geometryChanged()
        // Restoring focus avoids leaving it in an invisible outline view.
        if item.isCollapsed { owner.focusBrowser() }
    }

    /// Opens the sidebar at `width` before folding it away: a divider only moves
    /// while the views at its sides are shown and laid out.
    func arrange(width: Double = AdjustableSize.sidebarWidth.standard, collapsed: Bool = false) {
        item.isCollapsed = false
        rememberedWidth = AdjustableSize.sidebarWidth.clamped(width)
        splitController.view.window?.contentView?.layoutSubtreeIfNeeded()
        splitController.splitView.setPosition(rememberedWidth, ofDividerAt: 0)
        item.isCollapsed = collapsed
        rememberedCollapsed = collapsed
    }

    /// Tells the session about a new width, or the sidebar folded or opened.
    func geometryChanged() {
        guard !owner.isRestoringSession else { return }
        let width = width, collapsed = isCollapsed
        guard abs(width - rememberedWidth) > 0.1 || collapsed != rememberedCollapsed else { return }
        rememberedWidth = width
        rememberedCollapsed = collapsed
        owner.onSessionChanged?()
    }
}
