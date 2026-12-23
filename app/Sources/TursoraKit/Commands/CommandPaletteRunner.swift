import AppKit

/// Runs a palette row. Commands go back through the application's own menu:
/// the `NSMenuItem` whose identifier equals the catalog ID is validated on the
/// window's responder chain and then dispatched with `NSApp.sendAction`, so a
/// command behaves exactly as it does from the menu bar. A `KeyCommand` has no
/// menu item and runs as it does from its key. Folder rows navigate the active
/// pane.
enum CommandPaletteRunner {

    /// Depth-first search of the main menu for a command's item.
    static func menuItem(id: String, in menu: NSMenu?) -> NSMenuItem? {
        guard let menu else { return nil }
        for item in menu.items {
            if item.action != nil, item.identifier?.rawValue == id { return item }
            if let found = menuItem(id: id, in: item.submenu) { return found }
        }
        return nil
    }

    /// Refreshes every submenu's validation once, so a whole palette build
    /// pays for one pass instead of one per row.
    static func refreshValidation(_ menu: NSMenu?) {
        guard let menu else { return }
        menu.update()
        for item in menu.items { refreshValidation(item.submenu) }
    }

    /// The object AppKit would send the action to. The palette panel is key
    /// while it is open, so the target is resolved against the browser window's
    /// responder chain explicitly rather than through the key window.
    private static func target(for action: Selector, item: NSMenuItem, in controller: MainWindowController) -> AnyObject? {
        if let explicit = item.target, (explicit as AnyObject).responds(to: action) { return explicit as AnyObject }
        var responder = controller.window?.firstResponder
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        let fallbacks: [AnyObject?] = [controller.browser, controller, controller.window, NSApp.delegate, NSApp]
        return fallbacks.compactMap { $0 }.first { $0.responds(to: action) }
    }

    /// Asks the row's menu item as it was last validated: see `refreshValidation`.
    static func isEnabled(_ entry: PaletteEntry, in controller: MainWindowController) -> Bool {
        guard entry.kind == .command else { return entry.url != nil }
        guard let item = menuItem(id: entry.id, in: NSApp.mainMenu), let action = item.action else {
            return KeyCommand.command(entry.id)?.isEnabled(controller) ?? false
        }
        guard let target = target(for: action, item: item, in: controller) else { return false }
        if let validator = target as? NSMenuItemValidation { return validator.validateMenuItem(item) }
        if let validator = target as? NSUserInterfaceValidations { return validator.validateUserInterfaceItem(item) }
        return true
    }

    @discardableResult
    static func run(_ entry: PaletteEntry, in controller: MainWindowController) -> Bool {
        switch entry.kind {
        case .favourite, .recent:
            guard let url = entry.url else { return false }
            if entry.opensAsFile { return controller.browser.fileOpener(url) }
            controller.browser.navigate(to: url)
            return true
        case .command:
            guard let item = menuItem(id: entry.id, in: NSApp.mainMenu), let action = item.action else {
                return KeyCommand.command(entry.id)?.run(in: controller) ?? false
            }
            item.menu?.update()
            guard isEnabled(entry, in: controller), let target = target(for: action, item: item, in: controller) else { return false }
            return NSApp.sendAction(action, to: target, from: item)
        }
    }
}
