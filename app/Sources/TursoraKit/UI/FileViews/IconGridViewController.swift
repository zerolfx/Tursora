import AppKit

/// Icon view: an NSCollectionView grid of the directory's top level, with
/// Dolphin-style zoom (icon size) and Quick Look thumbnails as previews.
final class IconGridViewController: FileViewController, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    let collectionView = FileCollectionView()
    let scrollView = NSScrollView()
    override var focusView: NSView { collectionView }
    private lazy var nameField = FieldRename(in: self)
    override var rename: InlineRename { nameField }

    private var layout = IconGridViewController.makeLayout()
    private var layoutSignature: [Int] = []
    /// What the rows on screen are, while the model may already hold others.
    private var shownItems: [IndexPath: FileItem] = [:]

    private static let itemID = NSUserInterfaceItemIdentifier("file")
    private static let headerID = NSUserInterfaceItemIdentifier("groupHeader")

    convenience init(model: DirectoryModel) { self.init(model: model, mode: .icons) }

    override func loadView() {
        view = NSView()
        applyItemSize()
        collectionView.fileView = self
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.controlBackgroundColor]
        collectionView.register(FileCollectionItem.self, forItemWithIdentifier: Self.itemID)
        collectionView.register(GroupHeaderView.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: Self.headerID)
        collectionView.dataSource = self
        collectionView.delegate = self

        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        view.pinToEdges(scrollView)
    }

    // MARK: - Sections ↔ groups

    private func node(at ip: IndexPath) -> FileNode? {
        guard model.groups.indices.contains(ip.section) else { return nil }
        let g = model.groups[ip.section]
        return g.nodes.indices.contains(ip.item) ? g.nodes[ip.item] : nil
    }

    /// The item at an index path, for spring loading and other collaborators
    /// outside this file.
    func item(at indexPath: IndexPath) -> FileItem? { node(at: indexPath)?.item }

    private func indexPath(for url: URL) -> IndexPath? {
        let target = url.itemPath
        for (s, g) in model.groups.enumerated() {
            if let i = g.nodes.firstIndex(where: { $0.url.itemPath == target }) { return IndexPath(item: i, section: s) }
        }
        return nil
    }

    /// Item after `ip` in reading order, across sections.
    private func indexPath(after ip: IndexPath) -> IndexPath? {
        var next = IndexPath(item: ip.item + 1, section: ip.section)
        while model.groups.indices.contains(next.section) {
            if model.groups[next.section].nodes.indices.contains(next.item) { return next }
            next = IndexPath(item: 0, section: next.section + 1)
        }
        return nil
    }

    // MARK: - Rows

    override func reloadRows() {
        let selected = selectedItems.map(\.url)
        shownItems = [:]
        for (section, group) in model.groups.enumerated() {
            for (index, node) in group.nodes.enumerated() { shownItems[IndexPath(item: index, section: section)] = node.item }
        }
        collectionView.reloadData()
        let signature = [model.isGrouped ? 1 : 0] + model.groups.map { $0.nodes.count }
        if layoutSignature != signature {
            // A reused offscreen flow layout can keep stale section counts on
            // macOS 26 even after invalidation. Replace it when topology changes.
            layoutSignature = signature
            layout = Self.makeLayout()
            applyItemSize()
            collectionView.collectionViewLayout = layout
        } else { applyItemSize(); layout.invalidateLayout() }
        collectionView.needsLayout = true
        select(urls: selected)
    }

    override func frameOnScreen(for url: URL) -> NSRect {
        guard let ip = indexPath(for: url), let window = collectionView.window,
              let frame = collectionView.layoutAttributesForItem(at: ip)?.frame else { return .zero }
        return window.convertToScreen(collectionView.convert(frame, to: nil))
    }

    // MARK: - Selection

    override var selectedItems: [FileItem] {
        collectionView.selectionIndexPaths.sorted().compactMap { shownItems[$0] }
    }

    override var selectionScopeItems: [FileItem] {
        shownItems.keys.sorted().compactMap { shownItems[$0] }
    }

    override var clickedItems: [FileItem] {
        guard let ip = collectionView.clickedIndexPath, let item = item(at: ip) else { return [] }
        return collectionView.selectionIndexPaths.contains(ip) ? selectedItems : [item]
    }

    override func itemAfterSelection() -> FileItem? {
        collectionView.selectionIndexPaths.max().flatMap(indexPath(after:)).flatMap(item(at:))
    }

    override func select(urls: [URL]) {
        collectionView.selectionIndexPaths = Set(urls.compactMap { indexPath(for: $0) })
        scrollToSelection()
        onSelectionChanged?()
    }

    // MARK: - Scrolling

    override func scrollToSelection() {
        guard let first = collectionView.selectionIndexPaths.min() else { return }
        collectionView.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge)
    }

    /// Clamped both ways: NSClipView.scroll(to:) does not constrain, and a
    /// value captured mid rubber-band (negative) or from a longer listing
    /// would otherwise leave blank space above or below the rows.
    override var scrollOffset: CGFloat {
        get { max(0, scrollView.contentView.bounds.origin.y) }
        set {
            scrollView.layoutSubtreeIfNeeded()
            let maxY = max(0, (scrollView.documentView?.frame.height ?? 0) - scrollView.contentView.bounds.height)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(newValue, 0), maxY)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    // MARK: - Rename

    override func openNameEditor(for item: FileItem) {
        guard let ip = indexPath(for: item.url) else { return }
        collectionView.selectionIndexPaths = [ip]
        collectionView.scrollToItems(at: [ip], scrollPosition: .nearestHorizontalEdge)
        // `item(at:)` "returns nil if the CollectionView isn't currently
        // maintaining an NSCollectionViewItem instance for the given
        // indexPath" (NSCollectionView.h) — true for an item that has just
        // been inserted, or one outside the visible rect, until layout runs.
        collectionView.layoutSubtreeIfNeeded()
        guard let label = (collectionView.item(at: ip) as? FileCollectionItem)?.label else { return }
        nameField.begin(item, in: label) { label.window?.makeFirstResponder(label) }
    }

    // MARK: - Layout

    private static func makeLayout() -> NSCollectionViewFlowLayout {
        let layout = NSCollectionViewFlowLayout(), margin = IconCellMetrics.margin
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(top: margin, left: margin, bottom: margin, right: margin)
        layout.sectionHeadersPinToVisibleBounds = true
        return layout
    }

    private func applyItemSize() {
        let width = scrollView.contentSize.width
        let size = IconCellMetrics.itemSize(iconSize: iconSize, gridWidth: width, showsLocation: model.isSearchResults)
        if layout.itemSize != size { layout.itemSize = size }
        let header = model.isGrouped ? NSSize(width: max(1, width), height: GroupHeaderView.height) : .zero
        if layout.headerReferenceSize != header { layout.headerReferenceSize = header }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        applyItemSize()
    }

    // MARK: - Data source

    func numberOfSections(in collectionView: NSCollectionView) -> Int { model.groups.count }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        model.groups.indices.contains(section) ? model.groups[section].nodes.count : 0
    }

    func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at indexPath: IndexPath) -> NSView {
        let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: Self.headerID, for: indexPath) as! GroupHeaderView
        header.title = model.groups.indices.contains(indexPath.section) ? model.groups[indexPath.section].title : ""
        return header
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: Self.itemID, for: indexPath) as! FileCollectionItem
        guard let node = node(at: indexPath) else { return cell }
        let item = node.item
        cell.representedObject = node
        withdrawThumbnail(of: cell)
        cell.configure(item: item, iconSize: iconSize, faded: isCut(item), showsLocation: model.isSearchResults)
        cell.onDoubleClick = { [weak self] in self?.onOpen?(item) }
        cell.onCommandDoubleClick = { [weak self] in self?.openInNewTab(item) }
        cell.onMiddleClick = { [weak self] in self?.onOpenInNewTab?(item) }
        let token = ThumbnailToken()
        cell.thumbnailToken = token
        requestThumbnail(for: item, token: token) { [weak cell] in cell?.thumbnailToken === token ? cell?.iconView : nil }
        return cell
    }

    // MARK: - Delegate

    /// A cell scrolled away withdraws its thumbnail request.
    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        if let cell = item as? FileCollectionItem { withdrawThumbnail(of: cell) }
    }

    private func withdrawThumbnail(of cell: FileCollectionItem) {
        cell.thumbnailToken.map(thumbnailCanceller)
        cell.thumbnailToken = nil
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { onSelectionChanged?() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { onSelectionChanged?() }

    // Drag source
    override func setDragSourceMask(_ mask: NSDragOperation, forLocal isLocal: Bool) {
        collectionView.setDraggingSourceOperationMask(mask, forLocal: isLocal)
    }
    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
        indexPaths.contains { item(at: $0)?.canAccess == true }
    }
    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        item(at: indexPath).flatMap(ArchiveDragExport.writer(for:))
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
        dragWillBegin(with: indexPaths.compactMap(item(at:)))
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
        dragDidEnd()
    }

    /// Onto a folder icon → into that folder; anywhere else → into the listed directory.
    private func dropDestination(_ indexPath: IndexPath, _ op: NSCollectionView.DropOperation) -> URL? {
        guard !isReadOnly else { return nil }
        if op == .on, let item = item(at: indexPath), item.isNavigable { return item.url }
        return model.url
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard !isReadOnly else { return [] }
        let ip = proposedIndexPath.pointee as IndexPath
        let onFolder = dropOperation.pointee == .on && item(at: ip)?.isNavigable == true
        if !onFolder {
            // No insertion gap: the whole grid is the target.
            dropOperation.pointee = .before
            let last = max(model.groups.count - 1, 0)
            proposedIndexPath.pointee = NSIndexPath(forItem: model.groups.indices.contains(last) ? model.groups[last].nodes.count : 0, inSection: last)
        }
        return FileDrop.validate(draggingInfo, into: dropDestination(ip, onFolder ? .on : .before))
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        FileDrop.accept(draggingInfo, into: dropDestination(indexPath, dropOperation), perform: onDropFiles)
    }
}
