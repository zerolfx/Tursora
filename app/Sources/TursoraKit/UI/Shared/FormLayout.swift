import AppKit

extension NSStackView {
    /// Rows from the top down with their leading edges aligned. An alignment is
    /// not a fill mode: a row keeps its natural width unless it is stretched.
    static func column(_ rows: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    /// Views side by side with their centres on one line.
    static func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    /// Gives `rows` the stack's full width.
    func stretch(_ rows: [NSView]) {
        for row in rows { row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
    }
}

extension NSBox {
    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}

extension NSButton {
    static func push(_ title: String, target: AnyObject?, action: Selector?) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        return button
    }
}

extension NSScrollView {
    /// Scrolls `document` up and down over what is behind it.
    static func transparent(_ document: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = document
        return scroll
    }

    /// The same for a document laid out by constraints, at the width of the
    /// viewport. `fillsViewport` keeps a short one as tall as the viewport.
    static func vertical(_ document: NSView, fillsViewport: Bool) -> NSScrollView {
        document.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView.transparent(document)
        let viewport = scroll.contentView
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: viewport.leadingAnchor),
            document.topAnchor.constraint(equalTo: viewport.topAnchor),
            document.widthAnchor.constraint(equalTo: viewport.widthAnchor),
        ])
        if fillsViewport { document.heightAnchor.constraint(greaterThanOrEqualTo: viewport.heightAnchor).isActive = true }
        return scroll
    }
}
