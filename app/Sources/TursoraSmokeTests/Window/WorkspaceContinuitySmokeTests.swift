import AppKit
@testable import TursoraKit

enum WorkspaceContinuitySmokeTests: SmokeSuite {
    static let name = "Workspace continuity"
    static let checkPrefix = "workspace continuity: "

    @MainActor static func run() async throws {
        try modelRules()
        for mode in ViewMode.allCases { try await viewRestoration(mode: mode) }
        try await listHorizontalRestoration()
        try await columnHorizontalRestoration()
        try await externalPreviewRefresh()
    }

    private static func paths(_ urls: [URL]) -> Set<String> { Set(urls.map(\.standardizedFileURL.path)) }

    @MainActor private static func selection(in pane: BrowserViewController) -> Set<String> {
        paths(pane.fileView.selectedItems.map(\.url))
    }

    @MainActor private static func writeItems(_ count: Int, in workspace: SmokeWorkspace) throws -> [URL] {
        try (0..<count).map { try workspace.file(String(format: "Files/item-%03d.txt", $0), "file") }
    }

    private static func modelRules() throws {
        let a = URL(fileURLWithPath: "/tmp/a.txt")
        let state = WorkspacePaneViewState(mode: .columns,
            selectedURLs: [a, a, URL(string: "https://example.com/a")!],
            scrollOffset: .infinity, columnScrollOffsets: ["/tmp": -30, "relative": 4, "/bad": .nan],
            listHorizontalScrollOffset: .infinity).sanitized()
        check("view state removes invalid URLs, duplicates and unsafe offsets",
              state.selectedURLs == [a] && state.scrollOffset == 0 && state.columnScrollOffsets == ["/tmp": 0]
                && state.listHorizontalScrollOffset == 0)
        let pane = WorkspacePaneState(url: a.deletingLastPathComponent(), viewState: state)
        let roundTrip = try JSONDecoder().decode(WorkspacePaneState.self, from: JSONEncoder().encode(pane))
        check("selection and all scroll representations round-trip", roundTrip == pane)
        let legacy = try JSONDecoder().decode(WorkspacePaneState.self, from: Data("{\"url\":\"file:///tmp/\"}".utf8))
        check("older panes still decode without a view snapshot", legacy.viewState == nil)
        let legacyView = WorkspacePaneViewState(mode: .details)
        let legacyData = try JSONEncoder().encode(legacyView)
        let legacyObject = try JSONSerialization.jsonObject(with: legacyData) as! [String: Any]
        let decodedLegacyView = try JSONDecoder().decode(WorkspacePaneViewState.self, from: legacyData)
        check("older view snapshots decode without a list horizontal field",
              legacyObject["listHorizontalScrollOffset"] == nil && decodedLegacyView.listHorizontalScrollOffset == nil)
        let boundedX = [-30.0, 10_000_001, Double.nan].map {
            WorkspacePaneViewState(mode: .details, listHorizontalScrollOffset: $0).sanitized().listHorizontalScrollOffset
        }
        check("list horizontal offsets clamp negative, excessive and nonfinite values", boundedX == [0, 10_000_000, 0])
    }

    @MainActor private static func viewRestoration(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("continuity")
        defer { workspace.remove() }
        let folder = try workspace.folder("Files")
        let files = try writeItems(140, in: workspace)
        let original = workspace.openWindow(at: folder, key: true)
        let pane = original.browser
        await waitUntil("\(mode) initial rows") { pane.model.items.count == files.count }
        pane.setViewMode(mode)
        pane.setGroupKey(.kind)
        pane.fileView.select(urls: [files[90], files[91]])
        original.window?.contentView?.layoutSubtreeIfNeeded()
        if mode == .columns { pane.columnView.browser.scrollRowToVisible(100, inColumn: 0) }
        else { pane.fileView.scrollOffset = 480 }
        let captured = original.workspaceSessionState
        let saved = captured.tabs[0].panes[0].viewState!
        let expectedPaths = paths([files[90], files[91]])
        let savedPaths = paths(saved.selectedURLs)
        check("\(mode) captures the full selection", savedPaths == expectedPaths,
              "actual \(savedPaths.sorted()); expected \(expectedPaths.sorted())")
        if mode == .columns {
            check("column scroll is captured from its real native scroll view",
                  (saved.columnScrollOffsets[folder.path] ?? 0) > 0, "\(saved.columnScrollOffsets)")
        } else { check("\(mode) fixture actually scrolled", saved.scrollOffset > 0) }

        let relaunched = try RelaunchedWindow(workspace, restoring: captured)
        defer { relaunched.close() }
        let restored = relaunched.controller.browser
        await waitUntil("\(mode) restored rows and position") {
            restored.model.items.count == files.count && restored.restorer.snapshot == nil
        }
        check("\(mode) restores selection into fresh native views", selection(in: restored) == savedPaths,
              "actual \(selection(in: restored).sorted()); expected \(savedPaths.sorted())")
        check("\(mode) restores its saved scroll offset", abs(Double(restored.fileView.scrollOffset) - saved.scrollOffset) < 2)
        if mode == .columns { await columnBounds(in: restored, folder: folder, saved: saved) }
        recentTabs(in: relaunched.controller, folder: folder)
    }

