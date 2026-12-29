import AppKit
@testable import TursoraKit

/// One window at a Home of its own: its chrome, a walk into a folder and back,
/// its tabs, and its address bar.
enum NavigationSmokeTests: SmokeSuite {
    static let name = "Navigation and address bar"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("navigation")
        defer { workspace.remove() }
        let home = try workspace.folder("Home")
        try workspace.folder("Home/Applications/Utilities")
        try workspace.folder("Home/Documents")
        // Sorts ahead of both folders by name alone.
        try workspace.file("Home/1 note.txt")
        try workspace.file("Home/.hidden")
        let places = PlacesModel()
        places.addFavourite(home)
        let wc = workspace.openWindow(at: home, provider: SmokeFixtures.HeldProvider(root: home), places: places,
                                      size: WindowPlacement.defaultContentSize, key: true)
        await listed(wc.browser, at: home, names: ["Applications", "Documents", "1 note.txt"])
        guard let folder = wc.browser.model.items.first(where: { $0.isNavigable }) else { fail("navigation fixture has a subfolder") }

        await windowChrome(wc)
        initialListing(wc)
        await openFolder(wc, folder)
        await goUpBackAndForward(wc, folder)
        hiddenFiles(wc)
        await tabs(wc, folder)
        pathResolution(home: home, folder: folder)
        await addressBarEditing(wc, folder)
        try narrowAddressBar(in: workspace)
        breadcrumbLayout()
    }

    // MARK: - Window

    @MainActor private static func windowChrome(_ wc: MainWindowController) async {
        guard let window = wc.window else { fail("window exists") }
        window.contentView?.layoutSubtreeIfNeeded()
        // The sidebar's own Home, which is the user's; nothing lists it.
        let symbol = wc.sidebar.symbolView(atRow: wc.sidebar.row(for: FileManager.default.homeDirectoryForCurrentUser))
        symbol?.superview?.layoutSubtreeIfNeeded()
        check("Home symbol uses the shared 18pt sidebar canvas",
              symbol.map { $0.alignmentRect(forFrame: $0.frame).size } == NSSize(width: 18, height: 18), "\(String(describing: symbol?.frame))")
        check("small SF Symbols can scale up", symbol?.imageScaling == .scaleProportionallyUpOrDown)
        let side = wc.sidebar.view.convert(wc.sidebar.view.bounds, to: nil)
        let content = wc.tabs.view.convert(wc.tabs.view.bounds, to: nil)
        check("sidebar and content share full-height edges", abs(side.minY - content.minY) < 1 && abs(side.maxY - content.maxY) < 1)
        check("sidebar starts at a practical width", (160...220).contains(side.width), "\(side.width)")
        let toggle = window.toolbar?.items.first
        check("sidebar toggle is a fixed leading navigation item",
              toggle?.itemIdentifier.rawValue == "tursora.sidebar" && toggle?.isNavigational == true)

        // AppKit draws the item as a button of its own.
        let button = window.contentView?.superview.flatMap { control(in: $0, sending: #selector(MainWindowController.toggleSidebar(_:))) }
        func buttonFrame() -> NSRect? { button.map { $0.convert($0.bounds, to: nil) } }
        let frame = window.frame, originalButtonFrame = buttonFrame()
        /// What moves does so in a later layout pass; what stays gives no sign.
        func settle() async {
            await timersFired(within: 0.2)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        window.makeFirstResponder(wc.sidebar.outlineView)
        wc.toggleSidebar(nil)
        await settle()
        check("sidebar collapses without moving the window", wc.sidebarPane.isCollapsed && window.frame == frame)
        check("collapsing restores visible browser focus", window.firstResponder === wc.browser.focusView)
        check("sidebar toggle does not move after collapse", button?.window === window && buttonFrame() == originalButtonFrame)
        wc.toggleSidebar(nil)
        await settle()
        check("sidebar expands without moving the window", !wc.sidebarPane.isCollapsed && window.frame == frame)
        check("sidebar toggle does not move after expansion", button?.window === window && buttonFrame() == originalButtonFrame)
    }

    @MainActor private static func control(in view: NSView, sending action: Selector) -> NSControl? {
        if let control = view as? NSControl, control.action == action { return control }
        return view.subviews.lazy.compactMap { control(in: $0, sending: action) }.first
    }

    @MainActor private static func initialListing(_ wc: MainWindowController) {
        let b = wc.browser, home = b.provider.homeURL
        check("window title", wc.window?.title == b.provider.displayName(for: home), wc.window?.title ?? "nil")
        check("window does not repeat the breadcrumb path", wc.window?.subtitle == "", wc.window?.subtitle ?? "nil")
        check("home listed", b.model.items.count > 0, "\(b.model.items.count) items")
        check("sidebar rows", wc.sidebar.outlineView.numberOfRows > 2, "\(wc.sidebar.outlineView.numberOfRows) rows")
        let homeRow = wc.sidebar.row(for: home)
        check("sidebar synced to Home", homeRow >= 0 && wc.sidebar.outlineView.selectedRow == homeRow,
              "\(wc.sidebar.outlineView.selectedRow) of \(homeRow)")
        check("table rows match model", b.fileList.tableView.numberOfRows == b.model.items.count)
        let firstFile = b.model.items.firstIndex { !$0.isNavigable }
        check("folders sorted first when sorting by name",
              firstFile.map { !b.model.items[$0...].contains { $0.isNavigable } } == true, "\(b.model.items.map(\.name))")
        check("hidden files hidden", !b.model.items.contains { $0.isHidden })
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        check("browser view is visible", !b.view.isHidden)
        check("browser view has size", b.view.frame.height > 150 && b.view.frame.width > 300, "\(b.view.frame.size)")
        check("file list fills the browser", b.fileList.view.frame.height > 150, "\(b.fileList.view.frame.size)")
        check("table is inside the window", b.fileList.tableView.window === wc.window)
        check("no history yet", !b.canGoBack && !b.canGoForward)
        check("address bar: home is one segment", wc.tabs.addressBar.segments.count == 1, "\(wc.tabs.addressBar.segmentTitles)")
        check("tab bar stays visible with one tab", !wc.tabs.tabBar.isHidden)
    }

    // MARK: - Folders and history

    @MainActor private static func openFolder(_ wc: MainWindowController, _ folder: FileItem) async {
        let b = wc.browser
        b.fileList.select(name: folder.name)
        check("selection applied", b.fileList.selectedItems.first?.name == folder.name)
        wc.openSelection(nil)
        await listed(b, at: folder.url)
        check("currentURL updated", b.currentURL?.standardizedFileURL == folder.url.standardizedFileURL)
        check("title follows folder", wc.window?.title == b.provider.displayName(for: folder.url))
        check("representedURL set", wc.window?.representedURL == folder.url)
        check("can go back", b.canGoBack && !b.canGoForward)
        let bar = wc.tabs.addressBar
        check("address bar: two segments", bar.segments.count == 2, "\(bar.segmentTitles)")
        check("address bar: last segment is folder", bar.segmentTitles.last == b.provider.displayName(for: folder.url))
        let siblings = bar.subfolderMenu(of: b.provider.homeURL, current: folder.url)
        check("sibling menu lists home's subfolders", siblings.items.map(\.title) == ["Applications", "Documents"],
              "\(siblings.items.map(\.title))")
        check("sibling menu ticks the current one", siblings.items.filter { $0.state == .on }.map(\.title) == [folder.name])
    }

    @MainActor private static func goUpBackAndForward(_ wc: MainWindowController, _ folder: FileItem) async {
        let b = wc.browser, home = b.provider.homeURL
        b.goUp()
        await listed(b, at: home)
        check("back at home", b.currentURL?.standardizedFileURL == home.standardizedFileURL)
        check("left folder selected after go-up", b.fileList.selectedItems.first?.name == folder.name)
        check("history: home, folder, home", b.history.entries.count == 3 && b.history.index == 2)
        b.goBack()
        await listed(b, at: folder.url)
        check("goBack landed in folder", b.currentURL?.lastPathComponent == folder.name)
        b.goForward()
        await listed(b, at: home)
        check("goForward landed home", b.currentURL?.standardizedFileURL == home.standardizedFileURL)
    }

    @MainActor private static func hiddenFiles(_ wc: MainWindowController) {
        wc.browser.showsHiddenFiles = true
        check("hidden files now visible", wc.browser.model.items.contains { $0.isHidden })
        wc.browser.showsHiddenFiles = false
    }

    // MARK: - Tabs

    @MainActor private static func tabs(_ wc: MainWindowController, _ folder: FileItem) async {
        let t = wc.tabs, first = t.current
        let homeTitle = wc.provider.displayName(for: wc.provider.homeURL), folderTitle = wc.provider.displayName(for: folder.url)
        t.newTab(at: folder.url)
        check("newTab: count 2, current is new", t.count == 2 && t.currentIndex == 1)
        check("tab bar visible with two tabs", !t.tabBar.isHidden)
        check("tabs have independent history", t.current !== first && t.current.history.entries.count <= 1)
        await listed(t.current, at: folder.url)
        check("new tab loaded its folder", t.current.currentURL?.lastPathComponent == folder.name)
        check("window title follows current tab", wc.window?.title == folderTitle)
        check("address bar follows current tab", t.addressBar.segmentTitles.last == folderTitle)
        check("tab titles", t.tabBar.titles == [homeTitle, folderTitle], "\(t.tabBar.titles)")
        t.selectTab(at: 0)
        check("selectTab(0)", t.currentIndex == 0 && t.current === first)
        check("window title back to first tab", wc.window?.title == homeTitle)
        t.selectNext()
        check("selectNext wraps forward", t.currentIndex == 1)
        t.selectNext()
        check("selectNext wraps around", t.currentIndex == 0)
        t.selectPrevious()
        check("selectPrevious wraps around", t.currentIndex == 1)
        t.moveTab(from: 1, to: 0)
        check("moveTab keeps current tab current", t.currentIndex == 0 && t.current !== first)
        t.moveTab(from: 0, to: 1)
        check("closeCurrentTab", t.closeCurrentTab() && t.count == 1)
        check("single tab keeps its title and context menu visible", !t.tabBar.isHidden)
        check("can reopen", t.canReopenClosedTab)
        check("reopenClosedTab restores it", t.reopenClosedTab() && t.count == 2 && t.current.currentURL?.lastPathComponent == folder.name)
        check("reopened tab kept its history", t.current.history.entries.count == 1)
        t.closeTab(at: 1)
        check("last tab cannot be closed via closeTab", !t.closeCurrentTab() && t.count == 1)
    }

    // MARK: - Address bar

    @MainActor private static func pathResolution(home: URL, folder: FileItem) {
        check("resolve ~", PathCompleter.resolveDirectory("~", cwd: home, home: home) == home.standardizedFileURL)
        check("resolve ~/folder", PathCompleter.resolveDirectory("~/\(folder.name)", cwd: home, home: home)?.lastPathComponent == folder.name)
        check("resolve relative", PathCompleter.resolveDirectory(folder.name, cwd: home, home: home)?.lastPathComponent == folder.name)
        check("resolve rejects a file / nonsense",
              PathCompleter.resolveDirectory("/definitely/not/here", cwd: home, home: home) == nil
                && PathCompleter.resolveDirectory("1 note.txt", cwd: home, home: home) == nil)
        let partial = String(folder.name.prefix(2))
        let names = PathCompleter.completions(for: "~/\(partial)", cwd: home, home: home)
        check("completion for ~/\(partial) contains \(folder.name)/", names.contains(folder.name + "/"), "\(names)")
        check("completions end with /", names.allSatisfy { $0.hasSuffix("/") })
        check("split last component", PathCompleter.splitLastComponent("~/Work/Do") == ("~/Work/", "Do"))
    }

    @MainActor private static func addressBarEditing(_ wc: MainWindowController, _ folder: FileItem) async {
        let bar = wc.tabs.addressBar, home = wc.provider.homeURL
        bar.beginEditing()
        check("beginEditing enters edit mode", bar.isEditing)
        check("text field is first responder", wc.window?.firstResponder is NSTextView)
        check("commit rejects bad path", !bar.textField.commit("/definitely/not/here") && bar.isEditing)
        guard let editor = bar.textField.currentEditor() as? NSTextView else { fail("field editor") }
        func type(_ text: String) async {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            bar.textField.textChanged()
            await waitUntil("address completion finishes") { !bar.textField.isCompletingPath }
        }

        let partial = String(folder.name.prefix(2)), typed = "~/" + partial
        await type(typed)
        check("inline fill completes the folder name", bar.textField.stringValue == "~/\(folder.name)/", bar.textField.stringValue)
        check("typed part stays before the caret", bar.textField.typedText == typed, bar.textField.typedText)
        check("completed tail is selected", bar.textField.inlineCompletion == folder.name.dropFirst(partial.count) + "/", bar.textField.inlineCompletion ?? "nil")
        check("candidate list is showing", bar.textField.completion.isVisible && bar.textField.completion.candidates.first == folder.name + "/",
              "\(bar.textField.completion.candidates)")
        let popup = bar.textField.completion.list.geometryForTesting
        check("popup height fits its rows",
              popup.panelHeight == CGFloat(bar.textField.completion.candidates.count) * 22 + 8 && popup.clipHeight >= popup.tableHeight - 0.5,
              "panel \(popup.panelHeight) clip \(popup.clipHeight) table \(popup.tableHeight)")
        check("first row is fully inside the popup", popup.firstRow.minY >= 0 && popup.firstRow.maxY <= popup.panelHeight + 0.5,
              "\(popup.firstRow) in \(popup.panelHeight)")
        check("first row sits at the top, not the bottom", abs(popup.firstRow.maxY - (popup.panelHeight - 4)) < 1,
              "row maxY \(popup.firstRow.maxY), expected \(popup.panelHeight - 4)")

        await type("~/" + partial.prefix(1))
        check("no inline fill while deleting", bar.textField.stringValue == "~/" + partial.prefix(1), bar.textField.stringValue)

        await type(typed)
        check("Tab accepts the inline completion",
              bar.textField.acceptCompletion() && bar.textField.inlineCompletion == nil && bar.textField.stringValue == "~/\(folder.name)/")
        await waitUntil("accepted completion lists subfolders") { !bar.textField.isCompletingPath }
        let inside = PathCompleter.completions(for: "~/\(folder.name)/", cwd: home, home: home)
        check("after accept the list shows the folder's subfolders", inside == ["Utilities/"] && bar.textField.completion.candidates == inside,
              "\(bar.textField.completion.candidates) vs \(inside)")
        let reshown = bar.textField.completion.list.geometryForTesting
        check("re-shown list is pinned to the top too", abs(reshown.firstRow.maxY - (reshown.panelHeight - 4)) < 1 && reshown.firstRow.minY >= 0,
              "row \(reshown.firstRow) panel \(reshown.panelHeight)")

        await type(typed)
        _ = bar.textField.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))
        check("↓ selects the first candidate", bar.textField.completion.selectedCandidate == folder.name + "/")
        _ = bar.textField.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        check("Return commits the completed path", !bar.isEditing && !bar.textField.completion.isVisible)
        await listed(wc.browser, at: folder.url)
        check("edit-commit landed", wc.browser.currentURL?.lastPathComponent == folder.name)
        check("focus returned to list", wc.window?.firstResponder === wc.browser.fileList.tableView)
    }

    /// A bar on its own showing a deep path: leading segments must fold into
    /// "…" and nothing may run past the right edge.
    @MainActor private static func narrowAddressBar(in workspace: SmokeWorkspace) throws {
        let outer = try workspace.folder("A very long folder name number one")
        let deep = try workspace.folder("A very long folder name number one/Another quite long folder name two/third")
        func layOut(_ url: URL, width: CGFloat) -> BreadcrumbBar {
            let bar = BreadcrumbBar(frame: NSRect(x: 0, y: 0, width: width, height: BreadcrumbBar.height))
            bar.url = url
            bar.layout()
            return bar
        }
        func rightEdge(_ bar: BreadcrumbBar) -> CGFloat { bar.visibleSegmentFrames.map(\.maxX).max() ?? .infinity }

        let bar = layOut(deep, width: 260)
        check("deep path folds leading segments", bar.hasOverflowMenu && bar.visibleSegmentFrames.count < bar.segments.count,
              "\(bar.visibleSegmentFrames.count) of \(bar.segments.count) visible")
        check("nothing runs past the right edge", rightEdge(bar) <= 260 - 6 + 20, "max x \(rightEdge(bar))")
        // The root and the last segment never fold, so a long one must shrink.
        let short = layOut(outer, width: 220)
        check("long segments shrink to fit", rightEdge(short) <= 220, "max x \(rightEdge(short)), \(short.visibleSegmentFrames.count) visible")
    }

    private static func breadcrumbLayout() {
        func layOut(_ captions: [CGFloat], width: CGFloat) -> BreadcrumbLayout { BreadcrumbLayout(size: CGSize(width: width, height: 30), captionWidths: captions) }
        func frame(_ x: CGFloat, _ width: CGFloat) -> CGRect { CGRect(x: x, y: 4, width: width, height: 22) }

        let roomy = layOut([50, 60], width: 400)
        check("segments and their subfolder controls follow one another", roomy.folded.isEmpty && roomy.overflowFrame == nil
              && roomy.segmentFrames == [frame(6, 50), frame(76, 60)] && roomy.chevronFrames == [frame(56, 20), frame(136, 20)])
        check("a caption alone does not fill the bar", layOut([900], width: 1000).segmentFrames == [frame(6, 220)])
        let folded = layOut([50, 100, 100, 100], width: 300)
        check("folded segments give the first one's subfolder control to the overflow menu", folded.folded == 1..<3
              && folded.segmentFrames == [frame(6, 50), nil, nil, frame(86, 100)] && folded.overflowFrame == frame(56, 30)
              && folded.chevronFrames == [nil, nil, nil, frame(186, 20)])
        let two = layOut([220, 220], width: 232)
        check("two segments never fold, the widest give way", two.folded.isEmpty && two.segmentFrames.compactMap { $0?.width }.sorted() == [60, 120]
              && two.chevronFrames.last??.maxX == 226)
        check("the narrowest bar shares what the controls leave", layOut([220, 220], width: 100).segmentFrames.map { $0?.width } == [24, 24])
        check("a bar without a location lays out nothing", layOut([], width: 0).segmentFrames.isEmpty && layOut([], width: 0).overflowFrame == nil)
    }
}
