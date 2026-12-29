import AppKit

/// Quick-navigation sidebar: a source-list NSOutlineView over PlacesModel.
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSplitViewDelegate {

    let places: PlacesModel
    let outlineView = SidebarOutlineView()
    private let folderProvider: FileProvider
    private let panelsSplit = NSSplitView()
    private(set) var foldersPanel: FoldersPanelController?
    private(set) var foldersVisible = false
    var foldersFraction = AdjustableSize.foldersFraction.standard
    var onFoldersChanged: (() -> Void)?
    private var foldersLocation: URL?
    private var isArrangingPanels = false

    /// What a place or a tree folder does when it is picked.
    var actions = LocationActions() { didSet { foldersPanel?.actions = actions } }
    /// A file or app favourite was clicked: open it rather than browse.
    var onOpenFile: ((URL) -> Void)?
    /// A place a drag hovered long enough to spring open.
    var onSpringLoad: ((URL) -> Void)?
    private static let placeType = NSPasteboard.PasteboardType("com.tursora.place")
    private static let dndDebug = ProcessInfo.processInfo.environment["TURSORA_DND_DEBUG"] != nil

    private final class SectionNode {
        let title: String
        let children: [PlaceNode]
        init(_ s: PlacesModel.Section) {
            title = s.title
            children = s.places.map(PlaceNode.init)
        }
    }
    private final class PlaceNode {
        let place: PlacesModel.Place
        init(_ p: PlacesModel.Place) { place = p }
    }

    // Source-list cells stretch their standard imageView to the row height.
    // An independent symbol view keeps every glyph on the same square canvas.
    private final class PlaceCell: NSTableCellView {
        let symbolView = NSImageView()
        init(identifier: NSUserInterfaceItemIdentifier) {
            super.init(frame: .zero)
            self.identifier = identifier
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            symbolView.translatesAutoresizingMaskIntoConstraints = false
            symbolView.imageScaling = .scaleProportionallyUpOrDown
            addSubview(symbolView)
            addSubview(label)
            textField = label
            NSLayoutConstraint.activate([
                symbolView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
                symbolView.widthAnchor.constraint(equalToConstant: 18),
                symbolView.heightAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: symbolView.trailingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
        required init?(coder: NSCoder) { fatalError() }
    }

    /// The place on `row`; nil for section headers and empty rows.
    func place(atRow row: Int) -> PlacesModel.Place? {
        guard row >= 0, row < outlineView.numberOfRows else { return nil }
        return (outlineView.item(atRow: row) as? PlaceNode)?.place
    }

    /// A click on a file or app favourite opens it; the pane stays where it
    /// is and the highlight stays on its folder, because such a row is never
    /// selected. Arrow keys pass over it without opening anything.
    @objc private func placeClicked(_ sender: Any?) { openFilePlace(atRow: outlineView.clickedRow) }

    @discardableResult
    func openFilePlace(atRow row: Int) -> Bool {
        guard let place = place(atRow: row), place.opensAsFile else { return false }
        onOpenFile?(place.url)
        return true
    }

    func symbolView(atRow row: Int) -> NSImageView? {
        (outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? PlaceCell)?.symbolView
    }

    private var nodes: [SectionNode] = []
    private var isSyncingSelection = false
    private var placesObserver: NotificationToken?
    private static let headerID = NSUserInterfaceItemIdentifier("header")
    private static let placeID = NSUserInterfaceItemIdentifier("place")

    init(places: PlacesModel, provider: FileProvider = LocalFileProvider()) {
        self.places = places
        self.folderProvider = provider
        super.init(nibName: nil, bundle: nil)
        rebuildNodes()
        placesObserver = NotificationCenter.default.observe(PlacesModel.didChange, object: places) { [weak self] _ in self?.placesChanged() }
    }

    private func placesChanged() {
        let selected = (outlineView.item(atRow: outlineView.selectedRow) as? PlaceNode)?.place.url
        rebuildNodes()
        outlineView.reloadData()
        outlineView.expandItem(nil, expandChildren: true)
        if let selected { syncSelection(to: selected) }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func rebuildNodes() {
        nodes = places.sections.map(SectionNode.init)
    }

    override func loadView() {
        view = SidebarOutlineView.background()
        outlineView.floatsGroupRows = false
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.action = #selector(placeClicked(_:))
        outlineView.contextMenuForRow = { [weak self] row in self?.contextMenu(forRow: row) }
        outlineView.registerForDraggedTypes(FileDrop.types + [Self.placeType])
        outlineView.setDraggingSourceOperationMask(.move, forLocal: true)

        panelsSplit.isVertical = false
        panelsSplit.dividerStyle = .thin
        panelsSplit.delegate = self
        panelsSplit.addArrangedSubview(NSScrollView.transparent(outlineView))
        view.pinToEdges(panelsSplit)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        outlineView.expandItem(nil, expandChildren: true)
    }

    /// Row of the first visible place with this URL, or -1. Also used by the smoke test.
    func row(for url: URL) -> Int {
        for section in nodes {
            for node in section.children where node.place.url.isSameItem(as: url) {
                let row = outlineView.row(forItem: node)
                if row >= 0 { return row }
            }
        }
        return -1
    }

    /// Highlight the place matching `url`, or clear the highlight if none does.
    func syncSelection(to url: URL) {
        foldersLocation = url
        foldersPanel?.follow(url)
        isSyncingSelection = true
        defer { isSyncingSelection = false }
        let row = row(for: url)
        if row >= 0 { outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        else { outlineView.deselectAll(nil) }
    }

    /// Places remains at the top; the optional folder tree has its own scroll
    /// area and divider, without narrowing either file pane.
    func setFoldersPanelVisible(_ visible: Bool, active: Bool = true) {
        _ = view
        guard foldersVisible != visible else {
            foldersPanel?.setActive(visible && active)
            return
        }
        isArrangingPanels = true
        defer { isArrangingPanels = false }
        foldersVisible = visible
        if visible {
            if foldersPanel == nil {
                let panel = FoldersPanelController(provider: folderProvider)
                panel.actions = actions
                panel.onClose = { [weak self] in self?.setFoldersPanelVisible(false); self?.onFoldersChanged?() }
                panel.onOptionsChanged = { [weak self] in self?.onFoldersChanged?() }
                addChild(panel)
                foldersPanel = panel
            }
            guard let panel = foldersPanel else { return }
            panel.view.frame = NSRect(x: 0, y: 0, width: view.bounds.width, height: max(140, view.bounds.height * foldersFraction))
            panelsSplit.addArrangedSubview(panel.view)
            view.layoutSubtreeIfNeeded()
            panelsSplit.setPosition(panelsSplit.bounds.height * (1 - foldersFraction), ofDividerAt: 0)
            panel.follow(foldersLocation ?? folderProvider.homeURL)
            panel.setActive(active)
        } else if let panel = foldersPanel {
            panel.setActive(false)
            panelsSplit.removeArrangedSubview(panel.view)
            panel.view.removeFromSuperview()
            panelsSplit.adjustSubviews()
            if let responder = view.window?.firstResponder as? NSView, responder.isDescendant(of: panel.view) {
                view.window?.makeFirstResponder(outlineView)
            }
        }
    }

    func setFoldersActive(_ active: Bool) { foldersPanel?.setActive(foldersVisible && active) }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { min(100, splitView.bounds.height * 0.3) }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { max(100, splitView.bounds.height - 140) }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard foldersVisible, !isArrangingPanels, let panel = foldersPanel, panelsSplit.bounds.height > 0 else { return }
        let fraction = AdjustableSize.foldersFraction.clamped(panel.view.frame.height / panelsSplit.bounds.height)
        if abs(foldersFraction - fraction) > 0.005 { foldersFraction = fraction; onFoldersChanged?() }
    }

    // MARK: - Context menu

    private func contextMenu(forRow row: Int) -> NSMenu? {
        guard let place = place(atRow: row) else { return nil }
        let menu = NSMenu()
        if place.opensAsFile {
            menu.addRow("Open") { [weak self] in self?.onOpenFile?(place.url) }
        } else {
            actions.addRows(to: menu, for: place.url)
        }
        if place.isRemovable {
            menu.addItem(.separator())
            menu.addRow("Remove from Favourites") { [places] in places.removeFavourite(place.url) }
            menu.addRow("Reset Favourites") { [places] in
                if places.isFavourite(place.url) { places.resetFavourites() }
            }
        }
        if places.isEjectable(place.url) {
            menu.addItem(.separator())
            menu.addRow("Eject “\(place.name)”") { [weak self] in self?.eject(place.url) }
        }
        return menu
    }

    private func eject(_ url: URL) {
        guard places.isEjectable(url) else { return }
        do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) }
        catch { Alerts.report(error, context: "eject", on: view.window) }
    }

    // MARK: - Drag & drop: reorder favourites, add folders, drop files onto places

    private var favouritesSection: SectionNode? { nodes.first }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        // Any favourite (built-in or not) can be dragged; volumes cannot.
        guard let node = item as? PlaceNode, favouritesSection?.children.contains(where: { $0 === node }) == true else { return nil }
        let pb = NSPasteboardItem()
        pb.setString(node.place.url.path, forType: Self.placeType)
        return pb
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        let pb = info.draggingPasteboard
        guard let fav = favouritesSection else { return [] }

        if pb.types?.contains(Self.placeType) == true {
            // Reordering a user favourite: keep it inside the user part of Favourites.
            let point = outlineView.convert(info.draggingLocation, from: nil)
            let target = reorderTargetIndex(item: item, childIndex: index, pointerY: point.y)
            if Self.dndDebug {
                let desc = (item as? PlaceNode).map { "place(\($0.place.name))" } ?? ((item as? SectionNode).map { "section(\($0.title))" } ?? "nil")
                print("[dnd] validate item=\(desc) childIndex=\(index) y=\(point.y) → target=\(target)")
            }
            outlineView.setDropItem(fav, dropChildIndex: target)
            return .move
        }

        let urls = info.fileURLs
        guard !urls.isEmpty else { return [] }

        if let node = item as? PlaceNode, index == NSOutlineViewDropOnItemIndex, !node.place.opensAsFile {
            return FileDrop.validate(info, into: node.place.url)
        }
        // Dropping folders, files or apps between favourites adds them at that
        // position; a file favourite is not a drop destination itself, so a
        // drop on one inserts beside it. Only items on disk qualify: an
        // archive entry's logical URL is not a place anyone can return to (D101).
        if Self.canBecomeFavourites(urls), item as? SectionNode === fav || item is PlaceNode {
            let target = reorderTargetIndex(item: item, childIndex: index, pointerY: outlineView.convert(info.draggingLocation, from: nil).y)
            outlineView.setDropItem(fav, dropChildIndex: target)
            return .link
        }
        return []
    }

    /// Whether dropped URLs can be kept in Favourites: each must exist on disk
    /// and must not be inside an open archive.
    static func canBecomeFavourites(_ urls: [URL], workspace: ArchiveWorkspace = .shared) -> Bool {
        !urls.isEmpty && urls.allSatisfy {
            $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) && !workspace.locate($0).isMounted
        }
    }

    /// Where a dragged favourite would be inserted, as a child index of the
    /// Favourites section. Hovering *on* a row means "before it" in the row's
    /// upper half and "after it" in the lower half — otherwise only the thin
    /// gaps between rows would count and everything else would land at the end.
    func reorderTargetIndex(item: Any?, childIndex: Int, pointerY: CGFloat) -> Int {
        guard let fav = favouritesSection else { return 0 }
        var target: Int
        if let node = item as? PlaceNode, let pos = fav.children.firstIndex(where: { $0 === node }) {
            let row = outlineView.row(forItem: node)
            let mid = row >= 0 ? outlineView.rect(ofRow: row).midY : pointerY
            target = pointerY < mid ? pos : pos + 1          // flipped view: y grows downward
        } else if item as? SectionNode === fav, childIndex >= 0 {
            target = childIndex
        } else {
            target = fav.children.count
        }
        return min(max(target, 0), fav.children.count)
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        let pb = info.draggingPasteboard
        if let path = pb.string(forType: Self.placeType) {
            let url = URL(fileURLWithPath: path)
            guard let from = places.favouriteIndex(of: url) else {
                if Self.dndDebug { print("[dnd] accept: \(path) is not a favourite") }
                return false
            }
            var to = max(index, 0)
            if from < to { to -= 1 }
            if Self.dndDebug {
                print("[dnd] accept childIndex=\(index) from=\(from) to=\(to) order=\(places.sections[0].places.map(\.name))")
            }
            places.moveFavourite(from: from, to: to)
            return true
        }
        let urls = info.fileURLs
        guard !urls.isEmpty else { return false }
        if let node = item as? PlaceNode, index == NSOutlineViewDropOnItemIndex, !node.place.opensAsFile {
            return FileDrop.accept(info, into: node.place.url, perform: actions.dropFiles)
        }
        var at = index == NSOutlineViewDropOnItemIndex ? nil : Optional(index)
        // One that is already a favourite stays where it is and takes no position.
        for url in urls where !places.isFavourite(url) {
            places.addFavourite(url, at: at)
            if at != nil { at! += 1 }
        }
        return true
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return nodes.count }
        if let section = item as? SectionNode { return section.children.count }
        return 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let section = item as? SectionNode { return section.children[index] }
        return nodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is SectionNode
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        item is SectionNode
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? PlaceNode else { return false }
        return !node.place.opensAsFile
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let section = item as? SectionNode {
            let cell = (outlineView.makeView(withIdentifier: Self.headerID, owner: self) as? NSTableCellView)
                ?? NSTableCellView.make(identifier: Self.headerID, withIcon: false)
            cell.textField?.stringValue = section.title
            return cell
        }
        guard let node = item as? PlaceNode else { return nil }
        let cell = (outlineView.makeView(withIdentifier: Self.placeID, owner: self) as? PlaceCell)
            ?? PlaceCell(identifier: Self.placeID)
        cell.textField?.stringValue = node.place.name
        cell.symbolView.image = NSImage(systemSymbolName: node.place.symbolName,
                                        accessibilityDescription: node.place.name)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
        cell.symbolView.contentTintColor = .controlAccentColor
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection,
              let node = outlineView.item(atRow: outlineView.selectedRow) as? PlaceNode else { return }
        actions.open(node.place.url)
    }
}
