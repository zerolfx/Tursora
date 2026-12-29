import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {

    /// Keeps the menu bar in step with the settings.
    private var menuObservers: [NotificationToken] = []
    private(set) var windowControllers: [MainWindowController] = []
    let provider: FileProvider
    let places: PlacesModel
    private let dockDirectories: DockMenuDirectories
    private let updater: AppUpdater
    let workspaceStore: WorkspaceSessionStore
    private let viewPropertiesStore: DirectoryViewPropertiesStore
    private(set) var autosave: WorkspaceAutosave!
    private weak var activeWorkspaceWindow: MainWindowController?
    private var isCheckingTerminalQuit = false
    private var terminationPending = false
    var terminalTaskConfirmation: TerminalTaskConfirmation.Decision = TerminalTaskConfirmation.confirm
    /// What launching opens once the menus exist: the saved workspace, or what
    /// the smoke-test executable puts in its place.
    private let openFirstWindows: (AppDelegate) -> Void

    init(provider: FileProvider = LocalFileProvider(), places: PlacesModel = PlacesModel(),
         dockDirectories: DockMenuDirectories? = nil, updater: AppUpdater = .shared,
         workspaceStore: WorkspaceSessionStore = .shared,
         preferences: AppPreferences = .shared,
         viewPropertiesStore: DirectoryViewPropertiesStore = .shared,
         openFirstWindows: @escaping (AppDelegate) -> Void = { $0.beginWorkspaceSession() }) {
        self.updater = updater
        self.workspaceStore = workspaceStore
        self.viewPropertiesStore = viewPropertiesStore
        self.provider = provider
        self.places = places
        self.dockDirectories = dockDirectories ?? .system(home: provider.homeURL)
        self.openFirstWindows = openFirstWindows
        super.init()
        autosave = WorkspaceAutosave(store: workspaceStore, preferences: preferences) { [unowned self] in currentWorkspaceState }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A process-local visual QA override leaves the user's system
        // appearance and the normally launched application unchanged.
        switch ProcessInfo.processInfo.environment["TURSORA_UI_TEST_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        NSApp.mainMenu = MainMenu.build()
        menuObservers = [Notification.Name.tursoraPreferencesChanged, .tursoraShortcutsChanged].map {
            NotificationCenter.default.observe($0) { _ in
                if let menu = NSApp.mainMenu { MainMenu.applyPreferences(to: menu) }
            }
        }
        ShortcutDispatcher.installInputProtection()
        // A run that crashed or was force-quit leaves its ZIP staging behind.
        // Every live session registers its directory and is closed at quit, so
        // anything still there at launch belongs to nobody. Off the main thread:
        // it touches the filesystem and nothing on screen waits for it.
        DispatchQueue.global(qos: .utility).async { OwnedTemporaryDirectory.sweepOrphans() }
        openFirstWindows(self)
        updater.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Info windows save a comment still being typed when they close; ⌘Q
    /// closes nothing by itself, so do it here.
    func applicationWillTerminate(_ notification: Notification) {
        // Capture logical archive locations before any shutdown removes their
        // temporary workspace, and before cleanup changes focus or window state.
        autosave.prepareForTermination()
        do { try DirectoryViewPropertiesStore.shared.flush() }
        catch { NSLog("Could not save folder view settings: %@", error.localizedDescription) }
        InfoWindowController.closeAll()
        windowControllers.forEach {
            $0.terminal.shutdown()
            // Release transfer journals while the process is still alive so
            // private recovery storage is reclaimed on an ordinary quit.
            $0.window?.undoManager?.removeAllActions()
        }
        ArchiveWorkspace.shared.shutdownAll()
    }

    @objc func showSettings(_ sender: Any?) { SettingsWindowController.show() }

    @objc func checkForUpdates(_ sender: Any?) { updater.checkForUpdates(sender) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdates(_:)) { return updater.canCheckForUpdates }
        return true
    }

    @objc func showFileOperations(_ sender: Any?) { TransferTasksWindowController.shared.show() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPending { return .terminateLater }
        guard confirmTerminalTermination() else { return .terminateCancel }
        terminationPending = true
        // Save pending logical ZIP destinations before cancelling workers.
        autosave.prepareForTermination()
        // Reply only after AppKit has received terminateLater, even when there
        // are no workers. Temporary roots outlive their extraction processes.
        DispatchQueue.main.async {
            TransferTaskCenter.shared.cancelAll {
                ArchiveWorkspace.shared.shutdownAll {
                    let terminals = DispatchGroup()
                    for controller in self.windowControllers {
                        terminals.enter()
                        controller.terminal.shutdown { terminals.leave() }
                    }
                    terminals.notify(queue: .main) {
                        // A just-closed window may already have left our array
                        // while its owned process shutdown is still finishing.
                        TerminalProcessLifecycle.whenAllStopped {
                            sender.reply(toApplicationShouldTerminate: true)
                        }
                    }
                }
            }
        }
        return .terminateLater
    }

    /// Ask before freezing workspace saves or cancelling any unrelated work.
    /// Sparkle's relaunch quit request uses this same application delegate path.
    func confirmTerminalTermination() -> Bool {
        guard !isCheckingTerminalQuit else { return false }
        isCheckingTerminalQuit = true
        defer { isCheckingTerminalQuit = false }
        return terminalTaskConfirmation(.quit, windowControllers.compactMap { $0.terminal.panel?.activitySnapshot() })
    }

    /// A file manager stays alive with no windows open, like Finder does.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon with no windows open should give you one.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { newWindow(self) }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        DockMenu.make(target: self, directories: dockDirectories)
    }

    // Dock actions can arrive with a nil sender, so each destination has a
    // distinct selector instead of depending on an NSMenuItem payload.
    @objc func newWindowFromDock(_ sender: Any?) { openDockWindow(.newWindow) }
    @objc func openDownloadsFromDock(_ sender: Any?) { openDockWindow(.downloads) }
    @objc func openApplicationsFromDock(_ sender: Any?) { openDockWindow(.applications) }

    private func openDockWindow(_ command: DockMenuCommand) {
        guard let url = command.destination(in: dockDirectories) else { return }
        newWindow(at: url)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Finder-style: dropping a folder on the Dock icon browses it, and a file
    /// is shown selected in its folder. Show in Finder from another
    /// application arrives here too once Tursora is the file viewer (D115).
    func application(_ application: NSApplication, open urls: [URL]) {
        for target in IncomingOpen.targets(for: urls) {
            let wc = newWindow(at: target.directory)
            if !target.items.isEmpty { wc.browser.reveal(target.items, in: target.directory) }
        }
    }

    @discardableResult @objc func newWindow(_ sender: Any?) -> MainWindowController {
        newWindow(at: provider.homeURL)
    }

    /// A launch places and shows the windows it opens by itself.
    @discardableResult
    func newWindow(at url: URL, show: Bool = true) -> MainWindowController {
        let wc = MainWindowController(provider: provider, places: places, initialURL: url, viewPropertiesStore: viewPropertiesStore)
        windowControllers.append(wc)
        wc.openWindow = { [weak self] in self?.newWindow(at: $0) }
        wc.onClose = { [weak self, weak wc] in
            guard let self else { return }
            self.windowControllers.removeAll { $0 === wc }
            if self.activeWorkspaceWindow === wc { self.activeWorkspaceWindow = self.windowControllers.last }
            self.autosave.windowsChanged()
        }
        wc.onSessionChanged = { [weak self, weak wc] in
            guard let self, let wc else { return }
            if wc.window?.isKeyWindow == true { self.activeWorkspaceWindow = wc }
            self.autosave.windowsChanged()
        }
        if show {
            // Cascade new windows instead of stacking them exactly on top of each other.
            if let last = windowControllers.dropLast().last?.window, let w = wc.window {
                WindowPlacement.cascade(w, from: last)
            }
            activeWorkspaceWindow = wc
            wc.showWindow(self)
        }
        autosave.windowsChanged()
        return wc
    }

    /// Called once at application launch, separately from menus/updater setup
    /// so lifecycle tests can use their own provider, preferences and disk file.
    func beginWorkspaceSession(showWindows: Bool = true) {
        autosave.begin { openWindows(of: $0, show: showWindows) }
    }

    private func openWindows(of saved: WorkspaceSessionState, show: Bool) {
        let explicitlyOpenedWindow = windowControllers.last
        var restored: [(MainWindowController, WorkspaceWindowState)] = []
        for savedWindow in saved.windows {
            guard let initialURL = savedWindow.tabs.first?.panes.first?.url else { continue }
            let wc = newWindow(at: initialURL, show: false)
            wc.restoreWorkspaceSession(savedWindow)
            restored.append((wc, savedWindow))
        }
        if windowControllers.isEmpty { newWindow(at: provider.homeURL, show: false) }
        if show {
            for (wc, saved) in restored {
                wc.window?.orderBack(nil)
                if saved.isMiniaturized { wc.window?.miniaturize(nil) }
            }
        }
        let selected = restored.indices.contains(saved.activeWindowIndex) ? restored[saved.activeWindowIndex].0 : windowControllers.first
        activeWorkspaceWindow = explicitlyOpenedWindow ?? selected
        // Restoring an all-minimized workspace should not unminimize it.
        if show, let active = activeWorkspaceWindow, active.window?.isMiniaturized != true {
            active.window?.makeKeyAndOrderFront(nil)
            active.window?.makeFirstResponder(active.browser.focusView)
        }
    }

    var currentWorkspaceState: WorkspaceSessionState {
        WorkspaceSessionState(windows: windowControllers.map(\.workspaceSessionState),
                              activeWindowIndex: windowControllers.firstIndex { $0 === activeWorkspaceWindow } ?? 0)
    }
}
