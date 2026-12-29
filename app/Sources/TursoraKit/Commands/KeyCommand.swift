import AppKit

/// A command that is reached by its key or from the command palette and has no
/// menu item for AppKit to validate and send.
struct KeyCommand {
    let id: String
    let title: String
    let defaultShortcut: Shortcut?
    var context = ShortcutContext.application
    /// Whether the focused view gets the key when the command cannot run.
    /// Every other command swallows it.
    var passesThroughWhenDisabled = false
    let isEnabled: (MainWindowController) -> Bool
    let perform: (MainWindowController) -> Void

    /// False when the command is not available; nothing happens then.
    @discardableResult
    func run(in window: MainWindowController) -> Bool {
        guard isEnabled(window) else { return false }
        perform(window)
        return true
    }

    static let all = [rename, open, quickLook, cancelArchiveOpening, nextTab, previousTab, zoomIn] + (1...9).map(selectTab)
    static func command(_ id: String) -> KeyCommand? { all.first { $0.id == id } }

    /// Several items are left alone: only the menu opens the batch sheet.
    static let rename = KeyCommand(
        id: "file.rename", title: "Rename (Return / Enter)", defaultShortcut: .init(keyEquivalent: "\r", modifierFlags: []), context: .fileView,
        isEnabled: { $0.browser.fileView.selectedItems.count == 1 && $0.browser.canRun(.rename) },
        perform: { FileCommand.rename.run(in: $0.browser) })
    /// Ships unbound. Finder's Return renames and ⌘↓ opens (D3); Windows
    /// Explorer and Dolphin open on Return, and this row is how a user who
    /// wants that swaps them. Kept after `rename` so Rename still wins a
    /// hand-edited override map that put Return on both.
    ///
    /// Nothing openable: fall through rather than swallow the key, so a
    /// pane with an empty selection behaves as it did before rebinding.
    static let open = KeyCommand(
        id: "file.open", title: "Open Selection (Alternative)", defaultShortcut: nil, context: .fileView, passesThroughWhenDisabled: true,
        isEnabled: { $0.browser.canRun(.open) },
        perform: { FileCommand.open.run(in: $0.browser) })
    static let quickLook = KeyCommand(
        id: "file.quickLook", title: "Quick Look (Space)", defaultShortcut: .init(keyEquivalent: " ", modifierFlags: []), context: .fileView,
        isEnabled: { $0.browser.canRun(.quickLook) },
        perform: { FileCommand.quickLook.run(in: $0.browser) })
    static let cancelArchiveOpening = KeyCommand(
        id: "file.cancelArchiveOpening", title: "Cancel Opening Archive",
        defaultShortcut: .init(keyEquivalent: "\u{1b}", modifierFlags: []), context: .fileView, passesThroughWhenDisabled: true,
        isEnabled: { $0.browser.isPreparingArchive },
        perform: { $0.browser.cancelArchiveOpening(nil) })
    static let nextTab = KeyCommand(
        id: "window.nextTabAlternative", title: "Next Tab (Alternative)", defaultShortcut: .init(keyEquivalent: "\t", modifierFlags: .control),
        isEnabled: { $0.tabs.count > 1 },
        perform: { $0.tabs.selectNext() })
    static let previousTab = KeyCommand(
        id: "window.previousTabAlternative", title: "Previous Tab (Alternative)",
        defaultShortcut: .init(keyEquivalent: "\t", modifierFlags: [.control, .shift]),
        isEnabled: { $0.tabs.count > 1 },
        perform: { $0.tabs.selectPrevious() })
    static let zoomIn = KeyCommand(
        id: "file.zoomInAlternative", title: "Zoom In (Alternative)", defaultShortcut: .init(keyEquivalent: "=", modifierFlags: .command),
        isEnabled: { $0.browser.canZoom(by: 1) },
        perform: { $0.browser.zoomIn(nil) })

    /// ⌘9 is the last tab, however many there are.
    static func selectTab(_ number: Int) -> KeyCommand {
        func index(in tabs: TabsController) -> Int { number == 9 ? tabs.count - 1 : number - 1 }
        return KeyCommand(
            id: "window.selectTab.\(number)", title: number == 9 ? "Select Last Tab" : "Select Tab \(number)",
            defaultShortcut: .init(keyEquivalent: String(number), modifierFlags: .command),
            isEnabled: { (0..<$0.tabs.count).contains(index(in: $0.tabs)) },
            perform: { $0.tabs.selectTab(at: index(in: $0.tabs)) })
    }
}
