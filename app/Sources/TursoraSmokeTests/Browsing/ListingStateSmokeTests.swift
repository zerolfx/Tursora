import AppKit
@testable import TursoraKit

/// What a pane keeps on screen, and what it drops, while its folder changes,
/// is filtered, or is left and entered again: open folders, the selection, the
/// name filter and the scroll position.
enum ListingStateSmokeTests: SmokeSuite {
    nonisolated static let name = "Listing state"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("listing-state")
        defer { workspace.remove() }
        try await expandInPlace(workspace)
        try await changesFromOutside(workspace)
        try await changesFromOtherPane(workspace)
        try await nameFilter(workspace)
        await foldedFilterField(workspace)
        await closingWhileFiltering(workspace)
        let long = try workspace.folder("long")
        for index in 0..<60 { try workspace.folder("long/" + String(format: "dir-%02d", index)) }
        await scrollClamp(workspace, folder: long)
        await scrollAfterOpeningFolder(workspace, folder: long)
        try await headerInset(workspace)
    }

    // MARK: - Folders opened in place

    @MainActor private static func expandInPlace(_ workspace: SmokeWorkspace) async throws {
        try workspace.folder("tree/sub/deeper")
        let zeta = try workspace.file("tree/sub/zeta.txt"), inside = zeta.deletingLastPathComponent()
        try workspace.file("tree/sub/.hiddenfile")
        try workspace.file("tree/note.txt")
        let folder = inside.deletingLastPathComponent()
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser, list = pane.fileList, table = list.tableView
        await listed(pane, at: folder)
        let before = table.numberOfRows
        guard let sub = pane.model.node(for: inside) else { fail("find sub") }
        check("folder is expandable", table.isExpandable(sub))
        list.expand(sub)
        check("expand adds rows", table.numberOfRows == before + 2, "\(before) → \(table.numberOfRows)")
        check("children folders-first", sub.children.map(\.item.name) == ["deeper", "zeta.txt"], "\(sub.children.map(\.item.name))")
        check("hidden child filtered", !sub.children.contains { $0.item.name == ".hiddenfile" })
        let row = table.row(forItem: sub)
        check("nested row resolves to child", list.item(atRow: row + 1)?.name == "deeper")
        check("nested row is indented", table.level(forRow: row + 1) == 1)
        pane.showsHiddenFiles = true
        check("hidden toggle reaches expanded children", sub.children.contains { $0.item.name == ".hiddenfile" } && list.isExpanded(sub))
        pane.showsHiddenFiles = false

        try workspace.file("tree/sub/new.txt")
        var generation = pane.model.generation
        pane.reload()
        await listed(pane, at: folder, after: generation)
        check("reload reuses the node object", pane.model.node(for: inside) === sub)
        check("reload keeps folder expanded", list.isExpanded(sub))
        check("reload refreshes expanded children", sub.children.contains { $0.item.name == "new.txt" })

        guard let child = sub.children.first(where: { $0.item.name == "zeta.txt" }) else { fail("find child") }
        generation = pane.model.generation
        pane.rename(child.item, to: "omega.txt")
        check("nested rename happened on disk", FileManager.default.fileExists(atPath: inside.appendingPathComponent("omega.txt").path))
        await listed(pane, at: folder, after: generation)
        check("nested rename reselects the renamed child", list.selectedItems.first?.name == "omega.txt", "\(list.selectedItems.map(\.name))")
        list.collapse(sub)
        check("collapse removes rows", table.numberOfRows == before)
    }

    // MARK: - Refreshes nobody asked for

    @MainActor private static func changesFromOutside(_ workspace: SmokeWorkspace) async throws {
        let inside = try workspace.folder("outside/sub"), folder = inside.deletingLastPathComponent()
        try workspace.file("outside/note.txt")
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser
        await listed(pane, at: folder)
        pane.fileView.select(name: "note.txt")
        try workspace.file("outside/external.txt")
        await expectEventually("external change shows up via FSEvents", detail: { "\(pane.model.items.map(\.name))" }) {
            pane.model.items.contains { $0.name == "external.txt" }
        }
        check("refresh kept the selection", pane.fileView.selectedItems.map(\.name) == ["note.txt"],
              "\(pane.fileView.selectedItems.map(\.name))")

        guard let sub = pane.model.node(for: inside) else { fail("find sub") }
        pane.fileList.expand(sub)
        check("expanded folder is a displayed directory", pane.refresher.displayedFolders.contains { samePath($0, inside) })
        try workspace.file("outside/sub/inner-external.txt")
        await expectEventually("change inside an expanded folder shows up", detail: { "\(sub.children.map(\.item.name))" }) {
            sub.children.contains { $0.item.name == "inner-external.txt" }
        }
    }

    @MainActor private static func changesFromOtherPane(_ workspace: SmokeWorkspace) async throws {
        let file = try workspace.file("two panes/moveme.txt"), folder = file.deletingLastPathComponent()
        let destination = try workspace.folder("two panes/sub")
        let window = workspace.openWindow(at: folder, key: true), tabs = window.tabs
        defer { workspace.close(window) }
        let source = window.browser
        await listed(source, at: folder)
        check("moveme.txt listed in source pane", source.model.items.contains { $0.name == "moveme.txt" })
        let right = tabs.currentPage.split(with: destination)
        await listed(right, at: destination)
        right.dropFiles([file], to: destination, op: .move)
        await expectEventually("moved into the destination pane") { right.model.items.contains { $0.name == "moveme.txt" } }
        await expectEventually("source pane refreshed without being asked", detail: { "\(source.model.items.map(\.name))" }) {
            !source.model.items.contains { $0.name == "moveme.txt" }
        }
        tabs.currentPage.activate(right)
        tabs.toggleSplit()
        check("back to one pane", !tabs.isSplit && tabs.current === source)
    }

    // MARK: - The toolbar's name filter

    @MainActor private static func nameFilter(_ workspace: SmokeWorkspace) async throws {
        let sub = try workspace.folder("filter/sub"), folder = sub.deletingLastPathComponent()
        for name in ["note.txt", "note copy.txt", "note copy 2.txt", "other.md"] { try workspace.file("filter/\(name)") }
        let window = workspace.openWindow(at: folder, key: true), tabs = window.tabs
        defer { workspace.close(window) }
        let pane = window.browser
        await listed(pane, at: folder)
        await filterField(window)
        filterPatterns(window)

        // The filter belongs to the pane; the field follows whichever is active.
        window.filterField.apply("sub")
        tabs.toggleSplit()
        let right = tabs.current
        await listed(right, at: folder)
        check("new pane starts unfiltered, field follows it", !right.isFiltering && window.filterField.searchField?.stringValue == "",
              "\(window.filterField.searchField?.stringValue ?? "nil")")
        check("left pane kept its own filter", pane.nameFilter == "sub")
        tabs.currentPage.activate(pane)
        check("switching back restores the field text", window.filterField.searchField?.stringValue == "sub",
              "field='\(window.filterField.searchField?.stringValue ?? "nil")' filter='\(pane.nameFilter)' active=\(tabs.current === pane) focused=\(window.filterField.isFocused)")
        tabs.currentPage.activate(right)
        tabs.toggleSplit()
        check("back on the filtered pane", tabs.current === pane && window.filterField.searchField?.stringValue == "sub")

        // Dolphin clears the filter when the folder changes.
        var generation = pane.model.generation
        pane.navigate(to: sub)
        await listed(pane, at: sub, after: generation)
        check("changing directory clears the filter and the field", !pane.isFiltering && window.filterField.searchField?.stringValue == "")
        generation = pane.model.generation
        pane.goBack()
        await listed(pane, at: folder, after: generation)
        window.focusFilter(nil)
        window.filterField.apply("note")
        window.filterField.cancel()                       // what Esc / the ⓧ button do
        check("cancel clears everything and returns focus to the list",
              !pane.isFiltering && window.filterField.searchField?.stringValue == "" && window.window?.firstResponder === pane.focusView)
        check("model unfiltered after cancel", pane.model.items.count == 5)
    }

    @MainActor private static func filterField(_ window: MainWindowController) async {
        let pane = window.browser, address = window.tabs.addressBar.frame
        func responder() -> String { "\(String(describing: window.window?.firstResponder.map { Swift.type(of: $0) }))" }
        check("toolbar has a search field", window.filterField.searchField != nil)
        check("filter field explains its scope", window.filterField.searchField?.toolTip?.contains("this folder") == true)
        window.focusFilter(nil)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        check("⌘F focuses the toolbar field", window.window?.firstResponder is NSTextView && window.filterField.searchField?.currentEditor() != nil,
              responder())
        check("focusing filter preserves address layout", window.tabs.addressBar.frame == address)
        window.window?.makeFirstResponder(pane.focusView)
        check("focus can leave the empty field", window.window?.firstResponder === pane.focusView, responder())
        await drainMainQueue()                      // the field acts on losing focus one pass later
        window.focusFilter(nil)
        check("⌘F focuses again", window.window?.firstResponder is NSTextView)
        window.filterField.apply("note")
        window.window?.contentView?.layoutSubtreeIfNeeded()
        check("filtering does not insert a redundant scope row", window.tabs.addressBar.frame == address)
    }

    /// The toolbar of a narrow window folds the field into an icon. ⌘F expands
    /// it, and it must fold back once the focus leaves it empty.
    @MainActor private static func foldedFilterField(_ workspace: SmokeWorkspace) async {
        let window = workspace.openWindow(size: NSSize(width: 640, height: 640), key: true)
        defer { workspace.close(window) }
        await listed(window.browser, at: workspace.root)
        await waitUntil("the toolbar folds the filter field") { window.filterField.searchField?.isHiddenOrHasHiddenAncestor == true }
        window.focusFilter(nil)
        check("⌘F expands the folded field", window.filterField.isExpandedFromIcon && window.window?.firstResponder is NSTextView)
        window.window?.makeFirstResponder(window.browser.focusView)
        await expectEventually("search interaction ended on empty blur") { !window.filterField.isExpandedFromIcon }
    }

    /// AppKit ends the editing of a window that goes away, and the parts of the
    /// window hear of it. None of them may keep the window, or act for it then.
    @MainActor private static func closingWhileFiltering(_ workspace: SmokeWorkspace) async {
        AppPreferences.shared.experimentalTerminalEnabled = true
        defer { AppPreferences.shared.experimentalTerminalEnabled = false }
        weak var closed: MainWindowController?
        func openAndClose() async {
            let window = workspace.openWindow(key: true)
            closed = window
            await listed(window.browser, at: workspace.root)
            window.toggleTerminal(nil)
            window.togglePreviewPane(nil)
            window.focusFilter(nil)
            (window.filterField.searchField?.currentEditor() as? NSTextView)?
                .insertText("tree", replacementRange: NSRange(location: 0, length: 0))
            check("typing in the field filters the pane", window.filterField.isFocused && window.browser.nameFilter == "tree")
            workspace.close(window)
        }
        await openAndClose()
        await expectEventually("a window closed while its filter is edited goes away") { closed == nil }
    }

    @MainActor private static func filterPatterns(_ window: MainWindowController) {
        let pane = window.browser
        func names(matching pattern: String) -> [String] { window.filterField.apply(pattern); return pane.model.items.map(\.name).sorted() }
        let notes = ["note copy 2.txt", "note copy.txt", "note.txt"]
        let plain = names(matching: "note")
        check("substring filter, case-insensitive", plain == notes, "\(plain)")
        check("filter summary", pane.statusBar.statusText == "3 of 5 items", pane.statusBar.statusText)
        let filter = NSMenuItem(title: "", action: #selector(MainWindowController.focusFilter(_:)), keyEquivalent: "")
        check("View ▸ Filter shows the on state", window.validateMenuItem(filter) && filter.state == .on)
        check("filter ignores case", names(matching: "NOTE COPY") == ["note copy 2.txt", "note copy.txt"])
        let wildcard = names(matching: "*.txt")
        check("wildcard pattern", wildcard == notes, "\(wildcard)")
        check("? wildcard", names(matching: "n?te").contains("note.txt"))
    }

    // MARK: - Scroll position

    /// The offset never leaves blank space above the rows.
    @MainActor private static func scrollClamp(_ workspace: SmokeWorkspace, folder: URL) async {
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser, list = pane.fileList, clip = list.scrollView.contentView
        await listed(pane, at: folder)
        clip.scroll(to: NSPoint(x: 0, y: -80))                       // what a rubber-band bounce looks like
        list.scrollView.reflectScrolledClipView(clip)
        check("getter never reports a bounce as negative", list.scrollOffset == 0)
        list.scrollOffset = -80
        check("setting a negative offset lands at the top", list.scrollOffset == 0, "\(clip.bounds.origin.y)")
        list.scrollOffset = 100_000
        var bottom = clip.bounds
        bottom.origin.y = 100_000
        let end = clip.constrainBoundsRect(bottom).origin.y
        check("setting a huge offset clamps to the end", clip.bounds.origin.y == end, "\(clip.bounds.origin.y) vs \(end)")
        list.scrollOffset = 0

        var generation = pane.model.generation
        pane.goUp()
        await listed(pane, at: folder.deletingLastPathComponent(), after: generation)
        generation = pane.model.generation
        pane.goBack()
        await listed(pane, at: folder, after: generation)
        check("restored offset is clamped, first row at the top", list.scrollOffset == 0 && list.tableView.rect(ofRow: 0).minY == 0,
              "\(clip.bounds.origin.y)")
        pane.setViewMode(.icons)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        pane.iconGrid.scrollOffset = -50
        check("icon grid clamps too", pane.iconGrid.scrollView.contentView.bounds.origin.y >= 0)
        pane.setViewMode(.details)                  // the folder remembers it
    }

    /// Opening a folder and pressing Back always remembers a selection — the
    /// folder you opened. Restoring only that scrolls its row barely into view,
    /// which is not where the user was, so the recorded offset has to be
    /// restored as well. The fixture holds only folders: a lone one among files
    /// would sort first, and selecting it would scroll the list to the top.
    @MainActor private static func scrollAfterOpeningFolder(_ workspace: SmokeWorkspace, folder: URL) async {
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser, list = pane.fileList
        await listed(pane, at: folder)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        list.scrollOffset = 400
        let before = list.scrollOffset
        check("the fixture is long enough to scroll", before > 0, "\(before)")
        await openAndGoBack(pane, folder.appendingPathComponent("dir-20"))
        let restored = list.scrollOffset
        check("Back restores where the user was, not just the selected row", abs(restored - before) < 4,
              "left at \(before), came back to \(restored)")
        check("and the folder that was opened is selected again", pane.fileView.selectedItems.first?.name == "dir-20",
              pane.fileView.selectedItems.first?.name ?? "nil")

        // The recorded offset is taken against whatever listing was on screen,
        // and a directory change clears the filter. A folder left filtered
        // records ~0, which must not then be replayed over a selection far down
        // the unfiltered list.
        pane.nameFilter = "dir-45"
        await openAndGoBack(pane, folder.appendingPathComponent("dir-45"))
        let selected = list.tableView.selectedRow
        let row = list.tableView.rect(ofRow: selected), visible = list.scrollView.contentView.bounds
        check("Back from a filtered folder still shows the row it selected", selected >= 0 && visible.intersects(row),
              "row=\(selected) rect=\(row) visible=\(visible)")
    }

    @MainActor private static func openAndGoBack(_ pane: BrowserViewController, _ folder: URL) async {
        guard let parent = pane.currentURL, pane.model.node(for: folder) != nil else { fail("the fixture has a folder to open") }
        pane.fileView.select(urls: [folder])
        var generation = pane.model.generation
        pane.navigate(to: folder)
        await listed(pane, at: folder, after: generation)
        check("opening the folder navigated", pane.currentURL?.lastPathComponent == folder.lastPathComponent,
              pane.currentURL?.lastPathComponent ?? "nil")
        generation = pane.model.generation
        pane.goBack()
        await listed(pane, at: parent, after: generation)
    }

    /// A list under a fixed native inset reproduces the coordinate system of
    /// the macOS table header on hosts whose own header has none.
    @MainActor private static func headerInset(_ workspace: SmokeWorkspace) async throws {
        for index in 0..<40 { try workspace.file("inset/" + String(format: "row-%02d.txt", index)) }
        let model = DirectoryModel(provider: LocalFileProvider())
        let list = FileListViewController(model: model)
        list.loadViewIfNeeded()
        list.view.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        await withCheckedContinuation { listed in
            model.load(workspace.root.appendingPathComponent("inset")) { listed.resume() }
        }
        list.reloadData()
        list.view.layoutSubtreeIfNeeded()
        let clip = list.scrollView.contentView
        clip.automaticallyAdjustsContentInsets = false
        clip.contentInsets = NSEdgeInsets(top: 34, left: 0, bottom: 0, right: 0)
        list.scrollOffset = 0
        check("list native header inset is the logical top", abs(clip.bounds.minY + 34) < 0.5 && list.scrollOffset == 0, "\(clip.bounds)")
        list.scrollOffset = 120
        let offset = list.scrollOffset
        check("list reports a nonzero top-relative distance", abs(offset - 120) < 0.5, "\(offset)")
        list.reloadData()
        list.scrollOffset = offset
        check("list restores nonzero distance through reload", abs(list.scrollOffset - 120) < 0.5, "\(list.scrollOffset)")
        var horizontal = clip.bounds
        horizontal.origin.x = 70
        clip.scroll(to: clip.constrainBoundsRect(horizontal).origin)
        let savedX = clip.bounds.minX
        list.scrollOffset = 0
        check("list vertical restoration preserves horizontal scroll", savedX > 0 && abs(clip.bounds.minX - savedX) < 0.5,
              "\(savedX) -> \(clip.bounds.minX)")
        list.scrollOffset = 100_000
        let oldBottom = list.scrollOffset
        model.nameFilter = "row-00"
        list.reloadData()
        list.scrollOffset = oldBottom
        check("shortened list clamps to its inset-aware top", list.scrollOffset == 0 && abs(clip.bounds.minY + 34) < 0.5, "\(clip.bounds)")
    }
}