    /// What only the column view restores, on the pane that has just restored `saved`.
    @MainActor private static func columnBounds(in pane: BrowserViewController, folder: URL, saved: WorkspacePaneViewState) async {
        let columns = pane.columnView
        let offset = columns.columnScrollOffsets[folder.path] ?? -1
        check("column vertical scroll survives restart", abs(offset - (saved.columnScrollOffsets[folder.path] ?? 0)) < 2)
        let prior = columns.scrollOffset
        columns.scrollOffset = .greatestFiniteMagnitude
        let maximum = max(0, (columns.horizontalScrollView?.documentView?.frame.width ?? 0)
                          - (columns.horizontalScrollView?.contentView.bounds.width ?? 0))
        check("an oversized column offset remains within native loaded columns",
              columns.scrollOffset >= 0 && columns.scrollOffset <= maximum && selection(in: pane) == paths(saved.selectedURLs),
              "offset \(columns.scrollOffset); maximum \(maximum); selection \(selection(in: pane).sorted()); "
                  + "expected \(paths(saved.selectedURLs).sorted())")
        columns.scrollOffset = prior
        let missing = folder.appendingPathComponent("Removed folder/selected.txt")
        WorkspacePaneState(url: folder,
            viewState: WorkspacePaneViewState(mode: .columns, selectedURLs: [missing], scrollOffset: 10_000_000))
            .restoreWorkspacePane(in: pane)
        await waitUntil("a missing saved descendant settles without invalid columns") { pane.restorer.snapshot == nil }
        check("missing descendants clear selection without changing the restored location",
              samePath(pane.currentURL, folder) && columns.selectedItems.isEmpty && columns.scrollOffset == 0)
    }

    @MainActor private static func listHorizontalRestoration() async throws {
        let workspace = try SmokeWorkspace("list-continuity")
        defer { workspace.remove() }
        let folder = try workspace.folder("Files"), other = try workspace.folder("Other")
        let files = try writeItems(110, in: workspace)
        let original = workspace.openWindow(at: folder, key: true)
        let pane = original.browser
        await waitUntil("list horizontal fixture rows") { pane.model.items.count == files.count }
        pane.setViewMode(.details)
        pane.setGroupKey(.kind)
        let right = original.tabs.currentPage.split(with: other)
        await listed(right, at: other)
        original.tabs.currentPage.activate(pane)
        pane.fileList.userResizedColumns(["name": 465])
        original.window?.contentView?.layoutSubtreeIfNeeded()
        try require("list restart fixture has narrow overflowing columns",
                    pane.view.bounds.width < 600
                      && pane.fileList.tableView.bounds.width > pane.fileList.scrollView.contentView.bounds.width + 100)
        let chosen = [files[90], files[91]]
        for (requestedX, omitField) in [(70.0, false), (0.0, false), (0.0, true)] {
            pane.fileView.select(urls: chosen)
            pane.fileView.scrollOffset = 480
            pane.fileList.horizontalScrollOffset = CGFloat(requestedX)
            var captured = original.workspaceSessionState
            let saved = captured.tabs[0].panes[0].viewState!
            try require("list restart captures exact selection and both native axes at x=\(requestedX)",
                        paths(saved.selectedURLs) == paths(chosen) && saved.scrollOffset > 0
                          && abs((saved.listHorizontalScrollOffset ?? -1) - requestedX) < 0.5)
            if omitField { captured.tabs[0].panes[0].viewState?.listHorizontalScrollOffset = nil }
            let relaunched = try RelaunchedWindow(workspace, restoring: captured)
            defer { relaunched.close() }
            let fresh = relaunched.controller.tabs.currentPage.panes[0]
            await waitUntil("list restart settles at x=\(requestedX), legacy=\(omitField)") {
                fresh.model.items.count == files.count && fresh.restorer.snapshot == nil
            }
            relaunched.controller.window?.contentView?.layoutSubtreeIfNeeded()
            check("list restart restores selection and both axes at x=\(requestedX), legacy=\(omitField)",
                  selection(in: fresh) == paths(chosen)
                    && abs(Double(fresh.fileView.scrollOffset) - saved.scrollOffset) < 2
                    && abs(Double(fresh.fileList.horizontalScrollOffset) - requestedX) < 0.5,
                  "selection \(selection(in: fresh)); x=\(fresh.fileList.horizontalScrollOffset); y=\(fresh.fileView.scrollOffset)")
            guard requestedX == 0 else { continue }
            let table = fresh.fileList.tableView
            let nameRect = table.rect(ofColumn: table.column(withIdentifier: ListColumn.name.id))
            check("list restart keeps Name visible at zero, legacy=\(omitField)",
                  nameRect.intersection(fresh.fileList.scrollView.documentVisibleRect).width >= 160)
        }
    }

