import AppKit

/// The toolbar's search field. The field belongs to the window, the filter and
/// the search draft to the pane: this keeps the two in step.
final class FilterField: NSObject, NSSearchFieldDelegate {
    private unowned let owner: MainWindowController
    private var item: NSSearchToolbarItem?
    private var isSynchronizing = false
    private weak var composingPane: BrowserViewController?
    /// True while we hold the toolbar item expanded via beginSearchInteraction.
    private(set) var isExpandedFromIcon = false

    init(window: MainWindowController) { owner = window }

    private var pane: BrowserViewController { owner.browser }
    var searchField: NSSearchField? { item?.searchField }

    func makeItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSSearchToolbarItem(itemIdentifier: id)
        item.label = "Filter"
        item.paletteLabel = "Filter"
        item.preferredWidthForSearchField = 200
        item.resignsFirstResponderWithCancel = true
        item.searchField.placeholderString = "Filter by Name"
        item.searchField.toolTip = "Filter this folder by name. Supports * and ? wildcards. Escape clears the filter."
        item.searchField.sendsSearchStringImmediately = true
        item.searchField.sendsWholeSearchString = false
        item.searchField.delegate = self
        self.item = item
        return item
    }

    var isFocused: Bool {
        guard let editor = searchField?.currentEditor() else { return false }
        return owner.window?.firstResponder === editor
    }

    /// Is the field actually on screen, or has the toolbar folded it into an icon?
    private var isVisible: Bool {
        guard let searchField, searchField.window != nil, !searchField.isHiddenOrHasHiddenAncestor else { return false }
        return searchField.frame.width > 40
    }

    func focus() {
        guard let searchField else { return }
        if isVisible {
            owner.window?.makeFirstResponder(searchField)
        } else {
            // Folded into an icon: the search interaction expands it. We end
            // it again as soon as focus leaves an empty field, like Finder.
            item?.beginSearchInteraction()
            isExpandedFromIcon = true
            if !isFocused { owner.window?.makeFirstResponder(searchField) }
        }
        sync()
    }

    /// Applies text from the toolbar to the current pane.
    func apply(_ text: String, scheduleSearch: Bool = true) {
        pane.applySearchFieldText(text, scheduleSearch: scheduleSearch)
        show(text)
        sync()
    }

    /// Esc / the field's cancel button: back to the plain listing.
    func cancel() {
        composingPane = nil
        show("")
        if pane.searchPanel.isShowingOptions { pane.closeSearch() }
        else {
            pane.nameFilter = ""
            pane.updateFilterSearchHint()
        }
        foldIfExpanded()                         // lets a collapsed toolbar fold the field away again
        sync()
        owner.focusBrowser()
    }

    private func foldIfExpanded() {
        guard isExpandedFromIcon else { return }
        item?.endSearchInteraction()
        isExpandedFromIcon = false
    }

    /// The ordinary filter and the recursive draft are separate pane state;
    /// switching panes must update chrome even while the editor has focus.
    func sync() {
        guard let searchField else { return }
        synchronizing {
            let recursive = pane.searchPanel.isShowingOptions
            if !recursive { pane.updateFilterSearchHint() }
            show(pane.searchFieldText)
            searchField.placeholderString = recursive ? "Search by Name" : "Filter by Name"
            searchField.toolTip = recursive
                ? "Search names containing this text in the selected folder and its subfolders. Return searches now; Escape returns to the folder."
                : "Filter this folder by name. Supports * and ? wildcards. Search Options includes subfolders and more conditions."
            item?.label = recursive ? "Search" : "Filter"
        }
    }

    private func show(_ text: String) {
        guard let searchField else { return }
        synchronizing {
            if searchField.stringValue != text { searchField.stringValue = text }
            if let editor = searchField.currentEditor(), editor.string != text { editor.string = text }
        }
    }

    /// Keeps the field's callbacks for changes of ours from being read as typing.
    private func synchronizing(_ change: () -> Void) {
        let wasSynchronizing = isSynchronizing
        isSynchronizing = true
        change()
        isSynchronizing = wasSynchronizing
    }

    // MARK: - NSSearchFieldDelegate

    func searchFieldDidStartSearching(_ sender: NSSearchField) {
        // AppKit can deliver this before textDidChange. Adopt the first edit
        // before syncing chrome, otherwise the previous empty filter erases it.
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sender))
    }

    /// Fires for ⓧ and Esc (the field is empty by then) but also when focus
    /// merely leaves the field. Finder keeps the search in the latter case;
    /// so do we — only an emptied field means "stop filtering".
    func searchFieldDidEndSearching(_ sender: NSSearchField) {
        guard !isSynchronizing else { return }
        // An empty name is valid for content/type-only searches. Blurring that
        // empty draft must keep options open; the native cancel cell, however,
        // clears a previously non-empty name before sending this callback.
        if sender.stringValue.isEmpty && (!pane.searchPanel.isShowingOptions || !pane.searchFieldText.isEmpty) { cancel() }
        else { sync() }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard !isSynchronizing, let field = obj.object as? NSSearchField, field === searchField else { return }
        let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        let pane = pane
        // Committing a candidate can remove marked text without changing its
        // characters. The draft already contains that text, but has no timer.
        let commitsUnchangedName = !composing && composingPane === pane
            && pane.searchPanel.isShowingOptions && pane.searchFieldText == field.stringValue
        composingPane = composing ? pane : nil
        apply(field.stringValue, scheduleSearch: !composing)
        if commitsUnchangedName { pane.searchPanel.scheduleSearch() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchField else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            composingPane = nil
            if pane.searchPanel.isShowingOptions { pane.searchPanel.search(nil) }
            owner.focusBrowser()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancel()
            return true
        default: return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === searchField else { return }
        // Focus left the field. Empty → let an expanded-from-icon field fold back
        // (Finder); with text the filter stays and so does the field.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if field.stringValue.isEmpty { self.foldIfExpanded() }
            self.sync()
        }
    }
}
