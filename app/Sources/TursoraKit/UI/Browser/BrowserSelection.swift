import AppKit

/// The commands that only change what is selected.
extension BrowserViewController {
    var selectedURLs: [URL] { fileView.selectedItems.map(\.url) }

    /// File commands must not replace selection while typing a path/name or
    /// using the sidebar. Context-menu actions capture their own targets.
    var hasFileViewFocus: Bool {
        let responder = view.window?.firstResponder
        return fileView.hasKeyboardFocus && !fileView.isRenaming && !(responder is NSTextView) && !(responder is NSTextField)
    }

    @objc func deselectAllFiles(_ sender: Any?) {
        guard hasFileViewFocus else { return }
        fileView.deselectAllItems()
    }

    @objc func invertFileSelection(_ sender: Any?) {
        guard hasFileViewFocus else { return }
        let selected = Set(selectedURLs.map(\.standardizedFileURL))
        let complement = fileView.selectionScopeItems.filter { !selected.contains($0.url.standardizedFileURL) }.map(\.url)
        if complement.isEmpty { fileView.deselectAllItems() }
        else { fileView.select(urls: complement) }
    }
}