    @MainActor private static func columnHorizontalRestoration() async throws {
        let workspace = try SmokeWorkspace("column-continuity")
        defer { workspace.remove() }
        let leaf = (0..<8).map { "Level-\($0)" }.joined(separator: "/")
        let files = try ["a.txt", "b.txt"].map { try workspace.file("\(leaf)/\($0)", "file") }
        let original = workspace.openWindow(key: true), restored = workspace.openWindow(key: true)
        for controller in [original, restored] {
            await listed(controller.browser, at: workspace.root)
            controller.browser.setViewMode(.columns)
        }
        let columns = original.browser.columnView
        columns.select(urls: files)
        original.window?.contentView?.layoutSubtreeIfNeeded()
        try require("long column fixture opens the complete native chain", columns.browser.lastColumn >= 8)
        guard let scroll = columns.horizontalScrollView else { throw SmokeFailure("native horizontal scroll view missing") }
        var bounds = scroll.contentView.bounds
        bounds.origin.x = 333
        scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        let nativeOffset = scroll.contentView.bounds.minX
        let captured = original.workspaceSessionState
        let saved = captured.tabs[0].panes[0].viewState!
        try require("column snapshot captures real partial-column horizontal pixels",
                    nativeOffset > 300 && abs(saved.scrollOffset - Double(nativeOffset)) < 1,
                    "native \(nativeOffset); saved \(saved.scrollOffset)")
        columns.scrollOffset = nativeOffset + 37
        try require("column offset moves even when its target column was already visible",
                    abs(scroll.contentView.bounds.minX - (nativeOffset + 37)) < 1)
        columns.scrollOffset = nativeOffset
        try require("column offset restores in the opposite direction", abs(scroll.contentView.bounds.minX - nativeOffset) < 1)
        restored.restoreWorkspaceSession(try captured.decodedCopy())
        await waitUntil("long column restart restores its native viewport") { restored.browser.restorer.snapshot == nil }
        let actual = restored.browser.columnView
        check("long column restart restores both selected leaves and partial-column scrolling",
              paths(actual.selectedItems.map(\.url)) == paths(files)
                && abs((actual.horizontalScrollView?.contentView.bounds.minX ?? -1) - nativeOffset) < 1,
              "selected \(actual.selectedItems.map { $0.url.path }); horizontal \(actual.horizontalScrollView?.contentView.bounds.minX ?? -1); expected \(nativeOffset)")
    }

    @MainActor private static func recentTabs(in controller: MainWindowController, folder: URL) {
        let tabs = controller.tabs
        _ = tabs.newTab(at: folder)
        let first = tabs.currentPage
        first.customTitle = "First closed"
        _ = tabs.newTab(at: folder)
        let second = tabs.currentPage
        second.customTitle = "Second closed"
        _ = tabs.closeTab(at: 1)
        _ = tabs.closeTab(at: 1)
        let menu = RecentlyClosedTabsMenu()
        menu.refresh(for: tabs)
        check("recent tabs lists newest first", menu.items.map(\.title) == ["Second closed", "First closed"])
        let older = menu.items[1]
        check("recent tab menu dispatches through its owning window", NSApp.sendAction(older.action!, to: older.target, from: older))
        check("selecting an older closed tab preserves the newer recovery entry",
              tabs.currentPage === first && tabs.recentlyClosedPages.first === second)
        let count = tabs.count
        _ = NSApp.sendAction(older.action!, to: older.target, from: older)
        check("a stale recovery row cannot reopen a different tab", tabs.count == count)
        check("the existing shortcut still reopens the newest remaining tab", tabs.reopenClosedTab() && tabs.currentPage === second)
    }

    @MainActor private static func externalPreviewRefresh() async throws {
        let workspace = try SmokeWorkspace("preview-refresh")
        defer { workspace.remove() }
        let note = try workspace.file("note.md", "# Original")
        let controller = workspace.openWindow(key: true)
        await listed(controller.browser, at: workspace.root, names: ["note.md"])
        controller.togglePreviewPane(nil)
        for mode in ViewMode.allCases {
            controller.browser.setViewMode(mode)
            controller.browser.fileView.select(urls: [note])
            let text = "Edited outside Tursora in \(mode.rawValue)"
            try Data("# \(text)".utf8).write(to: note, options: .atomic)
            await expectEventually("\(mode) external FSEvents refreshes unchanged Markdown URL", timeout: 8) {
                controller.preview.panel?.textView.string.contains(text) == true
            }
        }
    }
}
