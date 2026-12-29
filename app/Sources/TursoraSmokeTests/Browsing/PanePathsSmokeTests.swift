import AppKit
@testable import TursoraKit

/// Pane-owned navigation must keep both visible locations, editors and result
/// contexts independent, including when the window's field editor is shared.
enum PanePathsSmokeTests: SmokeSuite {
    static let name = "Pane paths"
    static let checkPrefix = "pane paths: "

    @MainActor static func run() async throws {
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        let workspace = try SmokeWorkspace("pane-paths")
        defer { workspace.remove() }
        let archiveInner = try makeFolder("Archive Documents/Inner", in: workspace)
        let archive = try await SmokeFixtures.compress([try makeFolder("Archive Documents", in: workspace)], to: workspace.root)
        let archiveBytes = try Data(contentsOf: archive)
        minimumWidthControls(at: archiveInner)
        for mode: ViewMode in [.details, .icons] {
            try await paneNavigation(mode: mode, workspace, archive: archive)
        }
        check("address navigation preserves the original ZIP bytes", try Data(contentsOf: archive) == archiveBytes)
    }

    @MainActor private static func paneNavigation(mode: ViewMode, _ workspace: SmokeWorkspace, archive: URL) async throws {
        let leftURL = try makeFolder("\(mode)/Left", in: workspace)
        let leftChild = try makeFolder("\(mode)/Left/Alpha One", in: workspace)
        try makeFolder("\(mode)/Left/Alternative", in: workspace)
        let rightURL = try makeFolder("\(mode)/Right", in: workspace)
        let rightChild = try makeFolder("\(mode)/Right/Beta One", in: workspace)
        let thirdURL = try makeFolder("\(mode)/Third Tab", in: workspace)
        let needle = try workspace.file("\(mode)/Right/Beta One/needle.txt", "recursive result owned by the right pane")
        var defaults = DirectoryViewProperties()
        defaults.viewMode = mode
        defaults.groupKey = .kind
        workspace.viewProperties.setDefault(defaults)
        // Completion uses the real window field editor and child-panel focus.
        // A never-shown window cannot establish this native interaction path.
        let wc = workspace.openWindow(at: leftURL, key: true)
        defer { workspace.close(wc) }
        guard let window = wc.window else { fail("\(mode): browser window exists") }
        let left = wc.browser
        await opened(left, at: leftURL)
        wc.tabs.openInOtherPane(rightURL)
        let right = wc.browser
        await opened(right, at: rightURL)
        let page = wc.tabs.currentPage
        check("\(mode): each visible pane owns its address bar and actual file view",
              left !== right && left.addressBar !== right.addressBar
              && left.addressBar.isDescendant(of: left.view) && right.addressBar.isDescendant(of: right.view)
              && (mode == .details ? left.fileView === left.fileList : left.fileView === left.iconGrid)
              && (mode == .details ? right.fileView === right.fileList : right.fileView === right.iconGrid))
        check("\(mode): both paths remain visible while the compatibility accessor follows focus",
              samePath(left.addressBar.url, leftURL) && samePath(right.addressBar.url, rightURL)
              && !left.addressBar.isHidden && !right.addressBar.isHidden && wc.tabs.addressBar === right.addressBar)

        for width: CGFloat in [1000, 680, 1120] {
            window.setContentSize(NSSize(width: width, height: 640))
            window.contentView?.layoutSubtreeIfNeeded()
            page.splitView.adjustSubviews()
            window.contentView?.layoutSubtreeIfNeeded()
            for pane in [left, right] { pane.addressBar.layoutSubtreeIfNeeded() }
            let leftBar = left.addressBar.convert(left.addressBar.bounds, to: nil)
            let rightBar = right.addressBar.convert(right.addressBar.bounds, to: nil)
            let leftFrame = left.view.convert(left.view.bounds, to: nil)
            let rightFrame = right.view.convert(right.view.bounds, to: nil)
            check("\(mode): address rows align with their panes at width \(Int(width))",
                  aligned(leftBar, with: leftFrame) && aligned(rightBar, with: rightFrame)
                  && leftBar.maxX <= rightBar.minX + 1 && abs(leftBar.minY - rightBar.minY) < 1,
                  "left=\(leftBar) in \(leftFrame); right=\(rightBar) in \(rightFrame)")
            check("\(mode): breadcrumb controls stay inside their own pane at width \(Int(width))",
                  [left, right].allSatisfy { pane in
                      !pane.addressBar.visibleNavigationFrames.isEmpty
                          && pane.addressBar.visibleNavigationFrames.allSatisfy {
                              $0.minX >= 0 && $0.maxX <= pane.addressBar.bounds.width + 1
                          }
                  })
        }

        left.nameFilter = "marker"
        right.nameFilter = "Beta"
        left.addressBar.beginEditing()
        check("\(mode): editing an inactive pane activates that owner and its field editor",
              wc.browser === left && wc.tabs.addressBar === left.addressBar
              && left.addressBar.isEditing && !right.addressBar.isEditing
              && left.addressBar.textField.currentEditor() is NSTextView
              && window.firstResponder === left.addressBar.textField.currentEditor()
              && samePath(left.currentURL, leftURL) && samePath(right.currentURL, rightURL))
        check("\(mode): the left relative address resolves from the left folder", left.addressBar.textField.commit("Alpha One"))
        await opened(left, at: leftChild)
        check("\(mode): left navigation clears only its own filter and updates only its own path",
              wc.browser === left && left.nameFilter.isEmpty && right.nameFilter == "Beta"
              && samePath(left.addressBar.url, leftChild) && samePath(right.addressBar.url, rightURL)
              && historyPaths(right) == [rightURL.path] && !left.addressBar.isEditing)
        check("\(mode): a direct inactive right address commit resolves against the right folder",
              right.addressBar.textField.commit("Beta One"))
        await opened(right, at: rightChild)
        check("\(mode): right address commit activates the right pane without retargeting the left",
              wc.browser === right && wc.tabs.addressBar === right.addressBar
              && samePath(left.currentURL, leftChild) && samePath(right.addressBar.url, rightChild)
              && historyPaths(left) == [leftURL.path, leftChild.path]
              && historyPaths(right) == [rightURL.path, rightChild.path])
        right.nameFilter = "needle"
        page.activate(left)
        left.goBack()
        await opened(left, at: leftURL)
        check("\(mode): Back in the left pane leaves the right history, selection filter and address intact",
              left.canGoForward && samePath(right.currentURL, rightChild)
              && right.history.index == 1 && right.nameFilter == "needle"
              && samePath(left.addressBar.url, leftURL) && samePath(right.addressBar.url, rightChild))
        left.goForward()
        await opened(left, at: leftChild)
        check("\(mode): Forward restores only the left location",
              samePath(left.addressBar.url, leftChild) && samePath(right.addressBar.url, rightChild)
              && right.nameFilter == "needle" && right.history.index == 1)
        left.goBack()
        await opened(left, at: leftURL)
        page.activate(right)
        right.goBack()
        await opened(right, at: rightURL)

        left.addressBar.beginEditing()
        check("\(mode): reopening the same address editor survives the old field-editor end callback",
              left.addressBar.isEditing && left.addressBar.textField.currentEditor() is NSTextView
              && window.firstResponder === left.addressBar.textField.currentEditor())
        typeText("Al", in: left.addressBar)
        await waitUntil("left path completion finishes") { !left.addressBar.textField.isCompletingPath }
        check("\(mode): left completion uses its own current directory",
              wc.browser === left && left.addressBar.textField.completion.isVisible
              && Set(left.addressBar.textField.completion.candidates) == ["Alpha One/", "Alternative/"])
        right.addressBar.beginEditing()
        check("\(mode): switching address editors cancels the earlier draft and popup without navigation",
              wc.browser === right && !left.addressBar.isEditing && !left.addressBar.textField.completion.isVisible
              && right.addressBar.isEditing && right.addressBar.textField.currentEditor() is NSTextView
              && window.firstResponder === right.addressBar.textField.currentEditor()
              && samePath(left.currentURL, leftURL) && samePath(right.currentURL, rightURL))
        typeText("Be", in: right.addressBar)
        await waitUntil("right path completion finishes") { !right.addressBar.textField.isCompletingPath }
        check("\(mode): the new editor completes from the other pane's directory",
              right.addressBar.textField.completion.isVisible && right.addressBar.textField.completion.candidates == ["Beta One/"])
        let third = wc.tabs.newTab(at: thirdURL)
        await opened(third, at: thirdURL)
        check("\(mode): switching tabs cancels every hidden pane editor and child popup",
              page.view.isHidden && wc.browser === third && wc.tabs.addressBar === third.addressBar
              && [left, right].allSatisfy { !$0.addressBar.isEditing && !$0.addressBar.textField.completion.isVisible }
              && samePath(left.currentURL, leftURL) && samePath(right.currentURL, rightURL))
        // The field editor belongs to the window and can send delayed end-edit
        // notifications after a tab changed; these must never navigate a pane.
        right.addressBar.textField.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification,
                                                                         object: right.addressBar.textField))
        check("\(mode): a delayed hidden-editor notification leaves the visible tab untouched",
              wc.browser === third && samePath(third.currentURL, thirdURL) && !third.addressBar.isEditing)
        wc.tabs.selectTab(at: 0)
        check("\(mode): returning to the split restores both original address bars",
              !page.view.isHidden && wc.tabs.currentPage === page && wc.browser === right
              && samePath(left.addressBar.url, leftURL) && samePath(right.addressBar.url, rightURL))

        let request = SearchRequest(rootURL: rightURL, name: "needle")
        right.startSearch(request)
        await searched(right, "recursive search finishes")
        right.nameFilter = "needle"
        right.fileView.select(urls: [needle])
        let rightHistory = historyPaths(right)
        check("\(mode): the right search finds its nested file by the exact URL",
              right.model.items.map { $0.url.standardizedFileURL.path } == [needle.standardizedFileURL.path]
              && right.fileView.selectedItems.map { $0.url.standardizedFileURL.path } == [needle.standardizedFileURL.path],
              "expected=\(needle.absoluteString); session=\(right.searchSession.results.map { $0.url.absoluteString }); "
              + "model=\(right.model.items.map { $0.url.absoluteString }); selected=\(right.fileView.selectedItems.map { $0.url.absoluteString }); "
              + "status=\(right.searchSession.status.message); mode=\(right.viewMode); filter=\(right.nameFilter); "
              + "group=\(right.groupKey); rows=\(right.fileList.tableView.numberOfRows); firstResponder=\(String(describing: window.firstResponder))")
        check("\(mode): left address navigation remains available beside recursive search",
              left.addressBar.textField.commit("Alpha One"))
        await opened(left, at: leftChild)
        check("\(mode): changing the other path preserves search results, request, filter and selection",
              wc.browser === left && right.isSearching && right.model.isSearchResults
              && right.searchSession.request == request && right.nameFilter == "needle"
              && right.fileView.selectedItems.map { $0.url.standardizedFileURL.path } == [needle.standardizedFileURL.path]
              && historyPaths(right) == rightHistory
              && samePath(right.addressBar.url, rightURL) && samePath(left.addressBar.url, leftChild))
        let rightCrumb = right.addressBar.subviews.compactMap { $0 as? NSButton }
            .first { $0.toolTip == rightURL.path }
        check("\(mode): the inactive search pane exposes its own location breadcrumb", rightCrumb != nil)
        rightCrumb?.performClick(nil)
        await opened(right, at: rightURL)
        check("\(mode): clicking the inactive breadcrumb activates and navigates only its owner",
              wc.browser === right && !right.isSearching && samePath(left.currentURL, leftChild)
              && samePath(right.addressBar.url, rightURL))

        let archiveFolder = archive.appendingPathComponent("Archive Documents")
        let archiveInner = archiveFolder.appendingPathComponent("Inner")
        check("\(mode): the inactive pane accepts a logical ZIP address", left.addressBar.textField.commit(archiveFolder.path))
        await opened(left, at: archiveFolder)
        check("\(mode): both bars distinguish archive and ordinary locations",
              wc.browser === left && left.isBrowsingArchive && !right.isBrowsingArchive
              && samePath(left.addressBar.url, archiveFolder) && samePath(right.addressBar.url, rightURL)
              && left.addressBar.segmentTitles.suffix(2) == [archive.lastPathComponent, "Archive Documents"])
        left.addressBar.beginEditing()
        check("\(mode): ZIP address editing shows the original logical location",
              left.addressBar.textField.stringValue == archiveFolder.path)
        check("\(mode): ZIP relative navigation resolves inside its owning archive", left.addressBar.textField.commit("Inner"))
        await opened(left, at: archiveInner)
        check("\(mode): ZIP member navigation leaves the ordinary pane path and history intact",
              samePath(left.addressBar.url, archiveInner) && samePath(right.addressBar.url, rightURL)
              && left.isBrowsingArchive && left.fileView.isReadOnly && historyPaths(right) == rightHistory)
        left.goBack()
        await opened(left, at: archiveFolder)
        check("\(mode): ZIP Back updates that pane's logical address independently",
              samePath(left.addressBar.url, archiveFolder) && samePath(right.currentURL, rightURL))
    }

    /// Every folder holds marker.txt, so an empty listing is never the right one.
    @discardableResult
    @MainActor private static func makeFolder(_ path: String, in workspace: SmokeWorkspace) throws -> URL {
        try workspace.file(path + "/marker.txt", "listing marker")
        return workspace.root.appendingPathComponent(path)
    }

    @MainActor private static func opened(_ pane: BrowserViewController, at url: URL) async {
        await listed(pane, at: url)
        guard pane.model.allNodes.contains(where: { $0.item.name == "marker.txt" }) else {
            fail("the listing of \(url.lastPathComponent) holds its marker")
        }
    }

    @MainActor private static func minimumWidthControls(at url: URL) {
        let bar = BreadcrumbBar(frame: NSRect(x: 0, y: 0, width: 160, height: BreadcrumbBar.height))
        bar.url = url
        bar.layoutSubtreeIfNeeded()
        let controls = bar.visibleNavigationFrames
        check("captions, folder menus and overflow all fit a 160-point pane",
              bar.hasOverflowMenu && !controls.isEmpty
              && controls.allSatisfy { $0.minX >= 0 && $0.maxX <= 160 && $0.width >= 0 },
              "controls=\(controls)")
        let originalSubviews = bar.subviews.map(ObjectIdentifier.init)
        for width: CGFloat in [220, 360, 160, 160] {
            bar.frame.size.width = width
            bar.needsLayout = true
            bar.layoutSubtreeIfNeeded()
            check("repeated breadcrumb layout reuses its controls at width \(Int(width))",
                  bar.subviews.map(ObjectIdentifier.init) == originalSubviews
                  && bar.visibleNavigationFrames.allSatisfy { $0.minX >= 0 && $0.maxX <= width + 1 })
        }
    }

    private static func aligned(_ bar: NSRect, with pane: NSRect) -> Bool {
        bar.width > 100 && abs(bar.minX - pane.minX) < 1 && abs(bar.maxX - pane.maxX) < 1
            && abs(bar.height - BreadcrumbBar.height) < 1 && bar.minY >= pane.minY && bar.maxY <= pane.maxY + 1
    }

    private static func historyPaths(_ browser: BrowserViewController) -> [String] {
        browser.history.entries.map { $0.url.standardizedFileURL.path }
    }
}
