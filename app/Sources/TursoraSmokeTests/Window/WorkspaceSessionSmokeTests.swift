import AppKit
@testable import TursoraKit

/// Exercises saved workspaces through real windows and fresh controller trees.
/// Every fixture owns its directory-view store; no user's session file is opened.
enum WorkspaceSessionSmokeTests: SmokeSuite {
    static let name = "Workspace session UI"
    static let checkPrefix = "workspace UI: "

    @MainActor static func run() async throws {
        geometryChecks()
        try newWindowSize()
        for mode: ViewMode in [.details, .icons] { try await roundTrip(mode: mode) }
        try await searchRestoration()
        try await archiveRestoration()
        try await unavailableLocations()
        try await backgroundChanges()
        try await applicationLifecycle()
    }

    /// Five folders, each holding needle.txt.
    @MainActor private struct Folders {
        let left, right, other, nested, extra: URL
        init(in workspace: SmokeWorkspace) throws {
            func make(_ name: String) throws -> URL {
                try workspace.file("\(name)/needle.txt", "workspace fixture")
                return try workspace.folder(name)
            }
            left = try make("Left")
            right = try make("Right")
            other = try make("Other")
            nested = try make("Nested")
            extra = try make("Extra")
        }
    }

    @MainActor private static func roundTrip(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("workspace-ui")
        defer { workspace.remove() }
        let folders = try Folders(in: workspace)
        let original = workspace.openWindow(at: folders.left, key: true)
        let tabs = original.tabs
        let comparison = tabs.currentPage
        let left = comparison.active
        await listed(left, at: folders.left)
        left.navigate(to: folders.nested); await listed(left, at: folders.nested)
        left.navigate(to: folders.left); await listed(left, at: folders.left)
        let right = comparison.split(with: folders.right)
        await listed(right, at: folders.right)
        left.setViewMode(mode); right.setViewMode(mode)
        left.setGroupKey(.kind)
        right.setGroupKey(.dateModified)
        left.nameFilter = "needle"
        left.fileView.select(urls: [folders.left.appendingPathComponent("needle.txt")])
        let expectedActive = mode == .details ? 0 : 1
        comparison.activate(comparison.panes[expectedActive])
        original.window?.makeFirstResponder(comparison.active.focusView)
        tabs.setTitle("  Daily comparison  ", for: comparison)
        check("\(mode): configured split keeps the chosen physical side", comparison.activeIndex == expectedActive)

        let other = tabs.newTab(at: folders.other); await listed(other, at: folders.other)
        let nested = tabs.newTab(at: folders.nested); await listed(nested, at: folders.nested)
        tabs.moveTab(from: 2, to: 0)
        check("\(mode): reordering keeps the selected page by identity", tabs.current === nested && tabs.currentIndex == 0)
        tabs.selectTab(at: 1)
        check("\(mode): reselecting comparison focuses its saved side", tabs.currentPage === comparison && original.window?.firstResponder === comparison.active.focusView)
        check("\(mode): closing a background tab retains selected comparison", tabs.closeTab(at: 2) && tabs.currentPage === comparison)
        let extra = tabs.newTab(at: folders.extra, activate: false)
        await listed(extra, at: folders.extra)
        check("\(mode): background tab creation retains selected comparison", tabs.count == 3 && tabs.currentPage === comparison)
        comparison.setWorkspaceSplitFraction(mode == .details ? 0.37 : 0.63)
        original.window?.contentView?.layoutSubtreeIfNeeded()
        var sidebarAncestor = original.sidebar.view.superview
        while let view = sidebarAncestor, !(view is NSSplitView) { sidebarAncestor = view.superview }
        guard let sidebarSplit = sidebarAncestor as? NSSplitView else { fail("\(mode): sidebar is installed in its native split view") }
        sidebarSplit.setPosition(245, ofDividerAt: 0)
        original.window?.contentView?.layoutSubtreeIfNeeded()
        if mode == .icons { original.toggleSidebar(nil) }
        let undo = original.window!.undoManager!
        undo.registerUndo(withTarget: left) { _ in }
        let captured = original.workspaceSessionState
        check("\(mode): capture preserves tab order after reorder and close", captured.tabs.map { $0.panes[0].url } == [folders.nested, folders.left, folders.extra])
        check("\(mode): capture saves selected tab and split sides", captured.selectedTabIndex == 1 && captured.tabs[1].panes.map(\.url) == [folders.left, folders.right] && captured.tabs[1].activePaneIndex == expectedActive)
        check("\(mode): capture saves normalized custom title", captured.tabs[1].customTitle == "Daily comparison" && captured.tabs[0].customTitle == nil)
        check("\(mode): capture saves non-equal divider position", abs(captured.tabs[1].splitFraction - (mode == .details ? 0.37 : 0.63)) < 0.015)
        let sidebarDetail = "saved=\(captured.sidebarWidth), collapsed=\(captured.sidebarCollapsed), sidebar=\(original.sidebar.view.frame), "
            + "parent=\(String(describing: original.sidebar.parent)), splitBounds=\(sidebarSplit.bounds), "
            + "arranged=\(sidebarSplit.arrangedSubviews.map(\.frame))"
        check("\(mode): capture saves sidebar visibility and expanded width", captured.sidebarCollapsed == (mode == .icons) && abs(captured.sidebarWidth - 245) < 2, sidebarDetail)
        check("\(mode): capture records actual window geometry", captured.frame != nil && frame(captured.frame!) == original.window!.frame)
        check("\(mode): fixture includes transient state to discard", left.history.entries.count == 3 && left.isFiltering && !left.fileView.selectedItems.isEmpty && undo.canUndo && tabs.canReopenClosedTab)

        let relaunched = try RelaunchedWindow(workspace, restoring: captured)
        defer { relaunched.close() }
        let restored = relaunched.controller
        await allListed(restored, state: captured)
        let freshComparison = restored.tabs.pages[1]
        check("\(mode): restore replaces the initial tab without adding Home", restored.tabs.count == 3 && restored.tabs.pages.map { $0.panes[0].currentURL } == [folders.nested, folders.left, folders.extra])
        check("\(mode): restored pages and panes have fresh ownership", freshComparison !== comparison && freshComparison.panes[0] !== left && freshComparison.panes[1] !== right && freshComparison.panes.allSatisfy { $0.host === restored })
        check("\(mode): restore selects correct tab and active pane", restored.tabs.currentIndex == 1 && restored.browser === freshComparison.panes[expectedActive] && freshComparison.activeIndex == expectedActive)
        check("\(mode): restored keyboard focus agrees with active marker", restored.window?.firstResponder === restored.browser.focusView)
        check("\(mode): exactly the selected page is visible", restored.tabs.pages.enumerated().allSatisfy { $0.element.view.isHidden == ($0.offset != 1) })
        check("\(mode): labels and physical pane paths are restored", restored.tabs.tabBar.titles == ["Nested", "Daily comparison", "Extra"] && freshComparison.panes.map { $0.addressBar.url } == [folders.left, folders.right])
        check("\(mode): sidebar state is applied to actual layout", restored.sidebarPane.isCollapsed == captured.sidebarCollapsed && abs(restored.workspaceSessionState.sidebarWidth - captured.sidebarWidth) < 2)
        check("\(mode): split divider is applied after window layout", abs(freshComparison.workspaceSplitFraction - captured.tabs[1].splitFraction) < 0.015 && freshComparison.panes.allSatisfy { $0.view.bounds.width >= 159 })
        check("\(mode): window frame survives the round trip", restored.window!.frame == frame(captured.frame!))
        check("\(mode): directory-view preferences still choose the actual view", freshComparison.panes.allSatisfy { $0.viewMode == mode && ($0.fileView is IconGridViewController) == (mode == .icons) })
        check("\(mode): independently stored folder grouping survives", freshComparison.panes[0].model.groupKey == .kind && freshComparison.panes[1].model.groupKey == .dateModified)
        check("\(mode): history and local filters restart cleanly", restored.tabs.pages.flatMap(\.panes).allSatisfy { $0.history.entries.count == 1 && !$0.isFiltering })
        check("\(mode): selection returns without replaying undo or the closed-tab pool",
              freshComparison.panes[0].fileView.selectedItems.map(\.name) == ["needle.txt"]
                && restored.window?.undoManager?.canUndo == false && !restored.tabs.canReopenClosedTab)
        check("\(mode): originals retain their transient state independently", left.history.entries.count == 3 && left.isFiltering && undo.canUndo)

        restored.restoreWorkspaceSession(try captured.decodedCopy())
        await allListed(restored, state: captured)
        check("\(mode): repeated restoration stays at three tabs", restored.tabs.count == 3 && restored.tabs.pages.map { $0.panes[0].currentURL } == [folders.nested, folders.left, folders.extra])
        check("\(mode): repeated restoration retains active side and focus", restored.tabs.currentIndex == 1 && restored.tabs.currentPage.activeIndex == expectedActive && restored.window?.firstResponder === restored.browser.focusView)
        check("\(mode): recapture retains durable tab values", restored.workspaceSessionState.tabs.enumerated().allSatisfy {
            let expected = captured.tabs[$0.offset]
            return $0.element.panes == expected.panes && $0.element.customTitle == expected.customTitle
                && $0.element.activePaneIndex == expected.activePaneIndex && abs($0.element.splitFraction - expected.splitFraction) < 0.015
        })
        let resizedPage = restored.tabs.currentPage
        resizedPage.setWorkspaceSplitFraction(0.7)
        let wideFrame = restored.window!.frame
        var narrowFrame = wideFrame
        narrowFrame.size.width = 560
        restored.window?.setFrame(narrowFrame, display: false)
        restored.window?.contentView?.layoutSubtreeIfNeeded()
        check("\(mode): narrow layout keeps the requested ratio", abs(resizedPage.workspaceSplitFraction - 0.7) < 0.001)
        check("\(mode): narrow layout leaves both panes visible", resizedPage.panes.allSatisfy { $0.view.bounds.width > 120 })
        restored.tabs.selectTab(at: 0)
        restored.window?.setFrame(wideFrame, display: false)
        restored.window?.contentView?.layoutSubtreeIfNeeded()
        restored.tabs.selectTab(at: 1)
        restored.window?.contentView?.layoutSubtreeIfNeeded()
        let usableWidth = resizedPage.splitView.bounds.width - resizedPage.splitView.dividerThickness
        check("\(mode): background resize retains the requested ratio", abs(restored.workspaceSessionState.tabs[1].splitFraction - 0.7) < 0.001)
        check("\(mode): wide layout returns the divider to its saved proportion", usableWidth > 0 && abs(resizedPage.panes[0].view.frame.width / usableWidth - 0.7) < 0.015)
        check("\(mode): returning to resized background split restores focus", restored.window?.firstResponder === resizedPage.active.focusView)
    }

