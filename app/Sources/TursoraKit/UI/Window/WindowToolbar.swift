import AppKit

private extension NSToolbarItem.Identifier {
    static let sidebar = Self("tursora.sidebar")
    static let back = Self("tursora.back")
    static let forward = Self("tursora.forward")
    static let up = Self("tursora.up")
    static let split = Self("tursora.split")
    static let terminal = Self("tursora.terminal")
    static let viewMode = Self("tursora.viewMode")
    static let group = Self("tursora.group")
    static let share = Self("tursora.share")
    static let more = Self("tursora.more")
    static let search = Self("tursora.search")
}

/// The window's toolbar: its items, and what they show of the active pane.
final class WindowToolbar: NSObject, NSToolbarDelegate, NSSharingServicePickerToolbarItemDelegate {
    private unowned let owner: MainWindowController
    private let toolbar = NSToolbar(identifier: "TursoraMainToolbar")
    private var isUpdatingTerminalPresence = false

    init(window: MainWindowController) {
        owner = window
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
    }

    func attach() { owner.window?.toolbar = toolbar }

    // MARK: - Keeping the items in step

    private var shortcuts: ShortcutStore { ShortcutStore.shared }

    /// AppKit validates only the plain buttons. Items made of a view, and Share,
    /// follow by hand.
    func sync() {
        let pane = owner.browser
        (item(.back)?.view as? NSControl)?.isEnabled = pane.canGoBack
        (item(.forward)?.view as? NSControl)?.isEnabled = pane.canGoForward
        (item(.viewMode)?.view as? NSSegmentedControl).map(syncViewModes)
        item(.split).map(syncSplit)
        syncTerminal()
        item(.share)?.isEnabled = canShareSelection
        toolbar.validateVisibleItems()
    }

    /// Toolbars sharing an identifier share their item configuration, so a
    /// second window's insertion or removal reaches this one without passing
    /// through any code here. Items are therefore looked up, never remembered.
    private func item(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        toolbar.items.first { $0.itemIdentifier == id }
    }

    private func syncViewModes(_ control: NSSegmentedControl) {
        for (segment, mode) in ViewMode.menuOrder.enumerated() {
            control.setToolTip(shortcuts.hint("as \(mode.title)", for: mode.command), forSegment: segment)
            if mode == owner.browser.viewMode { control.selectedSegment = segment }
        }
    }

    private func syncSplit(_ item: NSToolbarItem) {
        sync(item, title: owner.tabs.splitActionTitle, isOn: owner.tabs.isSplit, command: #selector(MainWindowController.toggleSplit(_:)))
    }

    func syncTerminal() {
        syncTerminalPresence()
        item(.terminal).map(syncTerminal)
    }

    private func syncTerminal(_ item: NSToolbarItem) {
        sync(item, title: owner.terminal.toggleTitle, isOn: owner.terminal.isVisible, command: #selector(MainWindowController.toggleTerminal(_:)))
    }

    /// The button is present only while Settings keeps the entry point on. A
    /// permanently dimmed button explains nothing about why it cannot be used,
    /// so the toolbar drops it exactly as the View menu hides its command.
    private func syncTerminalPresence() {
        guard !isUpdatingTerminalPresence else { return }
        isUpdatingTerminalPresence = true
        defer { isUpdatingTerminalPresence = false }
        let placed = toolbar.items.firstIndex { $0.itemIdentifier == .terminal }
        switch (AppPreferences.shared.experimentalTerminalEnabled, placed) {
        case (true, nil):
            // Back into its own place: after Split View, ahead of the view modes.
            let split = toolbar.items.firstIndex { $0.itemIdentifier == .split }
            toolbar.insertItem(withItemIdentifier: .terminal, at: split.map { $0 + 1 } ?? toolbar.items.count)
        case (false, .some(let index)):
            toolbar.removeItem(at: index)
        default: break
        }
    }

    private func sync(_ item: NSToolbarItem, title: String, isOn: Bool, command: Selector) {
        let button = item.view as? NSButton, state: NSControl.StateValue = isOn ? .on : .off
        button?.state = state
        button?.toolTip = shortcuts.hint(title, for: command)
        button?.setAccessibilityLabel(title)
        item.label = title
        item.toolTip = button?.toolTip
        item.menuFormRepresentation?.title = title
        item.menuFormRepresentation?.state = state
    }

    // MARK: - Share

    /// Pure: read from the rows, so validating the toolbar never extracts.
    var canShareSelection: Bool { owner.browser.fileView.selectedItems.contains(where: \.canAccess) }
    /// What Share is handed: a file URL for anything on disk, and an item
    /// provider that extracts first for a ZIP entry not yet extracted (D101).
    var sharingItems: [Any] { owner.browser.fileView.selectedItems.compactMap(ArchiveDragExport.sharingItem(for:)) }

    func items(for pickerToolbarItem: NSSharingServicePickerToolbarItem) -> [Any] { sharingItems }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar).filter { $0 != .terminal || AppPreferences.shared.experimentalTerminalEnabled }
    }

