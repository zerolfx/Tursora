import AppKit
@testable import TursoraKit

/// The column view, driven through the real pane so the mode switch, the
/// browser's column chain, the preview column, the toolbar and menu, and the
/// per-folder persistence are exercised together rather than described.
enum ColumnViewSmokeTests: SmokeSuite {
    static let name = "Column view"
    static let checkPrefix = "columns: "

    @MainActor static func run() async throws {
        modeModel()
        try await inOwnWorkspaces("columns", paneBehaviour, renames, doubleClicks, bareRoot)
    }

    /// Pure model: the third mode has its own ladder, its own persisted index,
    /// and an older properties file without that index still decodes.
    private static func modeModel() {
        check("ViewMode walks all three cases",
              ViewMode.allCases == [.details, .icons, .columns])
        check("columns have their own zoom ladder and default",
              ZoomLevel.sizes(for: .columns).count == ZoomLevel.detailsSizes.count
                  && ZoomLevel.defaultIndex(for: .columns) == 1)
        var properties = DirectoryViewProperties()
        properties.viewMode = .columns
        properties.setZoomIndex(3, for: .columns)
        properties.setZoomIndex(0, for: .details)
        check("the columns zoom index is stored separately from the list's",
              properties.zoomIndex(for: .columns) == 3 && properties.zoomIndex(for: .details) == 0)
        guard let data = try? JSONEncoder().encode(properties),
              let back = try? JSONDecoder().decode(DirectoryViewProperties.self, from: data) else {
            fail("view properties round-trip")
        }
        check("columns mode and zoom survive a round trip",
              back.viewMode == .columns && back.zoomIndex(for: .columns) == 3)
        let legacy = Data(#"{"viewMode":"icons","detailsZoomIndex":1,"iconsZoomIndex":4}"#.utf8)
        let old = try? JSONDecoder().decode(DirectoryViewProperties.self, from: legacy)
        check("a properties file written before columns existed still decodes",
              old?.viewMode == .icons && old?.zoomIndex(for: .icons) == 4)
        check("and gets the columns default", old?.zoomIndex(for: .columns) == ZoomLevel.defaultIndex(for: .columns))
        // An unknown raw value must fall back rather than fail, as before.
        let future = Data(#"{"viewMode":"gallery"}"#.utf8)
        check("an unknown view mode falls back to the list",
              (try? JSONDecoder().decode(DirectoryViewProperties.self, from: future))?.viewMode == .details)

        check("the toolbar segment mapping is a bijection over every mode",
              ViewMode.menuOrder.count == ViewMode.allCases.count && Set(ViewMode.menuOrder) == Set(ViewMode.allCases))
    }

    /// The pane under test, with the paths the checks keep coming back to.
    @MainActor private struct Fixture {
        /// One unbreakable word that no narrow column can fit.
        static let longName = "quarterly-report-2026-final-draft-revision.txt"

        let workspace: SmokeWorkspace
        let window: MainWindowController
        let pane: BrowserViewController
        let docs: URL, deep: URL, top: URL
        var columns: ColumnViewController { pane.columnView }
        var root: URL { workspace.root }
        var selected: [String] { columns.selectedItems.map(\.url.lastPathComponent) }
        /// What the pane stores for the folder on screen.
        var remembered: DirectoryViewProperties { workspace.viewProperties.properties(forKey: pane.viewSettings.key) }

        init(in workspace: SmokeWorkspace) throws {
            self.workspace = workspace
            deep = try workspace.file("Docs/Notes/deep.md", "# Deep\n\nbody\n")
            docs = try workspace.folder("Docs")
            top = try workspace.file("top.txt", "top")
            try workspace.folder("Empty")
            try workspace.file(Self.longName, "long")
            window = workspace.openWindow(size: NSSize(width: 1300, height: 700), key: true)
            pane = window.browser
        }
    }

    /// One pane, taken through the parts of the view in order: each starts from
    /// what the one before it left on screen and on disk.
    @MainActor private static func paneBehaviour(_ workspace: SmokeWorkspace) async throws {
        let fixture = try Fixture(in: workspace)
        await expectEventually("fixture loaded") { fixture.pane.model.generation > 0 }
        modeSwitch(fixture)
        selectionChain(fixture)
        try await selectionChanges(fixture)
        previewRelease(fixture)
        try await refreshes(fixture)
        await switchingAndNavigating(fixture)
        try await previewColumn(fixture)
        rowDrawing(fixture)
        leavingColumns(fixture)
    }

    @MainActor private static func reload(_ fixture: Fixture, _ name: String) async {
        let generation = fixture.pane.model.generation
        fixture.window.reload(nil)
        await expectEventually(name) { fixture.pane.model.generation > generation }
    }

    @MainActor private static func row(of name: String, in pane: BrowserViewController) -> Int {
        guard let row = pane.model.nodes.firstIndex(where: { $0.item.name == name }) else { fail("\(name) is a row of the root column") }
        return row
    }

    /// The cell as the delegate dresses it for that row of the root column. This
    /// happens on a draw pass, which a headless window never gets.
    @MainActor private static func dressed<Cell: NSCell>(_ cell: Cell, row: Int, in columns: ColumnViewController) -> Cell {
        columns.browser(columns.browser, willDisplayCell: cell, atRow: row, column: 0)
        return cell
    }

    @MainActor private static func modeSwitch(_ fixture: Fixture) {
        let pane = fixture.pane, columns = fixture.columns
        pane.setViewMode(.columns)
        check("switching to columns mounts the column view",
              pane.viewMode == .columns && pane.fileView === columns && columns.view.superview != nil)
        check("the column view is the pane's focus view", pane.focusView === columns.browser)
        check("the toolbar shows the third segment selected",
              fixture.window.toolbarViewMode == .columns)
        let menuItem = NSApp.mainMenu?.firstItem(action: #selector(BrowserViewController.viewAsColumns(_:)))
        check("View ▸ as Columns exists with Finder's label and ⌥⌘3",
              menuItem?.title == "as Columns" && menuItem?.keyEquivalent == "3"
                  && menuItem?.keyEquivalentModifierMask == [.command, .option],
              "\(menuItem?.title ?? "nil") \(menuItem?.keyEquivalent ?? "")")
        if let menuItem { _ = pane.validateMenuItem(menuItem) }
        check("the menu item is checked while columns are showing", menuItem?.state == .on)
        check("the mode is remembered for the folder", fixture.remembered.viewMode == .columns)

        fixture.window.window?.contentView?.layoutSubtreeIfNeeded()
        check("the root column is open", columns.browser.lastColumn >= 0)
        let names = Set(pane.model.nodes.map(\.item.name))
        check("the root column shows the folder's contents", names.isSuperset(of: ["Docs", "Empty", "top.txt"]), "\(names)")
    }

    @MainActor private static func selectionChain(_ fixture: Fixture) {
        let pane = fixture.pane, columns = fixture.columns, docs = fixture.docs, deep = fixture.deep
        columns.select(urls: [docs])
        check("selecting a folder selects it", fixture.selected == ["Docs"], "\(fixture.selected)")
        check("and opens a second column", columns.browser.lastColumn >= 1, "\(columns.browser.lastColumn)")
        check("selecting never navigates the pane: the root stays the location",
              pane.currentURL?.standardizedFileURL == fixture.root.standardizedFileURL,
              pane.currentURL?.path ?? "nil")
        check("the open child folder is reported for change broadcasts",
              columns.displayedDirectoryURLs.map { $0.standardizedFileURL } == [docs.standardizedFileURL],
              "\(columns.displayedDirectoryURLs.map(\.lastPathComponent))")

        columns.select(urls: [deep])
        check("a deep file can be selected through the chain", fixture.selected == ["deep.md"], "\(fixture.selected)")
        check("its ancestors are all open as columns",
              columns.browser.lastColumn >= 2, "\(columns.browser.lastColumn)")
        let selection = pane.fileView.selectedItems.map(\.url)
        check("the pane's selection reads through the column view", selection.count == 1 && samePath(selection.first, deep),
              "\(selection.map(\.path)) vs \(deep.path)")

        // The pane's selection round-trips through the generic API
        pane.fileView.select(urls: [fixture.top])
        check("select(urls:) on a top-level file works",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["top.txt"])
        let next = pane.fileView.itemAfterSelection()
        check("itemAfterSelection walks the same column",
              next == nil || samePath(next?.url.deletingLastPathComponent(), fixture.root))

        // Read-only folders refuse edits through the browser delegate
        columns.isReadOnly = true
        check("a read-only location refuses in-place rename",
              !columns.browser(columns.browser, shouldEditItem: pane.model.nodes.first))
        columns.isReadOnly = false

        // Zoom applies to the row height and is stored under the columns index
        let before = columns.browser.rowHeight
        pane.setZoomIndex(3)
        check("zooming columns changes the row height", columns.browser.rowHeight > before,
              "\(before) -> \(columns.browser.rowHeight)")
        check("and is remembered under the columns index, not the list's",
              fixture.remembered.zoomIndex(for: .columns) == 3
                  && fixture.remembered.zoomIndex(for: .details) == ZoomLevel.defaultIndex(for: .details))

        pane.fileView.select(urls: [docs])
        pane.setViewMode(.details)
        check("switching to the list keeps the selection",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["Docs"])
        pane.setViewMode(.columns)
        check("and back to columns keeps it too",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["Docs"],
              "\(pane.fileView.selectedItems.map(\.url.lastPathComponent))")
    }

    @MainActor private static func selectionChanges(_ fixture: Fixture) async throws {
        let pane = fixture.pane, columns = fixture.columns
        // A change inside an open column must show up there, not only at the root.
        pane.fileView.select(urls: [fixture.docs])
        let added = try fixture.workspace.file("Docs/added.txt", "new")
        await reload(fixture, "reload lists again")
        columns.select(urls: [added])
        check("a file created inside an open column appears there after a reload",
              fixture.selected == ["added.txt"], "\(fixture.selected)")

        // NSBrowser's index paths belong to the listing it loaded; a sort must
        // not silently move the selection to whatever now sits at that index.
        columns.select(urls: [fixture.top])
        pane.setSort(key: .name, ascending: false)
        check("the selection survives a sort-order change",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["top.txt"],
              "\(pane.fileView.selectedItems.map(\.url.lastPathComponent))")
        pane.setSort(key: .name, ascending: true)

        // Programmatic selection must reach the pane like a table's would.
        let notified = notifications(from: columns) { columns.select(urls: [fixture.docs]) }
        check("select(urls:) notifies the pane", notified == 1, "\(notified)")

        // Mixed depths collapse to one column, as NSBrowser requires.
        columns.select(urls: [fixture.top, fixture.deep])
        check("a selection at mixed depths keeps one column only",
              Set(columns.browser.selectionIndexPaths.map(\.count)).count == 1,
              "\(columns.browser.selectionIndexPaths)")
    }

    /// How often the view reports a new selection while `change` runs.
    @MainActor private static func notifications(from columns: ColumnViewController, during change: () -> Void) -> Int {
        var count = 0
        let handler = columns.onSelectionChanged
        columns.onSelectionChanged = { count += 1; handler?() }
        change()
        columns.onSelectionChanged = handler
        return count
    }

    /// The preview column lets go of its item once no file is selected.
    @MainActor private static func previewRelease(_ fixture: Fixture) {
        let columns = fixture.columns
        columns.select(urls: [fixture.deep])
        columns.select(urls: [fixture.docs])
        check("selecting a folder after a file clears the preview column", columns.preview.shownURL == nil)
        check("the preview column has no close button", columns.preview.header.closeButton.isHidden)

        // select(name: nil) is the history path with no remembered name; it
        // must release the preview and tell the pane like any deselection.
        columns.select(urls: [fixture.deep])
        let cleared = notifications(from: columns) { columns.select(name: nil) }
        check("select(name: nil) drops the file, releases the preview and keeps the chain open",
              cleared == 1 && columns.preview.shownURL == nil
                  && !columns.selectedItems.contains { !$0.isNavigable } && columns.browser.lastColumn >= 2,
              "notified=\(cleared) selected=\(fixture.selected) columns=\(columns.browser.lastColumn)")
    }

    @MainActor private static func refreshes(_ fixture: Fixture) async throws {
        let columns = fixture.columns
        // Two selected files: no preview column, so nothing must be held.
        let added = fixture.docs.appendingPathComponent("added.txt")
        let second = try fixture.workspace.file("Docs/second.txt", "x")
        await reload(fixture, "second file listed")
        columns.reloadData()
        columns.select(urls: [added, second])
        check("both files are selected", columns.selectedItems.count == 2, "\(fixture.selected)")
        check("a multiple selection holds no preview item", columns.preview.shownURL == nil)

        // Deleting the selected file must not collapse the chain to the root.
        columns.select(urls: [fixture.deep])
        try FileManager.default.removeItem(at: fixture.deep)
        await reload(fixture, "reload after delete")
        columns.reloadData()
        check("deleting the selected file keeps its folder's column open",
              columns.browser.lastColumn >= 1 && fixture.selected == ["Notes"],
              "columns=\(columns.browser.lastColumn) selected=\(fixture.selected)")

        // A column re-opened later shows what the folder holds now.
        columns.select(urls: [fixture.top])
        let late = try fixture.workspace.file("Docs/late.txt", "late")
        columns.select(urls: [fixture.docs])
        columns.select(urls: [late])
        check("a re-opened column lists the folder afresh", fixture.selected == ["late.txt"], "\(fixture.selected)")
    }

    @MainActor private static func switchingAndNavigating(_ fixture: Fixture) async {
        let pane = fixture.pane, columns = fixture.columns, root = fixture.root
        // Cut markers made while another view was showing reach columns.
        pane.setViewMode(.details)
        pane.putOnPasteboard([fixture.top], cut: true)
        pane.setViewMode(.columns)
        check("cut markers follow the switch into columns", columns.cutURLs == [fixture.top])
        FileClipboard.clear()
        // So does the whole of what the pane decides, and a selection in a
        // folder opened in place.
        pane.setViewMode(.details)
        if let docs = pane.model.node(for: fixture.docs) { pane.fileList.expand(docs) }
        pane.fileView.select(urls: [fixture.docs.appendingPathComponent("added.txt")])
        pane.setViewMode(.columns)
        check("a nested selection follows the switch into columns", fixture.selected == ["added.txt"], "\(fixture.selected)")

        // Navigating to an ancestor is a fresh start: the chain the user just
        // left must not be re-drilled, leaving a folder selected they never
        // clicked. indexPath finds the old chain by path, so only the root
        // check stops it.
        columns.select(urls: [fixture.docs.appendingPathComponent("added.txt")])
        let parent = root.deletingLastPathComponent()
        pane.navigate(to: parent)
        await expectEventually("parent listed") { pane.currentURL?.lastPathComponent == parent.lastPathComponent }
        await listed(pane, at: parent)
        columns.reloadData()
        check("navigating to an ancestor leaves nothing selected and one column",
              columns.selectedItems.isEmpty && columns.browser.lastColumn == 0,
              "selected=\(fixture.selected) columns=\(columns.browser.lastColumn)")
        pane.navigate(to: root)
        await expectEventually("back at the fixture") { pane.currentURL?.standardizedFileURL == root.standardizedFileURL }
        await listed(pane, at: root)
    }

    /// A PDF is the ordinary case for the preview column: not Markdown, so it
    /// goes through Quick Look.
    @MainActor private static func previewColumn(_ fixture: Fixture) async throws {
        let pane = fixture.pane, columns = fixture.columns
        let pdf = fixture.root.appendingPathComponent("doc.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        guard let context = CGContext(pdf as CFURL, mediaBox: &box, nil) else { fail("the PDF fixture is written") }
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 20, y: 20, width: 100, height: 100))
        context.endPDFPage()
        context.closePDF()
        await reload(fixture, "pdf listed")
        columns.reloadData()
        columns.select(urls: [pdf])
        func previewed() -> String { columns.preview.shownURL?.lastPathComponent ?? "nil" }
        check("selecting a PDF holds it in the preview column", previewed() == "doc.pdf", previewed())
        check("and the PDF goes through Quick Look, not the Markdown view",
              columns.preview.isShowingMarkdown == false)
        // NSBrowser sizes a preview column through the autoresizing mask, so a
        // view laid out by constraints alone is handed a frame 0 pt high and
        // shows nothing however right its content is. Measured, then pinned.
        check("the preview column sizes itself the way NSBrowser expects",
              columns.preview.view.autoresizingMask.contains(.height))
        // The mask alone is not the fix: NSBrowser resizes from the frame it
        // finds, so a zero-height starting frame stays short. Both halves pinned.
        let start = PreviewPanelController(inColumn: true).view.frame
        check("and starts from a real frame, not a zero-height one", start.height > 0 && start.width > 0, "\(start)")
        // The delegate is what NSBrowser actually calls; drive it the same way.
        guard let node = pane.model.node(for: pdf) else { fail("the PDF is listed") }
        _ = columns.browser(columns.browser, previewViewControllerForLeafItem: node)
        check("the preview delegate holds the PDF after NSBrowser asks", previewed() == "doc.pdf", previewed())
        // A click is what the user does; its handler must not undo the preview.
        columns.browserClicked(nil)
        check("a click on the selected PDF does not clear the preview", previewed() == "doc.pdf", previewed())
    }

    @MainActor private static func rowDrawing(_ fixture: Fixture) {
        let pane = fixture.pane, columns = fixture.columns, topRow = row(of: "top.txt", in: pane)
        // The drawn title follows the show-extensions preference like the other views.
        AppPreferences.shared.showFileExtensions = false
        columns.reloadData()
        let plainTitle = dressed(NSBrowserCell(textCell: ""), row: topRow, in: columns).attributedStringValue.string
        // It begins with the icon attachment, so compare the text after it.
        check("a column title hides the extension when the preference says so",
              plainTitle.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFC} ")) == "top", plainTitle.debugDescription)
        AppPreferences.shared.showFileExtensions = true
        columns.reloadData()

        // An item-based NSBrowser draws rows with NSTextFieldCell, not
        // NSBrowserCell, so the icon has to reach that class of cell.
        let probe = dressed(NSTextFieldCell(textCell: ""), row: topRow, in: columns)
        let title = probe.attributedStringValue
        check("a column row draws an icon", hasIcon(title), title.string.debugDescription)
        check("and still carries the name", title.string.contains("top"), title.string.debugDescription)
        // Type-select defaults to the cell's own string, which now opens
        // with the attachment character — no typed letter could match it.
        let typeSelect = columns.browser(columns.browser, typeSelectStringForRow: topRow, inColumn: 0)
        check("a column row answers type-select with the real name", typeSelect == "top.txt", typeSelect ?? "nil")
        // The attachment character must not be what a screen reader reads.
        check("and reads its name to assistive clients, not U+FFFC",
              probe.accessibilityLabel() == "top.txt", "label=\(probe.accessibilityLabel() ?? "nil")")

        // A cell the browser owns, not a bare probe. This distinction is the
        // whole check: on a detached NSTextFieldCell the delegate's writes
        // all stick, but on a browser-owned cell `setAccessibilityValue`
        // writes through and replaces the attributed string, deleting the
        // icon that the probe still shows.
        guard let owned = columns.browser.loadedCell(atRow: topRow, column: 0) as? NSCell else {
            fail("the browser hands back a loaded cell to inspect")
        }
        check("the cell NSBrowser actually draws still carries the icon",
              hasIcon(owned.attributedStringValue), owned.attributedStringValue.string.debugDescription)
        check("and that cell still reads its name to assistive clients",
              owned.accessibilityLabel() == "top.txt", "label=\(owned.accessibilityLabel() ?? "nil")")

        // A column narrower than the name must truncate it, not drop it.
        // The cell's default is to wrap and a filename is one unbreakable
        // word, so the line breaks after the icon and a single-line cell
        // draws only that first line — icon, no name. Drawn and counted,
        // because nothing about the string itself reveals this: the
        // attributed value is identical either way.
        // Measured against the long name: `top.txt` fits at 70 pt, so a
        // check using it passes whether or not the bug is present.
        guard let long = columns.browser.loadedCell(atRow: row(of: Fixture.longName, in: pane), column: 0) as? NSCell else {
            fail("the browser hands back the cell of the long name")
        }
        let wide = nameInk(long, atColumnWidth: 320), narrow = nameInk(long, atColumnWidth: 90)
        check("a column too narrow for the name still draws it, truncated",
              narrow > 30 && wide > 30 && narrow < wide,
              "ink at 320pt=\(wide), at 90pt=\(narrow)")

        cutRow(fixture.top, row: topRow, in: columns)
    }

    @MainActor private static func cutRow(_ url: URL, row: Int, in columns: ColumnViewController) {
        func drawnRow() -> (colour: NSColor?, icon: NSImage?) {
            let title = dressed(NSTextFieldCell(textCell: ""), row: row, in: columns).attributedStringValue
            let nameStart = title.string.count > 1 ? 1 : 0
            return (title.attribute(.foregroundColor, at: nameStart, effectiveRange: nil) as? NSColor,
                    (title.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image)
        }
        let plain = drawnRow()
        columns.cutURLs = [url.standardizedFileURL]
        let cut = drawnRow()
        columns.cutURLs = []
        check("a cut column row is dimmed and an uncut one is not",
              plain.colour == .labelColor && cut.colour == .secondaryLabelColor,
              "plain=\(plain.colour?.description ?? "nil") cut=\(cut.colour?.description ?? "nil")")
        // The icon fades with the text; the list view fades the whole row,
        // so a full-strength icon beside dimmed text would be half-cut.
        // Compared by drawn pixels, because the two images are distinct
        // objects either way — NSWorkspace returns a fresh one per call.
        guard let plainIcon = plain.icon, let cutIcon = cut.icon else { fail("both rows draw an icon") }
        let plainInk = opacity(plainIcon), cutInk = opacity(cutIcon)
        check("and its icon is faded too, not drawn at full strength",
              cutInk < plainInk * 0.75 && cutInk > 0, String(format: "plain=%.3f cut=%.3f", plainInk, cutInk))
    }

    private static func hasIcon(_ title: NSAttributedString) -> Bool {
        var found = false
        title.enumerateAttribute(.attachment, in: NSRange(location: 0, length: title.length)) { value, _, _ in
            if (value as? NSTextAttachment)?.image != nil { found = true }
        }
        return found
    }

    /// How many pixels right of the icon the cell draws on.
    private static func nameInk(_ cell: NSCell, atColumnWidth width: Int) -> Int {
        let pixels = rgba(width: width, height: 24) { bounds in
            // Magenta: a ground no label or icon colour collides with.
            NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1).setFill()
            bounds.fill()
            cell.draw(withFrame: bounds, in: NSView(frame: bounds))
        }
        return pixels.indices.filter { index in
            let pixel = pixels[index]
            return index % width >= 22 && !(pixel[0] > 240 && pixel[1] < 15 && pixel[2] > 240)
        }.count
    }

    /// The mean alpha of the image, from 0 to 1.
    private static func opacity(_ image: NSImage) -> Double {
        let pixels = rgba(width: 32, height: 32) { image.draw(in: $0) }
        return pixels.reduce(0) { $0 + Double($1[3]) } / Double(pixels.count * 255)
    }

    /// The pixels `draw` leaves in a bitmap whose format is fixed here, so its
    /// bytes mean red, green, blue and alpha whatever the drawn image is made of.
    private static func rgba(width: Int, height: Int, _ draw: (NSRect) -> Void) -> [[UInt8]] {
        guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: bitmap), let bytes = bitmap.bitmapData else { fail("a bitmap to draw into") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        draw(NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return (0..<width * height).map { pixel in (0..<4).map { bytes[pixel * 4 + $0] } }
    }

    @MainActor private static func leavingColumns(_ fixture: Fixture) {
        let pane = fixture.pane, window = fixture.window.window
        // Leaving columns must not drop keyboard focus on the floor.
        window?.makeFirstResponder(fixture.columns.browser)
        pane.setViewMode(.details)
        check("keyboard focus follows the mode switch away from columns",
              window?.firstResponder === pane.fileList.focusView,
              String(describing: type(of: window?.firstResponder as Any)))
        pane.setViewMode(.columns)

        let again = BrowserViewController(provider: LocalFileProvider(), initialURL: fixture.root,
                                          viewPropertiesStore: fixture.workspace.viewProperties)
        _ = again.view
        check("a new pane on the folder opens in columns", again.viewMode == .columns && again.fileView === again.columnView)
    }

    // MARK: - Renaming and double-clicking

    // `NSBrowser` reports neither the end of an unchanged edit nor where a
    // double-click landed, so the controller has to notice both by itself.

    /// A window in columns over Docs/nested.txt and top.txt.
    @MainActor private static func openColumns(in workspace: SmokeWorkspace) async throws -> (NSWindow, BrowserViewController) {
        try workspace.file("Docs/nested.txt", "x")
        try workspace.file("top.txt", "x")
        let controller = workspace.openWindow(size: NSSize(width: 1300, height: 700), key: true)
        guard let window = controller.window else { fail("the rename fixture has a window") }
        await listed(controller.browser, at: workspace.root, names: ["Docs", "top.txt"])
        controller.browser.setViewMode(.columns)
        window.contentView?.layoutSubtreeIfNeeded()
        return (window, controller.browser)
    }

    @MainActor private static func renames(_ workspace: SmokeWorkspace) async throws {
        let (window, pane) = try await openColumns(in: workspace)
        let columns = pane.columnView, top = workspace.root.appendingPathComponent("top.txt")

        func edit(_ url: URL) -> NSTextView? {
            columns.select(urls: [url])
            window.makeFirstResponder(columns.browser)
            if let item = pane.model.node(for: url)?.item { columns.beginRename(item: item) }
            return columns.isRenaming ? window.firstResponder as? NSTextView : nil
        }

        for ending in ["Return", "clicking away"] {
            let editor = edit(top)
            check("a rename opens before \(ending)", editor?.string == "top.txt", editor?.string ?? "no editor")
            if ending == "Return" { editor?.insertNewline(nil) } else { window.makeFirstResponder(columns.browser) }
            await drainMainQueue()
            check("\(ending) with the name unchanged ends the rename", !columns.isRenaming)
            check("\(ending) with the name unchanged gives the file commands back", pane.hasFileViewFocus,
                  "first responder \(String(describing: window.firstResponder))")
        }
        // A rename wrongly believed to be open would make the next refresh
        // capture whichever field is being typed into, and reopen as a rename.
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        (window.firstResponder as? NSTextView)?.insertText("typed", replacementRange: NSRange(location: 0, length: 0))
        columns.reloadData()
        await drainMainQueue()
        await drainMainQueue()
        check("a refresh leaves another field's typing alone",
              field.currentEditor()?.string == "typed" && !columns.isRenaming,
              "editor \(field.currentEditor()?.string ?? "gone"), renaming \(columns.isRenaming)")
        field.removeFromSuperview()
        columns.endRename(commit: false)

        for file in [top, workspace.root.appendingPathComponent("Docs/nested.txt")] {
            let name = file.lastPathComponent, editor = edit(file)
            check("\(name): a rename opens", editor?.string == name, editor?.string ?? "no editor")
            editor?.string = "half"
            let generation = pane.model.generation
            pane.refreshPreservingSelection()
            await expectEventually("\(name): a refresh carries the typing across", timeout: 5, detail: {
                "renaming \(columns.isRenaming), editor \((window.firstResponder as? NSTextView)?.string ?? "none")"
            }) {
                pane.model.generation > generation && columns.isRenaming
                    && (window.firstResponder as? NSTextView)?.string == "half"
            }
            columns.endRename(commit: false)
            check("\(name): the refresh renamed nothing", FileManager.default.fileExists(atPath: file.path))
        }
    }

    @MainActor private static func doubleClicks(_ workspace: SmokeWorkspace) async throws {
        let (window, pane) = try await openColumns(in: workspace)
        let columns = pane.columnView, browser = columns.browser
        columns.select(urls: [workspace.root.appendingPathComponent("Docs")])
        window.contentView?.layoutSubtreeIfNeeded()
        // AppKit drops a click on a window that is not key, which would let the
        // empty-space check below pass without testing anything.
        await waitUntil("the column window is key before it is clicked") {
            if !window.isKeyWindow { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
            return window.isKeyWindow
        }
        var opened: [String] = []
        columns.onOpen = { opened.append($0.name) }
        let area = browser.frame(ofColumn: 1), row = browser.frame(ofRow: 0, inColumn: 1)
        doubleClick(browser.convert(NSPoint(x: area.midX, y: browser.isFlipped ? area.maxY - 40 : area.minY + 40), to: nil),
                    in: window)
        check("a double-click below a column's rows opens nothing", opened.isEmpty, "opened \(opened)")
        doubleClick(browser.convert(NSPoint(x: row.midX, y: row.midY), to: nil), in: window)
        check("a double-click on a row opens it", opened == ["nested.txt"], "opened \(opened)")
    }

    /// Both presses of a double-click, delivered to the view under the point.
    /// The releases are queued first: the control tracks the mouse until it
    /// sees one.
    @MainActor private static func doubleClick(_ point: NSPoint, in window: NSWindow) {
        for clicks in 1...2 {
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp), let content = window.contentView,
                  let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point) else {
                fail("a synthetic click finds a view", "\(point)")
            }
            NSApp.postEvent(up, atStart: false)
            hit.mouseDown(with: down)
        }
    }

    /// The selection survives a move to the folder that holds it, also when
    /// the new root's URL lacks the slash a listing gives a folder, as an
    /// archive's root does.
    @MainActor private static func bareRoot(_ workspace: SmokeWorkspace) async throws {
        let (_, pane) = try await openColumns(in: workspace)
        let docs = workspace.root.appendingPathComponent("Docs")
        pane.columnView.select(urls: [docs.appendingPathComponent("nested.txt")])
        // By generation: a refresh that takes this listing's place drops its completion.
        let before = pane.model.generation
        pane.model.load(URL(fileURLWithPath: docs.path, isDirectory: false))
        await waitUntil("the bare root is listed") { pane.model.generation > before }
        let kept = pane.columnView.selectedItems.map(\.name)
        check("a root without a trailing slash keeps the selection it holds", kept == ["nested.txt"], "\(kept)")
    }
}
