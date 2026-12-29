import AppKit

/// "Name & Extension:" — an editable name and "Hide extension".
final class InfoNamePane: InfoPane, NSTextFieldDelegate {
    let field: NSTextField
    private(set) lazy var hiddenExtensionBox =
        NSButton(checkboxWithTitle: "Hide extension", target: self, action: #selector(toggleHiddenExtension(_:)))
    /// The window renames, because it follows the item and owns the Undo. False when the item kept its name.
    private let rename: (URL, String) -> Bool

    init(url: URL, window: NSWindow?, rename: @escaping (URL, String) -> Bool) {
        field = NSTextField(string: url.lastPathComponent)
        self.rename = rename
        super.init(key: "name", title: "Name & Extension:", url: url, window: window)
    }

    override func makeContent() -> NSView {
        field.font = Self.font
        field.delegate = self
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        hiddenExtensionBox.font = Self.font
        hiddenExtensionBox.state = FileInfo.hasHiddenExtension(url) ? .on : .off
        hiddenExtensionBox.isEnabled = !url.pathExtension.isEmpty
        let rows = NSStackView.column([field, hiddenExtensionBox], spacing: 6)
        rows.stretch([field])
        return rows
    }

    override var isEditing: Bool { field.currentEditor() != nil }

    func controlTextDidEndEditing(_ notification: Notification) {
        commit(field.stringValue)
        onEndEditing()
    }

    func commit(_ newName: String) {
        let oldName = url.lastPathComponent
        let isUsable = !newName.isEmpty && newName != oldName && !newName.contains("/")
        if !isUsable || !rename(url, newName) { field.stringValue = oldName }
    }

    @objc private func toggleHiddenExtension(_ sender: NSButton) {
        let on = sender.state == .on
        if !change({ try FileInfo.setHiddenExtension(on, $0) }) { sender.state = on ? .off : .on }
    }
}
