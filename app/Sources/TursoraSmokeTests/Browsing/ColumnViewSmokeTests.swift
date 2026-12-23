import AppKit
@testable import TursoraKit

/// The column view, driven through the real pane so the mode switch, the
/// browser's column chain, the preview column, the toolbar and menu, and the
/// per-folder persistence are exercised together rather than described.
enum ColumnViewSmokeTests: SmokeSuite {
    static var checkPrefix: String { "columns: " }

    static func run(_ completion: @escaping () -> Void) {
        print("== column view ==")
        modeModel()
        Task { @MainActor in
            await paneBehaviour()
            await renamesAndDoubleClicks()
            completion()
        }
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
            check("view properties round-trip", false); return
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
              ViewMode.allCases.allSatisfy { MainWindowController.mode(forSegment: MainWindowController.segment(for: $0)) == $0 })
    }

    @MainActor
    private static func paneBehaviour() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tursora-columns-\(UUID().uuidString)")
        let fm = FileManager.default
        try? fm.createDirectory(at: root.appendingPathComponent("Docs/Notes"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        try? "# Deep\n\nbody\n".write(to: root.appendingPathComponent("Docs/Notes/deep.md"), atomically: true, encoding: .utf8)
        try? "top".write(to: root.appendingPathComponent("top.txt"), atomically: true, encoding: .utf8)
        // A name no narrow column can fit, for the truncation check below. One
        // unbreakable word is the case that loses the name entirely.
        let longName = "quarterly-report-2026-final-draft-revision.txt"
        try? "long".write(to: root.appendingPathComponent(longName), atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: root) }

        // EmptyProvider lists nothing by design; columns need real folders.
        let provider = LocalFileProvider()
        let viewFile = root.appendingPathComponent("views.json")
        let store = DirectoryViewPropertiesStore(fileURL: viewFile)
        let controller = MainWindowController(provider: provider, places: PlacesModel(), initialURL: root,
                                              viewPropertiesStore: store)
        defer { controller.close(); try? store.flush() }
        controller.window?.setContentSize(NSSize(width: 1300, height: 700))
        controller.window?.makeKeyAndOrderFront(nil)
        await expectEventually("fixture loaded") { controller.browser.model.generation > 0 }
        let pane = controller.browser

        // Mode switch
        pane.setViewMode(.columns)
        check("switching to columns mounts the column view",
              pane.viewMode == .columns && pane.fileView === pane.columnView
                  && pane.columnView.view.superview != nil)
        check("the column view is the pane's focus view", pane.focusView === pane.columnView.browser)
        check("the toolbar shows the third segment selected",
              controller.selectedToolbarViewModeForTesting == .columns)
        let menuItem = menuItem(for: #selector(BrowserViewController.viewAsColumns(_:)))
        check("View ▸ as Columns exists with Finder's label and ⌥⌘3",
              menuItem?.title == "as Columns" && menuItem?.keyEquivalent == "3"
                  && menuItem?.keyEquivalentModifierMask == [.command, .option],
              "\(menuItem?.title ?? "nil") \(menuItem?.keyEquivalent ?? "")")
        if let menuItem {
            _ = pane.validateMenuItem(menuItem)
            check("the menu item is checked while columns are showing", menuItem.state == .on)
        }
        check("the mode is remembered for the folder",
              store.properties(forKey: pane.viewPropertiesKey).viewMode == .columns)

        // The root column lists the folder
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let columns = pane.columnView
        check("the root column is open", columns.openColumnCountForTesting >= 1)
        let names = Set(pane.model.nodes.map(\.item.name))
        check("the root column shows the folder's contents", names.isSuperset(of: ["Docs", "Empty", "top.txt"]), "\(names)")

        // Selecting a folder opens the next column and keeps the root put
        let docs = root.appendingPathComponent("Docs")
        columns.select(urls: [docs])
        check("selecting a folder selects it", columns.selectedItems.map(\.url.lastPathComponent) == ["Docs"],
              "\(columns.selectedItems.map(\.url.lastPathComponent))")
        check("and opens a second column", columns.openColumnCountForTesting >= 2, "\(columns.openColumnCountForTesting)")
        check("selecting never navigates the pane: the root stays the location",
              pane.currentURL?.standardizedFileURL == root.standardizedFileURL,
              pane.currentURL?.path ?? "nil")
        check("the open child folder is reported for change broadcasts",
              columns.displayedDirectoryURLs.map { $0.standardizedFileURL } == [docs.standardizedFileURL],
              "\(columns.displayedDirectoryURLs.map(\.lastPathComponent))")

        // A deeper selection walks the chain
        let deep = root.appendingPathComponent("Docs/Notes/deep.md")
        columns.select(urls: [deep])
        check("a deep file can be selected through the chain",
              columns.selectedItems.map(\.url.lastPathComponent) == ["deep.md"],
              "\(columns.selectedItems.map(\.url.lastPathComponent))")
        check("its ancestors are all open as columns",
              columns.openColumnCountForTesting >= 3, "\(columns.openColumnCountForTesting)")
        func real(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        check("the pane's selection reads through the column view",
              pane.fileView.selectedItems.map { real($0.url) } == [real(deep)],
              "\(pane.fileView.selectedItems.map(\.url.path)) vs \(deep.path)")

        // The pane's selection round-trips through the generic API
        pane.fileView.select(urls: [root.appendingPathComponent("top.txt")])
        check("select(urls:) on a top-level file works",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["top.txt"])
        check("itemAfterSelection walks the same column",
              pane.fileView.itemAfterSelection() == nil
                  || pane.fileView.itemAfterSelection().map { real($0.url.deletingLastPathComponent()) } == real(root))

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
              store.properties(forKey: pane.viewPropertiesKey).zoomIndex(for: .columns) == 3
                  && store.properties(forKey: pane.viewPropertiesKey).zoomIndex(for: .details) == ZoomLevel.defaultIndex(for: .details))

        // Switching away and back keeps the selection
        pane.fileView.select(urls: [docs])
        pane.setViewMode(.details)
        check("switching to the list keeps the selection",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["Docs"])
        pane.setViewMode(.columns)
        check("and back to columns keeps it too",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["Docs"],
              "\(pane.fileView.selectedItems.map(\.url.lastPathComponent))")

        // A change inside an open column must show up there, not only at the root.
        pane.fileView.select(urls: [docs])
        let added = docs.appendingPathComponent("added.txt")
        try? "new".write(to: added, atomically: true, encoding: .utf8)
        let generation = pane.model.generation
        controller.reload(nil)
        await expectEventually("reload lists again") { pane.model.generation > generation }
        columns.select(urls: [added])
        check("a file created inside an open column appears there after a reload",
              columns.selectedItems.map(\.url.lastPathComponent) == ["added.txt"],
              "\(columns.selectedItems.map(\.url.lastPathComponent))")

        // NSBrowser's index paths belong to the listing it loaded; a sort must
        // not silently move the selection to whatever now sits at that index.
        columns.select(urls: [root.appendingPathComponent("top.txt")])
        pane.fileList.setSort(key: .name, ascending: false)
        check("the selection survives a sort-order change",
              pane.fileView.selectedItems.map(\.url.lastPathComponent) == ["top.txt"],
              "\(pane.fileView.selectedItems.map(\.url.lastPathComponent))")
        pane.fileList.setSort(key: .name, ascending: true)

        // Programmatic selection must reach the pane like a table's would.
        var notified = 0
        let previous = columns.onSelectionChanged
        columns.onSelectionChanged = { notified += 1; previous?() }
        columns.select(urls: [docs])
        check("select(urls:) notifies the pane", notified == 1, "\(notified)")
        columns.onSelectionChanged = previous

        // Mixed depths collapse to one column, as NSBrowser requires.
        columns.select(urls: [root.appendingPathComponent("top.txt"), deep])
        check("a selection at mixed depths keeps one column only",
              Set(columns.selectedIndexPathsForTesting().map(\.count)).count == 1,
              "\(columns.selectedIndexPathsForTesting())")

        // The preview column lets go of its item once no file is selected.
        columns.select(urls: [deep])
        columns.select(urls: [docs])
        check("selecting a folder after a file clears the preview column", columns.isPreviewColumnEmptyForTesting)
        check("the preview column has no close button", columns.isPreviewCloseButtonHiddenForTesting)

        // The drawn title follows the show-extensions preference like the other views.
        let showedExtensions = AppPreferences.showFileExtensions
        AppPreferences.showFileExtensions = false
        columns.reloadData()
        // Titles are built in willDisplayCell, which only runs on a draw pass a
        // headless window never gets; call the delegate method itself.
        let topRow = pane.model.nodes.firstIndex { $0.item.name == "top.txt" } ?? -1
        let probe = NSBrowserCell(textCell: "")
        if topRow >= 0 { columns.browser(columns.browser, willDisplayCell: probe, atRow: topRow, column: 0) }
        // The drawn title now begins with the icon attachment, so compare the
        // text after it.
        let drawnName = probe.attributedStringValue.string
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFC} "))
        check("a column title hides the extension when the preference says so",
              topRow >= 0 && drawnName == "top",
              "row=\(topRow) drawn=\(probe.attributedStringValue.string.debugDescription)")
        AppPreferences.showFileExtensions = showedExtensions
        columns.reloadData()

        // select(name: nil) is the history path with no remembered name; it
        // must release the preview and tell the pane like any deselection.
        columns.select(urls: [deep])
        var cleared = 0
        let priorHandler = columns.onSelectionChanged
        columns.onSelectionChanged = { cleared += 1; priorHandler?() }
        columns.select(name: nil)
        columns.onSelectionChanged = priorHandler
        check("select(name: nil) drops the file, releases the preview and keeps the chain open",
              cleared == 1 && columns.isPreviewColumnEmptyForTesting
                  && !columns.selectedItems.contains { !$0.isNavigable } && columns.openColumnCountForTesting >= 3,
              "notified=\(cleared) selected=\(columns.selectedItems.map(\.url.lastPathComponent)) columns=\(columns.openColumnCountForTesting)")

        // Two selected files: no preview column, so nothing must be held.
        let second = docs.appendingPathComponent("second.txt")
        try? "x".write(to: second, atomically: true, encoding: .utf8)
        let g1 = pane.model.generation
        controller.reload(nil)
        await expectEventually("second file listed") { pane.model.generation > g1 }
        columns.reloadData()
        columns.select(urls: [added, second])
        check("both files are selected", columns.selectedItems.count == 2, "\(columns.selectedItems.map(\.url.lastPathComponent))")
        check("a multiple selection holds no preview item", columns.isPreviewColumnEmptyForTesting)

        // Deleting the selected file must not collapse the chain to the root.
        columns.select(urls: [deep])
        try? fm.removeItem(at: deep)
        let g2 = pane.model.generation
        controller.reload(nil)
        await expectEventually("reload after delete") { pane.model.generation > g2 }
        columns.reloadData()
        check("deleting the selected file keeps its folder's column open",
              columns.openColumnCountForTesting >= 2 && columns.selectedItems.map(\.url.lastPathComponent) == ["Notes"],
              "columns=\(columns.openColumnCountForTesting) selected=\(columns.selectedItems.map(\.url.lastPathComponent))")

        // A column re-opened later shows what the folder holds now.
        columns.select(urls: [root.appendingPathComponent("top.txt")])
        let late = docs.appendingPathComponent("late.txt")
        try? "late".write(to: late, atomically: true, encoding: .utf8)
        columns.select(urls: [docs])
        columns.select(urls: [late])
        check("a re-opened column lists the folder afresh",
              columns.selectedItems.map(\.url.lastPathComponent) == ["late.txt"],
              "\(columns.selectedItems.map(\.url.lastPathComponent))")

        // Cut markers made while another view was showing reach columns.
        pane.setViewMode(.details)
        pane.fileList.cutURLs = [root.appendingPathComponent("top.txt")]
        pane.setViewMode(.columns)
        check("cut markers follow the switch into columns", columns.cutURLs == pane.fileList.cutURLs)
        pane.fileList.cutURLs = []
        columns.cutURLs = []

        // Navigating to an ancestor is a fresh start: the chain the user just
        // left must not be re-drilled, leaving a folder selected they never
        // clicked. indexPath finds the old chain by path, so only the root
        // check stops it.
        columns.select(urls: [deep])
        pane.navigate(to: root.deletingLastPathComponent())
        await expectEventually("parent listed") { pane.currentURL?.lastPathComponent == root.deletingLastPathComponent().lastPathComponent }
        columns.reloadData()
        check("navigating to an ancestor leaves nothing selected and one column",
              columns.selectedItems.isEmpty && columns.openColumnCountForTesting == 1,
              "selected=\(columns.selectedItems.map(\.url.lastPathComponent)) columns=\(columns.openColumnCountForTesting)")
        pane.navigate(to: root)
        await expectEventually("back at the fixture") { pane.currentURL?.standardizedFileURL == root.standardizedFileURL }

        // A PDF is the ordinary case for the preview column: not Markdown, so
        // it goes through Quick Look. The owner reported it showing nothing.
        let pdf = root.appendingPathComponent("doc.pdf")
        let page = NSMutableData()
        if let consumer = CGDataConsumer(data: page as CFMutableData) {
            var box = CGRect(x: 0, y: 0, width: 200, height: 200)
            if let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) {
                ctx.beginPDFPage(nil); ctx.setFillColor(NSColor.black.cgColor)
                ctx.fill(CGRect(x: 20, y: 20, width: 100, height: 100)); ctx.endPDFPage(); ctx.closePDF()
            }
        }
        try? page.write(to: pdf)
        let g3 = pane.model.generation
        controller.reload(nil)
        await expectEventually("pdf listed") { pane.model.generation > g3 }
        columns.reloadData()
        columns.select(urls: [pdf])
        check("selecting a PDF holds it in the preview column",
              columns.previewedURLForTesting?.lastPathComponent == "doc.pdf",
              "\(columns.previewedURLForTesting?.lastPathComponent ?? "nil")")
        check("and the PDF goes through Quick Look, not the Markdown view",
              columns.isPreviewColumnShowingMarkdownForTesting == false)
        // NSBrowser sizes a preview column through the autoresizing mask, so a
        // view laid out by constraints alone is handed a frame 0 pt high and
        // shows nothing however right its content is. Measured, then pinned.
        check("the preview column sizes itself the way NSBrowser expects",
              columns.previewAutoresizesForTesting)
        // The mask alone is not the fix: NSBrowser resizes from the frame it
        // finds, so a zero-height starting frame stays short. Both halves pinned.
        check("and starts from a real frame, not a zero-height one",
              columns.previewStartFrameForTesting.height > 0 && columns.previewStartFrameForTesting.width > 0,
              "\(columns.previewStartFrameForTesting)")
        // The delegate is what NSBrowser actually calls; drive it the same way.
        if let node = pane.model.node(for: pdf) {
            _ = columns.browser(columns.browser, previewViewControllerForLeafItem: node)
            check("the preview delegate holds the PDF after NSBrowser asks",
                  columns.previewedURLForTesting?.lastPathComponent == "doc.pdf",
                  "\(columns.previewedURLForTesting?.lastPathComponent ?? "nil")")
        }
        // A click is what the user does; its handler must not undo the preview.
        columns.simulateClickForTesting()
        check("a click on the selected PDF does not clear the preview",
              columns.previewedURLForTesting?.lastPathComponent == "doc.pdf",
              "\(columns.previewedURLForTesting?.lastPathComponent ?? "nil")")

        // Rows must draw an icon; an item-based NSBrowser uses NSTextFieldCell,
        // so a cast to NSBrowserCell silently disabled icons, displayName and
        // the dimming of a cut item all at once.
        let iconProbe = NSTextFieldCell(textCell: "")
        let topRow2 = pane.model.nodes.firstIndex { $0.item.name == "top.txt" } ?? -1
        if topRow2 >= 0 {
            columns.browser(columns.browser, willDisplayCell: iconProbe, atRow: topRow2, column: 0)
            var hasIcon = false
            let title = iconProbe.attributedStringValue
            title.enumerateAttribute(NSAttributedString.Key.attachment, in: NSRange(location: 0, length: title.length)) { value, _, _ in
                if (value as? NSTextAttachment)?.image != nil { hasIcon = true }
            }
            check("a column row draws an icon", hasIcon, title.string.debugDescription)
            check("and still carries the name", title.string.contains("top"), title.string.debugDescription)
            // Type-select defaults to the cell's own string, which now opens
            // with the attachment character — no typed letter could match it.
            check("a column row answers type-select with the real name",
                  columns.browser(columns.browser, typeSelectStringForRow: topRow2, inColumn: 0) == "top.txt",
                  columns.browser(columns.browser, typeSelectStringForRow: topRow2, inColumn: 0) ?? "nil")
            // The attachment character must not be what a screen reader reads.
            check("and reads its name to assistive clients, not U+FFFC",
                  iconProbe.accessibilityLabel() == "top.txt",
                  "label=\(iconProbe.accessibilityLabel() ?? "nil")")

            // A cell the browser owns, not a bare probe. This distinction is the
            // whole check: on a detached NSTextFieldCell the delegate's writes
            // all stick, but on a browser-owned cell `setAccessibilityValue`
            // writes through and replaces the attributed string, deleting the
            // icon. A probe-only check passed three green rounds while every
            // row on screen had lost its icon.
            if let owned = columns.browser.loadedCell(atRow: topRow2, column: 0) as? NSCell {
                let drawn = owned.attributedStringValue
                var ownedIcon = false
                drawn.enumerateAttribute(.attachment, in: NSRange(location: 0, length: drawn.length)) { value, _, _ in
                    if (value as? NSTextAttachment)?.image != nil { ownedIcon = true }
                }
                check("the cell NSBrowser actually draws still carries the icon",
                      ownedIcon, drawn.string.debugDescription)
                check("and that cell still reads its name to assistive clients",
                      owned.accessibilityLabel() == "top.txt",
                      "label=\(owned.accessibilityLabel() ?? "nil")")
            } else {
                check("the browser hands back a loaded cell to inspect", false)
            }

            // A column narrower than the name must truncate it, not drop it.
            // The cell's default is to wrap and a filename is one unbreakable
            // word, so the line breaks after the icon and a single-line cell
            // draws only that first line — icon, no name. Drawn and counted,
            // because nothing about the string itself reveals this: the
            // attributed value is identical either way.
            func nameInk(row: Int, atColumnWidth width: CGFloat) -> Int {
                guard let cell = columns.browser.loadedCell(atRow: row, column: 0) as? NSCell
                else { return -1 }
                let h = 24, w = Int(width)
                guard let rep = NSBitmapImageRep(
                        bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                        colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32),
                      let context = NSGraphicsContext(bitmapImageRep: rep) else { return -1 }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                // Magenta: a ground no label or icon colour collides with.
                NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1).setFill()
                NSRect(x: 0, y: 0, width: width, height: 24).fill()
                cell.draw(withFrame: NSRect(x: 0, y: 0, width: width, height: 24),
                          in: NSView(frame: NSRect(x: 0, y: 0, width: width, height: 24)))
                NSGraphicsContext.restoreGraphicsState()
                guard let bytes = rep.bitmapData else { return -1 }
                var ink = 0
                for y in 0..<h {
                    for x in 22..<w where !(bytes[(y * w + x) * 4] > 240
                                            && bytes[(y * w + x) * 4 + 1] < 15
                                            && bytes[(y * w + x) * 4 + 2] > 240) { ink += 1 }
                }
                return ink
            }
            // Measured against the long name: `top.txt` fits at 70 pt, so a
            // check using it passes whether or not the bug is present. That is
            // how the first version of this check failed its own mutation test.
            let longRow = pane.model.nodes.firstIndex { $0.item.name == longName } ?? -1
            if longRow >= 0 {
                let wide = nameInk(row: longRow, atColumnWidth: 320)
                let narrow = nameInk(row: longRow, atColumnWidth: 90)
                check("a column too narrow for the name still draws it, truncated",
                      narrow > 30 && wide > 30 && narrow < wide,
                      "ink at 320pt=\(wide), at 90pt=\(narrow)")
            } else {
                check("the fixture has a name too long for a narrow column", false)
            }

            // Dimming was the third thing the broken cast disabled, and nothing
            // read it back: cutURLs was always empty at probe time.
            func drawnRow() -> (colour: NSColor?, icon: NSImage?) {
                let probe = NSTextFieldCell(textCell: "")
                columns.browser(columns.browser, willDisplayCell: probe, atRow: topRow2, column: 0)
                let drawn = probe.attributedStringValue
                let nameStart = drawn.string.count > 1 ? 1 : 0
                let colour = drawn.attribute(.foregroundColor, at: nameStart, effectiveRange: nil) as? NSColor
                let icon = (drawn.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image
                return (colour, icon)
            }
            let plain = drawnRow()
            columns.cutURLs = [root.appendingPathComponent("top.txt").standardizedFileURL]
            let cut = drawnRow()
            columns.cutURLs = []
            check("a cut column row is dimmed and an uncut one is not",
                  plain.colour == .labelColor && cut.colour == .secondaryLabelColor,
                  "plain=\(plain.colour?.description ?? "nil") cut=\(cut.colour?.description ?? "nil")")
            // The icon fades with the text; the list view fades the whole row,
            // so a full-strength icon beside dimmed text would be half-cut.
            // Compared by drawn pixels, because the two images are distinct
            // objects either way — NSWorkspace returns a fresh one per call.
            // Drawn into a bitmap of a format we choose, so the bytes mean what
            // we think they mean; the images' own representations differ.
            func inkCoverage(_ image: NSImage?) -> Double? {
                guard let image else { return nil }
                let side = 32
                guard let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32),
                      let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
                NSGraphicsContext.restoreGraphicsState()
                guard let bytes = rep.bitmapData else { return nil }
                var total = 0
                for pixel in 0..<(side * side) { total += Int(bytes[pixel * 4 + 3]) }
                return Double(total) / Double(side * side * 255)
            }
            let plainInk = inkCoverage(plain.icon)
            let cutInk = inkCoverage(cut.icon)
            check("and its icon is faded too, not drawn at full strength",
                  cut.icon != nil && plainInk != nil && cutInk != nil
                      && cutInk! < plainInk! * 0.75 && cutInk! > 0,
                  "plain=\(plainInk.map { String(format: "%.3f", $0) } ?? "nil") cut=\(cutInk.map { String(format: "%.3f", $0) } ?? "nil")")
        }

        // Leaving columns must not drop keyboard focus on the floor.
        controller.window?.makeFirstResponder(columns.browser)
        pane.setViewMode(.details)
        check("keyboard focus follows the mode switch away from columns",
              controller.window?.firstResponder === pane.fileList.focusView,
              String(describing: type(of: controller.window?.firstResponder as Any)))
        pane.setViewMode(.columns)

        // A new pane on the same folder comes up in columns
        let again = BrowserViewController(provider: provider, initialURL: root, viewPropertiesStore: store)
        _ = again.view
        check("a new pane on the folder opens in columns", again.viewMode == .columns && again.fileView === again.columnView)
    }

    /// `NSBrowser` reports neither the end of an unchanged edit nor where a
    /// double-click landed, so the controller has to notice both by itself.
    @MainActor
    private static func renamesAndDoubleClicks() async {
        let fm = FileManager.default
        guard let root = try? SmokeFixtures.temporaryDirectory("columns-rename") else { fail("the rename fixture exists") }
        defer { try? fm.removeItem(at: root) }
        let docs = root.appendingPathComponent("Docs"), nested = docs.appendingPathComponent("nested.txt")
        let top = root.appendingPathComponent("top.txt")
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        for file in [nested, top] { try? Data("x".utf8).write(to: file) }
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"))
        let controller = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                              viewPropertiesStore: store)
        defer { controller.close(); try? store.flush() }
        controller.window?.setContentSize(NSSize(width: 1300, height: 700))
        controller.window?.makeKeyAndOrderFront(nil)
        let pane = controller.browser
        await waitUntil("rename fixture listed") { pane.model.items.contains { $0.name == "top.txt" } }
        pane.setViewMode(.columns)
        guard let window = controller.window, let content = window.contentView else { fail("the rename fixture has a window") }
        content.layoutSubtreeIfNeeded()
        let columns = pane.columnView, browser = columns.browser

        func edit(_ url: URL) -> NSTextView? {
            columns.select(urls: [url])
            window.makeFirstResponder(browser)
            if let item = pane.model.node(for: url)?.item { columns.beginRename(item: item) }
            return columns.isRenaming ? window.firstResponder as? NSTextView : nil
        }

        for ending in ["Return", "clicking away"] {
            let editor = edit(top)
            check("a rename opens before \(ending)", editor?.string == "top.txt", editor?.string ?? "no editor")
            if ending == "Return" { editor?.insertNewline(nil) } else { window.makeFirstResponder(browser) }
            await drainMainQueue()
            check("\(ending) with the name unchanged ends the rename", !columns.isRenaming)
            check("\(ending) with the name unchanged gives the file commands back", pane.hasFileViewFocus,
                  "first responder \(String(describing: window.firstResponder))")
        }
        // A rename believed to be still open made the next refresh capture
        // whichever field was being typed into, and reopen as a rename.
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        content.addSubview(field)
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

        for file in [top, nested] {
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
            check("\(name): the refresh renamed nothing", fm.fileExists(atPath: file.path))
        }

        columns.select(urls: [docs])
        content.layoutSubtreeIfNeeded()
        // AppKit drops a click on a window that is not key, which would let the
        // empty-space check below pass without testing anything.
        await waitUntil("the column window is key before it is clicked") {
            if !window.isKeyWindow { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
            return window.isKeyWindow
        }
        var opened: [String] = []
        let open = columns.onOpen
        columns.onOpen = { opened.append($0.name) }
        let area = browser.frame(ofColumn: 1), row = browser.frame(ofRow: 0, inColumn: 1)
        doubleClick(browser.convert(NSPoint(x: area.midX, y: browser.isFlipped ? area.maxY - 40 : area.minY + 40), to: nil),
                    in: window)
        check("a double-click below a column's rows opens nothing", opened.isEmpty, "opened \(opened)")
        doubleClick(browser.convert(NSPoint(x: row.midX, y: row.midY), to: nil), in: window)
        check("a double-click on a row opens it", opened == ["nested.txt"], "opened \(opened)")
        columns.onOpen = open

        // The selection survives a move to the folder that holds it, also when
        // the new root's URL lacks the slash a listing gives a folder, as an
        // archive's root does.
        columns.select(urls: [nested])
        // By generation: a refresh that takes this listing's place drops its completion.
        let listed = pane.model.generation
        pane.model.load(URL(fileURLWithPath: docs.path, isDirectory: false))
        await waitUntil("the bare root is listed") { pane.model.generation > listed }
        let kept = columns.selectedItems.map(\.name)
        check("a root without a trailing slash keeps the selection it holds", kept == ["nested.txt"], "\(kept)")
    }

    /// Both presses of a double-click, delivered to the view under the point.
    /// The releases are queued first: the control tracks the mouse until it
    /// sees one.
    @MainActor
    private static func doubleClick(_ point: NSPoint, in window: NSWindow) {
        for clicks in 1...2 {
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp), let content = window.contentView,
                  let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point) else {
                check("a synthetic click finds a view", false, "\(point)"); return
            }
            NSApp.postEvent(up, atStart: false)
            hit.mouseDown(with: down)
        }
    }

    private static func menuItem(for action: Selector) -> NSMenuItem? {
        func find(in menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.action == action { return item }
                if let nested = find(in: item.submenu) { return nested }
            }
            return nil
        }
        return find(in: NSApp.mainMenu)
    }
}
