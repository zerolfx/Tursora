import AppKit

/// Dolphin-style URL navigator. Breadcrumb mode shows one button per path
/// segment with a `›` after each that lists that folder's subfolders (so you
/// can jump sideways without going up). Edit mode is a `PathField`.
/// Overflowing leading segments collapse into a `…` menu; the first segment is
/// always kept.
final class BreadcrumbBar: NSView {

    var url: URL? {
        get { textField.url }
        set {
            textField.url = newValue
            if !isEditing { rebuild() }
        }
    }
    var homeURL: URL {
        get { textField.homeURL }
        set { textField.homeURL = newValue }
    }
    var onNavigate: ((URL) -> Void)?
    /// Activate this navigator's pane before its field takes keyboard focus.
    var onBeginEditing: (() -> Void)?
    /// Called when editing ends for any reason, so focus can go back to the list.
    var onEndEditing: (() -> Void)?
    /// Files dropped on a breadcrumb segment: (urls, that segment's folder,
    /// the operation `DragAndDrop.dropOperation` decided on).
    var onDropFiles: (([URL], URL, NSDragOperation) -> Void)?

    let textField = PathField()
    var isEditing: Bool { textField.isEditing }
    private(set) var segments: [Segment] = []
    private(set) var segmentButtons: [NSButton] = []
    private var chevronButtons: [NSButton] = []
    private let overflowButton = NSButton(title: "…", target: nil, action: nil)
    private var foldedSegments = 0..<0
    private let dropHighlight = AdaptiveLayerView()
    private var hoverSegmentIndex: Int? { didSet { if hoverSegmentIndex != oldValue { updateDropHighlight() } } }

    struct Segment {
        let url: URL
        let title: String
        let icon: NSImage?
    }

    static let height: CGFloat = 30

    // MARK: - Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        textField.onCommit = { [weak self] in self?.onNavigate?($0) }
        textField.onEnd = { [weak self] returnFocus in
            self?.rebuild()
            if returnFocus { self?.onEndEditing?() }
        }
        addSubview(textField)
        overflowButton.target = self
        overflowButton.action = #selector(overflowClicked(_:))
        overflowButton.bezelStyle = .accessoryBarAction
        overflowButton.showsBorderOnlyWhileMouseInside = true
        overflowButton.toolTip = "Hidden segments"
        overflowButton.isHidden = true
        addSubview(overflowButton)
        dropHighlight.semanticBackgroundColor = .selectedContentBackgroundColor
        dropHighlight.alphaValue = 0.35
        dropHighlight.layer?.cornerRadius = 5
        dropHighlight.isHidden = true
        addSubview(dropHighlight, positioned: .below, relativeTo: nil)
        registerForDraggedTypes(FileDrop.types)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    // MARK: - Segments

    var segmentTitles: [String] { segments.map(\.title) }
    /// For tests: the visible segment buttons, left to right.
    var visibleSegmentFrames: [NSRect] { segmentButtons.filter { !$0.isHidden }.map(\.frame) }
    var visibleNavigationFrames: [NSRect] {
        (segmentButtons + chevronButtons + [overflowButton])
            .filter { !$0.isHidden }.map(\.frame)
    }
    var hasOverflowMenu: Bool { !overflowButton.isHidden }

