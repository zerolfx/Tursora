import AppKit

extension NSMenu {
    /// Adds a row that runs `action`. Whether it is enabled is decided here,
    /// as the menu is built, not each time AppKit validates it.
    @discardableResult
    func addRow(_ title: String, symbol: String? = nil, enabled: Bool = true, checked: Bool = false,
                action: @escaping () -> Void) -> NSMenuItem {
        let target = MenuRowTarget(enabled: enabled, action: action)
        let row = NSMenuItem(title: title, action: #selector(MenuRowTarget.runAction(_:)), keyEquivalent: "")
        row.target = target
        row.representedObject = target  // The target itself is held weakly.
        row.isEnabled = enabled
        row.state = checked ? .on : .off
        row.image = MenuIcons.image(symbol)
        addItem(row)
        return row
    }

    @discardableResult
    func addSubmenu(_ title: String) -> NSMenu {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        row.submenu = submenu
        addItem(row)
        return submenu
    }
}

private final class MenuRowTarget: NSObject, NSMenuItemValidation {
    private let enabled: Bool
    private let action: () -> Void

    init(enabled: Bool, action: @escaping () -> Void) {
        self.enabled = enabled
        self.action = action
    }

    /// Not `perform(_:)`: that names NSObject's `performSelector:`.
    @objc func runAction(_ sender: Any?) { action() }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { enabled }
}
