import AppKit
import SwiftTerm

/// Menu commands continue through AppKit's validation/responder chain. This
/// dispatcher covers aliases and contextual keys that a menu cannot express.
enum ShortcutDispatcher {
    private static var inputMonitor: Any?

    static func installInputProtection() {
        guard inputMonitor == nil else { return }
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            protectInput(event) ? nil : event
        }
    }

    /// The command `event` is the shortcut of: the first in catalog order.
    private static func action(for event: NSEvent) -> ShortcutAction? {
        let pressed = Shortcut.from(event), bindings = ShortcutStore.shared.bindings
        return ShortcutCatalog.actions.first { bindings[$0.id]?.isEquivalent(to: pressed) == true }
    }

    /// Applies to Info and Settings field editors too, not only browser windows.
    @discardableResult
    static func protectInput(_ event: NSEvent) -> Bool {
        guard !event.modifierFlags.contains(.command), let responder = event.window?.firstResponder,
              responder is NSTextView || responder is NSTextField || responder is TerminalView else { return false }
        // Read-only text, such as the preview, has no typing to protect.
        if let text = responder as? NSTextView, !text.isEditable { return false }
        guard let action = action(for: event),
              action.selector != #selector(MainWindowController.toggleTerminal(_:)) else { return false }
        // Calling keyDown directly bypasses the menu equivalent without changing
        // the text system's own completion, selection or terminal input handling.
        responder.keyDown(with: event)
        return true
    }

    /// The view's own `keyDown`, which is what an *inactive* pane's file view
    /// reaches — `handle` declines there because that pane is not the window's
    /// active one. Open is offered alongside rename so a rebound Return means
    /// the same thing in both panes.
    static func handleFileView(_ event: NSEvent, onRename: (() -> Void)?, onQuickLook: (() -> Void)?, onOpen: (() -> Void)?) -> Bool {
        let pressed = Shortcut.from(event), bindings = ShortcutStore.shared.bindings
        for (command, run) in [(KeyCommand.rename, onRename), (.open, onOpen), (.quickLook, onQuickLook)] {
            if bindings[command.id]?.isEquivalent(to: pressed) == true { run?(); return true }
        }
        return false
    }

    static func handle(_ event: NSEvent, in controller: MainWindowController) -> Bool {
        guard event.window === controller.window else { return false }
        guard !(controller.window?.firstResponder is ShortcutRecorderButton), let action = action(for: event) else { return false }
        if protectInput(event) { return true }
        // Native menu dispatch, including disabled actions.
        guard let command = KeyCommand.command(action.id) else { return false }
        if command.context == .fileView, !controller.browser.fileView.hasKeyboardFocus { return false }
        return command.run(in: controller) || !command.passesThroughWhenDisabled
    }
}