    private func rebuild() {
        segmentButtons.forEach { $0.removeFromSuperview() }
        chevronButtons.forEach { $0.removeFromSuperview() }
        segmentButtons = []; chevronButtons = []
        segments = Self.segments(for: url, home: homeURL)

        for (i, seg) in segments.enumerated() {
            let b = NSButton(title: seg.title, target: self, action: #selector(segmentClicked(_:)))
            b.bezelStyle = .accessoryBarAction
            b.showsBorderOnlyWhileMouseInside = true
            b.tag = i
            b.lineBreakMode = .byTruncatingMiddle
            b.font = i == segments.count - 1
                ? .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
                : .systemFont(ofSize: NSFont.systemFontSize)
            if let icon = seg.icon {
                b.image = icon
                b.imagePosition = .imageLeading
            }
            b.toolTip = seg.url.path
            addSubview(b)
            segmentButtons.append(b)

            let c = NSButton(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Subfolders")!,
                             target: self, action: #selector(chevronClicked(_:)))
            c.bezelStyle = .accessoryBarAction
            c.showsBorderOnlyWhileMouseInside = true
            c.tag = i
            c.toolTip = "Subfolders of \(seg.title)"
            addSubview(c)
            chevronButtons.append(c)
        }
        needsLayout = true
    }

    static func segments(for url: URL?, home: URL) -> [Segment] {
        guard let url else { return [] }
        let archive = ArchiveWorkspace.shared.locate(url).archiveURL?.standardizedFileURL
        let path = url.itemPath
        let homePath = home.itemPath
        var out: [Segment] = []
        var components: [String]
        var base: URL
        if path.isPath(atOrInside: homePath) {
            base = home
            let icon = NSImage(systemSymbolName: "house", accessibilityDescription: "Home")
            out.append(Segment(url: home, title: home.lastPathComponent, icon: icon))
            components = String(path.dropFirst(homePath.count)).split(separator: "/").map(String.init)
        } else {
            base = URL(fileURLWithPath: "/")
            let volume = (try? base.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "/"
            let icon = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: volume)
            out.append(Segment(url: base, title: volume, icon: icon))
            components = path.split(separator: "/").map(String.init)
        }
        for c in components {
            base = base.appendingPathComponent(c)
            let isArchive = base.standardizedFileURL == archive
            let insideArchive = archive.map { base.pathComponents.starts(with: $0.pathComponents) } ?? false
            let title = insideArchive ? c : FileManager.default.displayName(atPath: base.path)
            let icon = isArchive ? NSImage(systemSymbolName: "doc.zipper", accessibilityDescription: "ZIP archive") : nil
            out.append(Segment(url: base, title: title, icon: icon))
        }
        return out
    }

    private static func navigationIcon(for url: URL) -> NSImage? {
        let location = ArchiveWorkspace.shared.locate(url)
        let image: NSImage?
        if url.isSameItem(as: location.archiveURL) {
            image = NSImage(systemSymbolName: "doc.zipper", accessibilityDescription: "ZIP archive")
        } else if location.isMounted {
            image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Folder")
        } else {
            return .fileIcon(url, size: 16)
        }
        image?.size = NSSize(width: 16, height: 16)
        return image
    }

    // MARK: - Layout (manual, so overflow folding is deterministic)

    override func layout() {
        super.layout()
        if isEditing {
            let height = BreadcrumbLayout.controlHeight
            textField.frame = NSRect(x: BreadcrumbLayout.inset, y: (bounds.height - height) / 2,
                                     width: bounds.width - BreadcrumbLayout.inset * 2, height: height)
            if textField.completion.isVisible { textField.completion.hide() }     // field moved; the list would be stale
            for button in segmentButtons + chevronButtons + [overflowButton] { place(button, nil) }
            return
        }
        let layout = BreadcrumbLayout(size: bounds.size, captionWidths: segmentButtons.map(\.fittingSize.width))
        foldedSegments = layout.folded
        place(overflowButton, layout.overflowFrame)
        for index in segments.indices {
            place(segmentButtons[index], layout.segmentFrames[index])
            place(chevronButtons[index], layout.chevronFrames[index])
        }
        updateDropHighlight()
    }

    /// Keep the view hierarchy and visibility stable across layout passes.
    /// Recreating the overflow button (or briefly unhiding the root's
    /// chevron) invalidates AppKit layout again in narrow split panes.
    private func place(_ button: NSButton, _ frame: NSRect?) {
        if button.isHidden != (frame == nil) { button.isHidden = frame == nil }
        if let frame, button.frame != frame { button.frame = frame }
    }

    // MARK: - Actions

    @objc private func segmentClicked(_ sender: NSButton) {
        guard segments.indices.contains(sender.tag) else { return }
        onNavigate?(segments[sender.tag].url)
    }

    @objc private func chevronClicked(_ sender: NSButton) {
        guard segments.indices.contains(sender.tag) else { return }
        let folder = segments[sender.tag].url
        let menu = subfolderMenu(of: folder, current: segments.indices.contains(sender.tag + 1) ? segments[sender.tag + 1].url : nil)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func overflowClicked(_ sender: NSButton) {
        let menu = NSMenu()
        for segment in segments[foldedSegments] { addRow(for: segment.url, titled: segment.title, to: menu) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    /// The sideways-jump menu: subfolders of `folder`, the one on the current path ticked.
    func subfolderMenu(of folder: URL, current: URL?) -> NSMenu {
        let menu = NSMenu()
        let names = PathCompleter.completions(for: folder.path + "/", cwd: folder, home: homeURL, includeLinks: false)
        if names.isEmpty {
            menu.addRow("No Subfolders", enabled: false) {}
            return menu
        }
        for name in names {
            let child = folder.appendingPathComponent(String(name.dropLast()))
            let isCurrent = child.isSameItem(as: current)
            addRow(for: child, titled: String(name.dropLast()), checked: isCurrent, to: menu)
        }
        return menu
    }

    private func addRow(for url: URL, titled title: String, checked: Bool = false, to menu: NSMenu) {
        menu.addRow(title, checked: checked) { [weak self] in self?.onNavigate?(url) }.image = Self.navigationIcon(for: url)
    }

    /// Clicking empty bar space enters edit mode, like Dolphin.
    override func mouseDown(with event: NSEvent) {
        if !isEditing { beginEditing() } else { super.mouseDown(with: event) }
    }

    // MARK: - Edit mode

    func beginEditing() {
        onBeginEditing?()
        textField.beginEditing()
    }

    func endEditing(returnFocus: Bool = true) { textField.endEditing(returnFocus: returnFocus) }

    // MARK: - Files dragged over the breadcrumb

    /// Each visible segment is a drop target for the folder it names, using the
    /// same rule as the list, grid, sidebar, folder tree and tab strip. The
    /// "…" overflow menu's hidden segments are not targets.
    func segmentIndex(at point: NSPoint) -> Int? {
        guard !isEditing else { return nil }
        for (i, button) in segmentButtons.enumerated() where !button.isHidden {
            if button.frame.contains(point) { return i }
        }
        return nil
    }

    /// The operation a drop on `index` would perform, or none.
    func dropOperation(for urls: [URL], atSegment index: Int?, sourceMask: NSDragOperation) -> NSDragOperation {
        guard !isEditing, let index, segments.indices.contains(index), !urls.isEmpty else { return [] }
        return DragAndDrop.dropOperation(for: urls, into: segments[index].url, sourceMask: sourceMask)
    }

    /// Hands an accepted drop to the browser; the view never touches files.
    @discardableResult
    func performDrop(urls: [URL], sourceMask: NSDragOperation, onSegment index: Int?) -> Bool {
        let op = dropOperation(for: urls, atSegment: index, sourceMask: sourceMask)
        guard !op.isEmpty, let index, segments.indices.contains(index) else { return false }
        onDropFiles?(urls, segments[index].url, op)
        return true
    }

    private func updateDropHighlight() {
        guard let index = hoverSegmentIndex, segmentButtons.indices.contains(index), !segmentButtons[index].isHidden else {
            dropHighlight.isHidden = true
            return
        }
        dropHighlight.frame = segmentButtons[index].frame.insetBy(dx: -1, dy: -1)
        dropHighlight.isHidden = false
    }

    private func endDropHover() { hoverSegmentIndex = nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = sender.fileURLs
        let index = segmentIndex(at: convert(sender.draggingLocation, from: nil))
        let mask = sender.draggingSourceOperationMask
        let op = dropOperation(for: urls, atSegment: index, sourceMask: mask)
        hoverSegmentIndex = op.isEmpty ? nil : index
        return DragAndDrop.validationOperation(op, sourceMask: mask)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { endDropHover() }
    override func draggingEnded(_ sender: NSDraggingInfo) { endDropHover() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let index = segmentIndex(at: convert(sender.draggingLocation, from: nil))
        endDropHover()
        return performDrop(urls: sender.fileURLs, sourceMask: sender.draggingSourceOperationMask, onSegment: index)
    }
}
