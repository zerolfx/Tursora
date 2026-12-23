import AppKit

/// Translucent accent block over the half of the content area a dragged tab
/// would split into.
final class SplitDropOverlay: NSView {
    private(set) var side: PaneSide?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }    // never intercept the mouse

    func show(_ side: PaneSide?) {
        self.side = side
        isHidden = side == nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let side else { return }
        let half = NSRect(x: side == .left ? 0 : bounds.midX, y: 0, width: bounds.width / 2, height: bounds.height)
        let path = NSBezierPath(roundedRect: half.insetBy(dx: 6, dy: 6), xRadius: 8, yRadius: 8)
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill(); path.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.6).setStroke(); path.lineWidth = 2; path.stroke()
    }
}
