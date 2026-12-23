import AppKit

/// "Comments:" — Finder's xattr, saved when editing ends or the window closes.
final class InfoCommentsPane: InfoPane, NSTextViewDelegate {
    let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: InfoWindowController.width - 32, height: 60))
    /// The comment as the text view last took it from the file or wrote it
    /// back: only text that differs from it was edited here.
    private var loadedComment = ""

    init(url: URL, window: NSWindow?) {
        super.init(key: "comments", title: "Comments:", url: url, window: window)
    }

    override func makeContent() -> NSView {
        textView.font = Self.font
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.minSize = NSSize(width: 0, height: 60)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = FileInfo.comment(for: url)
        loadedComment = textView.string
        textView.delegate = self
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.heightAnchor.constraint(equalToConstant: 60).isActive = true
        scroll.documentView = textView
        return scroll
    }

    override var isEditing: Bool { window?.firstResponder === textView }

    func textDidEndEditing(_ notification: Notification) {
        saveEdits()
        onEndEditing()
    }

    /// Unedited text may be older than the file's comment, which Finder or
    /// another window can have changed meanwhile.
    override func saveEdits() {
        let text = textView.string
        guard text != loadedComment else { return }
        do {
            if text != FileInfo.comment(for: url) { try FileInfo.setComment(text, for: url) }
            loadedComment = text
        } catch { report(error) }
    }
}
