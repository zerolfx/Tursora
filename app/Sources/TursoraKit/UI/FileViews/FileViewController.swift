import AppKit

/// One way of showing a pane's files: the list, the icon grid or the columns.
/// What the three share is written here: what a view reports, what the pane
/// hands it, and the rules that hold in all of them. Selection, rename, drag &
/// drop and the context menu are the view's; navigation, file operations and
/// Quick Look are the pane's.
///
/// A member that stops with `isAbstract` is the subclass's to override.
class FileViewController: NSViewController {
    let model: DirectoryModel

    init(model: DirectoryModel, mode: ViewMode) {
        self.model = model
        iconSize = ZoomLevel.sizes(for: mode)[ZoomLevel.defaultIndex(for: mode)]
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        focusView.registerForDraggedTypes(FileDrop.types)
        updateDragSourceMask()
    }

    private func isAbstract(_ member: StaticString = #function) -> Never { fatalError("\(type(of: self)) has no \(member)") }

    // MARK: - What a view reports

    /// Called once per item the user asked to open (double-click, ⌘↓).
    final var onOpen: ((FileItem) -> Void)?
    /// ⌘-double-click or middle-click on a folder.
    final var onOpenInNewTab: ((FileItem) -> Void)?
    /// Inline rename finished with a different, non-empty name.
    final var onRenameCommitted: ((FileItem, String) -> Void)?
    final var onSelectionChanged: (() -> Void)?
    /// The view took keyboard focus (used to activate its pane in a split).
    final var onFocus: (() -> Void)?
    final var onQuickLook: (() -> Void)?
    /// Files dropped into a folder: (urls, destination, .copy or .move).
    final var onDropFiles: (([URL], URL, NSDragOperation) -> Void)?
    /// Spring-loaded folders: a drag hovered over this folder long enough that
    /// the pane should open it. Never a file mutation.
    final var onSpringLoad: ((URL) -> Void)?
    /// +1 / -1 from ⌘-scroll or pinch.
    final var onZoomGesture: ((Int) -> Void)?
    /// The user gave columns other widths: what that changes in the folder's settings.
    final var onColumnsResized: (((inout DirectoryViewProperties) -> Void) -> Void)?

    // MARK: - What the pane hands it

    /// Archive locations allow navigation and copying out, never edits or drops in.
    final var isReadOnly = false { didSet { updateDragSourceMask() } }
    /// False inside the Trash: Finder renames nothing there, but dragging an
    /// item out is still an ordinary same-volume move.
    final var allowsRenaming = true
    /// Items marked by ⌘X are drawn faded until pasted or the pasteboard changes.
    final var cutURLs: Set<URL> = [] {
        didSet {
            cutPaths = Set(cutURLs.map(\.itemPath))
            if model.lists(anyOf: cutURLs.symmetricDifference(oldValue)) { reloadData() }
        }
    }
    private var cutPaths: Set<String> = []
    private(set) final var iconSize: CGFloat
    private(set) final var showPreviews = true

    final func setIconSize(_ size: CGFloat, showPreviews: Bool) {
        guard size != iconSize || showPreviews != self.showPreviews else { return }
        iconSize = size
        self.showPreviews = showPreviews
        iconSizeDidChange()
        reloadData()
    }
    /// The rows are about to be reloaded for a new icon size.
    func iconSizeDidChange() {}

    /// Shows the columns the folder's settings name, at the widths the user gave them.
    func arrangeColumns(as settings: DirectoryViewProperties) {}

    final var contextMenu: NSMenu? {
        get { focusView.menu }
        set { focusView.menu = newValue }
    }

    final func isCut(_ item: FileItem) -> Bool { !cutPaths.isEmpty && cutPaths.contains(item.url.itemPath) }
    final func canRename(_ item: FileItem) -> Bool { !isReadOnly && allowsRenaming && item.canAccess && !item.isArchiveEntry }

    // MARK: - Rows

    /// The view that should have keyboard focus.
    var focusView: NSView { isAbstract() }
    /// `NSBrowser` hands it on to a view inside.
    final var hasKeyboardFocus: Bool { (focusView.window?.firstResponder as? NSView)?.isDescendant(of: focusView) == true }

    /// Shows the model's rows as they are now, keeping the selection, the open
    /// folders and what is typed into an open rename. The pane keeps the scroll
    /// position (`ViewRestorer.redrawing`).
    final func reloadData() {
        thumbnailGeneration += 1
        let interrupted = rename.interrupt()
        reloadRows()
        // On the next run-loop pass, so the pane's own `select(urls:)` has
        // already run: moving the selection out from under an open editor
        // would end and commit it.
        guard let interrupted else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let item = self.model.node(for: interrupted.url)?.item else { return }
            self.beginRename(item: item)
            self.rename.resume(interrupted)
        }
    }
    func reloadRows() { isAbstract() }

