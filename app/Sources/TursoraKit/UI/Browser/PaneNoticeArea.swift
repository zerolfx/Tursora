import AppKit

/// What a pane says about its location: a strip above the files, or a text in
/// place of them when nothing could be listed.
final class PaneNoticeArea: NSView {
    let archive = ArchiveNavigationNotice()
    var location: LocationNotice? { notice as? LocationNotice }
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    private var notice: PaneNotice?
    /// Why the last listing or read failed.
    private var error: Error?
    private lazy var collapsed = heightAnchor.constraint(equalToConstant: 0)

    init() {
        super.init(frame: .zero)
        collapsed.isActive = true
        errorLabel.alignment = .center
        errorLabel.textColor = .secondaryLabelColor
        errorLabel.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    var hasError: Bool { error != nil || location != nil }

    // MARK: - Text

    func show(_ error: Error) {
        setError(error, text: error.localizedDescription)
        errorLabel.toolTip = error.localizedDescription
        errorLabel.isHidden = false
    }

    /// The text appears when the rows go, not before.
    func listingFailed(_ error: Error) {
        setError(error, text: "Cannot open this folder.\n\(error.localizedDescription)")
    }
    func rowsDidChange() { errorLabel.isHidden = error == nil }

    private func setError(_ error: Error, text: String) {
        self.error = error
        errorLabel.stringValue = text
    }

    func clearError() {
        error = nil
        errorLabel.isHidden = true
    }

    // MARK: - Strip

    /// A strip takes the place of the text, and of any other strip.
    func show(_ notice: PaneNotice) {
        clearError()
        guard notice !== self.notice else { return }
        clearNotice()
        self.notice = notice
        collapsed.isActive = false
        pinToEdges(notice)
    }

    func clearNotice() {
        notice?.removeFromSuperview()
        notice = nil
        collapsed.isActive = true
    }
}
