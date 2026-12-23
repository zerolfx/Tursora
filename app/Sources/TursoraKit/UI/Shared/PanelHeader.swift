import AppKit

/// The strip at the top of a docked panel: its title, and a button that hides
/// the panel. A panel's own controls go in front of `closeButton`.
final class PanelHeader: NSStackView {
    let titleLabel: NSTextField
    let closeButton: NSButton

    init(title: String, closeLabel: String, target: AnyObject, action: Selector) {
        titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        closeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: closeLabel)!,
                               target: target, action: action)
        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.toolTip = closeLabel
        super.init(frame: .zero)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for view in [titleLabel, spacer, closeButton] { addArrangedSubview(view) }
        spacing = 10
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Fills `panel` with this header and `content` under it.
    func install(in panel: NSView, above content: NSView) {
        for view in [self, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            panel.addSubview(view)
        }
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 10),
            trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -10),
            topAnchor.constraint(equalTo: panel.topAnchor, constant: 5),
            heightAnchor.constraint(equalToConstant: 24),
            content.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            content.topAnchor.constraint(equalTo: bottomAnchor, constant: 4),
            content.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        ])
    }
}
