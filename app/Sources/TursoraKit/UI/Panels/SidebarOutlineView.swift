import AppKit

/// The source list of Places and of the Folders panel: one column, no header.
///
/// A context click identifies its row without navigating there first. AppKit's
/// clickedRow is not a persistent menu target, so capture the hit before tracking.
final class SidebarOutlineView: SpringLoadingOutlineView {
    /// Accessibility offers Show Menu only for a view that has a menu of its own.
    /// It then asks `menu(for:)` about the selected row, so that one stays empty.
    var contextMenuForRow: ((Int) -> NSMenu?)? { didSet { menu = NSMenu() } }

    convenience init() {
        self.init(frame: .zero)
        let column = NSTableColumn(identifier: .init("main"))
        addTableColumn(column)
        outlineTableColumn = column
        headerView = nil
        style = .sourceList
        rowSizeStyle = .default
    }

    /// The material the list stands on.
    static func background() -> NSVisualEffectView {
        let background = NSVisualEffectView()
        background.material = .sidebar
        background.blendingMode = .behindWindow
        return background
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuForRow?(row(at: convert(event.locationInWindow, from: nil)))
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
        else { super.mouseDown(with: event) }
    }
}