    @MainActor private static func searchRestoration() async throws {
        let workspace = try SmokeWorkspace("workspace-search")
        defer { workspace.remove() }
        let folders = try Folders(in: workspace)
        let original = workspace.openWindow(at: folders.left, key: true)
        await listed(original.browser, at: folders.left)
        let request = SearchRequest(rootURL: folders.nested, name: "needle", kind: .document)
        original.browser.startSearch(request)
        await searched(original.browser)
        let right = original.tabs.currentPage.split(with: folders.right)
        await listed(right, at: folders.right)
        original.tabs.currentPage.activate(original.tabs.currentPage.panes[0])
        let captured = original.workspaceSessionState
        check("search capture retains origin separately from search scope", captured.tabs[0].panes[0].url == folders.left && captured.tabs[0].panes[0].search == request)
        check("search capture keeps the ordinary peer pane ordinary", captured.tabs[0].panes[1].search == nil && captured.tabs[0].panes[1].url == folders.right)
        let freshResult = try workspace.file("Nested/new-needle.txt", "created after the session snapshot")
        let restored = workspace.openWindow(key: true)
        restored.restoreWorkspaceSession(captured)
        let pane = restored.tabs.currentPage.panes[0]
        await searched(pane)
        await listed(restored.tabs.currentPage.panes[1], at: folders.right)
        check("restored search re-runs saved conditions", pane.searchSession.request == request && pane.model.items.contains { samePath($0.url, freshResult) }, "request=\(String(describing: pane.searchSession.request)), expected=\(request), status=\(pane.searchSession.status.message), items=\(pane.model.items.map(\.url)), fresh=\(freshResult)")
        check("restored search results use real file URLs", pane.model.items.allSatisfy { $0.url.isFileURL && samePath($0.url.deletingLastPathComponent(), folders.nested) })
        check("restored search preserves the original browsing location", pane.currentURL == folders.left && pane.history.entries.count == 1)
        check("restored search has active keyboard focus", restored.browser === pane && restored.window?.firstResponder === pane.focusView)
        check("restored search leaves the peer pane unswitched", !restored.tabs.currentPage.panes[1].isSearching && restored.tabs.currentPage.panes[1].currentURL == folders.right)
        check("restored search exposes its conditions and title", pane.searchPanel.isShowingOptions && restored.tabs.tabBar.titles[0] == "Search: needle | Right")
        pane.closeSearch()
        await listed(pane, at: folders.left)
        check("closing restored search returns to the original directory", !pane.isSearching && pane.currentURL == folders.left && restored.workspaceSessionState.tabs[0].panes[0].search == nil)
        check("closing a restored search leaves the original search intact", original.tabs.currentPage.panes[0].isSearching && original.tabs.currentPage.panes[0].searchSession.request == request)
    }

