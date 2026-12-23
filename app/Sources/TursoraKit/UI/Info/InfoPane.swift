import AppKit

/// What one section of an Info window shows and changes. A pane acts on the
/// item it was built for, never on whatever the window shows by the time a
/// sheet or a deferred click lands; only a rename of that item moves `url`.
class InfoPane: NSObject {
    static let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

    let key: String
    let title: String
    var url: URL
    /// Where its sheets and alerts go. The content has no window while its section is collapsed.
    private(set) weak var window: NSWindow?
    private(set) lazy var content = makeContent()
    /// Called once text typed here has been committed.
    var onEndEditing: () -> Void = {}
    /// The value of each label/value row, by its label.
    private(set) var values: [String: NSTextField] = [:]
    private var wrappingTexts: [NSTextField] = []

    init(key: String, title: String, url: URL, window: NSWindow?) {
        self.key = key
        self.title = title
        self.url = url
        self.window = window
    }

    // MARK: - For a pane to override

    func makeContent() -> NSView { NSView() }
    /// True while text is being typed here.
    var isEditing: Bool { false }
    /// Writes text edited here that has not reached the item yet.
    func saveEdits() {}
    /// The window is done with the pane.
    func close() {}

    // MARK: - Changing the item

    /// Changes the item and tells every view of its folder. When that fails, says why and returns false.
    @discardableResult
    func change(_ edit: (URL) throws -> Void) -> Bool {
        do {
            try edit(url)
        } catch {
            report(error)
            return false
        }
        DirectoryChanges.post([url.deletingLastPathComponent()])
        return true
    }

    func report(_ error: Error) { Alerts.report(error, context: "info window", on: window) }

    // MARK: - Rows

    /// Finder's label/value rows: labels right-aligned in a fixed column.
    func grid(_ rows: [(String, String)]) -> NSGridView {
        let grid = NSGridView(numberOfColumns: 2, rows: 0)
        grid.rowSpacing = 4
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 84
        grid.column(at: 1).xPlacement = .fill
        for (label, text) in rows {
            let caption = NSTextField(labelWithString: label + ":")
            caption.font = Self.font
            caption.textColor = .secondaryLabelColor
            caption.alignment = .right
            let value = wrappingText(text)
            values[label] = value
            grid.addRow(with: [caption, value])
        }
        return grid
    }

    func wrappingText(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = Self.font
        field.isSelectable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        wrappingTexts.append(field)
        return field
    }

    /// Wrapping text follows the width of the window.
    func wrapTexts(inWindowOfWidth windowWidth: CGFloat) {
        let width = max(100, windowWidth - 32 - 84 - 8)
        for text in wrappingTexts where text.preferredMaxLayoutWidth != width { text.preferredMaxLayoutWidth = width }
    }
}

/// Label/value rows and nothing to change.
final class InfoFactsPane: InfoPane {
    private let facts: [(String, String)]

    init(key: String, title: String, facts: [(String, String)], url: URL, window: NSWindow?) {
        self.facts = facts
        super.init(key: key, title: title, url: url, window: window)
    }

    override func makeContent() -> NSView { grid(facts) }
}
