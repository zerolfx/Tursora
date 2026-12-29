import AppKit

/// An item's name open for editing in its row or under its icon. The list and
/// the grid edit a text field of their own, the columns a cell of `NSBrowser`.
protocol InlineRename: AnyObject {
    var isOpen: Bool { get }
    /// Ends the edit, applying the typed name or discarding it.
    func end(commit: Bool)
    /// What has been typed so far, ending the edit without committing it.
    func interrupt() -> InterruptedRename?
    /// Puts interrupted typing back into the editor now open, if one is.
    func resume(_ interrupted: InterruptedRename)
}

/// An inline rename caught by a listing reload. Every view drops the cell that
/// owns the field editor when it reloads, so the edit cannot simply be left
/// alone: ending it would commit whatever was half-typed. It is ended without
/// committing, and re-opened on the item's new row once the reload and the
/// pane's selection restore have both finished (D88).
struct InterruptedRename {
    let url: URL
    let text: String
    let selection: NSRange

    init(of item: FileItem, in editor: NSText?) {
        url = item.url
        text = editor?.string ?? item.name
        selection = editor?.selectedRange ?? NSRange()
    }

    func resume(in editor: NSText) {
        editor.string = text
        editor.selectedRange = selection
    }
}

extension FileItem {
    /// What is selected when the name opens for editing: Finder's base name, so
    /// typing replaces it and keeps the extension. Selecting everything would
    /// turn "photo.jpg" plus a typed word into a file with no extension at all.
    var baseNameRange: NSRange {
        let base = isNavigable ? name : (name as NSString).deletingPathExtension
        return NSRange(location: 0, length: ((base.isEmpty ? name : base) as NSString).length)
    }

    /// The name to give the item after `typed` was entered for it, or nil to
    /// leave it alone. A name left alone is no rename, even one that trimming
    /// would change.
    func newName(typed: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed == name || trimmed == name || trimmed.isEmpty || trimmed.contains("/") ? nil : trimmed
    }
}

/// A rename in a text field of a list row or an icon. The field is editable
/// only for the duration of the edit, so an ordinary click never starts one by
/// itself.
final class FieldRename: NSObject, InlineRename, NSTextFieldDelegate {
    private weak var view: FileViewController?
    private var target: (item: FileItem, field: NSTextField)?
    var isOpen: Bool { target != nil }

    init(in view: FileViewController) { self.view = view }

    /// `openEditor` gives the field the keyboard, in whichever way its view does that.
    func begin(_ item: FileItem, in field: NSTextField, openEditor: () -> Void) {
        target = (item, field)
        field.delegate = self
        field.stringValue = item.name
        field.isEditable = true
        openEditor()
        if let editor = field.currentEditor() {
            editor.selectedRange = item.baseNameRange
        } else {
            // No editor opens without a key window. Leaving `target` set would
            // make `isOpen` lie and arm the field.
            target = nil
            close(field, of: item)
        }
    }

    private func close(_ field: NSTextField, of item: FileItem) {
        field.isEditable = false
        field.stringValue = item.displayName
    }

    func end(commit: Bool) {
        guard let target else { return }
        // Committing goes through the window so `controlTextDidEndEditing`
        // runs and applies the typed name; `target` must still be set.
        if commit { target.field.window?.endEditing(for: target.field); return }
        self.target = nil
        _ = target.field.abortEditing()
        close(target.field, of: target.item)
    }

    func interrupt() -> InterruptedRename? {
        guard let target else { return nil }
        defer { end(commit: false) }
        return InterruptedRename(of: target.item, in: target.field.currentEditor())
    }

    func resume(_ interrupted: InterruptedRename) {
        guard let target, let editor = target.field.currentEditor() else { return }
        interrupted.resume(in: editor)
        target.field.stringValue = interrupted.text
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        field.isEditable = false
        guard let (item, edited) = target, edited === field else { return }
        target = nil
        if let view, view.canRename(item), let name = item.newName(typed: field.stringValue) {
            view.onRenameCommitted?(item, name)
        } else {
            field.stringValue = item.displayName
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)), let (item, field) = target, field === control else { return false }
        textView.string = item.name
        field.stringValue = item.name
        field.window?.makeFirstResponder(view?.focusView)
        return true
    }
}
