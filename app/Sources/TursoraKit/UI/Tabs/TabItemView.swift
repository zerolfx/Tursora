import AppKit

/// One tab in the strip: its name, or the two names of a split tab, and the
/// close button. The strip acts on what the mouse does here.
final class TabItemView: NSView {
    unowned let bar: TabBarView
    var index = 0
    var title = TabTitle("") {
        didSet {
            label.stringValue = title.left
            trailingLabel.stringValue = title.right ?? ""
            trailingLabel.isHidden = !title.isSplit
            setAccessibilityLabel(title.accessibilityLabel)
            needsLayout = true
            needsDisplay = true
        }
    }
    /// Text height, the close button's reserved width on both sides, and the
    /// room the drawn divider takes between the two halves of a split name.
    static let titleHeight: CGFloat = 16
    static let titleInset: CGFloat = 28
    static let titlePadding: CGFloat = 6
    private static let titleFont = NSFont.systemFont(ofSize: 12)

    /// Every title label is built here, so the field a measurement is taken
    /// from cannot drift from the fields that actually render.
    private static func makeTitleField() -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = titleFont
        field.lineBreakMode = .byTruncatingMiddle
        field.alignment = .center
        field.setAccessibilityElement(false)
        return field
    }

    /// A truncating cell clips before its text reaches the frame edge, so a
    /// label framed at the raw glyph width renders an ellipsis even in a tab
    /// with room to spare. `intrinsicContentSize` does not cover it either: it
    /// reports only half the shortfall. Rather than hardcode the 8 pt this
    /// machine wants, ask a real cell where it stops offering to expand — which
    /// on measurement is exactly the width at which the whole string renders.
    private static let labelInset: CGFloat = {
        let probe = makeTitleField()
        probe.stringValue = "Mwq"
        let glyphs = ceil(("Mwq" as NSString).size(withAttributes: [.font: titleFont]).width)
        for extra in stride(from: CGFloat(0), through: 24, by: 1) {
            probe.frame = NSRect(x: 0, y: 0, width: glyphs + extra, height: titleHeight)
            if probe.cell?.expansionFrame(withFrame: probe.bounds, in: probe).isEmpty ?? true { return extra }
        }
        return 8
    }()

    /// The width this title needs with nothing truncated, including the room
    /// the drawn rule takes between the two halves of a split name.
    static func naturalWidth(for title: TabTitle) -> CGFloat {
        var content = textWidth(title.left)
        if let right = title.right { content += textWidth(right) + TabBarView.titleDividerSpan }
        return content + (titleInset + titlePadding) * 2
    }
    var isSelected = false {
        didSet { refreshAppearance(); setAccessibilityValue(isSelected ? 1 : 0) }
    }
    var isDropTarget = false { didSet { needsDisplay = true } }
    let label = TabItemView.makeTitleField()
    let trailingLabel = TabItemView.makeTitleField()
    /// Set by `layout()`; nil for a tab that is not split.
    private(set) var dividerFrame: NSRect?
    let closeButton = NSButton()
    var hovered = false {
        didSet { needsDisplay = true; closeButton.isHidden = !hovered }
    }
    private var tracking: NSTrackingArea?
    private var dragStart: NSPoint?
    private var didDrag = false

    init(bar: TabBarView) {
        self.bar = bar
        super.init(frame: .zero)
        wantsLayer = true
        for field in [label, trailingLabel] { addSubview(field) }
        trailingLabel.isHidden = true
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")
        closeButton.symbolConfiguration = .init(pointSize: 9, weight: .medium)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.isHidden = true
        closeButton.toolTip = "Close Tab"
        addSubview(closeButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Close Tab", target: self, selector: #selector(accessibilityCloseTab))])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        closeButton.frame = NSRect(x: 4, y: (bounds.height - 20) / 2, width: 20, height: 20)
        let content = NSRect(x: Self.titleInset, y: (bounds.height - Self.titleHeight) / 2,
                             width: max(0, bounds.width - Self.titleInset * 2), height: Self.titleHeight)
        guard let right = title.right else {
            label.frame = content
            trailingLabel.frame = .zero
            dividerFrame = nil
            return
        }
        let text = max(0, content.width - TabBarView.titleDividerSpan)
        let leftNatural = Self.textWidth(title.left), rightNatural = Self.textWidth(right)
        // Each half keeps its natural width while both fit. When they do not, a
        // half that needs less than its share keeps all of it and the other
        // takes the rest, so a short name is never truncated next to a long one.
        let half = text / 2
        var leftWidth = leftNatural, rightWidth = rightNatural
        if leftNatural + rightNatural > text {
            if leftNatural <= half { rightWidth = text - leftNatural }
            else if rightNatural <= half { leftWidth = text - rightNatural }
            else { leftWidth = half; rightWidth = text - half }
        }
        let originX = content.minX + max(0, (content.width - leftWidth - rightWidth - TabBarView.titleDividerSpan) / 2)
        label.frame = NSRect(x: originX, y: content.minY, width: leftWidth, height: content.height)
        let dividerX = originX + leftWidth + TabBarView.titleDividerGap
        // The rule runs the whole height of the tab, flush with the selected
        // pill's outline, so it cannot be mistaken for a letterform.
        dividerFrame = NSRect(x: dividerX, y: 0.5, width: TabBarView.titleDividerWidth, height: max(0, bounds.height - 1))
        trailingLabel.frame = NSRect(x: dividerX + TabBarView.titleDividerWidth + TabBarView.titleDividerGap, y: content.minY,
                                     width: rightWidth, height: content.height)
    }

    /// What a label needs to render `value` whole: its glyphs plus the inset a
    /// truncating cell keeps. Framing a field at the glyph width alone
    /// truncates it, which is the ellipsis D78 exists to remove.
    static func textWidth(_ value: String) -> CGFloat {
        ceil((value as NSString).size(withAttributes: [.font: titleFont]).width) + labelInset
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    func refreshAppearance() {
        needsDisplay = true
        label.textColor = isSelected ? bar.colors.selectedText : bar.colors.inactiveText
        trailingLabel.textColor = label.textColor
        closeButton.contentTintColor = bar.colors.selectedText
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = bar.colors
        let surface = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: surface, xRadius: surface.height / 2, yRadius: surface.height / 2)
        if isSelected {
            palette.selectedFill.setFill(); path.fill()
            palette.selectedBorder.setStroke(); path.lineWidth = 0.5; path.stroke()
        } else if hovered {
            palette.hoverFill.setFill(); path.fill()
        } else if index > 0 && index - 1 != bar.selectedIndex {
            palette.divider.setFill()
            NSRect(x: 0, y: 8, width: 0.5, height: max(0, bounds.height - 16)).fill()
        }
        if let dividerFrame {
            (isSelected ? palette.titleDivider : palette.inactiveTitleDivider).setFill()
            dividerFrame.fill()
        }
        if isDropTarget {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill(); path.fill()
            NSColor.controlAccentColor.setStroke(); path.lineWidth = 2; path.stroke()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { bar.menuForTab?(index) }
    @objc private func closeClicked() { bar.close(self) }
    @objc private func accessibilityCloseTab() -> Bool { bar.close(self); return true }
    override func accessibilityPerformPress() -> Bool { bar.select(self); return true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        dragStart = bar.convert(event.locationInWindow, from: nil)
        didDrag = false
    }
    override func mouseDragged(with event: NSEvent) {
        let point = bar.convert(event.locationInWindow, from: nil)
        if !didDrag, let start = dragStart, hypot(point.x - start.x, point.y - start.y) > 4 {
            didDrag = true
            bar.beginDrag(self, at: start)
        }
        if didDrag { bar.drag(to: point, windowPoint: event.locationInWindow) }
    }
    override func mouseUp(with event: NSEvent) {
        if didDrag { bar.endDrag(windowPoint: event.locationInWindow) }
        else if dragStart != nil { bar.select(self) }
        dragStart = nil; didDrag = false
    }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { bar.close(self) } else { super.otherMouseDown(with: event) }
    }
}
