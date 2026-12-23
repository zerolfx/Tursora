import AppKit

/// One palette row: the title with its matched characters emphasised, then the
/// command's category and its current shortcut, dimmed when unavailable.
final class PaletteRowView: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let category = NSTextField(labelWithString: "")
    private let shortcut = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        title.lineBreakMode = .byTruncatingMiddle
        title.font = .systemFont(ofSize: 13)
        textField = title
        category.font = .systemFont(ofSize: 11)
        category.textColor = .secondaryLabelColor
        category.lineBreakMode = .byTruncatingTail
        shortcut.font = .systemFont(ofSize: 12)
        shortcut.textColor = .secondaryLabelColor
        shortcut.alignment = .right
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        category.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        for view in [title, category, shortcut] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            category.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 8),
            category.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcut.leadingAnchor.constraint(equalTo: category.trailingAnchor, constant: 8),
            shortcut.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            shortcut.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(_ match: PaletteMatch, enabled: Bool) {
        let colour: NSColor = enabled ? .labelColor : .disabledControlTextColor
        let secondary: NSColor = enabled ? .secondaryLabelColor : .tertiaryLabelColor
        let text = NSMutableAttributedString(string: match.entry.title, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: colour,
        ])
        let characters = Array(match.entry.title)
        for offset in match.matchedOffsets where characters.indices.contains(offset) {
            let start = String(characters[0..<offset]).utf16.count
            let length = String(characters[offset]).utf16.count
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .bold),
                              range: NSRange(location: start, length: length))
        }
        title.attributedStringValue = text
        category.stringValue = match.entry.category
        category.textColor = secondary
        shortcut.stringValue = match.entry.shortcut
        shortcut.textColor = secondary
    }
}