    @MainActor private static func unavailableLocations() async throws {
        let workspace = try SmokeWorkspace("workspace-unavailable")
        defer { workspace.remove() }
        let folders = try Folders(in: workspace)
        let missing = workspace.root.appendingPathComponent("unmounted-or-renamed", isDirectory: true)
        let regularFile = try workspace.file("no-longer-a-folder", "a file now occupies the old folder path")
        let state = WorkspaceWindowState(tabs: [
            WorkspaceTabState(panes: [WorkspacePaneState(url: folders.left), WorkspacePaneState(url: missing)], activePaneIndex: 1),
            WorkspaceTabState(panes: [WorkspacePaneState(url: regularFile)], activePaneIndex: 0)
        ], selectedTabIndex: 0)
        let wc = workspace.openWindow(key: true)
        wc.restoreWorkspaceSession(state)
        await allListed(wc, state: state, unavailable: [missing, regularFile])
        let missingPane = wc.tabs.pages[0].panes[1]
        let replacedPane = wc.tabs.pages[1].active
        await waitUntil("missing directory displays an inline error") { visibleError(in: missingPane) }
        wc.tabs.selectTab(at: 1)
        await waitUntil("file replacing a directory displays an inline error") { visibleError(in: replacedPane) }
        check("unavailable locations retain their saved URLs", missingPane.currentURL?.path == missing.path && replacedPane.currentURL == regularFile && wc.workspaceSessionState.tabs[0].panes[1].url.path == missing.path)
        check("unavailable locations do not replace healthy peers", wc.tabs.pages[0].panes[0].currentURL == folders.left && !wc.tabs.pages[0].panes[0].model.items.isEmpty)
        check("unavailable locations keep their slots and active side", wc.tabs.count == 2 && wc.tabs.pages[0].isSplit && wc.tabs.pages[0].activeIndex == 1)
        check("unavailable location errors never open a modal or sheet", NSApp.modalWindow == nil && wc.window?.attachedSheet == nil)
        try workspace.file("unmounted-or-renamed/returned.txt", "available again")
        wc.tabs.selectTab(at: 0)
        missingPane.reload()
        await waitUntil("previously missing location can be refreshed") { missingPane.model.items.contains { $0.name == "returned.txt" } }
        check("refresh retains the recovered pane's identity and location", wc.browser === missingPane && missingPane.currentURL?.path == missing.path && wc.tabs.count == 2)
        missingPane.navigate(to: folders.right)
        await listed(missingPane, at: folders.right)
        check("navigation out of unavailable location clears inline failure", !visibleError(in: missingPane) && wc.workspaceSessionState.tabs[0].panes[1].url == folders.right)
    }