    /// Folders the view shows beyond the pane's own, so a change broadcast for
    /// one of them is not filtered out. Only the column view has any.
    var displayedDirectoryURLs: [URL] { [] }

    func frameOnScreen(for url: URL) -> NSRect { isAbstract() }

    // MARK: - Selection

    var selectedItems: [FileItem] { isAbstract() }
    /// The displayed selection domain: list rows, icon entries or the current
    /// browser column. Group headings never become selectable files.
    var selectionScopeItems: [FileItem] { isAbstract() }
    /// Targets of a context-menu action: the selection if the clicked item is
    /// in it, else the clicked item alone, else nothing (background).
    var clickedItems: [FileItem] { isAbstract() }
    /// The item after the last selected one (what to select after a delete).
    func itemAfterSelection() -> FileItem? { isAbstract() }
    func select(urls: [URL]) { isAbstract() }
    func deselectAllItems() { select(urls: []) }

    // MARK: - Scrolling

    /// How far the view is scrolled in its own direction: down, or sideways for the columns.
    var scrollOffset: CGFloat {
        get { isAbstract() }
        set { isAbstract() }
    }
    var scrollPosition: ScrollPosition {
        get { ScrollPosition(offset: scrollOffset) }
        set { scrollOffset = newValue.offset }
    }

    /// Only while the view shows the model's rows as they are.
    final var isSelectionInSight: Bool {
        guard let first = selectedItems.first, let window = view.window else { return false }
        return window.convertToScreen(view.convert(view.bounds, to: nil)).intersects(frameOnScreen(for: first.url))
    }
    /// Moves no further than it takes to show the first selected item.
    func scrollToSelection() { isAbstract() }

    // MARK: - Opening

    final func openSelection() { selectedItems.forEach { onOpen?($0) } }

    /// ⌘-double-click: a folder opens in a new tab, and a file, which has no tab, just opens.
    final func openInNewTab(_ item: FileItem) {
        if item.isNavigable { onOpenInNewTab?(item) } else { onOpen?(item) }
    }

    // MARK: - Rename

    var rename: InlineRename { isAbstract() }
    final var isRenaming: Bool { rename.isOpen }
    /// Ends an open inline rename, applying the typed name or discarding it.
    final func endRename(commit: Bool) { rename.end(commit: commit) }

    /// Opens the item's name for editing. It is a no-op when no editor can be
    /// opened (no key window, item filtered out).
    final func beginRename(item: FileItem) {
        if canRename(item) { openNameEditor(for: item) }
    }
    /// The item may have appeared in a listing that arrived in this run-loop
    /// pass, so force whatever layout is needed before looking for its cell.
    func openNameEditor(for item: FileItem) { isAbstract() }

    // MARK: - Dragging out

    /// Set while a drag carries archive entries, which can only ever be copied.
    private var isDraggingArchiveEntries = false { didSet { updateDragSourceMask() } }
    final func dragWillBegin(with items: [FileItem]) { isDraggingArchiveEntries = items.contains(where: \.isArchiveEntry) }
    final func dragDidEnd() { isDraggingArchiveEntries = false }

