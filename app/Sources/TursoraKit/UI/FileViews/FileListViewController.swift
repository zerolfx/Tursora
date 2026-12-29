import AppKit

/// Details view: a view-based NSOutlineView over a DirectoryModel. Folders
/// expand in place with a disclosure triangle, like Finder's list view.
final class FileListViewController: FileViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    /// An NSOutlineView; the name is kept because it is a table to everyone else.
    let tableView = FileOutlineView()
    let scrollView = NSScrollView()
    override var focusView: NSView { tableView }
    private lazy var nameField = FieldRename(in: self)
    override var rename: InlineRename { nameField }

    convenience init(model: DirectoryModel) { self.init(model: model, mode: .details) }

    // MARK: - Columns

    let headerView = FileListHeaderView()
    private(set) var visibleColumns = Set(DirectoryViewProperties.defaultListColumns.compactMap(ListColumn.init))
    /// Those the user has given; the other columns have their own.
    private(set) var columnWidths: [String: Double] = [:]

    override func arrangeColumns(as settings: DirectoryViewProperties) {
        let columns = Set(ListColumn.optional.filter { settings.listColumns.contains($0.rawValue) })
        if columns != visibleColumns {
            visibleColumns = columns
            if isViewLoaded { showColumns() }
        }
        if settings.listColumnWidths != columnWidths {
            columnWidths = settings.listColumnWidths
            if isViewLoaded { sizeColumns() }
        }
    }

    private func showColumns() {
        for column in ListColumn.optional {
            tableView.tableColumn(withIdentifier: column.id)?.isHidden = !visibleColumns.contains(column)
        }
    }

    private func sizeColumns() {
        // Once Name has an explicit size it stays that size even in a narrow
        // pane. Other folders retain the existing fill-width default.
        tableView.columnAutoresizingStyle = columnWidths[ListColumn.name.rawValue] == nil
            ? .firstColumnOnlyAutoresizingStyle : .noColumnAutoresizing
        for column in ListColumn.allCases {
            tableView.tableColumn(withIdentifier: column.id)?.width = columnWidths[column.rawValue] ?? column.defaultWidth
        }
    }

    func userResizedColumns(_ widths: [String: Double]) {
        onColumnsResized?({
            $0.listColumnWidths = DirectoryViewProperties.normalizedListColumnWidths($0.listColumnWidths.merging(widths) { _, new in new })
        })
    }

    // MARK: - View

    override func loadView() {
        view = NSView()
        tableView.fileView = self
        for column in ListColumn.allCases {
            let col = NSTableColumn(identifier: column.id)
            col.title = column.title
            col.width = column.defaultWidth
            col.minWidth = column.minimumWidth
            col.resizingMask = [.userResizingMask, .autoresizingMask]
            col.sortDescriptorPrototype = column.sortKey.map { NSSortDescriptor(key: $0.rawValue, ascending: true) }
            col.isHidden = column == .location && !model.isSearchResults
            tableView.addTableColumn(col)
            if column == .name { tableView.outlineTableColumn = col }
        }
        headerView.onUserResizedColumns = { [weak self] in self?.userResizedColumns($0) }
        tableView.headerView = headerView
        showColumns()
        sizeColumns()
        tableView.allowsMultipleSelection = true
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.style = .fullWidth
        tableView.rowSizeStyle = .custom          // .default ignores rowHeight, which the zoom drives
        tableView.rowHeight = Self.rowHeight(forIconSize: iconSize)   // setIconSize may have run before loadView
        tableView.indentationPerLevel = 16
        tableView.indentationMarkerFollowsCell = true
        tableView.autoresizesOutlineColumn = false
        tableView.floatsGroupRows = true          // Finder's sticky group headers
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked(_:))
        showSort()

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        view.pinToEdges(scrollView)
    }

    // MARK: - Rows

    /// Folders the user has expanded, tracked from the outline view's own
    /// notifications. Kept here rather than read back from the view because
    /// by the time reloadData() runs the model has already changed, and the
    /// view's cached row count would make it query rows that no longer exist.
    private var expandedURLs: Set<URL> = []
    var expandedFolderURLs: [URL] { Array(expandedURLs) }
    /// The model generation the open folders were listed from.
    private var shownGeneration = -1

    /// True while `reloadData` puts expanded folders back, which reads what
    /// the model holds; only the user opening a folder lists it again.
    private var isReexpanding = false

    /// Keeps folders that were expanded expanded. When the change is
    /// a fresh listing (not just a re-sort) their contents are re-listed too.
    override func reloadRows() {
        let selected = selectedItems.map(\.url)
        tableView.tableColumn(withIdentifier: ListColumn.location.id)?.isHidden = !model.isSearchResults
        let locationIndex = tableView.column(withIdentifier: ListColumn.location.id)
        let desiredIndex = model.isSearchResults ? 1 : tableView.tableColumns.count - 1
        if locationIndex >= 0, locationIndex != desiredIndex { tableView.moveColumn(locationIndex, toColumn: desiredIndex) }
        showSort()
        if model.isSearchResults { expandedURLs = [] }
        let refresh = model.generation != shownGeneration
        shownGeneration = model.generation
        // Parents come first, so each is refreshed before its children.
        let nodes = model.nodes(atPaths: Set(expandedURLs.map(\.itemPath)))
        // Refresh BEFORE reloadData: the outline view keeps the same node
        // objects expanded across a reload and re-reads their children right
        // then, so the fresh listing has to be in place already.
        if refresh, !nodes.isEmpty {
            for n in nodes { model.loadChildren(of: n, refresh: true) }
            model.requestFolderMetrics()
        }
        isReexpanding = true
        tableView.reloadData()
        if model.isGrouped { for g in model.groups { tableView.expandItem(g) } }   // groups are always open
        for n in nodes where tableView.row(forItem: n) >= 0 { tableView.expandItem(n) }
        isReexpanding = false
        expandedURLs = Set(nodes.map { $0.url.standardizedFileURL })
        select(urls: selected)
    }

    func item(atRow row: Int) -> FileItem? { (tableView.item(atRow: row) as? FileNode)?.item }

    // MARK: - Selection

    override var selectedItems: [FileItem] {
        tableView.selectedRowIndexes.compactMap { item(atRow: $0) }
    }

    override var selectionScopeItems: [FileItem] {
        (0..<tableView.numberOfRows).compactMap { item(atRow: $0) }
    }

    override var clickedItems: [FileItem] {
        let clicked = tableView.clickedRow
        guard clicked >= 0, let item = item(atRow: clicked) else { return [] }
        return tableView.selectedRowIndexes.contains(clicked) ? selectedItems : [item]
    }

    /// The next row that is a file or folder and does not go away with the
    /// selection, as a selected folder's own children do.
    override func itemAfterSelection() -> FileItem? {
        guard let last = tableView.selectedRowIndexes.last else { return nil }
        let folders = selectedItems.filter(\.isNavigable).map(\.url.itemPath)
        return ((last + 1)..<tableView.numberOfRows).lazy.compactMap { self.item(atRow: $0) }.first { item in
            !folders.contains(where: item.url.itemPath.isPath(inside:))
        }
    }

    /// 16→24 (Finder's list row), 32→40, 64→72.
    static func rowHeight(forIconSize size: CGFloat) -> CGFloat { max(24, size + 8) }

    /// Dolphin's details-view zoom: bigger icons, taller rows, previews from 32pt.
    override func iconSizeDidChange() { tableView.rowHeight = Self.rowHeight(forIconSize: iconSize) }

    override func frameOnScreen(for url: URL) -> NSRect {
        guard let node = model.node(for: url), let window = tableView.window else { return .zero }
        let row = tableView.row(forItem: node), column = nameColumn
        guard row >= 0, column >= 0 else { return .zero }
        return window.convertToScreen(tableView.convert(tableView.frameOfCell(atColumn: column, row: row), to: nil))
    }

    override func select(urls: [URL]) {
        let targets = Set(urls.map(\.itemPath))
        let rows = IndexSet((0..<tableView.numberOfRows).filter {
            item(atRow: $0).map { targets.contains($0.url.itemPath) } ?? false
        })
        tableView.selectRowIndexes(rows, byExtendingSelection: false)
        scrollToSelection()
    }

    // MARK: - Scrolling

    override func scrollToSelection() {
        if let first = tableView.selectedRowIndexes.first { tableView.scrollRowToVisible(first) }
    }

    /// AppKit may place the real top at a negative y to accommodate its table
    /// header. History stores distance from that top, not raw clip coordinates.
    private var topScrollOrigin: CGFloat {
        let clip = scrollView.contentView
        var proposed = clip.bounds
        proposed.origin.y = min(0, tableView.frame.minY)
            - max(1, clip.bounds.height) - abs(clip.contentInsets.top)
        return clip.constrainBoundsRect(proposed).origin.y
    }

    /// Native bounds constraints account for headers, insets and document size.
    /// Clamping raw y to zero hides the first row after a refresh restores it.
    override var scrollOffset: CGFloat {
        get { max(0, scrollView.contentView.bounds.origin.y - topScrollOrigin) }
        set {
            scrollView.layoutSubtreeIfNeeded()
            scrollView.scrollContent(to: NSPoint(x: horizontalScrollOffset, y: topScrollOrigin + max(0, newValue)))
        }
    }

    /// Selecting a full-width row can scroll a narrow list horizontally.
    /// Presentation-only reloads restore this axis independently of vertical
    /// history scrolling, preserving both Name and deliberate metadata scroll.
    var horizontalScrollOffset: CGFloat {
        get { scrollView.contentView.bounds.minX }
        set {
            scrollView.layoutSubtreeIfNeeded()
            scrollView.scrollContent(to: NSPoint(x: newValue, y: scrollView.contentView.bounds.minY))
        }
    }

    override var scrollPosition: ScrollPosition {
        get { ScrollPosition(offset: scrollOffset, listHorizontal: horizontalScrollOffset) }
        set {
            scrollOffset = newValue.offset
            if let horizontal = newValue.listHorizontal { horizontalScrollOffset = horizontal }
        }
    }

    // MARK: - Sorting

    /// The arrow in the header says how the model sorts, whoever asked for it.
    private func showSort() {
        let sort = NSSortDescriptor(key: model.sortKey.rawValue, ascending: model.ascending)
        if tableView.sortDescriptors.first != sort { tableView.sortDescriptors = [sort] }
    }

    // MARK: - Rename

    /// Where the Name column is now; its header can be dragged elsewhere.
    private var nameColumn: Int { tableView.column(withIdentifier: ListColumn.name.id) }

    override func openNameEditor(for item: FileItem) {
        guard let node = model.node(for: item.url) else { return }
        let row = tableView.row(forItem: node), column = nameColumn
        guard row >= 0, column >= 0 else { return }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        // A row that arrived in this run-loop pass has no cell until the
        // outline view lays out, and `makeIfNecessary` cannot conjure one.
        tableView.layoutSubtreeIfNeeded()
        let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView
        guard let field = cell?.textField else { return }
        nameField.begin(node.item, in: field) { tableView.editColumn(column, row: row, with: nil, select: true) }
    }

    // MARK: - Actions

    @objc private func doubleClicked(_ sender: Any?) {
        tableView.cancelPendingRename()
        let row = tableView.clickedRow
        // Double-clicking empty space or a column header should not open the selection.
        guard row >= 0, let item = item(atRow: row) else { return }
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true { openInNewTab(item) }
        else if tableView.selectedRowIndexes.contains(row) { openSelection() }
        else { onOpen?(item) }
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let group = item as? GroupNode { return group.nodes.count }
        guard let node = item as? FileNode else { return model.isGrouped ? model.groups.count : model.nodes.count }
        return node.children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let group = item as? GroupNode { return group.nodes[index] }
        guard let node = item as? FileNode else { return model.isGrouped ? model.groups[index] : model.nodes[index] }
        return node.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if item is GroupNode { return true }
        return !model.isSearchResults && ((item as? FileNode)?.item.isNavigable ?? false)
    }

    // Group rows: Finder-style headers — not selectable, no disclosure, always open.
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item is GroupNode }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { !(item is GroupNode) }
    func outlineView(_ outlineView: NSOutlineView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        IndexSet(proposed.filter { !(outlineView.item(atRow: $0) is GroupNode) })   // rubber bands skip headers too
    }
    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { !(item is GroupNode) }
    func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool { !(item is GroupNode) }
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        item is GroupNode ? 26 : tableView.rowHeight
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
        // Nothing watches a closed folder, so what it held last time is no answer.
        model.loadChildren(of: node, refresh: !isReexpanding)
        if !isReexpanding { requestExpandedFolderMetrics() }
    }

    private var metricsRequestPending = false

    /// Option-click, or opening a folder with open ones inside, expands many
    /// folders in one event, and a request goes through every folder listed.
    /// One request after the event covers them all.
    private func requestExpandedFolderMetrics() {
        guard !metricsRequestPending else { return }
        metricsRequestPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.metricsRequestPending = false
            self.model.requestFolderMetrics()
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
        expandedURLs.insert(node.url.standardizedFileURL)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
        expandedURLs.remove(node.url.standardizedFileURL)
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let arrow = outlineView.sortDescriptors.first, let key = arrow.key.flatMap(DirectoryModel.SortKey.init) else { return }
        model.setSort(key: key, ascending: arrow.ascending)
    }

    // MARK: - Dragging

    override func setDragSourceMask(_ mask: NSDragOperation, forLocal isLocal: Bool) {
        tableView.setDraggingSourceOperationMask(mask, forLocal: isLocal)
    }

    // Archive entries go out as their file, or as a promise when not yet
    // extracted, with a copy-only mask (D101).
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let entry = (item as? FileNode)?.item else { return nil }
        return ArchiveDragExport.writer(for: entry)
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        dragWillBegin(with: draggedItems.compactMap { ($0 as? FileNode)?.item })
        tableView.noteDragSessionBegan()
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        tableView.noteDragSessionEnded()
        dragDidEnd()
    }

    /// Where a drop would land: onto a folder row, between an expanded
    /// folder's children (= into that folder), or into the listed directory.
    func dropDestination(item: Any?) -> (url: URL, node: FileNode?)? {
        guard !isReadOnly else { return nil }
        if let node = item as? FileNode {
            return node.item.isNavigable ? (node.url, node) : nil
        }
        return model.url.map { ($0, nil) }          // root gap or a group row: the listed directory
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let destination = dropDestination(item: item) else { return [] }
        // Highlight the folder (or the whole list), never an insertion line.
        outlineView.setDropItem(destination.node, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return FileDrop.validate(info, into: destination.url)
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        FileDrop.accept(info, into: dropDestination(item: item)?.url, perform: onDropFiles)
    }

    // MARK: - NSOutlineViewDelegate

    private static let groupCellID = NSUserInterfaceItemIdentifier("group")

    /// A row scrolled away withdraws its thumbnail request.
    func outlineView(_ outlineView: NSOutlineView, didRemove rowView: NSTableRowView, forRow row: Int) {
        cancelThumbnails(in: rowView)
    }

    private func cancelThumbnails(in rowView: NSTableRowView) {
        for column in 0..<rowView.numberOfColumns {
            if let token = (rowView.view(atColumn: column) as? NSTableCellView)?.objectValue as? ThumbnailToken {
                thumbnailCanceller(token)
            }
        }
    }

    /// Off screen, nothing on screen wants a thumbnail.
    override func viewDidDisappear() {
        super.viewDidDisappear()
        tableView.enumerateAvailableRowViews { rowView, _ in cancelThumbnails(in: rowView) }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let group = item as? GroupNode {
            let cell = (outlineView.makeView(withIdentifier: Self.groupCellID, owner: self) as? NSTableCellView)
                ?? NSTableCellView.make(identifier: Self.groupCellID, withIcon: false)
            cell.textField?.stringValue = group.title
            cell.textField?.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold)
            cell.textField?.textColor = .secondaryLabelColor
            return cell
        }
        guard let tableColumn, let column = ListColumn(rawValue: tableColumn.identifier.rawValue),
              let node = item as? FileNode else { return nil }
        let item = node.item

        // The name cell's icon constraints depend on the zoom, so its reuse
        // identifier carries the size and pools never mix.
        let id = column == .name ? NSUserInterfaceItemIdentifier("name-\(Int(iconSize))") : column.id
        let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView)
            ?? NSTableCellView.make(identifier: id, withIcon: column == .name,
                                    alignment: column == .size ? .right : .natural, iconSize: iconSize)
        cell.alphaValue = isCut(item) ? 0.45 : 1
        cell.toolTip = model.isSearchResults ? item.url.path : nil

        cell.textField?.stringValue = column.text(for: item, sizes: model.folderSizes)
        cell.textField?.textColor = column != .name || item.isHidden ? .secondaryLabelColor : .labelColor
        if column == .location { cell.textField?.lineBreakMode = .byTruncatingMiddle }
        if column == .name {
            cell.imageView?.image = item.icon(size: iconSize)
            if let previous = cell.objectValue as? ThumbnailToken { thumbnailCanceller(previous) }
            let token = ThumbnailToken()
            cell.objectValue = token
            requestThumbnail(for: item, token: token) { [weak cell] in
                (cell?.objectValue as? ThumbnailToken) === token ? cell?.imageView : nil
            }
            cell.textField?.isEditable = false          // a rename turns it on
        }
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        (item as? FileNode)?.item.name
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        tableView.cancelPendingRename()
        onSelectionChanged?()
    }
}

extension ListColumn {
    var id: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
}