    @MainActor private static func archiveRestoration() async throws {
        let manager = FileManager.default
        let workspace = try SmokeWorkspace("workspace-zip")
        var extracted: [ArchiveBrowsingSession] = []
        defer {
            workspace.remove()
            // Release only snapshots prepared by this fixture. Closing the
            // shared registry would disable subsequent archive smoke tests.
            extracted.forEach { $0.close() }
        }
        let folders = try Folders(in: workspace)
        try workspace.file("ZIP # 会话/Nested/note.txt", "restored ZIP content")
        let archive = try await SmokeFixtures.compress([workspace.root.appendingPathComponent("ZIP # 会话")], to: workspace.root)
        let archiveBytes = try Data(contentsOf: archive)
        let logical = archive.appendingPathComponent("ZIP # 会话/Nested")
        useShippedDefault(forKey: "experimentalZIPBrowsingEnabled")
        check("ZIP sessions restore with the fresh browsing default", AppPreferences.shared.experimentalZIPBrowsingEnabled)
        let original = workspace.openWindow(at: folders.left, key: true)
        await listed(original.browser, at: folders.left)
        original.browser.navigate(to: logical)
        let pending = original.workspaceSessionState
        check("ZIP navigation captures the logical destination while extraction is pending", original.browser.isPreparingArchive && pending.tabs[0].panes[0].url.path == logical.path)
        await listed(original.browser, at: logical)
        guard let firstSession = ArchiveWorkspace.shared.session(for: logical) else { fail("ZIP fixture prepares a retained snapshot") }
        extracted.append(firstSession)
        let physical = try ArchiveWorkspace.shared.physicalURL(for: logical)
        original.browser.navigate(to: physical)
        await listed(original.browser, at: logical)
        let captured = original.workspaceSessionState
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let encoded = try encoder.encode(captured)
        let document = String(decoding: encoded, as: UTF8.self)
        check("ZIP capture maps private snapshot navigation back to its logical archive path", captured.tabs[0].panes[0].url.path == logical.path && !document.contains(firstSession.storageURL.path) && !document.contains(firstSession.rootURL.path))
        check("ZIP capture retains a read-only ordinary navigation entry", captured.tabs[0].panes[0].search == nil && original.browser.isBrowsingArchive && !original.browser.canModifyCurrentLocation)
        workspace.close(original)
        firstSession.close()
        // Closing removes storage at once when nothing is extracting, and once
        // a running extraction has stopped otherwise (D96); a listing of the
        // same folder can still be in flight here.
        await waitUntil("the first private extraction is removed", detail: { firstSession.storageURL.path }) {
            !manager.fileExists(atPath: firstSession.storageURL.path)
        }
        check("ZIP fixture removes its first private extraction before restoration", !manager.fileExists(atPath: firstSession.storageURL.path) && ArchiveWorkspace.shared.session(for: logical) == nil)

        let restored = workspace.openWindow(at: folders.extra, key: true)
        restored.restoreWorkspaceSession(try JSONDecoder().decode(WorkspaceWindowState.self, from: encoded))
        check("ZIP restoration starts a fresh extraction and preserves pending capture", restored.browser.isPreparingArchive && restored.workspaceSessionState.tabs[0].panes[0].url.path == logical.path)
        await listed(restored.browser, at: logical)
        guard let secondSession = ArchiveWorkspace.shared.session(for: logical) else { fail("restored ZIP prepares a fresh snapshot") }
        extracted.append(secondSession)
        check("ZIP restoration creates a different private snapshot", secondSession !== firstSession && secondSession.rootURL != firstSession.rootURL && manager.fileExists(atPath: secondSession.rootURL.path))
        check("restored ZIP displays original content using logical file URLs", restored.browser.model.items.map(\.name) == ["note.txt"] && restored.browser.model.items.allSatisfy { $0.url.path.hasPrefix(logical.path + "/") && $0.isArchiveEntry })
        // The folder on screen is prefetched in the background (D102).
        await waitUntil("the restored folder is prefetched") { restored.browser.model.items.first?.publishedContentURL != nil }
        let readable = restored.browser.model.items.first?.publishedContentURL
        let contents = try readable.map { try String(contentsOf: $0) }
        check("restored ZIP reads the re-extracted file", contents == "restored ZIP content")
        check("restored ZIP retains fresh history and active keyboard focus", restored.browser.history.entries.count == 1 && restored.window?.firstResponder === restored.browser.focusView && restored.browser.isBrowsingArchive && !restored.browser.canModifyCurrentLocation)

        AppPreferences.shared.experimentalZIPBrowsingEnabled = false
        let disabled = workspace.openWindow(at: folders.left, key: true)
        disabled.restoreWorkspaceSession(captured)
        await listed(disabled.browser, at: archive.deletingLastPathComponent())
        check("disabled ZIP restoration opens the archive's enclosing folder", !disabled.browser.isBrowsingArchive && disabled.workspaceSessionState.tabs[0].panes[0].url.path == archive.deletingLastPathComponent().path && disabled.tabs.count == 1)
        check("disabled ZIP restoration leaves the existing read-only pane intact", restored.browser.isBrowsingArchive && restored.browser.currentURL?.path == logical.path)
        let plainZIP = try workspace.folder("ordinary-folder.zip")
        disabled.restoreWorkspaceSession(WorkspaceWindowState(tabs: [WorkspaceTabState(panes: [WorkspacePaneState(url: plainZIP)])]))
        await listed(disabled.browser, at: plainZIP)
        check("an ordinary directory ending in zip restores normally with the experiment off", disabled.browser.currentURL?.path == plainZIP.path && !disabled.browser.isBrowsingArchive)
        check("session restoration never modifies the source archive", try Data(contentsOf: archive) == archiveBytes)

        workspace.close(restored)
        secondSession.close()
        try manager.removeItem(at: archive)
        for enabled in [false, true] {
            AppPreferences.shared.experimentalZIPBrowsingEnabled = enabled
            let missing = workspace.openWindow(at: folders.right, key: true)
            missing.restoreWorkspaceSession(captured)
            await listingFailed(missing.browser, at: logical)
            await waitUntil("missing ZIP shows an inline location error") { visibleError(in: missing.browser) }
            check("missing ZIP retains its full logical location with the experiment \(enabled ? "on" : "off")", missing.browser.currentURL?.path == logical.path && missing.workspaceSessionState.tabs[0].panes[0].url.path == logical.path && missing.tabs.count == 1)
            check("missing ZIP restoration never presents a modal or sheet", NSApp.modalWindow == nil && missing.window?.attachedSheet == nil)
        }

        let corruptZIP = try workspace.file("corrupt-workspace.zip", "not an archive")
        let failed = workspace.openWindow(at: folders.left, key: true)
        await listed(failed.browser, at: folders.left)
        failed.browser.navigate(to: corruptZIP)
        await waitUntil("corrupt ZIP preparation finishes") { !failed.browser.isPreparingArchive }
        check("failed ZIP navigation retains the currently displayed ordinary location", failed.browser.currentURL?.path == folders.left.path && !failed.browser.isBrowsingArchive && failed.workspaceSessionState.tabs[0].panes[0].url.path == folders.left.path)
        // Restored into a damaged ZIP, a pane has no listing at all; copies of
        // it still belong to the location it shows, not to Home.
        let damaged = corruptZIP.appendingPathComponent("Inner")
        let unlisted = workspace.openWindow(at: folders.right, key: true)
        unlisted.restoreWorkspaceSession(WorkspaceWindowState(tabs: [WorkspaceTabState(panes: [WorkspacePaneState(url: damaged)])]))
        await waitUntil("restored corrupt ZIP reports its failure") { unlisted.browser.navigator.failedURL != nil }
        check("a pane restored into a corrupt ZIP has no listing", unlisted.browser.currentURL == nil)
        check("a tab snapshot of that pane keeps its logical location", TabPaneSnapshot(unlisted.browser).url.path == damaged.path,
              TabPaneSnapshot(unlisted.browser).url.path)
        let copy = unlisted.tabs.currentPage.split()
        check("splitting that pane opens the same location", copy.workspacePaneState.url.path == damaged.path,
              copy.workspacePaneState.url.path)
        let afterFailureRequest = SearchRequest(rootURL: folders.left, name: "needle")
        failed.browser.startSearch(afterFailureRequest)
        await searched(failed.browser)
        let afterFailureState = failed.workspaceSessionState
        check("a search after failed ZIP navigation captures the displayed directory as origin", afterFailureState.tabs[0].panes[0].url.path == folders.left.path && afterFailureState.tabs[0].panes[0].search == afterFailureRequest)
        let freshSearch = workspace.openWindow(at: folders.extra, key: true)
        freshSearch.restoreWorkspaceSession(afterFailureState)
        await searched(freshSearch.browser)
        check("restoring a search after failed ZIP navigation returns to its ordinary origin", freshSearch.browser.currentURL?.path == folders.left.path && freshSearch.browser.searchSession.request == afterFailureRequest && freshSearch.browser.model.items.map(\.name) == ["needle.txt"])
    }