    private func updateDragSourceMask() {
        for local in [true, false] {
            setDragSourceMask(DragAndDrop.sourceMask(readOnly: isReadOnly || isDraggingArchiveEntries, local: local), forLocal: local)
        }
    }
    func setDragSourceMask(_ mask: NSDragOperation, forLocal isLocal: Bool) { isAbstract() }

    // MARK: - Previews on icons

    final var thumbnailLoader: ThumbnailProvider.Loader = { item, size, scale, token, completion in
        ThumbnailProvider.shared.thumbnail(for: item, size: size, scale: scale, token: token, completion: completion)
    }
    /// Withdraws a cell's thumbnail request: a cell reused or scrolled away no
    /// longer wants one, and a ZIP entry's is then never extracted (D100).
    final var thumbnailCanceller: (ThumbnailToken) -> Void = { ThumbnailProvider.shared.cancel($0) }
    /// A cell from before a reload still holds its own token, but the image it
    /// asked for may be of another size.
    private var thumbnailGeneration = 0
    private var drawsPreviews: Bool { showPreviews && iconSize >= ZoomLevel.previewThreshold }
    private var backingScale: CGFloat { focusView.window?.backingScaleFactor ?? 2 }

    /// Draws the item's preview, now or when it arrives. `imageView` answers nil
    /// once the cell that holds `token` has gone on to something else.
    final func requestThumbnail(for item: FileItem, token: ThumbnailToken, into imageView: @escaping () -> NSImageView?) {
        guard item.canAccess, drawsPreviews, ThumbnailProvider.canPreview(item) else { return }
        let scale = backingScale, generation = thumbnailGeneration
        let cached = thumbnailLoader(item, iconSize, scale, token) { [weak self] image in
            guard let self, let image, self.showPreviews, self.thumbnailGeneration == generation, self.backingScale == scale else { return }
            imageView()?.image = image
        }
        if let cached { imageView()?.image = cached }
    }

    // MARK: - Events the native view passes on

    private var zoomGesture = ZoomGestureAccumulator()
    private var drawnScale: CGFloat = 2

    /// ⌘-scroll zooms (Dolphin's Ctrl-wheel). False for ordinary scrolling, which passes through.
    final func handleScroll(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        if let step = zoomGesture.step(scrollingDeltaY: event.scrollingDeltaY) { onZoomGesture?(step) }
        return true
    }

    final func handleMagnify(_ event: NSEvent) {
        if let step = zoomGesture.step(magnification: event.magnification) { onZoomGesture?(step) }
    }

    final func handleKey(_ event: NSEvent) -> Bool {
        ShortcutDispatcher.handleFileView(event, onRename: { [self] in
            if selectedItems.count == 1 { beginRename(item: selectedItems[0]) }
        }, onQuickLook: onQuickLook, onOpen: openSelection)
    }

    /// Quick Look's arrow keys.
    final func forwardKey(_ event: NSEvent) { focusView.keyDown(with: event) }

    /// The view came to a window, or its window to a screen, that may have
    /// another pixel density; previews are drawn for one.
    final func backingScaleMayHaveChanged() {
        guard let scale = focusView.window?.backingScaleFactor, scale != drawnScale else { return }
        drawnScale = scale
        if drawsPreviews { reloadData() }
    }
}

/// ⌘-scroll and pinch both zoom one step per accumulated threshold.
private struct ZoomGestureAccumulator {
    private var wheel: CGFloat = 0
    private var magnification: CGFloat = 0

    /// +1 / -1 once the accumulated ⌘-scroll reaches 8 pt, else nil.
    mutating func step(scrollingDeltaY delta: CGFloat) -> Int? { Self.step(&wheel, delta, threshold: 8) }
    /// +1 / -1 once the accumulated pinch reaches 0.12, else nil.
    mutating func step(magnification delta: CGFloat) -> Int? { Self.step(&magnification, delta, threshold: 0.12) }

    private static func step(_ total: inout CGFloat, _ delta: CGFloat, threshold: CGFloat) -> Int? {
        total += delta
        guard abs(total) >= threshold else { return nil }
        defer { total = 0 }
        return total > 0 ? 1 : -1
    }
}
