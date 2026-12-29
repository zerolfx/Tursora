import AppKit

/// A per-window, newest-first view of the existing ten-tab recovery pool.
final class RecentlyClosedTabsMenu: NSMenu, NSMenuDelegate {
    init() {
        super.init(title: "Recently Closed Tabs")
        delegate = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let owner = (NSApp.keyWindow?.windowController as? MainWindowController)
            ?? (NSApp.mainWindow?.windowController as? MainWindowController)
        refresh(for: owner?.tabs)
    }

    func refresh(for tabs: TabsController?) {
        removeAllItems()
        for page in tabs?.recentlyClosedPages ?? [] {
            let row = addRow(page.tabTitle.plain) { [weak tabs] in tabs?.reopenClosedTab(page) }
            row.toolTip = page.panes.map { $0.chromeLocationURL.path }.joined(separator: "\n")
        }
        if items.isEmpty { addRow("No Recently Closed Tabs", enabled: false) {} }
    }
}