    @MainActor private static func backgroundChanges() async throws {
        let workspace = try SmokeWorkspace("workspace-changes")
        defer { workspace.remove() }
        let folders = try Folders(in: workspace)
        let wc = workspace.openWindow(at: folders.left, key: true)
        await listed(wc.browser, at: folders.left)
        var changes = 0
        wc.onSessionChanged = { changes += 1 }
        var baseline = changes
        let left = wc.browser
        let right = wc.tabs.currentPage.split(with: folders.right)
        await listed(right, at: folders.right)
        check("creating a split reports a session change", changes > baseline)
        baseline = changes
        wc.tabs.currentPage.activate(left)
        check("switching active side reports a session change", changes > baseline)
        baseline = changes
        right.navigate(to: folders.other); await listed(right, at: folders.other)
        check("inactive peer navigation reports a session change", changes > baseline && wc.browser === left)
        baseline = changes
        let background = wc.tabs.newTab(at: folders.nested, activate: false)
        await listed(background, at: folders.nested)
        check("adding a background tab reports a session change", changes > baseline && wc.browser === left)
        let backgroundPage = wc.tabs.pages[1]
        baseline = changes
        background.navigate(to: folders.extra); await listed(background, at: folders.extra)
        check("background tab navigation reports a session change", changes > baseline && wc.browser === left && wc.workspaceSessionState.tabs[1].panes[0].url == folders.extra)
        baseline = changes
        wc.tabs.setTitle("Background work", for: backgroundPage)
        check("background rename reports a session change", changes > baseline && wc.workspaceSessionState.tabs[1].customTitle == "Background work")
        baseline = changes
        wc.tabs.moveTab(from: 1, to: 0)
        check("tab reorder reports a session change without switching pages", changes > baseline && wc.tabs.currentIndex == 1 && wc.browser === left)
        baseline = changes
        let split = wc.tabs.currentPage.splitView
        split.setPosition((split.bounds.width - split.dividerThickness) * 0.4, ofDividerAt: 0)
        check("divider adjustment reports a session change", changes > baseline && abs(wc.workspaceSessionState.tabs[1].splitFraction - 0.4) < 0.015)
        guard let columns = (wc.tabs.parent as? NSSplitViewController)?.splitView else { fail("the tabs stand beside the sidebar") }
        baseline = changes
        columns.setPosition(250, ofDividerAt: 0)
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        check("sidebar divider adjustment reports a session change", changes > baseline && abs(wc.workspaceSessionState.sidebarWidth - 250) < 1,
              "\(wc.workspaceSessionState.sidebarWidth)")
        baseline = changes
        wc.toggleSidebar(nil)
        check("sidebar collapse reports a session change", changes > baseline && wc.workspaceSessionState.sidebarCollapsed)
        baseline = changes
        wc.tabs.selectTab(at: 0)
        check("tab selection reports a session change", changes > baseline && wc.workspaceSessionState.selectedTabIndex == 0)
        baseline = changes
        wc.tabs.closeTab(at: 0)
        check("closing a tab reports a session change", changes > baseline && wc.workspaceSessionState.tabs.count == 1)
        // A removed page may finish work later. Its old callback must not turn
        // a closed tab back into persisted state or change the active window.
        // Lay out the page now shown first: that scrolls it, a change of its own.
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        baseline = changes
        background.navigate(to: folders.right); await listed(background, at: folders.right)
        check("late navigation from a closed page cannot affect session state", changes == baseline && wc.workspaceSessionState.tabs.count == 1 && wc.browser === left)
        baseline = changes
        wc.tabs.toggleSplit()
        check("closing a pane reports the surviving location", changes > baseline && wc.workspaceSessionState.tabs[0].panes.count == 1 && wc.browser === right)
        wc.toggleSidebar(nil)
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        workspace.close(wc)
        baseline = changes
        columns.setPosition(200, ofDividerAt: 0)
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        check("the sidebar of a closed window moves without a session change", changes == baseline && abs(wc.sidebar.view.frame.width - 200) < 1,
              "\(wc.sidebar.view.frame.width)")
    }

