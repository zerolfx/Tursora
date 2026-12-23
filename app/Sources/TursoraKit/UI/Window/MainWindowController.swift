import AppKit

/// One window: the tabs, and around them the sidebar, the preview and the
/// terminal. It puts the parts together and answers for the active pane; what a
/// part remembers lives with that part.
final class MainWindowController: NSWindowController, NSWindowDelegate, BrowserHost {

    let provider: FileProvider
    let places: PlacesModel
    let sidebar: SidebarViewController
    let tabs: TabsController
    var browser: BrowserViewController { tabs.current }

    /// The sidebar, the tabs and the preview, side by side.
    private let columns = NSSplitViewController()
    /// The columns, and the terminal under them.
    private let rows = NSSplitViewController()
    private(set) lazy var sidebarPane = SidebarPane(window: self, in: columns)
    private(set) lazy var preview = PreviewPane(window: self, in: columns)
    private(set) lazy var terminal = TerminalPane(window: self, in: rows)
    private(set) lazy var toolbar = WindowToolbar(window: self)
    private(set) lazy var filterField = FilterField(window: self)
    /// Made when it is first shown.
    var viewOptions: ViewOptionsWindowController?

    private var observers: [NotificationToken] = []
    private var eventMonitors: [Any] = []
    /// What moves while a saved session is put back is no change to remember.
    private(set) var isRestoringSession = false

    var onClose: (() -> Void)?
    var onSessionChanged: (() -> Void)?
    /// Opens another window at a folder; nil when nothing can.
    var openWindow: (URL) -> MainWindowController? = { _ in nil }
    private(set) lazy var commandPalette = CommandPaletteController(host: self)

    init(provider: FileProvider, places: PlacesModel, initialURL: URL,
         viewPropertiesStore: DirectoryViewPropertiesStore = .shared) {
        self.provider = provider
        self.places = places
        self.sidebar = SidebarViewController(places: places, provider: provider)
        self.tabs = TabsController(provider: provider, initialURL: initialURL, host: nil, viewPropertiesStore: viewPropertiesStore)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: WindowPlacement.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.minSize = WindowPlacement.minimumSize
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .automatic
        window.tabbingMode = .disallowed          // D1: tabs are ours, not the window's
        super.init(window: window)
        window.delegate = self

        columns.splitView.dividerStyle = .thin
        columns.addSplitViewItem(sidebarPane.item)
        columns.addSplitViewItem(NSSplitViewItem(viewController: tabs))
        rows.splitView.isVertical = false
        rows.splitView.dividerStyle = .thin
        rows.addSplitViewItem(NSSplitViewItem(viewController: columns))
        window.contentViewController = rows
        toolbar.attach()
        WindowPlacement.applyInitialFrame(to: window)
        sidebarPane.arrange()

        // Only now: loading the panes already reports a selection, and there was
        // no toolbar to show it in.
        connectTabs()
        connectSidebar()
        window.initialFirstResponder = browser.focusView
        installEventMonitors()
        observers = [
            NotificationCenter.default.observe(NSSplitView.didResizeSubviewsNotification, object: columns.splitView, queue: .main) { [weak self] _ in
                self?.sidebarPane.geometryChanged()
            },
            NotificationCenter.default.observe(.tursoraShortcutsChanged, queue: .main) { [weak self] _ in self?.toolbar.sync() },
            NotificationCenter.default.observe(.tursoraPreferencesChanged, queue: .main) { [weak self] _ in self?.preferencesChanged() },
        ]
    }
    required init?(coder: NSCoder) { fatalError() }

    private func connectTabs() {
        tabs.host = self
        tabs.onCloseLastTab = { [weak self] in self?.window?.performClose(nil) }
        tabs.onDetachTab = { [weak self] snapshot in
            guard let url = snapshot.panes.first?.url, let detached = self?.openWindow(url) else { return false }
            snapshot.restore(in: detached.tabs)
            return true
        }
        tabs.onCurrentLocationChanged = { [weak self] url in self?.locationChanged(url) }
        tabs.onTabsChanged = { [weak self] in self?.toolbar.sync(); self?.filterField.sync() }
        tabs.onWorkspaceSessionChanged = { [weak self] in self?.onSessionChanged?() }
    }

    private func connectSidebar() {
        sidebar.actions = LocationActions(
            open: { [weak self] url in self?.browser.navigate(to: url) },
            openInNewTab: { [weak self] url in self?.tabs.newTab(at: url) },
            openInOtherPane: { [weak self] url in self?.tabs.openInOtherPane(url) },
            dropFiles: { [weak self] urls, dest, op in self?.browser.dropFiles(urls, to: dest, op: op) })
        sidebar.onOpenFile = { [weak self] url in _ = self?.browser.fileOpener(url) }
        // Spring-loaded places select the place; the folder tree expands in place.
        sidebar.onSpringLoad = { [weak self] url in self?.browser.navigate(to: url) }
        sidebar.onFoldersChanged = { [weak self] in
            guard let self, !self.isRestoringSession else { return }
            self.onSessionChanged?()
        }
    }

    private func locationChanged(_ url: URL) {
        viewOptions?.refresh()
        guard let window else { return }
        let representedURL = browser.archiveSourceURL ?? url
        window.title = provider.displayName(for: representedURL)
        window.representedURL = representedURL
        sidebar.syncSelection(to: browser.folderOnDisk ?? url)
        terminal.followBrowser()
        toolbar.sync()
        filterField.sync()
        preview.refresh()
    }

    private func preferencesChanged() {
        if !AppPreferences.shared.experimentalTerminalEnabled { terminal.hide() }
        toolbar.syncTerminal()
    }

    func focusBrowser() { window?.makeFirstResponder(browser.focusView) }

