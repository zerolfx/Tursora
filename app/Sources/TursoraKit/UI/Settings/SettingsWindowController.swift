import AppKit

extension NSEdgeInsets {
    /// The margins of every Settings page.
    static let settingsPage = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
}

/// The Settings window: one tab per page. A page builds and refreshes itself;
/// the window decides which one shows and when a shortcut stops being recorded.
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTabViewDelegate {
    private static let shared = SettingsWindowController()

    static func show() {
        guard !RunMode.isHeadless else { return }
        shared.generalController.refresh()
        shared.showWindow(nil)
        shared.window?.makeKeyAndOrderFront(nil)
    }

    let settingsTabs = NSTabView()
    let generalController: GeneralSettingsViewController
    let shortcutsController: ShortcutsSettingsViewController
    let terminalController = TerminalSettingsViewController()
    let updatesController: UpdatesSettingsViewController
    private let preferences: AppPreferences
    private var preferencesObserver: NotificationToken?

    init(preferences: AppPreferences = .shared, shortcuts: ShortcutStore = .shared,
         viewPropertiesStore: DirectoryViewPropertiesStore = .shared,
         updater: AppUpdater = .shared,
         workspaceStore: WorkspaceSessionStore = .shared) {
        self.preferences = preferences
        generalController = GeneralSettingsViewController(preferences: preferences, viewPropertiesStore: viewPropertiesStore,
                                                          workspaceStore: workspaceStore)
        shortcutsController = ShortcutsSettingsViewController(store: shortcuts)
        updatesController = UpdatesSettingsViewController(updater: updater)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 745),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.center()
        addTab("general", "General", NSScrollView.vertical(generalController.view, fillsViewport: true))
        addTab("shortcuts", "Shortcuts", shortcutsController.view)
        addTab("terminal", "Terminal", NSScrollView.vertical(terminalController.view, fillsViewport: true))
        addTab("updates", "Updates", updatesController.view)
        settingsTabs.delegate = self
        window.contentView?.pinToEdges(settingsTabs, insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8))
        window.initialFirstResponder = generalController.extensionsCheckbox
        generalController.defaultFileManager.alertWindow = window
        preferencesObserver = preferences.notificationCenter.observe(.tursoraPreferencesChanged, object: preferences, queue: .main) {
            [weak self] _ in self?.followTerminalSwitch()
        }
        followTerminalSwitch()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func addTab(_ identifier: String, _ title: String, _ view: NSView) {
        let tab = NSTabViewItem(identifier: identifier)
        tab.label = title
        tab.view = view
        settingsTabs.addTabViewItem(tab)
    }

    /// The Terminal panel is switched on General, and off there it takes no settings.
    private func followTerminalSwitch() { terminalController.isAvailable = preferences.experimentalTerminalEnabled }

    func windowWillClose(_ notification: Notification) { shortcutsController.recorder.stopRecording() }
    func windowDidResignKey(_ notification: Notification) { shortcutsController.recorder.stopRecording() }
    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) { shortcutsController.recorder.stopRecording() }
    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard tabViewItem?.identifier as? String == "shortcuts" else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        shortcutsController.revealSelectedCommand()
    }

    /// The role can be handed to another application while this window sits
    /// open, so the line is read again whenever the window comes forward.
    func windowDidBecomeKey(_ notification: Notification) { generalController.defaultFileManager.sync() }
}
