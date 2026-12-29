import AppKit

/// A pop-up menu that stands for one of several values. Each item carries its
/// own, so nothing depends on where an item is or on what it is called.
extension NSPopUpButton {
    func setChoices<Value>(_ choices: [(title: String, value: Value)]) {
        removeAllItems()
        for (title, value) in choices {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = value
            menu?.addItem(item)
        }
    }

    func choice<Value>() -> Value? { selectedItem?.representedObject as? Value }

    /// Leaves the selection alone when no item stands for `value`.
    func choose<Value: Equatable>(_ value: Value) {
        if let item = itemArray.first(where: { $0.representedObject as? Value == value }) { select(item) }
    }
}
