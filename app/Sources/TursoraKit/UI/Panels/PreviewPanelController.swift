import AppKit
import Quartz
import UniformTypeIdentifiers

/// The docked preview pane: a resizable pane beside the file view that follows
/// the selection and stays put as you navigate.
///
/// Markdown is rendered as rich text (`MarkdownRenderer`); everything else
/// falls back to Quick Look, which is what the Inspector already uses. The two
/// surfaces are swapped rather than stacked, because `QLPreviewView` keeps
/// working — and can keep playing media — while hidden.
final class PreviewPanelController: NSViewController {

    private(set) lazy var header = PanelHeader(title: "Preview", closeLabel: "Hide Preview",
                                               target: self, action: #selector(closePanel(_:)))
    private let scrollView = NSScrollView()
    let textView = MarkdownTextView()
    private(set) var quickLook: QLPreviewView?
    let emptyLabel = NSTextField(labelWithString: "No selection")
    /// Asks for a preview the pane would not start on its own (D99).
    private(set) lazy var showAnywayButton = NSButton.push("Show Preview", target: self, action: #selector(showAnyway(_:)))

    /// What the pane is doing for a ZIP entry, whose bytes may still have to
    /// be extracted before there is anything to show.
    enum State: Equatable {
        case empty
        case preparing
        case showing(URL)
        /// Larger than a preview extracts unasked; waits for Show Preview.
        case tooLarge
        case unavailable
    }
    private(set) var state: State = .empty
    /// The item the pane stands for, and the extraction on its behalf. The
    /// request is keyed by the entry's logical URL, so a result that arrives
    /// after the selection has moved on is dropped.
    private var currentItem: FileItem?
    private var pending: (entry: URL, request: ArchiveCancellation)?
    /// The oversized entry the user asked to see anyway.
    private var oversizeAllowed: URL?

    /// The item on show, so a repeated selection of the same file does not
    /// re-read and re-render it on every arrow key.
    private(set) var shownURL: URL?
    private(set) var isShowingMarkdown = false

    var onClose: (() -> Void)?
    /// Whether the pane is the last column of a column view, not docked in the window.
    private let isInColumn: Bool

    init(inColumn: Bool = false) {
        isInColumn = inColumn
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        if isInColumn {
            // `NSBrowser` sizes a preview column's view through the autoresizing
            // mask, not through constraints: a view that relies on Auto Layout
            // alone is handed a frame 0 pt high and shows nothing, however correct
            // its content is. Measured. The docked pane is laid out by its split
            // view item and must not take this path.
            view.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
            view.autoresizingMask = [.width, .height]
        }
        header.closeButton.isHidden = isInColumn  // Inside a column there is nothing to close.
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        showAnywayButton.isHidden = true
        showAnywayButton.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = textView
        header.install(in: view, above: scrollView)
        view.addSubview(emptyLabel)
        view.addSubview(showAnywayButton)
        NSLayoutConstraint.activate([
            showAnywayButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            showAnywayButton.topAnchor.constraint(equalTo: emptyLabel.bottomAnchor, constant: 8),
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        show(nil)
    }

    @objc private func closePanel(_ sender: Any?) { onClose?() }

    /// Markdown by extension or declared type, mirroring the hedge
    /// `TextThumbnailRenderer.draws` already uses: the Markdown UTI is
    /// declared by third-party apps, so its presence cannot be relied on.
    static func isMarkdown(_ url: URL) -> Bool {
        if let type = UTType(filenameExtension: url.pathExtension),
           type.identifier == "net.daringfireball.markdown" { return true }
        return ["md", "markdown", "mdown", "mkd", "mdwn"].contains(url.pathExtension.lowercased())
    }

    /// Shows `url`, or the empty state for nil. Re-showing the same URL is a
    /// no-op so that holding an arrow key does not re-read the file each time;
    /// `force` is for a file that changed underneath us.
    func show(_ url: URL?, force: Bool = false) {
        // Hiding the pane clears `shownURL` and leaves the document, so nil can
        // match it while an earlier file is still on show.
        guard force || url != shownURL || state == .preparing || state == .tooLarge || state == .unavailable
            || (url == nil && state != .empty) else { return }
        shownURL = url
        showAnywayButton.isHidden = true
        guard let url else {
            state = .empty
            header.titleLabel.stringValue = "Preview"
            emptyLabel.stringValue = "No selection"
            scrollView.isHidden = true
            releaseQuickLook()
            emptyLabel.isHidden = false
            isShowingMarkdown = false
            return
        }
        state = .showing(url)
        header.titleLabel.stringValue = url.lastPathComponent
        emptyLabel.isHidden = true

        if Self.isMarkdown(url), let snippet = TextSnippet.read(from: url, limit: MarkdownRenderer.maxSourceCharacters) {
            isShowingMarkdown = true
            releaseQuickLook()
            scrollView.isHidden = false
            textView.textStorage?.setAttributedString(
                MarkdownRenderer.render(snippet.text, baseURL: url.deletingLastPathComponent()))
            textView.scroll(.zero)
        } else {
            isShowingMarkdown = false
            scrollView.isHidden = true
            let preview = quickLook ?? makeQuickLook()
            preview.isHidden = false
            preview.previewItem = url as NSURL
        }
    }

    /// Shows an item, which for a ZIP entry may first have to be extracted:
    /// the pane says it is preparing, asks for the bytes without waiting, and
    /// shows them when they arrive — unless the selection has moved on. An
    /// entry larger than `ArchivePreviewLimit.automaticBytes` is not extracted
    /// unasked; the pane offers Show Preview instead (D99).
    func show(item: FileItem?, force: Bool = false) {
        currentItem = item
        guard let item else { cancelPending(); show(nil, force: force); return }
        guard item.isArchiveEntry else { cancelPending(); show(item.url, force: force); return }
        guard item.canAccess else { cancelPending(); showStatus(.unavailable, "Not available", title: item.name); return }
        if let url = item.previewContentURL { cancelPending(); show(url, force: force); return }
        if pending?.entry == item.url { return }
        cancelPending()
        if item.size > ArchivePreviewLimit.automaticBytes, oversizeAllowed != item.url {
            showStatus(.tooLarge, "Too large to preview automatically", title: item.name)
            showAnywayButton.isHidden = false
            return
        }
        showStatus(.preparing, "Preparing preview…", title: item.name)
        let entry = item.url
        pending = (entry, ArchiveWorkspace.shared.materialize([entry]) { [weak self] result in
            guard let self, self.pending?.entry == entry else { return }
            self.pending = nil
            switch result {
            case .success(let brought):
                if let url = brought.urls.first { self.show(url, force: true) }
                else { self.showStatus(.unavailable, "Not available", title: item.name) }
            case .failure(ArchiveError.cancelled): return
            case .failure: self.showStatus(.unavailable, "Not available", title: item.name)
            }
        })
    }

    @objc private func showAnyway(_ sender: Any?) {
        guard let item = currentItem else { return }
        oversizeAllowed = item.url
        show(item: item)
    }

    private func showStatus(_ next: State, _ message: String, title: String) {
        state = next
        shownURL = nil
        isShowingMarkdown = false
        header.titleLabel.stringValue = title
        scrollView.isHidden = true
        releaseQuickLook()
        emptyLabel.stringValue = message
        emptyLabel.isHidden = false
        showAnywayButton.isHidden = true
    }

    private func cancelPending() {
        pending?.request.cancel()
        pending = nil
    }

    /// Hiding a `QLPreviewView` does not stop it: a previewed video or sound
    /// keeps playing behind the Markdown view, or behind the empty state, with
    /// nothing on screen to explain the noise. Clearing the item is what
    /// actually stops it.
    private func releaseQuickLook() {
        guard let quickLook else { return }
        quickLook.previewItem = nil
        quickLook.isHidden = true
    }

    private func makeQuickLook() -> QLPreviewView {
        let preview = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.shouldCloseWithWindow = false
        view.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            preview.topAnchor.constraint(equalTo: scrollView.topAnchor),
            preview.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        quickLook = preview
        return preview
    }

    /// Called when the pane is hidden. The controller is kept — its scroll
    /// position and rendered document survive a reopen — but nothing should
    /// still be playing while the pane is off screen.
    /// `shownURL` is cleared as well as the Quick Look item: `show` treats a
    /// repeated URL as a no-op, so a pane hidden on a file and reopened without
    /// the selection changing would ask for the same URL, be skipped, and come
    /// back empty — the Quick Look view having been emptied on the way out.
    func paneHidden() { cancelPending(); releaseQuickLook(); shownURL = nil; isShowingMarkdown = false }

    /// `QLPreviewView` holds resources and can keep playing media, so it is
    /// closed explicitly when the window goes away rather than left to ARC.
    func shutdown() {
        cancelPending()
        quickLook?.close()
        quickLook?.removeFromSuperview()
        quickLook = nil
    }
}
