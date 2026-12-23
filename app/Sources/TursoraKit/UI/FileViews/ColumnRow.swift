import AppKit

/// A row of the column view.
///
/// An item-based `NSBrowser` draws its rows with `NSTextFieldCell`, not
/// `NSBrowserCell` — `setCellClass` and `cellPrototype` are both ignored in
/// this mode, measured. A text cell has no `image`, so the icon is an
/// attachment at the head of the title, which is also how the row picks up
/// `displayName` (the show-extensions preference) and the dimming a cut
/// item needs. Casting to `NSBrowserCell` here silently disabled all three.
struct ColumnRow {
    let item: FileItem
    let iconSize: CGFloat
    let isCut: Bool

    func show(in cell: NSCell) {
        let title = NSMutableAttributedString(attachment: iconAttachment)
        title.append(NSAttributedString(string: "  " + item.displayName, attributes: [
            .font: NSFont.systemFont(ofSize: max(11, min(13, iconSize * 0.55))),
            .foregroundColor: isCut ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]))
        // A column narrower than the name must truncate it, not drop it. The
        // cell's default is to wrap, and a filename is one unbreakable word, so
        // the line breaks after the icon and the cell then draws only that
        // first line: icon, no name at all.
        //
        // `usesSingleLineMode` is the line that fixes it, and the only one the
        // check covers. Measured at a 70 pt column: `lineBreakMode` alone and
        // `wraps = false` both still lose the name, and a paragraph style
        // inside the attributed string does nothing at all. `lineBreakMode`
        // here only chooses *where* the truncation falls — the middle, as the
        // list view and Finder do — which a pixel count cannot tell apart from
        // tail truncation, so nothing asserts it.
        cell.usesSingleLineMode = true
        cell.lineBreakMode = .byTruncatingMiddle
        cell.attributedStringValue = title
        // The attributed title is where an NSCell's accessibility text comes
        // from, and it now opens with the attachment's object-replacement
        // character, so a screen reader is given the plain name as the cell's
        // **label**.
        //
        // The value is deliberately left alone. `setAccessibilityValue` on a
        // cell owned by an NSBrowser writes through to the cell's own value and
        // replaces the attributed string with a plain one — which silently
        // deletes the icon. Measured on a real item-mode browser: with neither
        // call, or with the label alone, the attachment survives; with the
        // value set, `attributedStringValue` comes back as "dir-00" and no row
        // draws an icon. That is exactly how the icon fix reached users broken
        // in 0.4.1. The cost of leaving it is that the AX *value* still carries
        // U+FFFC ahead of the name; the label is what assistive clients prefer,
        // and a stray character there is worth far less than every icon.
        cell.setAccessibilityLabel(item.displayName)
    }

    /// A cut row's icon at the same 0.45 the list view gives the whole row.
    /// Drawn into a new image rather than by setting an alpha on the original,
    /// because an `NSTextAttachment` draws its image with no opacity of its own.
    private static func faded(_ icon: NSImage) -> NSImage {
        NSImage(size: icon.size, flipped: false) { rect in
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.45)
            return true
        }
    }

    /// The row's icon, drawn as the first character of the title.
    private var iconAttachment: NSTextAttachment {
        let attachment = NSTextAttachment()
        // FileItem's own rule, so a published package shows its real icon
        // here as it does in the other views.
        let icon = item.iconImage
        // A cut row fades as a whole in the list and icon views, so the icon
        // fades here too rather than leaving a full-strength icon beside dimmed
        // text.
        attachment.image = isCut ? Self.faded(icon) : icon
        // An attachment sits on the text baseline, so a square the height of a
        // row would hang below it; the negative y drops it back to the row's
        // vertical centre. The bounds do the sizing; `NSWorkspace` hands back a
        // fresh image per call (measured), so resizing it would be safe but
        // pointless work on every redraw.
        let side = max(12, iconSize - 4)
        attachment.bounds = NSRect(x: 0, y: (side - iconSize) / 2 - 3, width: side, height: side)
        return attachment
    }
}