    /// Issue #40: a new window opens at the default size, a remembered frame
    /// is restored over it once content and toolbar are attached, and the
    /// minimum-size frame the bug saved is discarded. Smoke windows have no
    /// autosave name (it would write the production domain), so the restore
    /// step is supplied here through the same seam AppKit's autosave uses.
    @MainActor private static func newWindowSize() throws {
        let workspace = try SmokeWorkspace("window-size")
        defer { workspace.remove() }
        // Built here, since `openWindow` chooses a size.
        let fresh = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: workspace.root,
                                         viewPropertiesStore: workspace.viewProperties)
        defer { workspace.close(fresh) }
        guard let window = fresh.window else { fail("window size: a new window exists") }
        check("window size: a new window opens at the default content size, not the content's own",
              window.contentRect(forFrameRect: window.frame).size == WindowPlacement.defaultContentSize,
              "\(window.contentRect(forFrameRect: window.frame).size)")
        check("window size: a smoke window has no autosave name", window.frameAutosaveName.isEmpty && WindowPlacement.frameAutosaveName == nil)
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let remembered = NSRect(x: screen.minX + 40, y: screen.minY + 40,
                                width: min(1200, screen.width - 80), height: min(760, screen.height - 80))
        WindowPlacement.applyInitialFrame(to: window) { $0.setFrame(remembered, display: false) }
        check("window size: a remembered frame is restored over the default", window.frame == remembered,
              "\(window.frame) vs \(remembered)")
        let collapsed = "\(Int(screen.minX + 100)) \(Int(screen.minY + 100)) \(Int(window.minSize.width)) \(Int(window.minSize.height)) "
            + "\(Int(screen.minX)) \(Int(screen.minY)) \(Int(screen.width)) \(Int(screen.height))"
        WindowPlacement.applyInitialFrame(to: window) { $0.setFrame(from: collapsed) }
        check("window size: the minimum-size frame issue #40 saved is discarded for the default",
              window.contentRect(forFrameRect: window.frame).size == WindowPlacement.defaultContentSize,
              "\(window.frame) from \(collapsed)")
        cascadeChecks(screen: screen)
        check("window size: a descriptor's size is its third and fourth fields",
              WindowPlacement.descriptorSize("210 687 560 360 0 0 1920 1050") == NSSize(width: 560, height: 360)
              && WindowPlacement.descriptorSize("garbage") == nil)
        let minimum = NSSize(width: 560, height: 360)
        check("window size: only a frame at the minimum in both directions counts as collapsed",
              WindowPlacement.isCollapsedFrame(minimum, minimum: minimum)
              && !WindowPlacement.isCollapsedFrame(NSSize(width: 560, height: 700), minimum: minimum)
              && !WindowPlacement.isCollapsedFrame(NSSize(width: 900, height: 360), minimum: minimum))
    }

    /// File ▸ New Window cascades from the last window without moving it: a
    /// move, even to where the window already is, untiles a tiled window
    /// (measured in the packaged app). Tiling cannot be reached headlessly,
    /// so the check counts frame changes on the window cascaded from.
    @MainActor private static func cascadeChecks(screen: NSRect) {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let last = FrameCountingWindow(contentRect: NSRect(x: screen.minX + 60, y: screen.minY + 60, width: 900, height: 600),
                                       styleMask: style, backing: .buffered, defer: true)
        let next = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: style, backing: .buffered, defer: true)
        last.isReleasedWhenClosed = false
        next.isReleasedWhenClosed = false
        let anchor = last.frame
        last.frameChanges = 0
        WindowPlacement.cascade(next, from: last)
        check("window size: a new window cascades without moving the window it cascades from",
              last.frameChanges == 0 && last.frame == anchor, "\(last.frameChanges) frame changes, \(last.frame) vs \(anchor)")
        check("window size: a new window opens one step down and to the right of the last",
              next.frame.minX > anchor.minX && next.frame.maxY < anchor.maxY
              && next.frame.minX - anchor.minX < 80 && anchor.maxY - next.frame.maxY < 80,
              "\(next.frame) from \(anchor)")
    }

    private static func geometryChecks() {
        let primary = NSRect(x: 0, y: 25, width: 1440, height: 850)
        let secondary = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let minimum = NSSize(width: 560, height: 360)
        func constrain(_ frame: NSRect, screens: [NSRect] = []) -> NSRect {
            WindowPlacement.constrainedFrame(frame, visibleFrames: screens.isEmpty ? [primary] : screens, minimumSize: minimum)
        }
        let intact = NSRect(x: 100, y: 150, width: 1000, height: 640)
        check("on-screen saved geometry is unchanged", constrain(intact) == intact)
        let secondaryFrame = NSRect(x: -1700, y: 100, width: 1000, height: 640)
        check("negative-origin connected displays retain their windows", constrain(secondaryFrame, screens: [primary, secondary]) == secondaryFrame)
        check("a removed display's window becomes fully reachable", primary.contains(constrain(NSRect(x: 3000, y: 200, width: 1000, height: 640))))
        check("a window below the visible display is moved back", primary.contains(constrain(NSRect(x: 100, y: -900, width: 1000, height: 640))))
        check("a window above the menu bar is moved back", primary.contains(constrain(NSRect(x: 100, y: 950, width: 1000, height: 640))))
        let oversized = constrain(NSRect(x: -100, y: -100, width: 4000, height: 2400))
        check("oversized windows fit the current display", primary.contains(oversized) && oversized.width >= minimum.width && oversized.height >= minimum.height)
        let tiny = constrain(NSRect(x: 100, y: 100, width: 30, height: 40))
        check("undersized saved windows respect current minimum size", primary.contains(tiny) && tiny.width >= minimum.width && tiny.height >= minimum.height)
        let seam = constrain(NSRect(x: -50, y: 100, width: 1000, height: 640), screens: [primary, secondary])
        check("a window straddling displays remains fully reachable on one", primary.contains(seam) || secondary.contains(seam))
    }

    // MARK: - Launching and quitting

    /// Launches of the application over one set of folders, each with the session store the check gives it.
    @MainActor private final class Launcher {
        let workspace: SmokeWorkspace
        let folders: Folders
        let preferences: AppPreferences
        /// A split comparison, and the active window on one folder.
        let session: WorkspaceSessionState
        private let domain = "com.tursora.workspace-smoke." + UUID().uuidString
        private let defaults: UserDefaults
        private var delegates: [AppDelegate] = []

        init() throws {
            workspace = try SmokeWorkspace("workspace-launch")
            folders = try Folders(in: workspace)
            defaults = UserDefaults(suiteName: domain)!
            preferences = AppPreferences(defaults: defaults, notificationCenter: NotificationCenter())
            session = WorkspaceSessionState(windows: [
                WorkspaceWindowState(tabs: [WorkspaceTabState(panes: [WorkspacePaneState(url: folders.right), WorkspacePaneState(url: folders.other)],
                                                              activePaneIndex: 1, customTitle: "Comparison")]),
                WorkspaceWindowState(tabs: [WorkspaceTabState(panes: [WorkspacePaneState(url: folders.nested)])])
            ], activeWindowIndex: 1)
        }

        func file(_ path: String) -> URL { workspace.root.appendingPathComponent(path) }

        func launch(_ store: WorkspaceSessionStore) -> AppDelegate {
            let delegate = AppDelegate(provider: SmokeFixtures.HeldProvider(root: folders.left), places: PlacesModel(),
                                       workspaceStore: store, preferences: preferences, viewPropertiesStore: workspace.viewProperties)
            delegates.append(delegate)
            return delegate
        }

        func remove() {
            for delegate in delegates {
                delegate.autosave.prepareForTermination()
                delegate.windowControllers.forEach(workspace.close)
            }
            workspace.remove()
            defaults.removePersistentDomain(forName: domain)
        }
    }

    @MainActor private static func applicationLifecycle() async throws {
        useShippedDefault(forKey: "experimentalTerminalEnabled")
        check("workspace lifecycle uses the fresh enabled terminal preference", AppPreferences.shared.experimentalTerminalEnabled)
        try await launchAndQuit()
        try await explicitWindow()
        try await restorationSwitch()
        try damagedSessions()
        try pendingDeletion()
    }

    @MainActor private static func launchAndQuit() async throws {
        let app = try Launcher()
        defer { app.remove() }
        let folders = app.folders
        let file = app.file("lifecycle/session.json")
        let store = WorkspaceSessionStore(fileURL: file)
        check("lifecycle fixture saves two windows", store.save(app.session))
        let first = app.launch(store)
        first.beginWorkspaceSession(showWindows: false)
        check("launch restores every saved window without an extra Home",
              first.windowControllers.count == 2 && first.currentWorkspaceState.windows.map { $0.tabs[0].panes[0].url } == [folders.right, folders.nested])
        check("restoring windows and split panes never creates a default-enabled terminal", first.windowControllers.allSatisfy { $0.terminal.panel == nil })
        check("launch restores the active window index", first.currentWorkspaceState.activeWindowIndex == 1)
        let comparison = first.windowControllers[0].tabs.currentPage
        check("launch retains split focus and custom title", comparison.activeIndex == 1 && comparison.customTitle == "Comparison")
        let windowIDs = first.windowControllers.map(ObjectIdentifier.init)
        first.beginWorkspaceSession(showWindows: false)
        check("launch restoration runs only once", first.windowControllers.map(ObjectIdentifier.init) == windowIDs)
        for (index, window) in first.windowControllers.enumerated() { await allListed(window, state: app.session.windows[index]) }

        let backgroundPane = comparison.panes[0]
        backgroundPane.navigate(to: folders.extra)
        await listed(backgroundPane, at: folders.extra)
        check("background navigation leaves every terminal panel uncreated", first.windowControllers.allSatisfy { $0.terminal.panel == nil })
        await waitUntil("background navigation is saved by the app debounce") { savedPane(store)?.url == folders.extra }
        check("automatic snapshots include background navigation and active window",
              savedPane(store)?.url == folders.extra && loaded(store)?.activeWindowIndex == 1)
        let clearRequest = SearchRequest(rootURL: folders.extra, name: "needle")
        backgroundPane.startSearch(clearRequest)
        await searched(backgroundPane)
        check("search-clear fixture persists an active background search", first.autosave.save() && savedPane(store)?.search == clearRequest)
        var clearEvents = 0
        let originalSessionCallback = first.windowControllers[0].onSessionChanged
        first.windowControllers[0].onSessionChanged = { clearEvents += 1; originalSessionCallback?() }
        backgroundPane.searchPanel.clearButton.performClick(nil)
        check("Clear reports a workspace change and removes the captured search", clearEvents > 0 && shownPane(first).search == nil)
        await waitUntil("clearing background search persists through the app debounce") {
            savedPane(store).map { $0.search == nil } == true
        }
        check("cleared search cannot return on the next launch", savedPane(store)?.search == nil && savedPane(store)?.url == folders.extra)

        backgroundPane.navigate(to: folders.right)
        first.autosave.prepareForTermination()
        check("immediate quit saves the final location before asynchronous listing", savedPane(store)?.url == folders.right)
        let quittingData = try Data(contentsOf: file)
        backgroundPane.navigate(to: folders.other)
        first.autosave.prepareForTermination()
        check("repeated termination preparation cannot overwrite the first quit snapshot", try Data(contentsOf: file) == quittingData)
        first.windowControllers.forEach { $0.close() }
        // Longer than the save's debounce: nothing shows that none came.
        try await Task.sleep(nanoseconds: 500_000_000)
        check("quit cleanup cannot replace the saved windows with an empty session", try Data(contentsOf: file) == quittingData)
        await closeEveryWindow(app, savedIn: file)
    }

    /// Relaunches from the two windows in `file`, closes them one by one, and launches once more.
    @MainActor private static func closeEveryWindow(_ app: Launcher, savedIn file: URL) async {
        let next = app.launch(WorkspaceSessionStore(fileURL: file))
        next.beginWorkspaceSession(showWindows: false)
        check("a fresh application instance restores the quit snapshot",
              next.windowControllers.count == 2 && next.currentWorkspaceState.activeWindowIndex == 1)
        next.windowControllers[0].close()
        check("normal window close removes the closed window from capture",
              next.currentWorkspaceState.windows.count == 1 && shownPane(next).url == app.folders.nested)
        check("normal close persists only surviving windows", next.autosave.save() && loaded(next.workspaceStore)?.windows.count == 1)
        next.windowControllers[0].close()
        check("closing every window persists an explicit empty session",
              next.autosave.save() && loaded(next.workspaceStore)?.windows.isEmpty == true)
        let empty = app.launch(WorkspaceSessionStore(fileURL: file))
        empty.beginWorkspaceSession(showWindows: false)
        check("an explicitly empty session launches one Home window",
              empty.windowControllers.count == 1 && shownPane(empty).url == app.folders.left)
        await listed(empty.windowControllers[0].browser, at: app.folders.left)
        check("launching Home with the terminal enabled keeps its panel uncreated", empty.windowControllers[0].terminal.panel == nil)
    }

    @MainActor private static func explicitWindow() async throws {
        let app = try Launcher()
        defer { app.remove() }
        let store = WorkspaceSessionStore(fileURL: app.file("explicit/session.json"))
        check("explicit-open fixture saves its old workspace", store.save(app.session))
        let explicit = app.launch(store)
        let requested = explicit.newWindow(at: app.folders.extra, show: false)
        await listed(requested.browser, at: app.folders.extra)
        check("an explicit new window does not eagerly construct a terminal", requested.terminal.panel == nil)
        explicit.beginWorkspaceSession(showWindows: false)
        check("a prelaunch explicit request coexists with restored windows",
              explicit.windowControllers.count == 3 && explicit.windowControllers[0] === requested)
        check("the explicit request remains the active launch destination",
              explicit.currentWorkspaceState.activeWindowIndex == 0 && shownPane(explicit).url == app.folders.extra)
        check("combining an explicit window with a restored workspace leaves all terminals uncreated",
              explicit.windowControllers.allSatisfy { $0.terminal.panel == nil })
    }

    @MainActor private static func restorationSwitch() async throws {
        let app = try Launcher()
        defer { app.remove() }
        let folders = app.folders
        let store = WorkspaceSessionStore(fileURL: app.file("option/session.json"))
        check("option fixture saves its previous workspace", store.save(app.session))
        app.preferences.restoreWorkspaceOnLaunch = false
        let disabled = app.launch(store)
        disabled.beginWorkspaceSession(showWindows: false)
        check("disabled restoration opens Home and clears the prior session",
              disabled.windowControllers.count == 1 && shownPane(disabled).url == folders.left && store.load() == .missing)
        let browser = disabled.windowControllers[0].browser
        browser.navigate(to: folders.other)
        await listed(browser, at: folders.other)
        check("disabled restoration does not save subsequent navigation", !disabled.autosave.save() && store.load() == .missing)
        app.preferences.restoreWorkspaceOnLaunch = true
        check("enabling restoration saves the current workspace immediately",
              savedPane(store)?.url == folders.other && disabled.windowControllers.count == 1)
        browser.navigate(to: folders.extra)
        app.preferences.restoreWorkspaceOnLaunch = false
        // Longer than the save's debounce: nothing shows that none came.
        try await Task.sleep(nanoseconds: 500_000_000)
        check("disabling restoration cancels a pending automatic save", store.load() == .missing)
    }

    @MainActor private static func damagedSessions() throws {
        let app = try Launcher()
        defer { app.remove() }
        for (name, content) in [("corrupt", "not JSON"), ("future", "{\"version\":999,\"windows\":[]}")] {
            let file = try app.workspace.file("\(name)-session.json", content)
            let bytes = Data(content.utf8)
            let store = WorkspaceSessionStore(fileURL: file)
            let damaged = app.launch(store)
            damaged.beginWorkspaceSession(showWindows: false)
            check("\(name) session launches a usable Home window",
                  damaged.windowControllers.count == 1 && shownPane(damaged).url == app.folders.left)
            damaged.windowControllers[0].browser.navigate(to: app.folders.right)
            let automaticSave = damaged.autosave.save()
            let preserved = try Data(contentsOf: file)
            check("\(name) session is not silently repaired by navigation", !automaticSave && preserved == bytes)
            damaged.autosave.prepareForTermination()
            check("quitting preserves a \(name) session file", try Data(contentsOf: file) == bytes)
            check("explicit retry can replace the \(name) session with current work",
                  damaged.autosave.save(replacingUnreadable: true) && savedPane(store)?.url == app.folders.right)
        }
    }

    @MainActor private static func pendingDeletion() throws {
        let app = try Launcher()
        defer { app.remove() }
        app.preferences.restoreWorkspaceOnLaunch = false
        let file = try app.workspace.folder("pending-clear-session.json")
        let store = WorkspaceSessionStore(fileURL: file)
        let clearing = app.launch(store)
        clearing.beginWorkspaceSession(showWindows: false)
        var isDirectory: ObjCBool = false
        check("disabled restoration preserves a directory blocking session deletion and reports the failure",
              store.lastError != nil && FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory)
                  && isDirectory.boolValue && clearing.windowControllers.count == 1)
        // Replace only this empty fixture directory with an owned regular
        // file, making the pending unlink possible without another toggle.
        try FileManager.default.removeItem(at: file)
        try JSONEncoder().encode(app.session).write(to: file)
        clearing.autosave.prepareForTermination()
        check("quit retries a pending session deletion while restoration remains disabled",
              !app.preferences.restoreWorkspaceOnLaunch && !FileManager.default.fileExists(atPath: file.path) && store.lastError == nil)
    }

    private static func loaded(_ store: WorkspaceSessionStore) -> WorkspaceSessionState? {
        if case .loaded(let state) = store.load() { return state }
        return nil
    }

    /// The first pane of the first window, as the store has it.
    private static func savedPane(_ store: WorkspaceSessionStore) -> WorkspacePaneState? {
        loaded(store)?.windows.first?.tabs.first?.panes.first
    }

    /// The same pane, as `delegate` would save it now.
    @MainActor private static func shownPane(_ delegate: AppDelegate) -> WorkspacePaneState {
        delegate.currentWorkspaceState.windows[0].tabs[0].panes[0]
    }

    // MARK: - Helpers

    /// Drops the preset, which switches the feature off, for what a new installation has.
    private static func useShippedDefault(forKey key: String) {
        AppDefaults.shared.removeObject(forKey: key)
        NotificationCenter.default.post(name: .tursoraPreferencesChanged, object: AppPreferences.shared)
    }

    private static func frame(_ state: WorkspaceWindowFrame) -> NSRect {
        NSRect(x: state.x, y: state.y, width: state.width, height: state.height)
    }

    @MainActor private static func allListed(_ wc: MainWindowController, state: WorkspaceWindowState, unavailable: [URL] = []) async {
        check("restored window has the expected number of tabs", wc.tabs.count == state.tabs.count)
        for (index, tab) in state.tabs.enumerated() {
            let panes = wc.tabs.pages[index].panes
            check("restored tab \(index) has the expected pane count", panes.count == tab.panes.count)
            for (pane, saved) in zip(panes, tab.panes) {
                if unavailable.contains(saved.url) { await listingFailed(pane, at: saved.url) } else { await listed(pane, at: saved.url) }
            }
        }
        wc.window?.contentView?.layoutSubtreeIfNeeded()
    }

    /// Waits until `pane` has given up listing `url`, which `listed` never accepts.
    @MainActor private static func listingFailed(_ pane: BrowserViewController, at url: URL) async {
        await waitUntil("listing \(url.lastPathComponent) fails", detail: { "\(pane.currentURL?.path ?? "nil") vs \(url.path)" }) {
            samePath(pane.currentURL, url) && samePath(pane.model.url, url) && pane.hasListingError
                && !pane.isPreparingArchive && !pane.model.isSearchResults
        }
    }

    @MainActor private static func visibleError(in pane: BrowserViewController) -> Bool {
        func containsError(_ view: NSView) -> Bool {
            if let label = view as? NSTextField, !label.isHidden,
               label.stringValue.contains("Cannot open this folder.") { return true }
            return view.subviews.contains(where: containsError)
        }
        return containsError(pane.view)
    }
}

/// Counts every frame change, including one to the frame the window already has.
private final class FrameCountingWindow: NSWindow {
    var frameChanges = 0
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        frameChanges += 1
        super.setFrame(frameRect, display: flag)
    }
    override func setFrameOrigin(_ point: NSPoint) {
        frameChanges += 1
        super.setFrameOrigin(point)
    }
    override func setFrameTopLeftPoint(_ point: NSPoint) {
        frameChanges += 1
        super.setFrameTopLeftPoint(point)
    }
}
