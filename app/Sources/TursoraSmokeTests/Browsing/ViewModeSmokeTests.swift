import AppKit
import Quartz
@testable import TursoraKit

/// The list, icon and column views of one folder, their zoom steps and
/// previews, and Finder's Use Groups / Group By.
enum ViewModeSmokeTests: SmokeSuite {
    nonisolated static let name = "View modes and groups"

    @MainActor static func run() async throws {
        try savedViewModes()
        iconCells()
        let workspace = try SmokeWorkspace("view-modes")
        defer { workspace.remove() }
        try await switchingViews(workspace)
        try await redrawsKeepPlace(workspace)
        try await nativeEvents(workspace)
        groupingRules()
        try await groups(workspace)
        try await groupingFromFavorites(workspace)
    }

    // MARK: - View modes

    @MainActor private static func savedViewModes() throws {
        let workspace = try SmokeWorkspace("saved-view-modes")
        defer { workspace.remove() }
        let file = try workspace.file("file.txt"), folder = try workspace.folder("folder")
        for mode in ViewMode.allCases {
            var properties = DirectoryViewProperties()
            properties.viewMode = mode
            workspace.viewProperties.setDefault(properties)
            let pane = BrowserViewController(provider: LocalFileProvider(), initialURL: workspace.root,
                                             viewPropertiesStore: workspace.viewProperties)
            _ = pane.view
            let expected: FileViewController
            switch mode {
            case .icons: expected = pane.iconGrid
            case .details: expected = pane.fileList
            case .columns: expected = pane.columnView
            }
            check("new pane mounts saved \(mode) view", pane.viewMode == mode && pane.fileView === expected)
            check("saved \(mode) view is attached",
                  expected.parent === pane && expected.view.superview != nil)
            check("saved \(mode) zoom matches the view", pane.zoomIndex == properties.zoomIndex(for: mode))
            var opened: [String] = [], tabs: [String] = []
            pane.fileView.onOpen = { opened.append($0.name) }
            pane.fileView.onOpenInNewTab = { tabs.append($0.name) }
            pane.fileView.openInNewTab(FileItem(url: file)!)
            pane.fileView.openInNewTab(FileItem(url: folder)!)
            check("\(mode): ⌘-double-click opens a folder in a new tab, and a file as usual", opened == ["file.txt"] && tabs == ["folder"])
        }
    }

    @MainActor private static func switchingViews(_ workspace: SmokeWorkspace) async throws {
        let note = try workspace.file("modes/note.txt", "hello"), folder = note.deletingLastPathComponent()
        try workspace.folder("modes/sub")
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser, list = pane.fileList
        await listed(pane, at: folder)
        check("starts in details", pane.viewMode == .details && pane.fileView === list)
        check("details at default zoom", pane.iconSize == 16 && list.tableView.rowHeight == 24,
              "\(pane.iconSize) / \(list.tableView.rowHeight)")
        pane.fileView.select(name: "note.txt")
        window.window?.makeFirstResponder(pane.focusView)
        pane.setViewMode(.icons)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        iconView(window, note: note)
        try await thumbnails(pane, note: note)

        pane.setViewMode(.details)
        check("toolbar follows the List action", window.toolbarViewMode == .details)
        check("back to details keeps selection", pane.viewMode == .details && pane.fileView.selectedItems.map(\.name) == ["note.txt"],
              "\(pane.fileView.selectedItems.map(\.name))")
        check("focus went back to the list", window.window?.firstResponder === list.tableView)
        pane.zoom(by: 2)
        check("details zoom: 32pt icons, taller rows", pane.iconSize == 32 && list.tableView.rowHeight == 40,
              "\(pane.iconSize) / \(list.tableView.rowHeight)")
        check("zoom remembered per mode",
              pane.viewSettings.properties.detailsZoomIndex == 2 && pane.viewSettings.properties.iconsZoomIndex == ZoomLevel.defaultIndex(for: .icons))
        pane.zoomActualSize(nil)
        check("details back to 16pt", pane.iconSize == 16 && list.tableView.rowHeight == 24)
        pane.togglePreviews(nil)
        check("previews toggle off", !pane.showsPreviews && !pane.viewSettings.properties.showPreviews)
    }

