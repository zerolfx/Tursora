import AppKit
@testable import TursoraKit

/// One or two panes in a tab, a tab dragged into a pane, and files dragged onto tabs.
enum SplitAndTabDragSmokeTests: SmokeSuite {
    nonisolated static let name = "Split panes and tab drag"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("split-and-tab-drag")
        defer { workspace.remove() }
        try workspace.file("note.txt")
        let sub = try workspace.folder("sub")
        try await splitView(workspace, sub: sub)
        try await tabDraggedIntoPane(workspace, sub: sub)
        try await filesDraggedOntoTabs(workspace, sub: sub)
    }

    /// Dolphin's split view: tabs on top, one or two panes per tab.
    @MainActor private static func splitView(_ workspace: SmokeWorkspace, sub: URL) async throws {
        let window = workspace.openWindow(key: true), tabs = window.tabs
        defer { workspace.close(window) }
        let left = tabs.current
        await listed(left, at: workspace.root)
        check("starts unsplit, no indicator", !tabs.isSplit && tabs.currentPage.panes.count == 1)
        tabs.toggleSplit()
        check("toggle opens a second pane", tabs.isSplit && tabs.currentPage.panes.count == 2)
        let right = tabs.current
        toolbarFollowsActivePane(window, left: left, right: right)
        check("new (right) pane is active", tabs.current !== left && tabs.currentPage.activeSide == .right)
        let toggle = NSMenuItem(title: "", action: #selector(MainWindowController.toggleSplit(_:)), keyEquivalent: "")
        _ = window.validateMenuItem(toggle)
        check("menu title names the active side", toggle.title == "Close Right Pane")

        await listed(right, at: workspace.root)
        check("second pane opened at the same folder", samePath(right.currentURL, left.currentURL))
        check("both panes laid out side by side",
              left.view.frame.width > 50 && right.view.frame.width > 50 && right.view.frame.minX >= left.view.frame.maxX - 1,
              "\(left.view.frame) | \(right.view.frame)")
        tabs.currentPage.activate(left)
        check("activate(left)", tabs.current === left && tabs.currentPage.activeSide == .left)
        tabs.focusOtherPane()
        check("focusOtherPane flips back", tabs.current !== left)
        check("keyboard focus moved with it", window.window?.firstResponder === right.fileList.tableView)

        tabs.openInOtherPane(sub)
        await listed(left, at: sub)
        check("openInOtherPane navigates the other pane", left.currentURL?.lastPathComponent == "sub",
              "\(left.currentURL?.lastPathComponent ?? "nil")")
        check("…and activates it", tabs.current === left)
        check("address bar follows the active pane", tabs.addressBar.segmentTitles.last == "sub", "\(tabs.addressBar.segmentTitles)")
        check("split tab title shows both paths without focus punctuation",
              tabs.tabBar.titles[tabs.currentIndex] == "sub | \(window.provider.displayName(for: workspace.root))", "\(tabs.tabBar.titles)")
        check("window title follows the active pane", window.window?.title == "sub")

        tabs.focusOtherPane()
        right.fileList.select(name: "note.txt")
        window.transferToOtherPane([workspace.root.appendingPathComponent("note.txt")], move: false)
        await expectEventually("copy to other pane landed in its folder") {
            FileManager.default.fileExists(atPath: sub.appendingPathComponent("note.txt").path)
        }
        check("copy menu item enabled only when split with a selection",
              right.validateMenuItem(NSMenuItem(title: "", action: #selector(BrowserViewController.copyToOtherPane(_:)), keyEquivalent: "")))
        tabs.toggleSplit()
        check("toggle closes the active pane", !tabs.isSplit && tabs.current === left)
        let width = left.view.frame.width, tabWidth = tabs.currentPage.view.bounds.width
        check("remaining pane fills the tab", width > 200 && width == tabWidth, "\(width) of \(tabWidth)")
    }

    @MainActor private static func toolbarFollowsActivePane(_ window: MainWindowController, left: BrowserViewController, right: BrowserViewController) {
        right.viewAsIcons(nil)
        check("toolbar follows the active split pane's view", window.toolbarViewMode == .icons)
        left.viewAsIcons(nil)
        left.viewAsList(nil)
        check("inactive pane cannot change the toolbar view", window.toolbarViewMode == .icons)
        window.tabs.focusOtherPane()
        check("toolbar follows switching to the list pane", window.toolbarViewMode == .details)
        window.tabs.focusOtherPane()
        check("toolbar follows switching back to the icon pane", window.toolbarViewMode == .icons)
        right.viewAsList(nil)
    }

    @MainActor private static func tabDraggedIntoPane(_ workspace: SmokeWorkspace, sub: URL) async throws {
        let window = workspace.openWindow(key: true), tabs = window.tabs
        defer { workspace.close(window) }
        let first = tabs.current
        await listed(first, at: workspace.root)
        let dragged = tabs.newTab(at: sub)
        await listed(dragged, at: sub)
        tabs.selectTab(at: 0)

        func side(at fraction: CGFloat) -> PaneSide? {
            let view = tabs.currentPage.view
            return tabs.splitSide(at: view.convert(NSPoint(x: view.bounds.width * fraction, y: view.bounds.midY), to: nil))
        }
        check("left third → .left", side(at: 0.1) == .left)
        check("middle band → no split", side(at: 0.5) == nil)
        check("right third → .right", side(at: 0.9) == .right)
        check("cannot split with the current tab itself", !tabs.canSplit(withTab: 0) && tabs.canSplit(withTab: 1))
        check("drag tab 1 into the left half splits tab 0", tabs.splitCurrentPage(withTab: 1, side: .left) && tabs.count == 1 && tabs.isSplit)
        check("adopted pane is on the left and active",
              tabs.currentPage.activeSide == .left && tabs.current === dragged && dragged.currentURL?.lastPathComponent == "sub")
        check("original pane is on the right", tabs.currentPage.panes[1] === first)
        check("single split tab keeps both directory names visible", !tabs.tabBar.isHidden)

        tabs.newTab(at: workspace.root)
        tabs.selectTab(at: 0)
        check("closing the split tab", tabs.closeCurrentTab() && tabs.count == 1)
        check("reopened tab is still split, same panes",
              tabs.reopenClosedTab() && tabs.isSplit && tabs.currentPage.panes[0] === dragged && tabs.currentPage.panes[1] === first)
        tabs.toggleSplit()
        check("back to a single pane", !tabs.isSplit && tabs.current === first)
        _ = tabs.closeTab(at: 0)
        check("one tab, one pane, original browser current", tabs.count == 1 && !tabs.isSplit && tabs.current === first)
    }

    @MainActor private static func filesDraggedOntoTabs(_ workspace: SmokeWorkspace, sub: URL) async throws {
        let file = try workspace.file("crosstab.txt")
        let window = workspace.openWindow(key: true), tabs = window.tabs, bar = tabs.tabBar
        defer { workspace.close(window) }
        let source = tabs.current
        await listed(source, at: workspace.root)
        let target = tabs.newTab(at: sub, activate: false)
        check("two tabs, first current", tabs.count == 2 && tabs.currentIndex == 0)
        await listed(target, at: sub)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        let frames = (0..<2).map { bar.frame(of: bar.items[$0]) }
        check("tab frames laid out", frames.allSatisfy { $0.width > 0 })
        check("hit-testing finds tab 1", bar.tabIndex(at: NSPoint(x: frames[1].midX, y: frames[1].midY)) == 1)
        check("empty strip space is no tab", bar.tabIndex(at: NSPoint(x: bar.bounds.width - 2, y: 3)) == nil)
        check("hover badge: same-volume move onto tab 1", bar.dropOperationForTab?(1, [file], [.copy, .move]) == .move)
        check("hover badge: ⌥ copies", bar.dropOperationForTab?(1, [file], .copy) == .copy)
        check("hover badge: file onto empty space refused", bar.dropOperationForTab?(nil, [file], [.copy, .move]) == [])
        check("hover badge: folder onto empty space opens a tab", bar.dropOperationForTab?(nil, [sub], [.copy, .move]) == .generic)

        check("drop on tab 1 accepted", bar.performDrop(urls: [file], sourceMask: [.copy, .move], onTabAt: 1))
        await expectEventually("file moved into tab 1's folder") {
            FileManager.default.fileExists(atPath: sub.appendingPathComponent("crosstab.txt").path)
        }
        await expectEventually("source tab's pane refreshed", detail: { "\(source.model.items.map(\.name))" }) {
            !source.model.items.contains { $0.name == "crosstab.txt" }
        }
        check("drop did not switch tabs", tabs.currentIndex == 0)

        // Hovering a tab activates it after Dolphin's 800 ms.
        bar.beginAutoActivation(1)
        check("auto-activation pending", bar.autoActivation != nil)
        bar.hoverTabIndex = 1
        await timersFired(within: TabBarView.autoActivationDelay)
        check("hovered tab became current", tabs.currentIndex == 1)

        // A folder dropped on empty strip space opens as a new background tab.
        check("folder drop on empty space accepted", bar.performDrop(urls: [sub], sourceMask: [.copy, .move], onTabAt: nil))
        check("…opened a new tab, not activated", tabs.count == 3 && tabs.currentIndex == 1)
        _ = tabs.closeTab(at: 2)
        tabs.selectTab(at: 0)
        _ = tabs.closeTab(at: 1)
        check("back to one tab", tabs.count == 1)
    }
}
