import AppKit

/// Column view: Finder's "as Columns", built on `NSBrowser` — which is what
/// Finder itself uses (`TColumnView : NSBrowser`, ColumnView.nib).
///
/// A selected folder opens its contents in the column to the right, and the
/// chain follows the selection; a selected file shows a preview in the last
/// column, reusing the docked pane's renderer. **Selecting never navigates
/// the pane.** The pane's `currentURL` stays the column root; only opening a
/// folder (double-click, ⌘↓ — Return renames by default, as everywhere else,
/// and opens when rebound to `ShortcutCatalog.openID`) moves it. That is a deliberate difference
/// from Finder, where the deepest selected folder becomes the location: per-
/// folder view properties are re-applied on every navigation, and a child
/// folder remembered as icons would tear the columns down mid-chain (D84).
///
/// The browser is fed from `DirectoryModel`'s node tree, so filtering and
/// sorting are the model's, and the root column is the same listing the list
/// and icon views show.
final class ColumnViewController: FileViewController, NSBrowserDelegate {
    let browser = ColumnBrowser()
    let preview = PreviewPanelController(inColumn: true)
    override var focusView: NSView { browser }
    private lazy var nameCell = ColumnRename(in: browser)
    override var rename: InlineRename { nameCell }

    /// What each column is actually showing. NSBrowser's index paths were
    /// computed against the listing it loaded; resolving them against the live
    /// model after a sort, filter or hidden-files change points at the wrong
    /// rows (the icon grid keeps the same kind of snapshot as `shownItems`).
    private var shown: [ObjectIdentifier: [FileNode]] = [:]
    /// The model generation the open columns were listed from, so a change
    /// broadcast re-lists every open column rather than only the root.
    private var shownGeneration = -1
    /// The folder the open columns belong to. A pane can navigate to an
    /// ancestor of the current chain, and then the old chain is still
    /// reachable by path — re-selecting into it would reopen a chain the user
    /// just left, with a folder selected they never clicked.
    private var shownRootURL: URL?
    /// Nodes `reloadData` has just re-listed, so the column loads that follow
    /// it read the model's cache instead of hitting the disk again.
    private var refreshedThisPass: Set<ObjectIdentifier> = []

    /// A stable object for the browser's root; `DirectoryModel` has no node
    /// for the listed folder itself, only for its contents.
    private let root = NSObject()

    init(model: DirectoryModel) {
        super.init(model: model, mode: .columns)
        // NSBrowser picks item mode or the legacy matrix mode from its
        // delegate, and `setRowHeight:` throws in matrix mode. The pane wires
        // a view — including its icon size — before it mounts it, so the
        // delegate must be in place from construction, not from loadView.
        browser.delegate = self
        browser.fileView = self
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        preview.shutdown()
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
    }