    /// What happens in the native view reaches the pane, which each view has to see to itself.
    @MainActor private static func nativeEvents(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("events")
        for name in ["one.txt", "two.txt"] { try workspace.file("events/" + name) }
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser
        await listed(pane, at: folder)
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 20, wheel2: 0, wheel3: 0)
        wheel?.flags = .maskCommand
        guard let commandScroll = wheel.flatMap(NSEvent.init(cgEvent:)) else { fail("a synthetic ⌘-scroll is made") }
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            pane.fileView.select(urls: [])
            window.window?.contentView?.layoutSubtreeIfNeeded()
            let zoom = pane.zoomIndex
            pane.focusView.scrollWheel(with: commandScroll)
            check("\(mode): ⌘-scroll in the native view zooms by a step", pane.zoomIndex == zoom + 1, "\(zoom) → \(pane.zoomIndex)")
            var reports = 0
            let report = pane.fileView.onSelectionChanged
            pane.fileView.onSelectionChanged = { reports += 1; report?() }
            pane.focusView.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil)
            check("\(mode): a selection made in the native view is reported",
                  reports > 0 && pane.fileView.selectedItems.count == 2, "\(reports) reports, \(pane.fileView.selectedItems.map(\.name))")
            pane.fileView.onSelectionChanged = report
        }
    }

    /// Zooming, previews and hidden extensions redraw the rows the user is
    /// looking at. They stay in place, in every direction a view scrolls.
    @MainActor private static func redrawsKeepPlace(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("place")
        for index in 0..<150 {
            try workspace.file(String(format: "place/f%03d.txt", index))
            try workspace.file(String(format: "place/Sub/f%03d.txt", index))
        }
        let window = workspace.openWindow(at: folder, size: NSSize(width: 700, height: 500), key: true)
        let pane = window.browser, showedExtensions = AppPreferences.shared.showFileExtensions
        defer {
            AppPreferences.shared.showFileExtensions = showedExtensions
            workspace.close(window)
        }
        await listed(pane, at: folder)
        let redraws: [(String, () -> Void)] = [
            ("zooming in", { pane.zoom(by: 1) }), ("zooming out", { pane.zoom(by: -1) }),
            ("turning previews over", { pane.togglePreviews(nil) }), ("previews again", { pane.togglePreviews(nil) }),
            ("turning extensions over", { AppPreferences.shared.showFileExtensions.toggle() }),
        ]
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            pane.fileView.select(name: "Sub")
            window.window?.contentView?.layoutSubtreeIfNeeded()
            var place = pane.scrollPosition
            if mode == .columns { place.columns = place.columns.mapValues { _ in 900 } } else { place.offset = 900 }
            if mode == .details { place.listHorizontal = 60 }
            pane.scrollPosition = place
            place = pane.scrollPosition
            check("\(mode) scrolls in every direction it has",
                  mode == .columns ? place.columns.count == 2 && place.columns.values.allSatisfy { $0 > 500 }
                      : place.offset > 500 && (place.listHorizontal ?? 60) > 30, "\(place)")
            for (name, redraw) in redraws {
                redraw()
                window.window?.contentView?.layoutSubtreeIfNeeded()
                check("\(mode): \(name) keeps the place and the selection",
                      pane.scrollPosition.isClose(to: place) && pane.fileView.selectedItems.map(\.name) == ["Sub"],
                      "\(pane.scrollPosition) instead of \(place)")
            }
            // Rows of another height leave that place at other items.
            pane.fileView.select(name: "f100.txt")
            check("\(mode): selecting a file far down scrolls to it", pane.fileView.isSelectionInSight)
            for index in [ZoomLevel.sizes(for: mode).count - 1, 0] {
                pane.setZoomIndex(index)
                window.window?.contentView?.layoutSubtreeIfNeeded()
                check("\(mode): zooming to step \(index) keeps the selected file in sight",
                      pane.fileView.isSelectionInSight && pane.fileView.selectedItems.map(\.name) == ["f100.txt"], "\(pane.scrollPosition)")
            }
        }
    }

    /// At every size and in a grid too narrow for it, an icon and its labels
    /// stay inside their cell and clear of each other.
    @MainActor private static func iconCells() {
        let badCells = ZoomLevel.iconSizes.flatMap { size in
            [0, 120, 900].filter { gridWidth in
                let cell = IconCellMetrics.itemSize(iconSize: size, gridWidth: gridWidth, showsLocation: true)
                let parts = IconCellMetrics(iconSize: size, width: cell.width), bounds = NSRect(origin: .zero, size: cell)
                return !(gridWidth == 0 || cell.width <= gridWidth)
                    || ![parts.iconFrame, parts.labelFrame, parts.locationFrame].allSatisfy(bounds.contains)
                    || parts.iconFrame.maxY > parts.labelFrame.minY || parts.labelFrame.maxY > parts.locationFrame.minY
            }.map { "\(Int(size)) pt in \(Int($0))" }
        }
        check("an icon and its labels fit their cell at every size", badCells.isEmpty, "\(badCells)")
    }

    @MainActor private static func iconView(_ window: MainWindowController, note: URL) {
        let pane = window.browser, grid = pane.iconGrid
        check("switched to icons", pane.viewMode == .icons && pane.fileView === grid)
        check("toolbar follows the Icons action", window.toolbarViewMode == .icons)
        let shown = grid.collectionView.numberOfItems(inSection: 0)
        check("grid shows every top-level item", shown == pane.model.items.count, "\(shown) vs \(pane.model.items.count)")
        check("selection carried over", pane.fileView.selectedItems.map(\.name) == ["note.txt"], "\(pane.fileView.selectedItems.map(\.name))")
        check("grid has size", grid.view.frame.width > 200 && grid.view.frame.height > 100, "\(grid.view.frame.size)")
        check("keyboard focus went to the grid", window.window?.firstResponder === grid.collectionView)
        let size = pane.iconSize
        pane.zoom(by: 1)
        check("zoom in enlarges icons", pane.iconSize > size, "\(size) → \(pane.iconSize)")
        check("slider follows zoom", Int(pane.statusBar.zoomSlider.doubleValue.rounded()) == pane.zoomIndex)
        grid.onZoomGesture?(-1)
        check("⌘-scroll / pinch gesture zooms out", pane.iconSize == size)
        pane.setZoomIndex(99)
        check("zoom clamps at the largest step", pane.zoomIndex == ZoomLevel.iconSizes.count - 1 && pane.iconSize == 512)
        pane.zoomActualSize(nil)
        check("actual size resets", pane.zoomIndex == ZoomLevel.defaultIndex(for: .icons))
        check("item frame on screen is real", pane.fileView.frameOnScreen(for: note).width > 0)
        check("Quick Look counts the grid selection", pane.quickLook.numberOfPreviewItems(in: QLPreviewPanel.shared()) == 1)
        check("no clicked item → background context menu", pane.fileView.clickedItems.isEmpty)
    }

    @MainActor private static func thumbnails(_ pane: BrowserViewController, note: URL) async throws {
        guard let item = pane.model.items.first(where: { samePath($0.url, note) }),
              let folder = pane.model.items.first(where: \.isNavigable) else { fail("find items") }
        var generated: NSImage?, finished = false
        let cached = ThumbnailProvider.shared.thumbnail(for: item, size: 128, scale: 2) { generated = $0; finished = true }
        await waitUntil("thumbnail completion") { cached != nil || finished }
        check("thumbnail generated for a text file", cached != nil || generated != nil,
              "cached=\(cached != nil) finished=\(finished) generated=\(generated != nil)")
        check("thumbnail cached on the second ask", ThumbnailProvider.shared.thumbnail(for: item, size: 128, scale: 2) { _ in } != nil)
        check("folders never get thumbnails", !ThumbnailProvider.canPreview(folder))
    }

    // MARK: - Groups

    @MainActor private static func daysAgo(_ days: Int) -> Date { Calendar.current.date(byAdding: .day, value: -days, to: Date())! }

    @MainActor private static func groupingRules() {
        check("date buckets", Grouping.dateBucket(Date()).title == "Today" && Grouping.dateBucket(daysAgo(1)).title == "Yesterday"
              && Grouping.dateBucket(daysAgo(5)).title == "Previous 7 Days" && Grouping.dateBucket(daysAgo(20)).title == "Previous 30 Days")
        let lastYear = Calendar.current.date(byAdding: .year, value: -1, to: Date())!
        check("older dates bucket by year", Grouping.dateBucket(lastYear).title == String(Calendar.current.component(.year, from: lastYear)))
        check("date groups are newest first", Grouping.dateBucket(Date()).order < Grouping.dateBucket(lastYear).order)
        check("future dates go to No Date (Finder's GROUP_FUTURE)", Grouping.dateBucket(daysAgo(-3)).title == "No Date")
        check("name buckets: letters, # for digits",
              Grouping.nameBucket("apple").title == "A" && Grouping.nameBucket("42.txt").title == "#"
              && Grouping.nameBucket("42.txt").order > Grouping.nameBucket("apple").order)
        check("no groups → one untitled group", Grouping.split([], by: .none).count == 1)
        check("Tags grouping is excluded by design",
              GroupKey(rawValue: "tags") == nil && MainMenu.groupByMenuItem().submenu?.items.contains { $0.title == "Tags" } == false)
    }

    @MainActor private static func groups(_ workspace: SmokeWorkspace) async throws {
        try workspace.file("grouped/Zeta folder/inner.txt", "x")
        try workspace.file("grouped/42.txt", "1")
        for (name, contents, age) in [("photo.png", "PNG", 1), ("paper.pdf", "%PDF-1.4", 5), ("notes.txt", "hello", 20),
                                      ("archive.zip", String(repeating: "0", count: 5000), 400)] {
            let file = try workspace.file("grouped/\(name)", contents)
            try FileManager.default.setAttributes([.modificationDate: daysAgo(age)], ofItemAtPath: file.path)
        }
        let folder = workspace.root.appendingPathComponent("grouped")
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser
        await listed(pane, at: folder)
        check("ungrouped: one group, list has plain rows",
              !pane.model.isGrouped && pane.model.groups.count == 1 && pane.fileList.item(atRow: 0) != nil)
        groupedList(window, folder: folder)
        otherGroupKeys(pane)
        await groupedGrid(window, folder: folder)
        pane.setGroupKey(.none)
        pane.setViewMode(.details)
        check("persisted folder grouping",
              pane.viewSettings.store.properties(forKey: pane.viewSettings.key).groupKey == .none && pane.viewSettings.properties.lastGroupKey == .kind)
    }

    @MainActor private static func groupedList(_ window: MainWindowController, folder: URL) {
        let pane = window.browser, list = pane.fileList, table = list.tableView
        pane.setGroupKey(.kind)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        let titles = pane.model.groups.map(\.title)
        check("kind groups use Finder's category names, sorted by name", titles == ["Folders", "Images", "Other", "PDF Documents", "Text"],
              "\(titles)")
        check("every item is in exactly one group", pane.model.groups.flatMap(\.nodes).count == pane.model.nodes.count)
        check("list: group header rows are not items",
              list.item(atRow: 0) == nil && table.numberOfRows == pane.model.nodes.count + pane.model.groups.count, "rows \(table.numberOfRows)")
        guard let header = table.item(atRow: 0) else { fail("list: the first row holds a group") }
        check("list: header row is a group row", header is GroupNode && table.delegate?.outlineView?(table, isGroupItem: header) == true)
        check("list: first item under Folders", list.item(atRow: 1)?.name == "Zeta folder")
        pane.fileView.select(name: "paper.pdf")
        check("select by name across groups", pane.fileView.selectedItems.map(\.name) == ["paper.pdf"])
        check("group rows are not selectable",
              table.delegate?.outlineView?(table, shouldSelectItem: header) == false
              && table.delegate?.outlineView?(table, selectionIndexesForProposedSelection: IndexSet([0, 1])) == IndexSet([1]))
        let useGroups = NSMenuItem(title: "", action: #selector(BrowserViewController.toggleGroups(_:)), keyEquivalent: "")
        check("View ▸ Use Groups is on", pane.validateMenuItem(useGroups) && useGroups.state == .on)
        let byKind = NSMenuItem(title: "", action: #selector(BrowserViewController.groupBy(_:)), keyEquivalent: "")
        byKind.representedObject = "kind"
        check("Group By ▸ Kind is checked", pane.validateMenuItem(byKind) && byKind.state == .on)
        guard let nested = pane.model.node(for: folder.appendingPathComponent("Zeta folder")) else { fail("the folder in a group is listed") }
        list.expand(nested)
        check("folder inside a group expands", list.item(atRow: 2)?.name == "inner.txt", "\(list.item(atRow: 2)?.name ?? "nil")")
        list.collapse(nested)
    }

    @MainActor private static func otherGroupKeys(_ pane: BrowserViewController) {
        func titles(by key: GroupKey) -> [String] { pane.setGroupKey(key); return pane.model.groups.map(\.title) }
        let dates = titles(by: .dateModified)
        check("date-modified groups in Finder order",
              dates == ["Today", "Yesterday", "Previous 7 Days", "Previous 30 Days", String(Calendar.current.component(.year, from: daysAgo(400)))], "\(dates)")
        let names = titles(by: .name)
        check("name groups end with #", names.last == "#" && names.first == "A", "\(names)")
        let sizes = titles(by: .size)
        check("size groups: Folders first, then Finder's decade labels, bigger first",
              sizes == ["Folders", "From 1 KB to 10 KB", "Under 1 KB"], "\(sizes)")
        let applications = titles(by: .application)
        check("application groups: folders under Finder", applications.first == "Finder", "\(applications)")
    }

    @MainActor private static func groupedGrid(_ window: MainWindowController, folder: URL) async {
        let pane = window.browser
        pane.setGroupKey(.kind)
        pane.setViewMode(.icons)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        let grid = pane.iconGrid.collectionView
        check("grid: one section per group", grid.numberOfSections == pane.model.groups.count && grid.numberOfItems(inSection: 0) == 1)
        // Supplementary views are materialized on a later AppKit layout pass.
        await expectEventually("grid: sticky header views") {
            grid.layoutSubtreeIfNeeded()
            return !grid.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader).isEmpty
        }
        pane.fileView.select(name: "paper.pdf")
        let section = grid.selectionIndexPaths.first?.section, expected = pane.model.groups.firstIndex { $0.title == "PDF Documents" }
        check("grid: select across sections",
              pane.fileView.selectedItems.map(\.name) == ["paper.pdf"] && section != nil && section == expected,
              "section \(section ?? -1) vs \(expected ?? -1)")
        check("grid: frame on screen across sections", pane.fileView.frameOnScreen(for: folder.appendingPathComponent("paper.pdf")).width > 0)
        pane.toggleGroups(nil)
        check("Use Groups off → ungrouped, one section",
              !pane.usesGroups && grid.numberOfSections == 1 && grid.numberOfItems(inSection: 0) == pane.model.nodes.count)
        pane.toggleGroups(nil)
        check("Use Groups on → back to the last key", pane.groupKey == .kind)
    }

    // MARK: - Commands while the sidebar has focus

    @MainActor private static func groupingFromFavorites(_ workspace: SmokeWorkspace) async throws {
        let home = try workspace.folder("home"), other = try workspace.folder("other")
        try workspace.folder("home/Documents")
        try workspace.folder("home/Music")
        let places = PlacesModel()
        places.addFavourite(home)
        let window = workspace.openWindow(at: other, places: places, key: true)
        defer { workspace.close(window) }
        check("Favorites home row exists",
              window.sidebar.row(for: window.provider.homeURL) >= 0 && window.sidebar.row(for: home) >= 0)
        let original = window.browser
        await listed(original, at: other)
        let inactive = window.tabs.newTab(at: other)
        await listed(inactive, at: other)
        inactive.setGroupKey(.name)
        window.tabs.toggleSplit()
        await listed(window.browser, at: other)
        for mode in [ViewMode.details, .icons] {
            await openFavorite(home, in: window)
            window.browser.setViewMode(mode)
            check("\(mode): Favorites navigates only the active pane", window.browser.currentURL == home && inactive.currentURL == other)
            check("\(mode): Favorites retains keyboard focus", window.window?.firstResponder === window.sidebar.outlineView)
            window.filterField.apply("Doc")
            groupCommands(mode, in: window)
            check("\(mode): grouping preserves sidebar focus and other panes",
                  window.window?.firstResponder === window.sidebar.outlineView && inactive.groupKey == .name
                  && original.groupKey == .none)
            fileCommands(mode, in: window)
            window.filterField.cancel()
        }
    }

    @MainActor private static func openFavorite(_ url: URL, in window: MainWindowController) async {
        let sidebar = window.sidebar.outlineView, generation = window.browser.model.generation
        sidebar.deselectAll(nil)
        window.window?.makeFirstResponder(sidebar)
        sidebar.selectRowIndexes(IndexSet(integer: window.sidebar.row(for: url)), byExtendingSelection: false)
        await listed(window.browser, at: url, after: generation)
    }

    @MainActor private static func groupCommands(_ mode: ViewMode, in window: MainWindowController) {
        let active = window.browser, sidebar = window.sidebar.outlineView
        func item(_ key: GroupKey, in menu: NSMenu?) -> NSMenuItem {
            guard let item = menu?.items.first(where: { ($0.representedObject as? String) == key.rawValue }) else {
                fail("Group By has \(key)")
            }
            return item
        }
        guard let toolbarMenu = window.window?.toolbar?.items.compactMap({ $0 as? NSMenuToolbarItem }).first?.menu else {
            fail("toolbar Group menu exists")
        }
        let kind = item(.kind, in: toolbarMenu)
        check("\(mode): toolbar grouping dispatches from Favorites", sidebar.tryToPerform(kind.action!, with: kind))
        check("\(mode): toolbar groups the filtered active pane", active.groupKey == .kind && active.nameFilter == "Doc")
        check("\(mode): toolbar checkmark follows active grouping", window.validateMenuItem(kind) && kind.state == .on)
        let size = item(.size, in: MainMenu.groupByMenuItem().submenu)
        check("\(mode): View menu grouping dispatches from Favorites",
              sidebar.tryToPerform(size.action!, with: size) && active.groupKey == .size)
        let toggle = NSMenuItem(title: "Use Groups", action: #selector(BrowserViewController.toggleGroups(_:)), keyEquivalent: "0")
        check("\(mode): Use Groups validates with Favorites focus", window.validateMenuItem(toggle) && toggle.state == .on)
        check("\(mode): Use Groups toggles from Favorites", sidebar.tryToPerform(toggle.action!, with: toggle) && active.groupKey == .none)
    }

    @MainActor private static func fileCommands(_ mode: ViewMode, in window: MainWindowController) {
        let active = window.browser, more = MainMenu.actionsMenu(target: window)
        check("\(mode): More excludes Tags and iPhone import",
              !more.items.contains { $0.title.localizedCaseInsensitiveContains("tag") || $0.title.contains("iPhone") })
        func item(_ action: FileCommand) -> NSMenuItem {
            guard let item = more.items.first(where: { ($0.representedObject as? String) == action.rawValue }) else {
                fail("More has \(action)")
            }
            return item
        }
        let rename = item(.rename), copy = item(.copy)
        active.fileView.select(names: [])
        check("\(mode): selection commands and sharing disable without files",
              !window.validateMenuItem(rename) && window.toolbar.sharingItems.isEmpty)
        guard let first = active.model.items.first else { fail("\(mode): the filtered home shows a folder") }
        active.fileView.select(names: [first.name])
        check("\(mode): More validates the active selection with sidebar focus", window.validateMenuItem(rename) && copy.target === window)
        NSPasteboard.general.clearContents()
        window.performFileAction(copy)
        check("\(mode): More Copy dispatches to the active pane", NSPasteboard.general.externalFileURLs == [first.url])
        guard let share = window.window?.toolbar?.items.compactMap({ $0 as? NSSharingServicePickerToolbarItem }).first else {
            fail("toolbar Share item exists")
        }
        check("\(mode): native Share receives the active pane selection",
              (window.toolbar.items(for: share) as? [URL]) == [first.url] && share.isEnabled, "items=\(window.toolbar.sharingItems), expected=\(first.url), enabled=\(share.isEnabled)")
        active.fileView.select(names: [])
        check("\(mode): native Share disables after deselection", !share.isEnabled)
    }
}