    // MARK: - The workspace session

    var workspaceSessionState: WorkspaceWindowState {
        let frame = window.map {
            WorkspaceWindowFrame(x: $0.frame.minX, y: $0.frame.minY,
                                 width: $0.frame.width, height: $0.frame.height)
        }
        return WorkspaceWindowState(tabs: tabs.pages.map(\.workspaceTabState),
                                    selectedTabIndex: tabs.currentIndex, frame: frame,
                                    sidebarWidth: sidebarPane.width,
                                    sidebarCollapsed: sidebarPane.isCollapsed,
                                    isMiniaturized: window?.isMiniaturized ?? false,
                                    foldersVisible: sidebar.foldersVisible, foldersFraction: sidebar.foldersFraction,
                                    foldersShowHidden: sidebar.foldersPanel?.model.showsHiddenFolders ?? false,
                                    foldersLimitToHome: sidebar.foldersPanel?.model.limitsToHome ?? true,
                                    previewVisible: preview.isVisible,
                                    previewWidth: Double(preview.width))
    }

    /// The application owns window ordering and minimization after every
    /// window is restored. This method does not bring a background window forward.
    func restoreWorkspaceSession(_ state: WorkspaceWindowState) {
        guard let state = state.sanitized() else { return }
        isRestoringSession = true
        defer { isRestoringSession = false }
        if let frame = state.frame, let window {
            let proposed = NSRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
            let safe = WindowPlacement.constrainedFrame(
                proposed, visibleFrames: NSScreen.screens.map(\.visibleFrame), minimumSize: window.minSize)
            window.setFrame(safe, display: false)
        }
        sidebarPane.arrange(width: state.sidebarWidth, collapsed: state.sidebarCollapsed)
        sidebar.foldersFraction = state.foldersFraction
        if state.foldersVisible || state.foldersShowHidden || !state.foldersLimitToHome {
            sidebar.setFoldersPanelVisible(true, active: false)
            sidebar.foldersPanel?.model.showsHiddenFolders = state.foldersShowHidden
            sidebar.foldersPanel?.model.limitsToHome = state.foldersLimitToHome
            sidebar.setFoldersPanelVisible(state.foldersVisible, active: !state.sidebarCollapsed)
        } else { sidebar.setFoldersPanelVisible(false) }
        tabs.restoreWorkspaceTabs(state.tabs, selectedIndex: state.selectedTabIndex)
        // The width is remembered before the pane is shown, so the restored
        // pane opens at the size it was closed at rather than the default.
        preview.width = CGFloat(state.previewWidth)
        if state.previewVisible { preview.toggle() }
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.initialFirstResponder = browser.focusView
        focusBrowser()
    }

    // MARK: - Keyboard & mouse that menus cannot express

    private func installEventMonitors() {
        let monitors = [
            // The same persistent catalog owns menu and contextual bindings.
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, e.window === self.window else { return e }
                return ShortcutDispatcher.handle(e, in: self) ? nil : e
            },
            // Mouse buttons 4/5 (buttonNumber 3/4) — back/forward, as in every browser.
            NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] e in
                guard let self, e.window === self.window else { return e }
                switch e.buttonNumber {
                case 3: self.browser.goBack(); return nil
                case 4: self.browser.goForward(); return nil
                default: return e
                }
            },
        ]
        eventMonitors = monitors.compactMap { $0 }
    }

    // MARK: - BrowserHost

    var isSplit: Bool { tabs.isSplit }
    var canTransferToOtherPane: Bool { tabs.currentPage.inactive?.canModifyCurrentLocation == true }
    func openInNewTab(_ url: URL, activate: Bool) { tabs.newTab(at: url, activate: activate) }
    func openInNewWindow(_ url: URL) { _ = openWindow(url) }
    func openInOtherPane(_ url: URL) { tabs.openInOtherPane(url) }
    func transferToOtherPane(_ urls: [URL], move: Bool) {
        guard let other = tabs.currentPage.inactive, other.canModifyCurrentLocation,
              !move || browser.canModifySelectedItems, let dest = other.currentURL else { return }
        browser.dropFiles(urls, to: dest, op: move ? .move : .copy)
    }

    func selectionDidChange(in pane: BrowserViewController) {
        guard pane === browser else { return }
        toolbar.sync()
        preview.refresh()
    }

    func contentsDidChange(in pane: BrowserViewController) {
        guard pane === browser else { return }
        preview.refresh(force: true)
    }

    func viewModeDidChange(in pane: BrowserViewController) {
        guard pane === browser else { return }
        viewOptions?.refresh()
        toolbar.sync()
    }

    func focusSearch(in pane: BrowserViewController) {
        guard pane === browser else { return }
        filterField.sync()
        filterField.focus()
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) { onSessionChanged?() }
    func windowDidResize(_ notification: Notification) { onSessionChanged?() }
    func windowDidMiniaturize(_ notification: Notification) { onSessionChanged?() }
    func windowDidDeminiaturize(_ notification: Notification) { onSessionChanged?() }
    func windowDidBecomeKey(_ notification: Notification) { onSessionChanged?() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard terminal.confirmClose() else { return false }
        let tasks = TransferTaskCenter.shared
        guard tasks.hasActiveTasks(ownedBy: sender) else { return true }
        tasks.cancelTasks(ownedBy: sender) { [weak self] in self?.window?.close() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        viewOptions?.close()
        tabs.pages.flatMap(\.panes).forEach { $0.suspend() }
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors = []
        terminal.shutdown()
        preview.shutdown()
        sidebar.setFoldersActive(false)
        // Undo entries keep their panes alive, and a closed window has no Undo.
        window?.undoManager?.removeAllActions()
        observers = []
        onClose?()
    }
}