    /// ⌘-scroll zooms in every file view. A column that overflows consumes
    /// the wheel in its own scroll view before the browser sees it, so the
    /// event is taken one step earlier, only for this window and this view.
    private var scrollMonitor: Any?
    override func viewWillAppear() {
        super.viewWillAppear()
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            // A background tab's column view keeps its window and its geometry
            // (tabs are hidden, not removed), so it would otherwise zoom itself
            // and swallow the wheel meant for the visible pane.
            guard let self, event.window === self.view.window, !self.view.isHiddenOrHasHiddenAncestor,
                  self.browser.bounds.contains(self.browser.convert(event.locationInWindow, from: nil)),
                  self.handleScroll(event) else { return event }
            return nil
        }
    }

    /// Off screen, nothing should keep playing in the preview column.
    override func viewDidDisappear() {
        super.viewDidDisappear()
        preview.show(item: nil)
    }

    /// Back on screen — a tab switch, say — the selected file is previewed
    /// again; NSBrowser only asks for the preview on a selection change.
    override func viewDidAppear() {
        super.viewDidAppear()
        let items = selectedItems
        if items.count == 1, !items[0].isNavigable {
            preview.show(item: items[0], force: true)
        }
    }

    // MARK: - View

    override func loadView() {
        view = NSView()
        browser.target = self
        browser.action = #selector(browserClicked(_:))
        browser.doubleAction = #selector(browserDoubleClicked(_:))
        browser.allowsMultipleSelection = true
        browser.allowsEmptySelection = true
        browser.hasHorizontalScroller = true
        browser.autohidesScroller = true
        browser.columnResizingType = .userColumnResizing
        browser.minColumnWidth = Self.columnWidth.range.lowerBound // Finder's ColumnView.nib
        browser.setDefaultColumnWidth(Self.columnWidth.standard)  // Finder's ColumnViewOptions.ColumnWidth
        browser.maxVisibleColumns = 6                              // Finder's ColumnView.nib
        browser.takesTitleFromPreviousColumn = false
        browser.isTitled = false
        view.pinToEdges(browser)
        sizeRows()
        browser.loadColumnZero()
    }

    /// Finder's row is 2 pt taller than its icon.
    private func sizeRows() { browser.rowHeight = max(18, iconSize + 2) }
    /// Before the view exists there is nothing to size; loadView sizes the rows.
    override func iconSizeDidChange() { if isViewLoaded { sizeRows() } }

    // MARK: - Column widths

    private static let columnWidth = DirectoryViewProperties.columnViewWidth
    /// Those the user has given, by depth.
    private(set) var columnWidths: [Double] = []
    private var hasUserColumnResize = false

    override func arrangeColumns(as settings: DirectoryViewProperties) {
        guard settings.columnViewWidths != columnWidths else { return }
        columnWidths = settings.columnViewWidths
        hasUserColumnResize = false
        guard isViewLoaded else { return }
        for column in 0...max(0, browser.lastColumn) { browser.setWidth(width(ofColumn: column), ofColumn: column) }
    }

    private func width(ofColumn column: Int) -> CGFloat {
        columnWidths.indices.contains(column) ? columnWidths[column] : Self.columnWidth.standard
    }

    func browser(_ browser: NSBrowser, shouldSizeColumn columnIndex: Int,
                 forUserResize: Bool, toWidth suggestedWidth: CGFloat) -> CGFloat {
        if forUserResize {
            hasUserColumnResize = true
            return Self.columnWidth.clamped(suggestedWidth)
        }
        return width(ofColumn: columnIndex)
    }

    func browserColumnConfigurationDidChange(_ notification: Notification) {
        guard hasUserColumnResize else { return }
        hasUserColumnResize = false
        let open = (0..<browser.lastColumn + 1).map { Double(browser.width(ofColumn: $0)) }
        let updated = DirectoryViewProperties.normalizedColumnViewWidths(open + columnWidths.dropFirst(open.count))
        guard updated != columnWidths else { return }
        columnWidths = updated          // The browser has them already.
        onColumnsResized?({ $0.columnViewWidths = updated })
    }

    // MARK: - Rows

    override func reloadRows() {
        guard isViewLoaded else { return }        // loadView loads column zero itself
        // Read the selection against the snapshot the browser was built from,
        // BEFORE anything is re-listed; that is the only moment the index paths
        // still mean what NSBrowser thinks they mean.
        // A navigation replaces the root. The old chain is not this folder's
        // chain, so nothing is carried over: no selection to restore and no
        // chain to drill back into.
        let movedRoot = shownRootURL != model.url
        let selected = movedRoot ? [] : selectedItems.map(\.url)
        let openFolders = movedRoot ? [] : displayedDirectoryURLs
        let changed = model.generation != shownGeneration
        refreshedThisPass = []
        // The bookkeeping runs whether or not the model changed: a zoom step
        // reloads without a generation bump, and without this every open
        // column would be listed from disk again on the way back down.
        if !movedRoot {
            shownGeneration = model.generation
            // Parent before child, which is column order, so a deeper node
            // survives its parent's merge and is then refreshed itself. Only
            // folders still in the model's tree: on a navigation the chain of
            // the folder being left is gone and must not be listed again.
            for column in 1..<(browser.lastColumn + 1) {
                if let node = browser.parentForItems(inColumn: column) as? FileNode, model.node(for: node.url) != nil {
                    if changed { model.loadChildren(of: node, refresh: true) }
                    refreshedThisPass.insert(ObjectIdentifier(node))
                }
            }
            // The selected file may have changed on disk; `show` short-circuits
            // on an unchanged URL, so forget it and let the re-drill re-read.
            if changed { preview.show(item: nil) }
        }
        shownGeneration = model.generation
        shownRootURL = model.url
        shown = [:]
        browser.loadColumnZero()
        if movedRoot { syncPreviewToSelection(); onSelectionChanged?() } else { select(urls: selected) }
        // A deleted selection must not collapse the chain to the root: drill
        // back to the deepest open folder that still exists.
        if browser.selectionIndexPaths.isEmpty {
            for folder in openFolders.reversed() where model.node(for: folder) != nil {
                select(urls: [folder]); break
            }
        }
        // The marker means "listed during this pass"; leaving it set would make
        // a column reopened later serve the listing it had at the last reload.
        refreshedThisPass = []
    }

    // MARK: - Selection

    override var selectedItems: [FileItem] {
        browser.selectionIndexPaths.compactMap { node(at: $0)?.item }
    }

    override var selectionScopeItems: [FileItem] {
        let column = max(0, browser.selectedColumn)
        return (0..<rowCount(inColumn: column)).compactMap { item(atRow: $0, inColumn: column) }
    }

    override func deselectAllItems() {
        // Unlike navigation's selection restore, explicit Deselect All clears
        // folder rows too, so their dependent columns consequently close.
        browser.selectRowIndexes(IndexSet(), inColumn: 0)
        syncPreviewToSelection()
        onSelectionChanged?()
    }

    override var clickedItems: [FileItem] {
        guard browser.clickedRow >= 0, browser.clickedColumn >= 0,
              let clicked = item(atRow: browser.clickedRow, inColumn: browser.clickedColumn) else { return [] }
        let selected = selectedItems
        return selected.contains { $0.url == clicked.url } ? selected : [clicked]
    }

    // MARK: - Scrolling

    /// User-resizable NSBrowser columns live in one horizontal scroll view.
    /// Its clip position is authoritative: firstVisibleColumn can remain zero
    /// after native scrolling, and scrollColumnToVisible only ensures visibility.
    var horizontalScrollView: NSScrollView? {
        browser.subviews.compactMap { $0 as? NSScrollView }.first { $0.hasHorizontalScroller }
    }

    /// Column view saves horizontal pixels; vertical offsets are per directory.
    override var scrollOffset: CGFloat {
        get { max(0, horizontalScrollView?.contentView.bounds.minX ?? 0) }
        set {
            guard let scroll = horizontalScrollView else { return }
            browser.layoutSubtreeIfNeeded()
            let bounds = scroll.contentView.bounds, maximum = max(0, (scroll.documentView?.frame.width ?? 0) - bounds.width)
            scroll.scrollContent(to: NSPoint(x: newValue.isFinite ? min(maximum, max(0, newValue)) : 0, y: bounds.minY))
        }
    }

    override func scrollToSelection() {
        guard let path = browser.selectionIndexPaths.first, let row = path.last else { return }
        browser.scrollRowToVisible(row, inColumn: path.count - 1)
    }

    override var scrollPosition: ScrollPosition {
        get { ScrollPosition(offset: scrollOffset, columns: columnScrollOffsets) }
        set {
            scrollOffset = newValue.offset
            columnScrollOffsets = newValue.columns
        }
    }

    override func select(urls: [URL]) {
        var paths = urls.compactMap { indexPath(for: $0) }
        // NSBrowser selects within one column. A list selection spanning an
        // expanded folder arrives at mixed depths; keep the first item's column.
        if let parent = paths.first?.dropLast() { paths = paths.filter { $0.dropLast() == parent } }
        guard let first = paths.first else {
            // "Deselect" keeps the structure, as deselectAll keeps the list's
            // expanded folders. An open column IS a selected folder row in the
            // column before it, so only a selected FILE is cleared; folder rows
            // stay, which also makes a repeated deselect a no-op rather than a
            // climb up the chain one column per call (D84).
            let column = browser.selectedColumn
            if column >= 0, selectedItems.contains(where: { !$0.isNavigable }) {
                browser.selectRowIndexes(IndexSet(), inColumn: column)
            }
            syncPreviewToSelection()
            onSelectionChanged?()
            return
        }
        // NSBrowser validates a path against the columns it has LOADED and
        // throws for a deeper one — "expecting a maximum 0 rows" — and each
        // assignment opens at most one further column. So drill down the way a
        // user does: select a row, which loads the next column, and repeat.
        // Every step is checked against the column's real row count first, so
        // an invalid path is dropped rather than handed to AppKit to throw on.
        let last = first.count - 1
        for depth in 0..<last {
            let row = first[depth]
            guard row < rowCount(inColumn: depth) else { return }
            browser.selectRow(row, inColumn: depth)
        }
        let rows = IndexSet(paths.map { $0[last] }.filter { $0 < rowCount(inColumn: last) })
        guard !rows.isEmpty else { return }
        browser.selectRowIndexes(rows, inColumn: last)
        browser.scrollColumnToVisible(last)
        syncPreviewToSelection()
        // Setting the paths programmatically fires no action; the pane still
        // needs to know, as it does when a table changes its selection.
        onSelectionChanged?()
    }

    /// NSBrowser removes the preview column when the leaf is deselected, but
    /// the controller behind it keeps its Quick Look item — and a video keeps
    /// playing — until told otherwise.
    private func syncPreviewToSelection() {
        // NSBrowser shows a preview column for exactly one selected leaf; the
        // controller behind it must let go in every other case.
        let items = selectedItems
        if !(items.count == 1 && !items[0].isNavigable) { preview.show(item: nil) }
    }

    // MARK: - Rename

    override func openNameEditor(for item: FileItem) {
        if let path = indexPath(for: item.url) { nameCell.begin(item, at: path) }
    }

    override func itemAfterSelection() -> FileItem? {
        guard let path = browser.selectionIndexPaths.last, let last = path.last else { return nil }
        let column = path.count - 1
        // `item(atRow:inColumn:)` hands the row straight to the delegate
        // without a bounds check, so the next row must be known to exist.
        guard last + 1 < rowCount(inColumn: column) else { return nil }
        return item(atRow: last + 1, inColumn: column)
    }

    override func frameOnScreen(for url: URL) -> NSRect {
        guard let path = indexPath(for: url), let row = path.last, let window = view.window else { return .zero }
        let column = path.count - 1
        let frame = browser.frame(ofRow: row, inColumn: column)
        return window.convertToScreen(browser.convert(frame, to: nil))
    }

    /// Every open column's folder, so directory-change broadcasts for deeper
    /// columns are not filtered out by the pane.
    override var displayedDirectoryURLs: [URL] {
        (0..<browser.lastColumn + 1).compactMap(openFolder(inColumn:))
    }

    /// The folder a column lists. Nil for the first, which lists the pane's own,
    /// and for the preview: its parent is a file, or a package, which is a
    /// directory on disk that nothing may be dropped into.
    func openFolder(inColumn column: Int) -> URL? {
        guard let node = browser.parentForItems(inColumn: column) as? FileNode, node.item.isNavigable else { return nil }
        return node.url
    }

    /// An item-based browser has no row-count API; a column's rows are its
    /// parent item's children, which is what the delegate reported.
    func rowCount(inColumn column: Int) -> Int {
        children(of: browser.parentForItems(inColumn: column) ?? root).count
    }

    // MARK: - Node lookup

    func item(atRow row: Int, inColumn column: Int) -> FileItem? { (browser.item(atRow: row, inColumn: column) as? FileNode)?.item }

    private func node(at path: IndexPath) -> FileNode? {
        var parent: Any = root
        var current: FileNode?
        for index in path {
            let children = self.children(of: parent)
            guard index < children.count else { return nil }
            current = children[index]
            parent = children[index]
        }
        return current
    }

    private func children(of item: Any) -> [FileNode] {
        let key = ObjectIdentifier(item as AnyObject)
        // A snapshot is only good for a column that is open right now: it is
        // what that column's rows are. A closed column's entry is stale by
        // definition — the folder may have changed since — so reopening it,
        // or walking into it to select, lists the folder afresh.
        let isRoot = item as AnyObject === root
        let isOpen = isRoot || (0...max(0, browser.lastColumn)).contains {
            (browser.parentForItems(inColumn: $0) as AnyObject?) === (item as AnyObject)
        }
        if isOpen, let list = shown[key] { return list }
        let list: [FileNode]
        if isRoot { list = model.nodes }
        else if let node = item as? FileNode {
            // `reloadData` already listed the open columns this pass; asking
            // again would hit the disk two more times per column, once for
            // the row count and once while the rows are built.
            list = model.loadChildren(of: node, refresh: !refreshedThisPass.contains(key))
        }
        else { list = [] }
        shown[key] = list
        return list
    }

    /// The path to `url` through the loaded tree, or nil when it is not
    /// under the column root.
    private func indexPath(for url: URL) -> IndexPath? {
        let target = url.itemPath
        var path = IndexPath()
        // Walk what the browser shows, not the live model: an open column's
        // rows are its snapshot, and an index must match those rows. A folder
        // that is not open has no snapshot and is listed afresh on the way
        // down, so a file created in it since is found.
        var level = children(of: root)
        while true {
            if let index = level.firstIndex(where: { $0.url.itemPath == target }) {
                path.append(index)
                return path
            }
            guard let ancestor = level.enumerated().first(where: {
                target.isPath(inside: $0.element.url.itemPath) && $0.element.item.isNavigable
            }) else { return nil }
            path.append(ancestor.offset)
            level = children(of: ancestor.element)
            if level.isEmpty { return nil }
        }
    }

    // MARK: - NSBrowserDelegate (item based)

    func rootItem(for browser: NSBrowser) -> Any? { root }

    func browser(_ browser: NSBrowser, numberOfChildrenOfItem item: Any?) -> Int {
        children(of: item ?? root).count
    }

    func browser(_ browser: NSBrowser, child index: Int, ofItem item: Any?) -> Any {
        let list = children(of: item ?? root)
        // AppKit can probe a row past the end (a lookup at `row + 1`, a column
        // mid-collapse). A file manager must not trap for that; the root
        // sentinel is never a FileNode, so every consumer reads it as nothing.
        guard index >= 0, index < list.count else { return root }
        return list[index]
    }

    func browser(_ browser: NSBrowser, isLeafItem item: Any?) -> Bool {
        guard let node = item as? FileNode else { return false }
        return !node.item.isNavigable
    }

    func browser(_ browser: NSBrowser, objectValueForItem item: Any?) -> Any? {
        (item as? FileNode)?.item.name
    }

    func browser(_ sender: NSBrowser, willDisplayCell cell: Any, atRow row: Int, column: Int) {
        guard let cell = cell as? NSCell, let item = item(atRow: row, inColumn: column) else { return }
        ColumnRow(item: item, iconSize: iconSize, isCut: isCut(item)).show(in: cell)
    }

    /// Type-select — typing a letter to jump to a row — defaults to the cell's
    /// own string, which is the drawn title: the attachment character first, so
    /// no typed letter could ever match. The real name is supplied instead, as
    /// the list view does through `outlineView(_:typeSelectStringFor:item:)`.
    /// The extension is included whether or not it is drawn, matching the list.
    func browser(_ browser: NSBrowser, typeSelectStringForRow row: Int, inColumn column: Int) -> String? {
        item(atRow: row, inColumn: column)?.name
    }

    /// The last column previews a selected file, reusing the docked pane's
    /// Markdown renderer and Quick Look fallback.
    func browser(_ browser: NSBrowser, previewViewControllerForLeafItem item: Any) -> NSViewController? {
        guard let node = item as? FileNode else { return nil }
        _ = preview.view
        // An archive entry not yet extracted is extracted for it first (D99).
        preview.show(item: node.item)
        return preview
    }

    func browser(_ browser: NSBrowser, shouldEditItem item: Any?) -> Bool {
        (item as? FileNode).map { canRename($0.item) } ?? false
    }

    func browser(_ browser: NSBrowser, setObjectValue object: Any?, forItem item: Any?) {
        nameCell.didEnd()
        guard let item = (item as? FileNode)?.item, let typed = object as? String, let name = item.newName(typed: typed) else { return }
        onRenameCommitted?(item, name)
    }

    // Drag out
    override func setDragSourceMask(_ mask: NSDragOperation, forLocal isLocal: Bool) {
        browser.setDraggingSourceOperationMask(mask, forLocal: isLocal)
    }

    func browser(_ browser: NSBrowser, writeRowsWith rowIndexes: IndexSet, inColumn column: Int,
                 to pasteboard: NSPasteboard) -> Bool {
        let items = rowIndexes.compactMap { item(atRow: $0, inColumn: column) }
        // Other apps get real paths: an archive entry's logical URL exists
        // nowhere on disk, so it is written as its file, or as a promise when
        // not yet extracted (D101), and such a drag can only ever copy.
        let writers = items.compactMap(ArchiveDragExport.writer(for:))
        guard !writers.isEmpty else { return false }
        dragWillBegin(with: items)
        pasteboard.clearContents()
        pasteboard.writeObjects(writers)
        return true
    }

    // Drop onto a folder row, or onto a column's background (its folder)
    func browser(_ browser: NSBrowser, validateDrop info: NSDraggingInfo, proposedRow row: UnsafeMutablePointer<Int>,
                 column: UnsafeMutablePointer<Int>, dropOperation: UnsafeMutablePointer<NSBrowser.DropOperation>)
        -> NSDragOperation {
        guard let destination = dropTarget(row: row.pointee, column: column.pointee, operation: dropOperation.pointee) else { return [] }
        // The highlight points where the drop will actually land: anywhere but
        // a folder row means the column's own folder.
        if !(dropOperation.pointee == .on && row.pointee >= 0
             && item(atRow: row.pointee, inColumn: column.pointee)?.isNavigable == true) {
            row.pointee = -1
            dropOperation.pointee = .on
        }
        return FileDrop.validate(info, into: destination)
    }

    func browser(_ browser: NSBrowser, acceptDrop info: NSDraggingInfo, atRow row: Int, column: Int,
                 dropOperation: NSBrowser.DropOperation) -> Bool {
        FileDrop.accept(info, into: dropTarget(row: row, column: column, operation: dropOperation), perform: onDropFiles)
    }

    private func dropTarget(row: Int, column: Int, operation: NSBrowser.DropOperation) -> URL? {
        guard !isReadOnly else { return nil }
        if operation == .on, row >= 0, let item = item(atRow: row, inColumn: column), item.isNavigable { return item.url }
        return column == 0 ? model.url : openFolder(inColumn: column)
    }

    // MARK: - Actions

    @objc func browserClicked(_ sender: Any?) {
        onFocus?()
        syncPreviewToSelection()
        onSelectionChanged?()
    }

    @objc private func browserDoubleClicked(_ sender: Any?) {
        // Also sent for the space below a column's rows, where the selection
        // is still whatever it was.
        guard browser.clickedRow >= 0, browser.clickedColumn >= 0 else { return }
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
            // ⌘ toggles the row's selection on the first click; the target is
            // the row under the cursor, as in the list view.
            if let item = item(atRow: browser.clickedRow, inColumn: browser.clickedColumn) { openInNewTab(item) }
        } else { openSelection() }
    }
}
