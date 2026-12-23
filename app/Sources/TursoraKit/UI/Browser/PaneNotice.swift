import AppKit

/// A pane-local strip with a message, its explanation and what can be done
/// about it. The listing under it stays usable, and no modal ever appears: a
/// headless run would hang on one.
class PaneNotice: NSView {
    let messageLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let controls = NSStackView.row([])
    /// The buttons stand in a column when the strip is narrower than this.
    fileprivate(set) var minimumRowWidth: CGFloat = 0 { didSet { layOutControls() } }

    fileprivate init(controls: [NSView]) {
        super.init(frame: .zero)
        messageLabel.font = .systemFont(ofSize: 12, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 3
        detailLabel.lineBreakMode = .byTruncatingTail
        for control in controls {
            if let button = control as? NSButton {
                button.controlSize = .small
                button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            }
            self.controls.addArrangedSubview(control)
        }
        let stack = NSStackView.column([messageLabel, detailLabel, self.controls], spacing: 6)
        stack.stretch([messageLabel, detailLabel])
        pinToEdges(stack, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
    }
    required init?(coder: NSCoder) { fatalError() }

    fileprivate func setMessage(_ message: String, about url: URL, detail: String? = nil, error: Error? = nil) {
        messageLabel.stringValue = message
        messageLabel.toolTip = url.path
        detailLabel.stringValue = [detail, error?.localizedDescription].compactMap { $0 }.joined(separator: "\n")
        detailLabel.toolTip = error?.localizedDescription
        detailLabel.isHidden = detailLabel.stringValue.isEmpty
    }

    private func layOutControls() {
        let column = bounds.width < minimumRowWidth
        let orientation: NSUserInterfaceLayoutOrientation = column ? .vertical : .horizontal
        guard controls.orientation != orientation else { return }
        controls.orientation = orientation
        controls.alignment = column ? .leading : .centerY
    }

    override func layout() {
        layOutControls()
        super.layout()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill(); bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}

/// Progress of opening a ZIP, and the ways on when that failed.
final class ArchiveNavigationNotice: PaneNotice {
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    let enclosingFolderButton = NSButton(title: "Open Enclosing Folder", target: nil, action: nil)
    private let spinner = NSProgressIndicator()

    init() {
        spinner.style = .spinning
        spinner.controlSize = .small
        super.init(controls: [spinner, cancelButton, retryButton, enclosingFolderButton])
        NSLayoutConstraint.activate([
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func showOpening(_ archive: URL) {
        setMessage("Opening \(archive.lastPathComponent)…", about: archive)
        setFailed(false)
        spinner.startAnimation(nil)
    }

    func showFailure(_ archive: URL, error: Error) {
        setMessage("Cannot open \(archive.lastPathComponent)", about: archive, error: error)
        setFailed(true)
        spinner.stopAnimation(nil)
    }

    private func setFailed(_ failed: Bool) {
        minimumRowWidth = failed ? 300 : 0
        spinner.isHidden = failed
        cancelButton.isHidden = failed
        retryButton.isHidden = !failed
        enclosingFolderButton.isHidden = !failed
    }
}

/// A location refused because Tursora lacks Full Disk Access.
final class LocationNotice: PaneNotice {
    let settingsButton = NSButton(title: "Open Privacy Settings", target: nil, action: nil)
    let retryButton = NSButton(title: "Try Again", target: nil, action: nil)
    /// What the banner is about, so the pane can list the same folder again.
    let url: URL

    /// Wording is Tursora's own: Finder never shows this banner (it is the
    /// system file manager and always has the access). Recorded as inferred in
    /// docs/research/trash.md.
    static func accessDeniedMessage(for url: URL) -> String {
        "Tursora doesn’t have permission to open “\(url.lastPathComponent)”."
    }
    static let accessDeniedDetail =
        "Give Tursora Full Disk Access in Privacy & Security settings, then try again."

    init(accessDeniedTo url: URL, error: Error) {
        self.url = url
        super.init(controls: [settingsButton, retryButton])
        minimumRowWidth = 340
        setMessage(Self.accessDeniedMessage(for: url), about: url, detail: Self.accessDeniedDetail, error: error)
        toolTip = error.localizedDescription
    }
    required init?(coder: NSCoder) { fatalError() }
}
