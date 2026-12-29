import AppKit

/// Where a shortcut counts: throughout the app, or only while the file view has focus.
enum ShortcutContext { case application, fileView }

/// One command a person can bind a key to.
struct ShortcutAction {
    let id: String
    let title: String
    let category: String
    /// What the menu item sends; nil for a `KeyCommand`.
    var selector: Selector? = nil
    let defaultShortcut: Shortcut?
    var context = ShortcutContext.application
    /// Declared as an alternate of the menu row above it.
    var isAlternate = false
}

/// Every command, in the order that decides ties: the menus' first, then the
/// ones that only have a key.
enum ShortcutCatalog {
    static let filterID = id(for: #selector(MainWindowController.focusFilter(_:)))

    static let actions = MainMenu.shortcutDefinitions() + KeyCommand.all.map {
        ShortcutAction(id: $0.id, title: $0.title, category: $0.context == .fileView ? "File View" : "Window",
                       defaultShortcut: $0.defaultShortcut, context: $0.context)
    }
    private static let actionsByID = Dictionary(uniqueKeysWithValues: actions.map { ($0.id, $0) })

    static func action(_ id: String) -> ShortcutAction? { actionsByID[id] }

    /// The ID a menu command's shortcut is saved under. It is made from the
    /// method's name, so renaming the method would lose what was bound to it.
    static func id(for selector: Selector, argument: String? = nil) -> String {
        "menu." + NSStringFromSelector(selector).replacingOccurrences(of: ":", with: "") + (argument.map { "." + $0 } ?? "")
    }
}
