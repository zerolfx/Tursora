import AppKit

/// Where the parts of an icon go in a cell of a given width. The grid sizes
/// its cells by the same numbers.
struct IconCellMetrics {
    let iconFrame, labelFrame, locationFrame: NSRect

    init(iconSize: CGFloat, width: CGFloat) {
        let drawnSize = min(iconSize, max(1, width - 16))
        iconFrame = NSRect(x: (width - drawnSize) / 2, y: 4, width: drawnSize, height: drawnSize)
        labelFrame = NSRect(x: 4, y: iconFrame.maxY + 4, width: width - 8, height: iconSize < 48 ? 30 : 34)
        locationFrame = NSRect(x: 4, y: labelFrame.maxY, width: width - 8, height: 28)
    }

    /// Around the cells of a group.
    static let margin: CGFloat = 12

    /// The size of a cell in a grid of this width, which is 0 while not known.
    static func itemSize(iconSize: CGFloat, gridWidth: CGFloat, showsLocation: Bool) -> NSSize {
        let preferred = max(iconSize + 28, 96)
        let width = gridWidth > 0 ? min(preferred, max(1, gridWidth - 2 * margin)) : preferred
        return NSSize(width: width, height: Self(iconSize: iconSize, width: width).labelFrame.maxY + (showsLocation ? 30 : 0))
    }
}

/// One icon: image above a two-line label; Finder-style selection (a tint
/// behind the icon, a filled pill behind the label).
final class FileCollectionItem: NSCollectionViewItem {

    let iconView = NSImageView()
    let label = NSTextField(wrappingLabelWithString: "")
    let locationLabel = NSTextField(wrappingLabelWithString: "")
    var onDoubleClick: (() -> Void)?
    var onCommandDoubleClick: (() -> Void)?
    var onMiddleClick: (() -> Void)?
    private var iconSize: CGFloat = 64
    /// The request this cell's thumbnail was asked for with, to withdraw it.
    var thumbnailToken: ThumbnailToken?
    private var faded = false

    private final class ItemView: NSView {
        weak var owner: FileCollectionItem?
        var selected = false { didSet { needsDisplay = true } }
        var emphasized = true { didSet { needsDisplay = true } }
        var iconFrame = NSRect.zero
        var labelFrame = NSRect.zero

        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard selected else { return }
            let tint: NSColor = emphasized ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
            tint.withAlphaComponent(emphasized ? 0.28 : 0.35).setFill()
            NSBezierPath(roundedRect: iconFrame.insetBy(dx: -6, dy: -6), xRadius: 8, yRadius: 8).fill()
            tint.setFill()
            NSBezierPath(roundedRect: labelFrame.insetBy(dx: -4, dy: -1), xRadius: 6, yRadius: 6).fill()
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                if event.modifierFlags.contains(.command) { owner?.onCommandDoubleClick?() } else { owner?.onDoubleClick?() }
                return
            }
            super.mouseDown(with: event)
        }
        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber == 2 { owner?.onMiddleClick?() } else { super.otherMouseDown(with: event) }
        }
    }

    override func loadView() {
        let v = ItemView()
        v.owner = self
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.imageAlignment = .alignCenter
        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        label.cell?.truncatesLastVisibleLine = true
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBordered = false
        label.focusRingType = .none
        v.addSubview(iconView)
        v.addSubview(label)
        locationLabel.alignment = .center
        locationLabel.font = .systemFont(ofSize: 10)
        locationLabel.textColor = .secondaryLabelColor
        locationLabel.maximumNumberOfLines = 2
        locationLabel.lineBreakMode = .byTruncatingMiddle
        v.addSubview(locationLabel)
        view = v
    }

    override var isSelected: Bool { didSet { refreshAppearance() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { refreshAppearance() } }

    func configure(item: FileItem, iconSize: CGFloat, faded: Bool, showsLocation: Bool = false) {
        thumbnailToken = nil
        self.iconSize = iconSize
        self.faded = faded
        iconView.image = item.icon(size: iconSize)
        label.stringValue = item.displayName
        label.font = .systemFont(ofSize: iconSize < 48 ? 11 : 12)
        locationLabel.isHidden = !showsLocation
        locationLabel.stringValue = (item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        view.toolTip = showsLocation ? item.url.path : item.name
        layoutSubviews()
        refreshAppearance()
    }

    private func layoutSubviews() {
        guard let v = view as? ItemView else { return }
        let metrics = IconCellMetrics(iconSize: iconSize, width: v.bounds.width)
        iconView.frame = metrics.iconFrame
        label.frame = metrics.labelFrame
        locationLabel.frame = metrics.locationFrame
        v.iconFrame = metrics.iconFrame
        v.labelFrame = label.frame.insetBy(dx: max(0, (metrics.labelFrame.width - textWidth()) / 2), dy: 0)
    }

    private func textWidth() -> CGFloat {
        let size = (label.stringValue as NSString).size(withAttributes: [.font: label.font ?? .systemFont(ofSize: 12)])
        return min(size.width + 4, view.bounds.width - 8)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutSubviews()
    }

    func refreshAppearance() {
        guard let v = view as? ItemView else { return }
        let emphasized = view.window?.firstResponder === collectionView && (view.window?.isKeyWindow ?? false)
        v.emphasized = emphasized
        v.selected = isSelected || highlightState == .asDropTarget
        label.textColor = (isSelected && emphasized) ? .alternateSelectedControlTextColor : .labelColor
        view.alphaValue = faded ? 0.45 : 1
        v.needsDisplay = true
    }
}

/// Finder's group header in icon view: a sticky title strip above each section.
final class GroupHeaderView: NSView, NSCollectionViewElement {
    static let height: CGFloat = 28
    private let label = NSTextField(labelWithString: "")
    var title: String = "" { didSet { label.stringValue = title } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold)
        label.textColor = .secondaryLabelColor
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 12, y: (bounds.height - 16) / 2, width: bounds.width - 24, height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.withAlphaComponent(0.92).setFill(); bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 12, y: 0, width: bounds.width - 24, height: 1).fill()
    }
}
