import AppKit

/// What a plain `NSBrowser` cannot do for us: the zoom gestures and the
/// middle-click every file view supports arrive at the browser, not at its
/// view controller, and so does the Escape that ends a rename.
final class ColumnBrowser: NSBrowser {
    weak var fileView: ColumnViewController?

    override func scrollWheel(with event: NSEvent) {
        if fileView?.handleScroll(event) != true { super.scrollWheel(with: event) }
    }
    override func magnify(with event: NSEvent) { fileView?.handleMagnify(event) }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        var row = -1, column = -1
        if getRow(&row, column: &column, for: convert(event.locationInWindow, from: nil)), row >= 0,
           let item = fileView?.item(atRow: row, inColumn: column) {
            fileView?.onOpenInNewTab?(item)
        }
    }

    /// Escape while renaming cancels the edit. The field editor forwards
    /// `cancelOperation:` up its responder chain, which passes through here
    /// before reaching the pane; `abortEditing` ends the session without
    /// committing. When nothing is being edited the event continues up the
    /// chain as before (the pane clears its filter on Escape).
    override func cancelOperation(_ sender: Any?) {
        // In item mode the editing session belongs to the column's inner
        // table view, not to the browser itself, so ask whoever owns the
        // field editor — that control's abortEditing ends it uncommitted.
        let owner = (window?.fieldEditor(false, for: nil)?.delegate as? NSControl)
        if owner?.abortEditing() == true || abortEditing() {
            fileView?.endRename(commit: false)
            window?.makeFirstResponder(self)
        } else {
            // See BrowserViewController.cancelOperation: NSResponder has no
            // implementation to call, so hand it on with tryToPerform.
            nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender)
        }
    }
}

/// A rename in a column, whose rows and field editor are `NSBrowser`'s own.
final class ColumnRename: InlineRename {
    private unowned let browser: NSBrowser
    /// The item whose name is open for editing. `NSBrowser` offers no editing
    /// state of its own, and `window.firstResponder is NSTextView` is true for
    /// the breadcrumb, filter, search and tab-rename fields as well.
    private var item: FileItem?
    /// The field editor reports the end of that edit: an edit that leaves the
    /// name as it was reaches no `browser(_:setObjectValue:forItem:)`.
    private var endOfEditing: NotificationToken?
    var isOpen: Bool { item != nil }

    init(in browser: NSBrowser) { self.browser = browser }

    func begin(_ item: FileItem, at path: IndexPath) {
        // The drawn title may hide the extension, and it carries the icon as a
        // leading attachment; the editor must show neither. Seeding the cell
        // first is not enough on its own — `editItem` redraws the row, and
        // `willDisplayCell` puts the drawn title straight back — so the field
        // editor is seeded again afterwards, which is the text the user edits.
        if let row = path.last, let cell = browser.loadedCell(atRow: row, column: path.count - 1) as? NSCell {
            cell.stringValue = item.name
        }
        browser.editItem(at: path, with: nil, select: true)
        guard let editor = browser.window?.firstResponder as? NSTextView else { return }
        self.item = item
        endOfEditing = NotificationCenter.default.observe(NSText.didEndEditingNotification, object: editor) { [weak self] _ in
            self?.didEnd()
        }
        if editor.string != item.name { editor.string = item.name }
        editor.selectedRange = item.baseNameRange
    }

    func didEnd() {
        item = nil
        endOfEditing = nil
    }

    private var fieldEditor: NSText? { browser.window?.fieldEditor(false, for: nil) }

    func end(commit: Bool) {
        guard isOpen else { return }
        didEnd()
        guard let owner = fieldEditor?.delegate as? NSControl else { return }
        if commit { owner.window?.endEditing(for: owner) } else { _ = owner.abortEditing() }
    }

    func interrupt() -> InterruptedRename? {
        guard let item else { return nil }
        defer { end(commit: false) }
        return InterruptedRename(of: item, in: fieldEditor)
    }

    func resume(_ interrupted: InterruptedRename) {
        if isOpen, let editor = browser.window?.firstResponder as? NSTextView { interrupted.resume(in: editor) }
    }
}
