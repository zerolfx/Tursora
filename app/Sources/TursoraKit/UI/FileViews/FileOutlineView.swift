import AppKit

/// NSOutlineView with the keys and clicks Finder gives a file list: Return
/// renames, Space previews, middle click opens a folder in a new tab, and a
/// click on the name of the single selected row starts a rename after the
/// double-click interval — unless a double-click, drag or selection change
/// arrives first.
final class FileOutlineView: SpringLoadingOutlineView {
    weak var fileView: FileListViewController?
    private var pendingRename: DispatchWorkItem?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        fileView?.backingScaleMayHaveChanged()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        fileView?.backingScaleMayHaveChanged()
    }

    override func scrollWheel(with event: NSEvent) {
        if fileView?.handleScroll(event) != true { super.scrollWheel(with: event) }
    }
    override func magnify(with event: NSEvent) { fileView?.handleMagnify(event) }
    override func keyDown(with event: NSEvent) {
        if fileView?.handleKey(event) != true { super.keyDown(with: event) }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { fileView?.onFocus?() }
        return ok
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        if let fileView, let item = fileView.item(atRow: row(at: convert(event.locationInWindow, from: nil))) {
            fileView.onOpenInNewTab?(item)
        }
    }

    override func mouseDown(with event: NSEvent) {
        cancelPendingRename()
        dragSessionBegan = false
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        let candidate = renameCandidate(row: row, point: point, event: event)
        let downAt = NSEvent.mouseLocation                    // screen coordinates, timing-independent
        super.mouseDown(with: event)      // selection, drag, double-click
        let travelled = hypot(NSEvent.mouseLocation.x - downAt.x, NSEvent.mouseLocation.y - downAt.y)
        guard renameAllowedAfterMouseUp(candidate: candidate, pointerTravelled: travelled) else { return }
        scheduleRename(row: row)
    }

    /// Set by the data source when a drag session starts or ends. Whether that
    /// happens before or after mouseDown returns must not matter, so it both
    /// blocks a rename that is not yet scheduled and cancels one that is.
    private var dragSessionBegan = false
    func noteDragSessionBegan() {
        dragSessionBegan = true
        cancelPendingRename()
    }
    func noteDragSessionEnded() { cancelPendingRename() }

    /// A rename may follow a click only if no drag session began and the
    /// pointer did not move past the drag threshold between down and up.
    func renameAllowedAfterMouseUp(candidate: Bool, pointerTravelled: CGFloat) -> Bool {
        defer { dragSessionBegan = false }
        return candidate && !dragSessionBegan && pointerTravelled <= 3
    }

    /// Finder's rule: a plain single click on the *name* of the one row that
    /// is already the sole selection.
    func renameCandidate(row: Int, point: NSPoint, event: NSEvent) -> Bool {
        guard let fileView, let item = fileView.item(atRow: row), fileView.canRename(item), event.clickCount == 1,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
              selectedRowIndexes == IndexSet(integer: row),
              let name = outlineTableColumn, let nameColumn = tableColumns.firstIndex(of: name),
              column(at: point) == nameColumn,
              let cell = view(atColumn: nameColumn, row: row, makeIfNecessary: false) as? NSTableCellView,
              let field = cell.textField else { return false }
        return field.frame.contains(convert(point, to: cell))
    }

    func scheduleRename(row: Int, after delay: TimeInterval = NSEvent.doubleClickInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.dragSessionBegan, self.selectedRowIndexes == IndexSet(integer: row) else { return }
            self.pendingRename = nil
            if let item = self.fileView?.item(atRow: row) { self.fileView?.beginRename(item: item) }
        }
        pendingRename = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    var hasPendingRename: Bool { pendingRename != nil }

    func cancelPendingRename() {
        pendingRename?.cancel()
        pendingRename = nil
    }
}

/// Table resize notifications also describe automatic layout. Record only
/// changes made during the header's native mouse tracking, after it finishes.
final class FileListHeaderView: NSTableHeaderView {
    var onUserResizedColumns: (([String: Double]) -> Void)?
    override func mouseDown(with event: NSEvent) {
        let before = tableView?.tableColumns.map { ($0.identifier.rawValue, $0.width) } ?? []
        super.mouseDown(with: event)
        var changed: [String: Double] = [:]
        for (identifier, width) in before {
            if let column = tableView?.tableColumn(withIdentifier: .init(identifier)), abs(column.width - width) > 0.5 {
                changed[identifier] = Double(column.width)
            }
        }
        if !changed.isEmpty { onUserResizedColumns?(changed) }
    }
}
