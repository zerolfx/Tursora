import AppKit

/// A quiet, appearance-aware tab strip. The document scrolls independently of
/// the trailing controls; the controller owns tab identity and all actions.
final class TabBarView: NSView {
    static let height: CGFloat = 36
    /// The rule drawn between the two halves of a split tab's name, and the air
    /// on either side of it (D78).
    static let titleDividerWidth: CGFloat = 1
    static let titleDividerGap: CGFloat = 7
    static var titleDividerSpan: CGFloat { titleDividerGap * 2 + titleDividerWidth }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onAdd: (() -> Void)?
    var onMove: ((Int, Int) -> Void)?
    var menuForTab: ((Int) -> NSMenu?)?
    /// Points are in window coordinates; the index is the original position.
    var onDragOutside: ((Int, NSPoint?) -> Void)?
    var onDropOutside: ((Int, NSPoint) -> Void)?
    var onFilesDroppedOnTab: ((Int?, [URL], NSDragOperation) -> Void)?
    var onAutoActivateTab: ((Int) -> Void)?
    var dropOperationForTab: ((Int?, [URL], NSDragOperation) -> NSDragOperation)?
    static let autoActivationDelay: TimeInterval = 0.8

    private(set) var tabTitles: [TabTitle] = []
    /// The single-string form of each tab's name, for checks and menus.
    var titles: [String] { tabTitles.map(\.plain) }
    private(set) var selectedIndex = 0
    private(set) var toolTips: [String] = []
    private(set) var items: [TabItemView] = []
    private let scrollView = TabScrollView()
    private let documentView = NSView()
    let addButton = NSButton()
    private let overflowButton = NSButton()
    private var windowObservers: [NotificationToken] = []
    private var shortcutObserver: NotificationToken?
    private var revealSelection = true
    private var previousViewportWidth: CGFloat = -1
    private var reloadGeneration = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = documentView
        scrollView.onScroll = { [weak self] delta in self?.scroll(by: delta) }
        addSubview(scrollView)
        configure(addButton, symbol: "plus", description: "New Tab", action: #selector(addClicked))
        refreshShortcutHint()
        shortcutObserver = NotificationCenter.default.observe(.tursoraShortcutsChanged, object: ShortcutStore.shared,
                                                              queue: .main) { [weak self] _ in self?.refreshShortcutHint() }
        configure(overflowButton, symbol: "chevron.down", description: "All Tabs", action: #selector(showOverflow))
        overflowButton.toolTip = "All Tabs"
        overflowButton.isHidden = true
        registerForDraggedTypes(FileDrop.types)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        dragScroll?.invalidate()
        autoActivation?.cancel()
    }

    private func refreshShortcutHint() {
        addButton.toolTip = ShortcutStore.shared.hint("New Tab", for: #selector(MainWindowController.newTab(_:)))
    }

    private func configure(_ button: NSButton, symbol: String, description: String, action: Selector) {
        button.bezelStyle = .circular
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        button.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        button.setAccessibilityLabel(description)
        button.target = self
        button.action = action
        addSubview(button)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    func reload(titles: [TabTitle], selected: Int, toolTips: [String]) {
        // Directory notifications can reload the strip during mouse tracking.
        // Stop the provisional reorder before rebinding views to model indices.
        cancelDrag()
        endHover()
        reloadGeneration += 1
        revealSelection = revealSelection || selected != selectedIndex || titles.count != tabTitles.count
        tabTitles = titles
        naturalTabWidth = titles.reduce(0) { max($0, TabItemView.naturalWidth(for: $1)) }
        self.toolTips = toolTips
        selectedIndex = selected
        while items.count < titles.count {
            let item = TabItemView(bar: self)
            documentView.addSubview(item)
            items.append(item)
        }
        while items.count > titles.count { items.removeLast().removeFromSuperview() }
        for (index, item) in items.enumerated() {
            item.index = index
            item.title = titles[index]
            item.toolTip = toolTips[index]
            item.isSelected = index == selected
        }
        needsLayout = true
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = tabIndex(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return menuForTab?(index)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers = window.map { window in
            [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
             NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification].map { name in
                NotificationCenter.default.observe(name, object: window, queue: .main) { [weak self] _ in self?.refreshAppearance() }
            }
        } ?? []
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        needsDisplay = true
        for item in items {
            if window?.isKeyWindow == false { item.hovered = false }
            item.refreshAppearance()
        }
        addButton.contentTintColor = colors.selectedText
        overflowButton.contentTintColor = colors.selectedText
    }

    var colors: TabStripColors { TabStripColors(appearance: effectiveAppearance, active: window?.isKeyWindow ?? true) }

    override func draw(_ dirtyRect: NSRect) {
        let palette = colors
        palette.background.setFill()
        bounds.fill()
        let geometry = geometry
        palette.rail.setFill()
        let railFrame = geometry.viewportFrame.insetBy(dx: 0, dy: 3)
        NSBezierPath(roundedRect: railFrame, xRadius: railFrame.height / 2, yRadius: railFrame.height / 2).fill()
        for frame in [geometry.addButtonFrame, geometry.overflowButtonFrame].compactMap({ $0 }) {
            palette.rail.setFill()
            NSBezierPath(ovalIn: frame.insetBy(dx: 1, dy: 1)).fill()
        }
        NSColor.separatorColor.withAlphaComponent(0.35).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 0.5).fill()
    }

    // MARK: - Layout and overflow

    var geometry: TabStripLayout {
        TabStripLayout(width: bounds.width, height: bounds.height, tabCount: items.count,
                       naturalTabWidth: naturalTabWidth)
    }

    /// The width the widest current title needs with nothing truncated. Lets a
    /// tab pass the preferred width when the strip can spare the room (D79).
    /// Recomputed when the titles change, because `layout()`, `draw()` and the
    /// drag handlers all read the geometry and measuring text is not free.
    private var naturalTabWidth: CGFloat = 0

    override func layout() {
        super.layout()
        let geometry = geometry
        let resized = previousViewportWidth != geometry.viewportFrame.width
        previousViewportWidth = geometry.viewportFrame.width
        scrollView.frame = geometry.viewportFrame
        documentView.frame = NSRect(x: 0, y: 0, width: geometry.contentWidth, height: bounds.height)
        for (index, item) in items.enumerated() where item !== activeDrag?.item {
            item.frame = geometry.frameForTab(index)
        }
        addButton.frame = geometry.addButtonFrame
        overflowButton.isHidden = !geometry.isOverflowing
        overflowButton.frame = geometry.overflowButtonFrame ?? .zero
        scroll(to: scrollView.contentView.bounds.minX)
        if activeDrag == nil, revealSelection || resized {
            revealSelectedTab()
            revealSelection = false
        }
    }

    private func revealSelectedTab() {
        guard items.indices.contains(selectedIndex) else { return }
        let frame = items[selectedIndex].frame.insetBy(dx: -2, dy: 0)
        let visible = scrollView.contentView.bounds
        if frame.minX < visible.minX { scroll(to: frame.minX) }
        else if frame.maxX > visible.maxX { scroll(to: frame.maxX - visible.width) }
    }

    func scroll(to offset: CGFloat) {
        let maximum = max(0, documentView.bounds.width - scrollView.contentView.bounds.width)
        scrollView.contentView.scroll(to: NSPoint(x: max(0, min(maximum, offset)), y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func scroll(by delta: CGFloat) { scroll(to: scrollView.contentView.bounds.minX + delta) }

    func overflowMenu() -> NSMenu {
        let menu = NSMenu(title: "All Tabs"), generation = reloadGeneration
        for (index, title) in titles.enumerated() {
            menu.addRow(title, checked: index == selectedIndex) { [weak self] in
                guard let self, reloadGeneration == generation else { return }
                select(items[index])
            }.toolTip = toolTips[index]
        }
        return menu
    }

    @objc private func showOverflow() {
        overflowMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: overflowButton.bounds.minY), in: overflowButton)
    }

    // MARK: - Files dragged over the strip

    var hoverTabIndex: Int? { didSet { if hoverTabIndex != oldValue { updateDropHighlight() } } }
    private(set) var autoActivation: DispatchWorkItem?

    func tabIndex(at point: NSPoint) -> Int? {
        guard scrollView.frame.contains(point) else { return nil }
        let documentPoint = documentView.convert(point, from: self)
        return items.first { $0.frame.contains(documentPoint) && !$0.isHidden }?.index
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource as? TabBarView !== self else { return [] }
        let urls = sender.fileURLs
        guard !urls.isEmpty else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        scrollAtEdge(point)
        let index = tabIndex(at: point)
        if index != hoverTabIndex { beginAutoActivation(index) }
        hoverTabIndex = index
        let mask = sender.draggingSourceOperationMask
        return DragAndDrop.validationOperation(dropOperationForTab?(index, urls, mask) ?? [], sourceMask: mask)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { endHover() }
    override func draggingEnded(_ sender: NSDraggingInfo) { endHover() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.fileURLs
        let index = tabIndex(at: convert(sender.draggingLocation, from: nil))
        endHover()
        return performDrop(urls: urls, sourceMask: sender.draggingSourceOperationMask, onTabAt: index)
    }

    @discardableResult
    func performDrop(urls: [URL], sourceMask: NSDragOperation, onTabAt index: Int?) -> Bool {
        guard !urls.isEmpty, let op = dropOperationForTab?(index, urls, sourceMask), !op.isEmpty else { return false }
        onFilesDroppedOnTab?(index, urls, op)
        return true
    }

    func beginAutoActivation(_ index: Int?) {
        autoActivation?.cancel()
        autoActivation = nil
        guard let index, titles.indices.contains(index), index != selectedIndex else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.hoverTabIndex == index else { return }
            self.autoActivation = nil
            self.onAutoActivateTab?(index)
        }
        autoActivation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoActivationDelay, execute: work)
    }

    private func endHover() {
        autoActivation?.cancel(); autoActivation = nil
        hoverTabIndex = nil
    }

    private func updateDropHighlight() {
        for item in items { item.isDropTarget = item.index == hoverTabIndex }
    }

    // MARK: - Interaction (called by TabItemView)

    func select(_ item: TabItemView) {
        revealSelection = true
        needsLayout = true
        onSelect?(item.index)
    }
    func close(_ item: TabItemView) { onClose?(item.index) }
    @objc private func addClicked() { onAdd?() }

    /// A tab being moved with the mouse.
    private struct Drag {
        let item: TabItemView
        /// Where the tab was in the model, whatever place it is shown at.
        let origin: Int
        /// From the tab's leading edge to the mouse.
        let offset: CGFloat
        var point: NSPoint
        /// Over the content below, where a drop can split the window.
        var isOutside = false
    }
    private var activeDrag: Drag? { didSet { if activeDrag == nil { dragScroll?.invalidate(); dragScroll = nil } } }
    private var dragScroll: Timer?

    private func cancelDrag() {
        guard let cancelled = activeDrag else { return }
        activeDrag = nil
        if cancelled.isOutside { onDragOutside?(cancelled.origin, nil) }
        needsLayout = true
    }

    func beginDrag(_ item: TabItemView, at point: NSPoint) {
        activeDrag = Drag(item: item, origin: item.index, offset: documentView.convert(point, from: self).x - item.frame.minX, point: point)
        documentView.addSubview(item)
        dragScroll?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, let drag = activeDrag, !drag.isOutside else { return }
            scrollAtEdge(drag.point)
            moveDraggedTab()
        }
        dragScroll = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func drag(to point: NSPoint, windowPoint: NSPoint) {
        guard let last = activeDrag else { return }
        let isOutside = point.y < -8
        activeDrag?.point = point
        activeDrag?.isOutside = isOutside
        if isOutside { onDragOutside?(last.origin, windowPoint); return }
        if last.isOutside { onDragOutside?(last.origin, nil) }
        moveDraggedTab()
    }

    func endDrag(windowPoint: NSPoint) {
        guard let ended = activeDrag else { return }
        activeDrag = nil
        needsLayout = true
        if ended.isOutside { onDropOutside?(ended.origin, windowPoint) }
        else if ended.item.index != ended.origin { onMove?(ended.origin, ended.item.index) }
    }

    private func scrollAtEdge(_ point: NSPoint) {
        guard geometry.isOverflowing, scrollView.frame.contains(point) else { return }
        if point.x < scrollView.frame.minX + 24 { scroll(by: -16) }
        else if point.x > scrollView.frame.maxX - 24 { scroll(by: 16) }
    }

    /// The tab follows the mouse, and the others make room for it.
    private func moveDraggedTab() {
        guard let drag = activeDrag else { return }
        let item = drag.item, x = documentView.convert(drag.point, from: self).x - drag.offset
        item.frame.origin.x = max(2, min(x, documentView.bounds.width - item.frame.width - 2))
        guard let target = geometry.targetIndex(atDocumentX: item.frame.midX), target != item.index else { return }
        items.remove(at: item.index)
        items.insert(item, at: target)
        for (index, item) in items.enumerated() { item.index = index }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }
}

/// Scrolls sideways with either wheel direction, and never by itself.
private final class TabScrollView: NSScrollView {
    var onScroll: ((CGFloat) -> Void)?
    override func scrollWheel(with event: NSEvent) {
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        onScroll?(-delta * (event.hasPreciseScrollingDeltas ? 1 : 12))
    }
}
