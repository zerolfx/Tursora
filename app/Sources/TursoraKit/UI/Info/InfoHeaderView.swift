import AppKit

/// The top of an Info window: icon, name, size, "Modified:" — Finder's InfoWindowSimpleHeaderView.
final class InfoHeaderView: NSView {
    let name: NSTextField
    /// "--" until the size is known.
    let size = NSTextField(labelWithString: "--")

    init(urls: [URL]) {
        let url = urls[0], isSummary = urls.count > 1
        name = NSTextField(wrappingLabelWithString: isSummary ? "\(urls.count) items" : url.lastPathComponent)
        super.init(frame: .zero)
        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.image = isSummary ? NSImage(named: NSImage.multipleDocumentsName) : .fileIcon(url, size: 64)
        name.font = .systemFont(ofSize: 13, weight: .bold)
        name.maximumNumberOfLines = 2
        name.lineBreakMode = .byTruncatingMiddle
        name.isSelectable = true
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        size.font = .systemFont(ofSize: 13, weight: .semibold)
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        let modified = NSTextField(labelWithString: "Modified: \(FileInfo.dateString(FileItem(url: url)?.modificationDate))")
        modified.font = InfoPane.font
        modified.textColor = .secondaryLabelColor
        modified.isHidden = isSummary

        let title = NSStackView(views: [name, size])
        title.alignment = .firstBaseline
        let text = NSStackView.column([title, modified], spacing: 2)
        text.stretch([title])
        for view in [icon, text] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),
            icon.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            text.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            text.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}
