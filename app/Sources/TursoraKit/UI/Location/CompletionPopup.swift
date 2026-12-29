import AppKit

/// The folder names that complete what is typed, under the address bar's text field.
final class CompletionPopup {
    var onChoose: ((String) -> Void)?
    private(set) var candidates: [String] = []
    let list = FloatingPickList(level: .popUpMenu, takesKey: false, cornerRadius: 8, rowHeight: 22)
    private static let padding: CGFloat = 4, maximumRows = 8

    init() {
        list.card.pinToEdges(list.scroll, insets: NSEdgeInsets(top: Self.padding, left: 0, bottom: Self.padding, right: 0))
        list.rowView = { [unowned self] table, row in
            let id = NSUserInterfaceItemIdentifier("candidate")
            let cell = (table.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? NSTableCellView.make(identifier: id, withIcon: true)
            let name = candidates[row]
            cell.textField?.stringValue = name.hasSuffix("/") ? String(name.dropLast()) : name
            cell.imageView?.image = NSWorkspace.shared.icon(for: .folder)
            return cell
        }
        list.onClick = { [unowned self] row in onChoose?(candidates[row]) }
    }

    var isVisible: Bool { list.panel.isVisible }
    var selectedCandidate: String? { list.selectedRow.map { candidates[$0] } }

    /// Show `candidates` in a list anchored under `fieldRectOnScreen`.
    func show(_ candidates: [String], below fieldRectOnScreen: NSRect, in window: NSWindow) {
        self.candidates = candidates
        list.reload(rowCount: candidates.count)
        guard !candidates.isEmpty else { hide(); return }
        let height = CGFloat(min(candidates.count, Self.maximumRows)) * list.rowHeight + 2 * Self.padding
        list.setFrame(NSRect(x: fieldRectOnScreen.minX, y: fieldRectOnScreen.minY - height - 2,
                             width: max(fieldRectOnScreen.width, 160), height: height))
        list.show(over: window)
    }

    func hide() { list.hide() }
    func moveSelection(by delta: Int) { list.moveSelection(by: delta) }
}
