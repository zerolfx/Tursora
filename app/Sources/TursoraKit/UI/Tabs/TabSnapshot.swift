import AppKit

/// A fresh pane can revisit a logical ZIP URL or rerun a search without moving
/// the old pane's history, selection, task ownership or undo manager.
struct TabPaneSnapshot {
    let url: URL
    let search: SearchRequest?

    init(_ pane: BrowserViewController) {
        url = pane.chromeLocationURL
        search = pane.isSearching ? pane.searchSession.request : nil
    }

    func restore(in pane: BrowserViewController) {
        // Navigate explicitly before search so deferred initial navigation cannot
        // replace the newly started result model on the next run-loop pass.
        pane.navigate(to: url)
        if let search { pane.startSearch(search) }
    }
}

struct TabSnapshot {
    let panes: [TabPaneSnapshot]
    let activeIndex: Int
    let customTitle: String?

    init(_ page: TabPage) {
        panes = page.panes.map(TabPaneSnapshot.init)
        activeIndex = page.activeIndex
        customTitle = page.customTitle
    }

    func restore(in tabs: TabsController) {
        guard let first = panes.first else { return }
        let page = tabs.currentPage
        first.restore(in: page.panes[0])
        if panes.count == 2 {
            let right = page.split(with: panes[1].url)
            panes[1].restore(in: right)
        }
        if page.panes.indices.contains(activeIndex) { page.activate(page.panes[activeIndex]) }
        tabs.setTitle(customTitle, for: page)
        tabs.view.window?.makeFirstResponder(page.active.focusView)
    }
}