    /// Always names the terminal, whatever Settings says: `insertItem` may only
    /// place an identifier its delegate allows, and that is how the button
    /// comes back when the entry point is switched on again.
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebar, .back, .forward, .up, .flexibleSpace, .split, .terminal, .viewMode, .group, .share, .more, .search]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .sidebar:
            let item = navigationItem(id, "Toggle Sidebar", "sidebar.leading", #selector(MainWindowController.toggleSidebar(_:)))
            item.visibilityPriority = .user
            return item
        case .back: return historyItem(id, "Back", "chevron.left", #selector(MainWindowController.goBack(_:)), back: true)
        case .forward: return historyItem(id, "Forward", "chevron.right", #selector(MainWindowController.goForward(_:)), back: false)
        case .up: return navigationItem(id, "Enclosing Folder", "arrow.up", #selector(MainWindowController.goUp(_:)))
        case .split:
            let item = toggleItem(id, "Split View", "rectangle.split.2x1", #selector(MainWindowController.toggleSplit(_:)))
            syncSplit(item)
            return item
        case .terminal:
            let item = toggleItem(id, "Terminal", "terminal", #selector(MainWindowController.toggleTerminal(_:)))
            syncTerminal(item)
            return item
        case .viewMode: return viewModeItem(id)
        case .group:
            // Finder's Group button: a menu of the Group By keys (items validate through the responder chain).
            let image = NSImage(systemSymbolName: "square.grid.3x1.below.line.grid.1x2", accessibilityDescription: "Group")
            return menuItem(id, "Group", image, toolTip: "Group By", indicator: true, MainMenu.groupByMenuItem().submenu ?? NSMenu())
        case .share:
            let item = NSSharingServicePickerToolbarItem(itemIdentifier: id)
            item.label = "Share"
            item.toolTip = "Share selected items"
            item.delegate = self
            item.autovalidates = false
            item.isEnabled = canShareSelection
            return item
        case .more:
            let image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More actions")
            return menuItem(id, "More", image, toolTip: "More actions", indicator: false, MainMenu.actionsMenu(target: owner))
        case .search: return owner.filterField.makeItem(id)
        default: return nil
        }
    }

    // MARK: - Making items

    private func navigationItem(_ id: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.isBordered = true
        item.isNavigational = true
        item.target = owner
        item.action = action
        return item
    }

    /// Back/forward: click navigates one step; long-press or right-click lists the history.
    private func historyItem(_ id: NSToolbarItem.Identifier, _ label: String, _ symbol: String,
                             _ action: Selector, back: Bool) -> NSToolbarItem {
        let button = LongPressMenuButton()
        button.bezelStyle = .texturedRounded
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.target = owner
        button.action = action
        button.toolTip = "\(label) — hold for history"
        button.menuProvider = { [weak owner] in owner?.browser.historyMenu(back: back) }
        button.isEnabled = false
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.paletteLabel = label
        item.view = button
        item.isNavigational = true
        item.autovalidates = false
        return item
    }

    /// Split / Terminal: a push-on-push-off button whose state follows by hand.
    private func toggleItem(_ id: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ action: Selector) -> NSToolbarItem {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: owner, action: action)
        button.bezelStyle = .texturedRounded
        button.setButtonType(.pushOnPushOff)
        button.imagePosition = .imageOnly
        let item = NSToolbarItem(itemIdentifier: id)
        item.paletteLabel = label
        item.view = button
        item.target = owner
        item.action = action
        item.autovalidates = false
        item.visibilityPriority = .high
        let overflow = NSMenuItem(title: label, action: action, keyEquivalent: "")
        overflow.target = owner
        item.menuFormRepresentation = overflow
        return item
    }

    private func viewModeItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let images = ViewMode.menuOrder.map { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.title)! }
        let control = NSSegmentedControl(images: images, trackingMode: .selectOne, target: self, action: #selector(viewModeChosen(_:)))
        control.segmentStyle = .automatic
        syncViewModes(control)
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "View"
        item.paletteLabel = "View"
        item.view = control
        item.autovalidates = false
        return item
    }

    @objc private func viewModeChosen(_ sender: NSSegmentedControl) {
        guard ViewMode.menuOrder.indices.contains(sender.selectedSegment) else { return }
        owner.browser.setViewMode(ViewMode.menuOrder[sender.selectedSegment])
    }

    private func menuItem(_ id: NSToolbarItem.Identifier, _ label: String, _ image: NSImage?, toolTip: String,
                          indicator: Bool, _ menu: NSMenu) -> NSToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: id)
        item.label = label
        item.paletteLabel = label
        item.toolTip = toolTip
        item.image = image
        item.showsIndicator = indicator
        item.menu = menu
        return item
    }
}
