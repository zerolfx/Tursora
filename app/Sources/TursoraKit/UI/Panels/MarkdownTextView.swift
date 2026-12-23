import AppKit

/// A text view that renders Markdown.
///
/// It exists as its own class for one reason: `NSTextTableBlock`, which is how
/// a Markdown table gets columns, **only takes effect under TextKit 1**. A
/// plain `NSTextView` uses TextKit 2, where the table blocks are ignored and
/// every cell simply stacks — with no error, no warning, and text that still
/// reads correctly in a log. Touching `layoutManager` at construction forces
/// the older stack.
final class MarkdownTextView: NSTextView {
    convenience init() {
        self.init(frame: .zero)
        _ = layoutManager                    // forces TextKit 1; see above
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        textContainerInset = NSSize(width: 14, height: 12)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        textContainer?.widthTracksTextView = true
        autoresizingMask = [.width]
    }

    /// Opens nothing. A previewed document is untrusted content: its relative
    /// links resolve to file URLs, so AppKit's own handling would turn one click
    /// on a downloaded note into `open` on an arbitrary neighbouring file — an
    /// .app or .command included.
    override func clicked(onLink link: Any, at charIndex: Int) {}
}
