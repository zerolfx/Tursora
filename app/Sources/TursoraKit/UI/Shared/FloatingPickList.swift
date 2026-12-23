import AppKit

/// A rounded card floating over a window, with a list to pick from: the address
/// bar's candidates, or the command palette with its search field above. The
/// list itself never takes the focus, so typing keeps going into the field
/// while the arrow keys and clicks pick from it.
final class FloatingPickList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    final class Panel: NSPanel {
        fileprivate var takesKey = false
        override var canBecomeKey: Bool { takesKey }
        override var canBecomeMain: Bool { false }
    }

    /// A clip view that anchors its document at the top. The default clip
    /// view is not flipped, so a table that is shorter than (or exactly as
    /// tall as) the clip sits at the *bottom* — rows got cut off by the
    /// panel's edge.
    private final class FlippedClipView: NSClipView {
        override var isFlipped: Bool { true }
    }

    /// Table that reports clicks without wanting focus.
    private final class ClickTableView: NSTableView {
        var onClickRow: ((Int) -> Void)?
        override var acceptsFirstResponder: Bool { false }
        override func mouseDown(with event: NSEvent) {
            let row = self.row(at: convert(event.locationInWindow, from: nil))
            if row >= 0 { onClickRow?(row) }
        }
    }

    let panel: Panel
    let card = AdaptiveLayerView()
    let scroll = NSScrollView()
    let rowHeight: CGFloat
    private let table = ClickTableView()
    private var parentAppearance: NSKeyValueObservation?

    private(set) var rowCount = 0
    var rowView: ((NSTableView, Int) -> NSView)?
    var onClick: ((Int) -> Void)?

    init(level: NSWindow.Level, takesKey: Bool, cornerRadius: CGFloat, rowHeight: CGFloat) {
        self.rowHeight = rowHeight
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.takesKey = takesKey
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = level == .floating
        panel.level = level
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true

        card.layer?.cornerRadius = cornerRadius
        card.semanticBackgroundColor = .windowBackgroundColor
        card.semanticBorderColor = .separatorColor
        card.layer?.borderWidth = 1
        panel.contentView = card

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row")))
        table.headerView = nil
        table.style = .plain                 // .inset (the default) pads 5pt top and bottom
        table.rowSizeStyle = .custom         // honour rowHeight
        table.rowHeight = rowHeight
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .regular
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.onClickRow = { [weak self] row in self?.onClick?(row) }
        scroll.contentView = FlippedClipView()          // before documentView
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
    }

    deinit { hide() }

    // MARK: - Presentation

    func show(over window: NSWindow) {
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
            // Child windows do not inherit an explicit parent-window override.
            // Observe while shown so an already-open popup follows hot changes.
            parentAppearance = window.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] window, _ in
                self?.panel.appearance = window.effectiveAppearance
            }
        }
        panel.orderFront(nil)
    }

    func hide() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        parentAppearance = nil
    }

    func setFrame(_ frame: NSRect) {
        panel.setFrame(frame, display: false)
        // Settle geometry now, then pin the list to its top: the clip view
        // may still be scrolled from a previous, longer list.
        card.layoutSubtreeIfNeeded()
        table.tile()
        scroll.scrollContent(to: .zero)
    }

    // MARK: - Rows

    /// Asks for `count` rows afresh. Nothing is selected afterwards.
    func reload(rowCount count: Int) {
        rowCount = count
        table.reloadData()
        table.deselectAll(nil)
    }

    var selectedRow: Int? { (0..<rowCount).contains(table.selectedRow) ? table.selectedRow : nil }

    func select(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    /// ↑/↓ — wraps around; from no selection, ↓ picks the first and ↑ the last.
    func moveSelection(by delta: Int) {
        guard rowCount > 0 else { return }
        select(selectedRow.map { ($0 + delta + rowCount) % rowCount } ?? (delta > 0 ? 0 : rowCount - 1))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { rowView?(tableView, row) }

    /// For the smoke test: where the first row sits inside the card (y up),
    /// and the panel/clip/table heights.
    var geometryForTesting: (panelHeight: CGFloat, clipHeight: CGFloat, tableHeight: CGFloat, firstRow: NSRect) {
        let first = rowCount > 0 ? table.convert(table.rect(ofRow: 0), to: card) : .zero
        return (panel.frame.height, scroll.contentView.bounds.height, table.frame.height, first)
    }
}
