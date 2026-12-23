import AppKit
@testable import TursoraKit

/// Runs the real toolbar and overflow actions without launching a user shell.
enum TerminalToolbarSmokeTests: SmokeSuite {
    static let name = "Terminal toolbar"
    static let checkPrefix = "terminal toolbar: "

    static func run() async throws {
        let workspace = try SmokeWorkspace("terminal-toolbar")
        defer { workspace.remove() }
        AppPreferences.shared.experimentalTerminalEnabled = true
        let home = workspace.root
        let provider = SmokeFixtures.EmptyProvider(homeURL: home)
        let first = workspace.openWindow(provider: provider)
        let second = workspace.openWindow(provider: provider)
        await listed(first.browser, at: home)
        await listed(second.browser, at: home)
        guard let toolbar = first.window?.toolbar else { fail("window has a toolbar") }
        let identifier = NSToolbarItem.Identifier("tursora.terminal")
        check("included in the default toolbar", first.toolbar.toolbarDefaultItemIdentifiers(toolbar).contains(identifier))
        let item = toolbar.items.first { $0.itemIdentifier == identifier }
            ?? first.toolbar.toolbar(toolbar, itemForItemIdentifier: identifier, willBeInsertedIntoToolbar: false)
        guard let button = first.toolbarButton("terminal"),
              let overflow = item?.menuFormRepresentation else { fail("button and overflow exist") }
        check("initial state describes opening", button.isEnabled && button.state == .off && item?.label == "Show Terminal")
        for mode in [ViewMode.details, .icons] {
            first.browser.setViewMode(mode)
            first.browser.nameFilter = "*.swift"
            first.browser.setGroupKey(.kind)
            button.performClick(nil)
            guard let panel = first.terminal.panel else { fail("click opens from \(mode)") }
            check("click opens from \(mode) without a headless shell", !panel.isRunning && panel.terminalView == nil)
            check("button and overflow reflect open panel", button.state == .on && item?.label == "Hide Terminal" && overflow.state == .on)
            check("another window is independent", second.terminal.panel == nil && second.toolbarButton("terminal")?.state == .off)
            first.tabs.toggleSplit()
            await listed(first.browser, at: home)
            first.tabs.newTab(at: home)
            await listed(first.browser, at: home)
            check("panel belongs to its window across panes and tabs", first.terminal.panel === panel && button.state == .on)
            check("overflow dispatches the same close action", NSApp.sendAction(overflow.action!, to: overflow.target, from: overflow))
            check("overflow hides the retained panel and restores file focus", !first.terminal.isVisible && first.terminal.panel === panel && button.state == .off && first.window?.firstResponder === first.browser.focusView)
        }
        button.performClick(nil)
        let opened = first.terminal.panel
        opened?.onClose?()
        check("panel hide updates toolbar and overflow without discarding it", !first.terminal.isVisible && first.terminal.panel === opened && button.state == .off && overflow.state == .off)
        button.performClick(nil)

        // Switched off, the button leaves the toolbar rather than sitting there
        // dimmed, in every open window and in the identifiers a new one builds from.
        AppPreferences.shared.experimentalTerminalEnabled = false
        let terminalMenuItem = NSApp.mainMenu?.firstItem(action: #selector(MainWindowController.toggleTerminal(_:)))
        check("settings opt-out withdraws the button from every window",
              !identifiers(of: first).contains(identifier) && !identifiers(of: second).contains(identifier),
              "first=\(names(of: first)) second=\(names(of: second))")
        check("the withdrawn button is released rather than detached and held",
              first.toolbarButton("terminal") == nil && second.toolbarButton("terminal") == nil)
        check("a window opened while off builds a toolbar without it",
              !first.toolbar.toolbarDefaultItemIdentifiers(toolbar).contains(identifier),
              names(first.toolbar.toolbarDefaultItemIdentifiers(toolbar)))
        check("the menu command hides on the same preference", terminalMenuItem?.isHidden == true,
              terminalMenuItem.map { "hidden=\($0.isHidden)" } ?? "no menu item")
        check("the opt-out hides the retained panel", !first.terminal.isVisible && first.terminal.panel === opened)
        check("the withdrawn item stays insertable", first.toolbar.toolbarAllowedItemIdentifiers(toolbar).contains(identifier))
        first.toggleTerminal(nil)
        check("the withdrawn action cannot reveal the retained panel", !first.terminal.isVisible && first.terminal.panel === opened)

        AppPreferences.shared.experimentalTerminalEnabled = true
        let split = NSToolbarItem.Identifier("tursora.split")
        check("re-enabling returns the button to its place after Split View",
              identifiers(of: first).firstIndex(of: identifier) == identifiers(of: first).firstIndex(of: split).map { $0 + 1 }
              && identifiers(of: second).contains(identifier)
              && first.toolbar.toolbarDefaultItemIdentifiers(toolbar).contains(identifier),
              "first=\(names(of: first))")
        check("re-enabling brings the menu command back", terminalMenuItem?.isHidden == false)
        guard let restored = first.toolbarButton("terminal"),
              let restoredItem = toolbar.items.first(where: { $0.itemIdentifier == identifier }),
              let restoredOverflow = restoredItem.menuFormRepresentation else {
            fail("the restored button and overflow exist")
        }
        check("the restored button describes opening the kept session",
              restored.isEnabled && restored.state == .off && restoredItem.label == "Show Terminal"
              && restoredOverflow.title == "Show Terminal" && restoredOverflow.state == .off
              && !first.terminal.isVisible && first.terminal.panel === opened)
        first.window?.setContentSize(NSSize(width: 560, height: 360))
        first.window?.contentView?.layoutSubtreeIfNeeded()
        check("narrow toolbar retains usable overflow", NSApp.sendAction(restoredOverflow.action!, to: restoredOverflow.target, from: restoredOverflow) && first.terminal.panel != nil)
        check("the restored button tracks the panel it reopened", restored.state == .on && restoredItem.label == "Hide Terminal")
        first.terminal.hide()
    }

    private static func identifiers(of wc: MainWindowController) -> [NSToolbarItem.Identifier] {
        wc.window?.toolbar?.items.map(\.itemIdentifier) ?? []
    }
    private static func names(of wc: MainWindowController) -> String { names(identifiers(of: wc)) }
    private static func names(_ ids: [NSToolbarItem.Identifier]) -> String {
        ids.map(\.rawValue).joined(separator: " ")
    }
}
