import AppKit
import Quartz

/// What a browsing pane needs from the window that hosts it.
protocol BrowserHost: AnyObject {
    var places: PlacesModel { get }
    var isSplit: Bool { get }
    /// The other pane shows a folder that takes files: not search results, a
    /// ZIP or the Trash.
    var canTransferToOtherPane: Bool { get }
    func openInNewTab(_ url: URL, activate: Bool)
    func openInNewWindow(_ url: URL)
    func openInOtherPane(_ url: URL)
    func transferToOtherPane(_ urls: [URL], move: Bool)
    func selectionDidChange(in pane: BrowserViewController)
    func contentsDidChange(in pane: BrowserViewController)
    func viewModeDidChange(in pane: BrowserViewController)
    func focusSearch(in pane: BrowserViewController)
}

extension BrowserHost {
    func contentsDidChange(in pane: BrowserViewController) {}
}

/// One browsing pane: its own path navigator, directory model, history, and
/// file views. A tab owns one or two independently navigable panes.
final class BrowserViewController: NSViewController, NSMenuDelegate, NSMenuItemValidation,
                                   QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    let provider: FileProvider
    let model: DirectoryModel
    let history = NavigationHistory()
    /// The details list (always present; the default view).
    let fileList: FileListViewController
    /// The icon grid, created on first use.
    private(set) lazy var columnView: ColumnViewController = {
        let c = ColumnViewController(model: model); wire(c); return c
    }()
    private(set) lazy var iconGrid: IconGridViewController = {
        let g = IconGridViewController(model: model)
        wire(g)
        return g
    }()
    /// Whichever of the two is showing.
    private(set) var fileView: FileViewing
    var focusView: NSView { fileView.focusView }
    let statusBar = StatusBarView()
    let addressBar = BreadcrumbBar()
    weak var host: BrowserHost?

    private(set) var viewMode: ViewMode = .details
    private(set) var zoomIndex: Int = 0
    private(set) var showsPreviews: Bool = true
    let viewPropertiesStore: DirectoryViewPropertiesStore
    var rememberedViewProperties = DirectoryViewProperties()
    var isApplyingViewProperties = false
    var lastAppliedViewProperties: DirectoryViewProperties?
    var viewPropertiesObserver: NSObjectProtocol?
    private(set) var viewPropertiesKey: String?
    var groupKey: GroupKey { model.groupKey }
    var usesGroups: Bool { model.groupKey != .none }

    /// ⌘X state is app-wide: cut in one tab, paste in another.
    static var cutState: (changeCount: Int, urls: [URL])? {
        didSet { NotificationCenter.default.post(name: .tursoraCutStateChanged, object: nil) }
    }

    var onLocationChanged: ((URL) -> Void)?
    /// Includes pending navigation, before a ZIP has finished preparing.
    var onWorkspaceSessionChanged: (() -> Void)?
    /// The pane took focus or was clicked — the tab page activates it.
    var onFocus: (() -> Void)?

    let searchSession: SearchSession
    let searchPanel = SearchPanelController()
    var isSearching = false
    /// See BrowserViewRestoration.swift for the rules of these five.
    var restoration: ViewRestoration?
    /// What the listing now replacing the rows is to put back; nil when they
    /// belong to the folder the pane has left.
    var arrivingView: ArrivingView?
    var isReplacingRows = false
    /// Old path → new URL for items the rows on screen still show under their
    /// old names, so the selection follows them instead of being dropped. The
    /// path as it is: `standardizedFileURL` answers differently once the old
    /// name is gone.
    var pendingRenames: [String: URL] = [:]
    /// The new paths among them that the listing now running may have missed.
    var renamedSinceListing: Set<String> = []
    var searchPanelHeight: NSLayoutConstraint?
    private(set) var currentURL: URL?
    private var workspaceNavigationURL: URL
    /// Startup panes need a name before loading succeeds. File actions still
    /// use currentURL, and an existing listing keeps its own location on failure.
    var chromeLocationURL: URL { currentURL ?? workspaceNavigationURL }
    var workspacePaneState: WorkspacePaneState {
        WorkspacePaneState(url: ArchiveWorkspace.shared.logicalURL(for: workspaceNavigationURL),
                           search: isSearching ? searchSession.request : nil,
                           viewState: pendingWorkspaceView?.state ?? capturedWorkspaceViewState)
    }
    var pendingWorkspaceView: (location: URL, search: Bool, state: WorkspacePaneViewState)?
    var isRestoringWorkspaceView = false
    private var navigationGeneration = 0
    private(set) var isPreparingArchive = false
    private var archivePreparation: ArchivePreparationSubscription?
    private var openingArchive: (source: URL, target: URL)?
    private var failedArchive: (source: URL, target: URL)?
    private var suspendedNavigation: URL?
    var failedArchiveURL: URL? { failedArchive?.target }
    let archiveNotice = ArchiveNavigationNotice()
    /// Access banner for a location that could not be listed; shares the
    /// archive notice's host. See UI/TrashBrowser.swift.
    var locationNotice: LocationNotice?
    private let archiveNoticeHost = NSView()
    private var archiveNoticeHeight: NSLayoutConstraint?
    var fileOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var archiveFileOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Test seam for Open With; nil opens through NSWorkspace.
    var openWithOpener: (([URL], URL) -> Void)?
    var archiveSourceURL: URL? { currentURL.flatMap { ArchiveWorkspace.shared.session(for: $0)?.archiveURL } }
    var isBrowsingArchive: Bool { archiveSourceURL != nil }
    var canModifyCurrentLocation: Bool { canModifySelectedItems && !isSearching && !isBrowsingTrash }
    var canModifySelectedItems: Bool { currentURL != nil && !isBrowsingArchive && !isPreparingArchive }
    var archiveStatus: String? { isBrowsingArchive ? "ZIP · Read-only" : nil }
    /// Whether the selection holds anything that can be read at all. Pure —
    /// it reads the rows, never the disk and never the archive tool — because
    /// menus, the toolbar and the command palette ask it constantly (D98).
    var hasAccessibleSelection: Bool { fileView.selectedItems.contains(where: \.canAccess) }
    var canPreviewSelection: Bool { hasAccessibleSelection && !isPreparingArchive }
    var canOpenSelection: Bool { canPreviewSelection }
    /// The selection's bytes that are on disk right now: what Share is handed
    /// without waiting.
    var publishedSelectionURLs: [URL] { fileView.selectedItems.compactMap(\.publishedContentURL) }
    /// What Quick Look shows for the selection.
    var previewSelectionURLs: [URL] { fileView.selectedItems.compactMap(\.previewContentURL) }
    /// Requests for archive bytes this pane started. Closing the pane cancels
    /// them; navigating does not, so an Open already asked for still happens.
    var archiveRequests: [UUID: ArchivePreparationCancellation] = [:]
    /// The history entry on screen while a remount from history prepares.
    private var pendingHistorySlot: Int?
    /// The failure notice on screen is for a remount, which Retry repeats as one.
    private var failedArchiveRemounts = false
    /// The ZIP location a closed tab was showing, to mount again on reopen.
    private var suspendedArchiveLocation: URL?
    /// The background fetch of the ZIP folder on screen.
    var prefetchRequest: ArchivePreparationCancellation?
    /// Quick Look's request for bytes, and what it covers.
    var quickLookRequest: (locations: Set<URL>, token: ArchivePreparationCancellation)?
    /// How many times Quick Look's bytes arrived and the panel was refreshed.
    private(set) var quickLookRefreshesForTesting = 0
    /// Opens asked for in this main-queue pass, sent as one request.
    var pendingArchiveOpens: [URL] = []
    var archiveOpensInFlight = Set<URL>()
    private let activeIndicator = AdaptiveLayerView()
    var activeIndicatorForTesting: AdaptiveLayerView { activeIndicator }
    private var indicatorHeight: NSLayoutConstraint?
    private var lastError: Error?
    var hasListingError: Bool { lastError != nil || !errorLabel.isHidden || locationNotice != nil }
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let contextMenu = FileContextMenu()
    /// Holds whichever file view is current.
    private let viewHost = NSView()
    private var watcher: DirectoryWatcher?
    private var refreshDebounce: DispatchWorkItem?

    init(provider: FileProvider, initialURL: URL,
         viewPropertiesStore: DirectoryViewPropertiesStore = .shared,
         searchBackend: SearchBackend = LocalSearchBackend()) {
        searchSession = SearchSession(backend: searchBackend)
        workspaceNavigationURL = ArchiveWorkspace.shared.logicalURL(for: initialURL)
        self.viewPropertiesStore = viewPropertiesStore
        let initialProperties = viewPropertiesStore.properties(forKey: Self.persistenceKey(for: initialURL))
        self.rememberedViewProperties = initialProperties
        self.viewMode = initialProperties.viewMode
        self.zoomIndex = initialProperties.zoomIndex(for: initialProperties.viewMode)
        self.showsPreviews = initialProperties.showPreviews
        let routedProvider = ArchiveFileProvider(base: provider)
        self.provider = routedProvider
        self.model = DirectoryModel(provider: routedProvider)
        self.fileList = FileListViewController(model: model)
        self.fileView = fileList
        model.groupKey = initialProperties.groupKey
        model.showHidden = initialProperties.showHidden
        model.setSort(key: initialProperties.sortKey, ascending: initialProperties.ascending)
        super.init(nibName: nil, bundle: nil)
        addressBar.homeURL = provider.homeURL
        addressBar.url = initialURL
        addressBar.onNavigate = { [weak self] url in
            guard let self else { return }
            self.onFocus?()
            self.navigate(to: url)
            self.view.window?.makeFirstResponder(self.focusView)
        }
        // Dropping on a breadcrumb segment lands in that ancestor folder.
        addressBar.onDropFiles = { [weak self] urls, dest, op in self?.dropFiles(urls, to: dest, op: op) }
        wire(fileList)
        observeListColumns()
        configureSearch()
        // Match the persisted mode before loadView mounts a child. Calling
        // setViewMode here would return early because viewMode already matches.
        switch viewMode {
        case .icons: fileView = iconGrid
        case .columns: fileView = columnView
        case .details: break
        }
        setCutMarkers(Self.liveCutURLs)
        contextMenu.delegate = self
        statusBar.onZoomChanged = { [weak self] index in self?.setZoomIndex(index) }
        NotificationCenter.default.addObserver(self, selector: #selector(directoriesChanged(_:)),
                                               name: .tursoraDirectoriesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(cutStateChanged(_:)),
                                               name: .tursoraCutStateChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(workspaceScrollChanged(_:)),
                                               name: NSView.boundsDidChangeNotification, object: nil)

        model.onChange = { [weak self] in
            guard let self else { return }
            // Folder counts and sizes arrive while the user reads. They leave
            // the rows where they are, and columns show neither.
            let metricsOnly = self.model.isApplyingFolderMetrics
            if !metricsOnly || self.viewMode != .columns || self.model.sortKey == .size {
                self.redrawing(keepingPosition: metricsOnly) { self.fileView.reloadData() }
            }
            self.errorLabel.isHidden = self.lastError == nil
            self.updateStatus()
            self.persistViewProperties()
        }
        model.onError = { [weak self] error in
            guard let self else { return }
            self.lastError = error
            self.errorLabel.stringValue = "Cannot open this folder.\n\(error.localizedDescription)"
            self.handleListingFailure(error)
        }
        model.onLoadSuccess = { [weak self] in
            guard let self else { return }
            self.lastError = nil
            self.errorLabel.isHidden = true
            self.dismissLocationNotice()
            self.host?.contentsDidChange(in: self)
        }
        model.onListingWillArrive = { [weak self] in self?.listingWillArrive() }
        model.onListingDidArrive = { [weak self] in self?.listingDidArrive() }
        observeViewProperties()
        // Deferred so the owner can wire onLocationChanged first.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.navigationGeneration == 0 else { return }
            self.navigate(to: initialURL)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        archivePreparation?.cancel()
        prefetchRequest?.cancel()
        // At once on the main thread: a new pane at the same address must not
        // lose its registration to a late removal.
        let owner = ObjectIdentifier(self)
        if Thread.isMainThread {
            MainActor.assumeIsolated { ArchiveWorkspace.shared.setDisplayed(nil, byOwner: owner) }
        } else {
            DispatchQueue.main.async { ArchiveWorkspace.shared.setDisplayed(nil, byOwner: owner) }
        }
        archiveRequests.values.forEach { $0.cancel() }
        NotificationCenter.default.removeObserver(self)
        if let viewPropertiesObserver { NotificationCenter.default.removeObserver(viewPropertiesObserver) }
    }

    // MARK: - Keeping the listing current

    /// Folders whose contents are on screen: the directory plus any expanded subfolders.
    var displayedDirectories: [URL] {
        if isSearching {
            return Array(Set(model.allNodes.map { $0.url.deletingLastPathComponent() }))
                + [searchSession.request?.effectiveRootURL].compactMap { $0 }
        }
        var out: [URL] = []
        if let currentURL { out.append(currentURL) }
        out += fileList.expandedFolderURLs
        out += fileView.displayedDirectoryURLs
        return out
    }

    /// FSEvents reports real paths (/private/var/…) even when we watch through
    /// a symlink (/var/…), so compare with symlinks resolved on both sides. The
    /// changed item can be a link itself, which resolves to somewhere else, or
    /// be gone, which resolves to nothing; its folder is resolved apart from it.
    func isDisplaying(_ path: String) -> Bool {
        let item = URL(fileURLWithPath: path)
        let real = item.resolvingSymlinksInPath().path
        let parent = item.deletingLastPathComponent().resolvingSymlinksInPath().path
        if isSearching, let root = searchSession.request?.effectiveRootURL.resolvingSymlinksInPath().path {
            return [real, parent].contains { $0 == root || $0.hasPrefix(root == "/" ? "/" : root + "/") }
        }
        let dirs = Set(displayedDirectories.map { $0.resolvingSymlinksInPath().path })
        return dirs.contains(real) || dirs.contains((real as NSString).deletingLastPathComponent) || dirs.contains(parent)
    }

    /// FSEvents saw changes; refresh if any touch what this pane shows.
    private func fileSystemChanged(_ paths: [String]) {
        guard paths.contains(where: isDisplaying) else { return }
        scheduleRefresh()
    }

    @objc private func directoriesChanged(_ note: Notification) {
        guard let dirs = note.userInfo?["directories"] as? [URL],
              dirs.contains(where: { isDisplaying($0.standardizedFileURL.path) }) else { return }
        if let renames = note.userInfo?["renames"] as? [URL: URL] {
            let new = Dictionary(renames.map { ($0.key.path, $0.value) }, uniquingKeysWith: { first, _ in first })
            // An item renamed twice before the refresh goes on to its last name.
            pendingRenames = pendingRenames.mapValues { new[$0.path] ?? $0 }.merging(new) { earlier, _ in earlier }
            if let wanted = restoration?.selection { restoration?.selection = wanted.map { new[$0.path] ?? $0 } }
            renamedSinceListing.formUnion(new.values.map(\.path))
        }
        scheduleRefresh()
    }

    /// Coalesce bursts (a copy of many files is many events) into one reload.
    func scheduleRefresh(after delay: TimeInterval = 0.15) {
        refreshDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshPreservingSelection() }
        refreshDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Lists again after a change *around* the user, not one they asked for.
    func refreshPreservingSelection() {
        if !isSearching, !model.isSearchResults, let currentURL,
           Self.persistenceKey(for: currentURL) != viewPropertiesKey {
            load(currentURL)
            return
        }
        // Another listing now would replace the navigation's own, whose
        // completion restores the view and selects what was asked for.
        if !isSearching, !model.isSearchResults, currentURL != nil, !isShowingCurrentListing {
            scheduleRefresh()
            return
        }
        relist()
    }

    /// Whether the rows on screen are the current location's. They are still
    /// the previous folder's while a listing is in flight.
    var isShowingCurrentListing: Bool {
        currentURL != nil && model.listedURL?.standardizedFileURL == currentURL?.standardizedFileURL
    }

    /// Archive locations, browsed or still being prepared, never accept edits or drops.
    private var isReadOnlyLocation: Bool { isBrowsingArchive || isPreparingArchive }
    private func syncReadOnly() {
        fileView.isReadOnly = isReadOnlyLocation
        fileView.allowsRenaming = !isBrowsingTrash
        fileView.allowsRenaming = !isBrowsingTrash
    }

    /// Hook a file view (list or grid) up to the browser.
    private func wire(_ v: FileViewing) {
        v.isReadOnly = isReadOnlyLocation
        v.allowsRenaming = !isBrowsingTrash
        v.onOpen = { [weak self] item in self?.open(item) }
        v.onOpenInNewTab = { [weak self] item in
            guard item.isNavigable else { return }
            self?.host?.openInNewTab(item.url, activate: false)
        }
        v.onRenameCommitted = { [weak self] item, name in self?.rename(item, to: name) }
        v.onSelectionChanged = { [weak self] in
            self?.updateStatus()
            if let self, !self.isRestoringWorkspaceView { self.onWorkspaceSessionChanged?() }
            if let self { NotificationCenter.default.post(name: .tursoraSelectionChanged, object: self) }
            if let self, QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
                // The new item on show, and the one after it, are asked for
                // now, so arrowing through a ZIP rarely waits (D99).
                self.requestQuickLookBytes(for: self.quickLookItemOnShow(in: panel))
                panel.reloadData()
            }
        }
        v.onFocus = { [weak self] in self?.onFocus?() }
        v.onQuickLook = { [weak self] in self?.toggleQuickLook() }
        v.onDropFiles = { [weak self] urls, dest, op in self?.dropFiles(urls, to: dest, op: op) }
        // Spring-loaded folders: navigate this pane, never mutate anything.
        v.onSpringLoad = { [weak self] url in
            guard let self else { return }
            self.onFocus?()
            self.navigate(to: url)
        }
        v.onZoomGesture = { [weak self] step in self?.zoom(by: step) }
        v.contextMenu = contextMenu
        v.setIconSize(ZoomLevel.sizes(for: viewMode)[zoomIndex], showPreviews: showsPreviews)
    }

    override func loadView() {
        let v = SwipeView()
        v.onSwipe = { [weak self] dx in
            // Trackpad "swipe between pages": right-to-left content motion = forward.
            if dx > 0 { self?.goBack() } else if dx < 0 { self?.goForward() }
        }
        view = v
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        activeIndicator.translatesAutoresizingMaskIntoConstraints = false
        viewHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(activeIndicator)
        addressBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(addressBar)
        NSLayoutConstraint.activate([
            addressBar.topAnchor.constraint(equalTo: activeIndicator.bottomAnchor),
            addressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            addressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            addressBar.heightAnchor.constraint(equalToConstant: BreadcrumbBar.height),
        ])
        addChild(searchPanel)
        searchPanel.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(searchPanel.view)
        searchPanel.view.isHidden = true
        let searchHeight = searchPanel.view.heightAnchor.constraint(equalToConstant: 0)
        searchPanelHeight = searchHeight
        NSLayoutConstraint.activate([
            searchPanel.view.topAnchor.constraint(equalTo: addressBar.bottomAnchor),
            searchPanel.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            searchPanel.view.trailingAnchor.constraint(equalTo: view.trailingAnchor), searchHeight,
        ])
        archiveNoticeHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(archiveNoticeHost)
        let noticeHeight = archiveNoticeHost.heightAnchor.constraint(equalToConstant: 0)
        archiveNoticeHeight = noticeHeight
        archiveNotice.cancelButton.target = self
        archiveNotice.cancelButton.action = #selector(cancelArchiveOpening(_:))
        archiveNotice.retryButton.target = self
        archiveNotice.retryButton.action = #selector(retryArchiveOpening(_:))
        archiveNotice.enclosingFolderButton.target = self
        archiveNotice.enclosingFolderButton.action = #selector(openArchiveEnclosingFolder(_:))
        view.addSubview(viewHost)
        view.addSubview(statusBar)
        let h = activeIndicator.heightAnchor.constraint(equalToConstant: 0)
        indicatorHeight = h
        NSLayoutConstraint.activate([
            activeIndicator.topAnchor.constraint(equalTo: view.topAnchor),
            activeIndicator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            activeIndicator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            h,
            archiveNoticeHost.topAnchor.constraint(equalTo: searchPanel.view.bottomAnchor),
            archiveNoticeHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            archiveNoticeHost.trailingAnchor.constraint(equalTo: view.trailingAnchor), noticeHeight,
            viewHost.topAnchor.constraint(equalTo: archiveNoticeHost.bottomAnchor),
            viewHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            viewHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            viewHost.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: StatusBarView.height),
        ])

        errorLabel.alignment = .center
        errorLabel.textColor = .secondaryLabelColor
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.7),
        ])
        mount(fileView)
        syncZoomSlider()
    }

    // MARK: - Name filter (driven by the window's toolbar search field)

    /// Filter-bar text for this pane; empty = unfiltered. Per pane, like Dolphin.
    var nameFilter: String {
        get { model.nameFilter }
        set { model.nameFilter = newValue; onFilterChanged?(newValue) }
    }
    var isFiltering: Bool { !model.nameFilter.isEmpty }
    /// Summary of the current directory name filter.
    var filterSummary: String {
        guard isFiltering else { return "" }
        return "\(model.items.count) of \(model.unfilteredCount) items"
    }
    var onFilterChanged: ((String) -> Void)?

    private func mount(_ v: FileViewing) {
        addChild(v.viewController)
        viewHost.pinToEdges(v.viewController.view)
    }

    // MARK: - View mode, zoom, previews

    func setViewMode(_ mode: ViewMode) {
        guard mode != viewMode else { return }
        let selected = fileView.selectedItems.map(\.url)
        // NSBrowser hands first-responder to an inner column view, so identity
        // with the focus view is too strict; a descendant counts, as it does
        // in ShortcutDispatcher.
        let responder = view.window?.firstResponder
        let hadFocus = responder === fileView.focusView
            || ((responder as? NSView)?.isDescendant(of: fileView.focusView) ?? false)
        fileView.viewController.view.removeFromSuperview()
        fileView.viewController.removeFromParent()
        viewMode = mode
        zoomIndex = rememberedViewProperties.zoomIndex(for: mode)
        switch mode {
        case .icons: fileView = iconGrid
        case .details: fileView = fileList
        case .columns: fileView = columnView
        }
        fileView.isReadOnly = isReadOnlyLocation
        // The list is the always-written source of cut markers; a lazily built
        // view that was not showing when ⌘X or a paste happened catches up here.
        fileView.cutURLs = fileList.cutURLs
        if isViewLoaded { mount(fileView) }
        fileView.setIconSize(ZoomLevel.sizes(for: mode)[zoomIndex], showPreviews: showsPreviews)
        fileView.reloadData()
        fileView.select(urls: selected)
        syncZoomSlider()
        if hadFocus { view.window?.makeFirstResponder(fileView.focusView) }
        host?.viewModeDidChange(in: self)
        persistViewProperties()
    }

    var iconSize: CGFloat { ZoomLevel.sizes(for: viewMode)[zoomIndex] }

    func setZoomIndex(_ index: Int) {
        let clamped = ZoomLevel.clamp(index, for: viewMode)
        guard clamped != zoomIndex else { return }
        zoomIndex = clamped
        rememberedViewProperties.setZoomIndex(clamped, for: viewMode)
        let selected = fileView.selectedItems.map(\.url)
        let offset = fileView.scrollOffset
        let listHorizontalOffset = viewMode == .details ? fileList.horizontalScrollOffset : nil
        fileView.setIconSize(iconSize, showPreviews: showsPreviews)
        fileView.select(urls: selected)
        fileView.scrollOffset = offset
        if let listHorizontalOffset { fileList.horizontalScrollOffset = listHorizontalOffset }
        syncZoomSlider()
        persistViewProperties()
    }

    func zoom(by step: Int) { setZoomIndex(zoomIndex + step) }

    func setShowsPreviews(_ on: Bool) {
        let selected = fileView.selectedItems.map(\.url)
        let offset = fileView.scrollOffset
        let listHorizontalOffset = viewMode == .details ? fileList.horizontalScrollOffset : nil
        showsPreviews = on
        fileView.setIconSize(iconSize, showPreviews: on)
        fileView.select(urls: selected)
        fileView.scrollOffset = offset
        if let listHorizontalOffset { fileList.horizontalScrollOffset = listHorizontalOffset }
        persistViewProperties()
    }

    private func syncZoomSlider() {
        statusBar.setZoom(index: zoomIndex, count: ZoomLevel.sizes(for: viewMode).count)
    }

    // MARK: - Groups (Finder's View ▸ Use Groups / Group By)

    func setGroupKey(_ key: GroupKey) {
        if key != .none { rememberedViewProperties.lastGroupKey = key }
        model.groupKey = key
        persistViewProperties()
    }

    /// ⌃⌘0: off → back to the last key used (Kind at first); on → off.
    @objc func toggleGroups(_ sender: Any?) {
        setGroupKey(usesGroups ? .none : rememberedViewProperties.lastGroupKey)
    }

    @objc func groupBy(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let key = GroupKey(rawValue: raw) else { return }
        setGroupKey(key)
    }

    @objc func viewAsIcons(_ sender: Any?) { setViewMode(.icons) }
    @objc func viewAsList(_ sender: Any?) { setViewMode(.details) }
    @objc func viewAsColumns(_ sender: Any?) { setViewMode(.columns) }
    @objc func zoomIn(_ sender: Any?) { zoom(by: 1) }
    @objc func zoomOut(_ sender: Any?) { zoom(by: -1) }
    @objc func zoomActualSize(_ sender: Any?) { setZoomIndex(ZoomLevel.defaultIndex(for: viewMode)) }
    @objc func togglePreviews(_ sender: Any?) { setShowsPreviews(!showsPreviews) }

    // MARK: - Quick Look (shared by both views)

    func toggleQuickLook() {
        guard canPreviewSelection else { return }
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.orderOut(nil); return }
        // The panel opens at once; an entry not yet extracted shows as a
        // placeholder until its bytes arrive (D99).
        requestQuickLookBytes(for: Array(quickLookItems.prefix(1)))
        panel.makeKeyAndOrderFront(nil)
    }

    /// The one item the panel shows, of a selection it steps through one at a
    /// time; the others are asked for as the panel reaches them.
    private func quickLookItemOnShow(in panel: QLPreviewPanel) -> [FileItem] {
        let items = quickLookItems
        let index = panel.currentPreviewItemIndex
        return items.indices.contains(index) ? [items[index]] : Array(items.prefix(1))
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil; panel.delegate = nil
        quickLookRequest?.token.cancel()
        quickLookRequest = nil
    }

    /// What Quick Look shows: the selection's readable items.
    private var quickLookItems: [FileItem] { fileView.selectedItems.filter(\.canAccess) }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { quickLookItems.count }

    /// Computed on demand, and never waits: bytes that are here are the file
    /// itself, and an entry not yet extracted is a placeholder whose bytes are
    /// asked for now.
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let items = quickLookItems
        guard items.indices.contains(index) else { return nil }
        let item = items[index]
        guard item.isArchiveEntry else { return item.previewContentURL.map { $0 as NSURL } }
        // The panel can hand what it shows to other applications, so it is
        // shown a hand-off copy; a folder, which would be only partly there,
        // shows as its name (D103).
        if item.isNavigable { return ArchivePendingPreviewItem(logicalURL: item.url, title: item.name) }
        if let url = item.publishedContentURL {
            if let handed = handOff(url) { return handed as NSURL }
            return ArchivePendingPreviewItem(logicalURL: item.url, title: item.name)
        }
        requestQuickLookBytes(for: [item])
        return ArchivePendingPreviewItem(logicalURL: item.url, title: item.name)
    }

    /// Quick Look's own extraction: the items asked for, plus the item after
    /// the selection when it is small enough to fetch unasked, in one request.
    /// A request that already covers them is left alone; anything else
    /// replaces it. On arrival the panel reloads its list and redraws the item
    /// on show — `reloadData` alone is not documented to redraw it.
    private func requestQuickLookBytes(for items: [FileItem]) {
        var wanted = items.filter { $0.isArchiveEntry && $0.canAccess && $0.previewContentURL == nil }
        if let next = fileView.itemAfterSelection(), next.isArchiveEntry, next.canAccess, !next.isNavigable,
           next.size <= ArchivePreviewLimit.automaticBytes, next.previewContentURL == nil,
           !wanted.contains(where: { $0.url == next.url }) {
            wanted.append(next)
        }
        let locations = Set(wanted.map(\.url))
        guard !locations.isEmpty else { return }
        if let current = quickLookRequest, current.locations.isSuperset(of: locations) { return }
        quickLookRequest?.token.cancel()
        let token = ArchiveWorkspace.shared.materialize(wanted.map(\.url)) { [weak self] result in
            guard let self, self.quickLookRequest?.locations == locations else { return }
            self.quickLookRequest = nil
            // Nothing brought, nothing to redraw: the panel would only ask for
            // the same entry again, without end.
            guard case .success(let brought) = result, !brought.urls.isEmpty else { return }
            self.quickLookRefreshesForTesting += 1
            if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
                panel.reloadData()
                panel.refreshCurrentPreviewItem()
            }
        }
        quickLookRequest = (locations, token)
    }

    /// Arrow keys in the panel move the selection, so ↑/↓ browse previews.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, [123, 124, 125, 126].contains(event.keyCode) else { return false }
        fileView.forwardKey(event)
        return true
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        guard let shown = (item as? ArchivePendingPreviewItem)?.logicalURL ?? item.previewItemURL else { return .zero }
        let url = ArchiveHandoffStore.shared.logicalURL(forHandOff: shown) ?? shown
        return fileView.frameOnScreen(for: ArchiveWorkspace.shared.logicalURL(for: url))
    }

    /// nil = not in a split (no indicator); true/false = active/inactive pane.
    func setActiveIndicator(_ active: Bool?) {
        _ = view
        indicatorHeight?.constant = active == nil ? 0 : 3
        activeIndicator.semanticBackgroundColor = active == true ? .controlAccentColor : .clear
    }

    func prepareSearchDisplay() {
        saveViewState()
        navigationGeneration += 1
        clearArchiveNotice()
        refreshDebounce?.cancel()
        watcher = nil
        lastError = nil
        errorLabel.isHidden = true
        restoration = nil
        cancelPendingRename()
    }

    // MARK: - Navigation

    var canGoBack: Bool { isPreparingArchive || isSearching || history.canGoBack }
    var canGoForward: Bool { history.canGoForward }
    var canGoUp: Bool { (currentURL ?? failedArchive?.source ?? openingArchive?.source).map { $0.path != "/" } ?? false }

    func navigate(to url: URL) { navigate(to: url, remounting: false) }

    /// Shows `items` selected in `directory` once it is listed — Show in
    /// Finder from another application, or a file dropped on the Dock icon.
    /// Navigates at once, so a new pane's deferred initial navigation cannot
    /// replace the destination and clear the selection with it.
    func reveal(_ items: [URL], in directory: URL) {
        navigate(to: directory)
        guard !items.isEmpty else { return }
        selectWhenListed(items, in: directory)
    }

    /// `remounting` opens a ZIP whatever the ZIP-browsing preference: for a
    /// location that was browsable when it was recorded (D103).
    private func navigate(to url: URL, remounting: Bool) {
        pendingWorkspaceView = nil
        // A remount from history still preparing: the cursor goes back to the
        // entry on screen first, so its view state is saved there and the new
        // location is pushed after it.
        if let slot = pendingHistorySlot { history.go(to: slot) }
        saveViewState()
        leaveSearchContext()
        stopArchivePreparation()
        clearArchiveNotice()
        suspendedNavigation = nil
        let workspace = ArchiveWorkspace.shared
        let logical = workspace.logicalURL(for: url)
        workspaceNavigationURL = logical
        navigationGeneration += 1
        let generation = navigationGeneration
        restoration = nil
        cancelPendingRename()
        isPreparingArchive = false
        syncReadOnly()
        onWorkspaceSessionChanged?()
        if workspace.session(for: logical) != nil {
            enterPreparedArchive(logical)
        } else if AppPreferences.experimentalZIPBrowsingEnabled || remounting,
                  let archive = workspace.archiveURL(containing: logical) {
            beginArchivePreparation(archive, target: logical, generation: generation, returningTo: nil)
        } else {
            history.push(logical)
            load(logical)
        }
    }

    /// Mounts a ZIP, then shows `logical` in it. From history (`slot` set) the
    /// location is shown without adding to history, and a failure puts the
    /// history cursor back on the entry still on screen.
    private func beginArchivePreparation(_ archive: URL, target logical: URL, generation: Int, returningTo slot: Int?) {
        let workspace = ArchiveWorkspace.shared
        isPreparingArchive = true
        syncReadOnly()
        openingArchive = (archive, logical)
        pendingHistorySlot = slot
        statusBar.beginBusy()
        archiveNotice.showOpening(archive)
        mountArchiveNotice()
        updateStatus()
        archivePreparation = workspace.prepare(archive: archive) { [weak self] result in
            guard let self, self.navigationGeneration == generation else { return }
            let slot = self.pendingHistorySlot
            self.stopArchivePreparation()
            switch result {
            case .success: self.enterPreparedArchive(logical, recordingHistory: slot == nil, returningTo: slot)
            case .failure(let error):
                if let slot { self.history.go(to: slot) }
                // The location on screen could not be mounted again — a
                // reopened tab whose ZIP is gone: its rows belong to a closed
                // session, so list it afresh, which says what is wrong.
                if slot != nil, self.isShowing(logical) { self.load(logical); return }
                self.failedArchiveRemounts = slot != nil
                self.showArchiveError(error, archive: archive, target: logical)
            }
        }
    }

    /// A location from history, or the one a reopened tab shows. Inside a ZIP
    /// whose private copy was let go (D103), it is mounted again first —
    /// whatever the ZIP-browsing preference, since it was browsable when it
    /// was recorded — and shown without adding to history.
    private func showHistoryLocation(_ url: URL, returningTo slot: Int) {
        pendingWorkspaceView = nil
        // Left by a navigation whose listing never arrived.
        restoration = nil
        let workspace = ArchiveWorkspace.shared
        guard workspace.session(for: url) == nil, let archive = workspace.archiveURL(containing: url) else {
            load(url)
            return
        }
        stopArchivePreparation()
        clearArchiveNotice()
        suspendedNavigation = nil
        navigationGeneration += 1
        beginArchivePreparation(archive, target: workspace.logicalURL(for: url), generation: navigationGeneration,
                                returningTo: slot)
    }

    private func isShowing(_ location: URL) -> Bool {
        currentURL.map { ArchiveWorkspace.shared.logicalURL(for: $0).standardizedFileURL == location.standardizedFileURL } ?? false
    }

    private func enterPreparedArchive(_ requested: URL, recordingHistory: Bool = true, returningTo slot: Int? = nil) {
        let logical = ArchiveWorkspace.shared.logicalURL(for: requested)
        do {
            _ = try ArchiveWorkspace.shared.physicalURL(for: logical)
            // Judged from the table of contents: entering a folder never
            // extracts anything here, on the main thread.
            guard ArchiveWorkspace.shared.isNavigableFolder(logical) else {
                throw ArchiveBrowsingSession.SessionError.notDirectory
            }
            if recordingHistory { history.push(logical) }
            load(logical)
        } catch {
            // Mounted, but the location is not a folder in it: the history
            // cursor goes back to the entry still on screen.
            if let slot { history.go(to: slot) }
            showArchiveError(error, archive: ArchiveWorkspace.shared.archiveURL(containing: logical) ?? logical,
                             target: logical)
        }
    }

    private func mountArchiveNotice() {
        _ = view
        lastError = nil
        errorLabel.isHidden = true
        guard archiveNotice.superview == nil else { return }
        archiveNoticeHeight?.isActive = false
        archiveNoticeHost.pinToEdges(archiveNotice)
    }

    private func clearArchiveNotice() {
        failedArchive = nil
        failedArchiveRemounts = false
        archiveNotice.removeFromSuperview()
        locationNotice?.removeFromSuperview()
        locationNotice = nil
        archiveNoticeHeight?.isActive = true
    }

    /// Shows any pane-local banner in the notice host, replacing the centred
    /// error text. Used by the archive notice and by UI/TrashBrowser.swift.
    func mountNotice(_ notice: NSView) {
        _ = view
        lastError = nil
        errorLabel.isHidden = true
        guard notice.superview == nil else { return }
        archiveNoticeHeight?.isActive = false
        archiveNoticeHost.pinToEdges(notice)
    }

    func clearNotice(_ notice: NSView) {
        notice.removeFromSuperview()
        archiveNoticeHeight?.isActive = true
    }

    private func stopArchivePreparation() {
        archivePreparation?.cancel()
        archivePreparation = nil
        openingArchive = nil
        pendingHistorySlot = nil
        if isPreparingArchive { statusBar.endBusy() }
        isPreparingArchive = false
        syncReadOnly()
    }

    @objc func cancelArchiveOpening(_ sender: Any?) {
        guard let openingArchive else { return }
        let remountingShown = pendingHistorySlot != nil && isShowing(openingArchive.target)
        if let slot = pendingHistorySlot { history.go(to: slot) }
        navigationGeneration += 1
        stopArchivePreparation()
        clearArchiveNotice()
        if remountingShown {
            // The rows on screen belong to a session let go: list afresh.
            load(openingArchive.target)
            view.window?.makeFirstResponder(focusView)
            return
        }
        if let currentURL {
            workspaceNavigationURL = ArchiveWorkspace.shared.logicalURL(for: currentURL)
            onWorkspaceSessionChanged?()
            updateStatus()
        } else {
            navigate(to: openingArchive.source.deletingLastPathComponent())
        }
        view.window?.makeFirstResponder(focusView)
    }

    override func cancelOperation(_ sender: Any?) {
        if isPreparingArchive { cancelArchiveOpening(sender) }
        // NSResponder declares cancelOperation: without implementing it, so a
        // direct super call is an unrecognized selector. Pass it on only to
        // a responder that actually implements it.
        else { nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender) }
    }

    @objc func retryArchiveOpening(_ sender: Any?) {
        // A failed remount of a recorded location retries as one, whatever
        // the ZIP-browsing preference.
        if let failedArchive { navigate(to: failedArchive.target, remounting: failedArchiveRemounts) }
    }

    @objc func openArchiveEnclosingFolder(_ sender: Any?) {
        if let failedArchive { navigate(to: failedArchive.source.deletingLastPathComponent()) }
    }

    /// Closed tabs retain controllers for Reopen Closed Tab. Stop the worker
    /// now, then retry the requested location only if that tab is reopened.
    func suspendPendingNavigation() {
        // A remount from history is dropped with its cursor put back: the tab
        // reopens on the location it was showing, mounted again if needed.
        if let slot = pendingHistorySlot { history.go(to: slot) }
        else if let openingArchive { suspendedNavigation = openingArchive.target }
        else if navigationGeneration == 0 { suspendedNavigation = workspaceNavigationURL }
        suspendedArchiveLocation = isBrowsingArchive || pendingHistorySlot != nil ? currentURL : nil
        navigationGeneration += 1
        stopArchivePreparation()
        cancelArchiveRequests()
        if suspendedNavigation != nil { clearArchiveNotice() }
        // A closed tab no longer shows its ZIP, so the ZIP may be let go;
        // reopening mounts it again (D103).
        ArchiveWorkspace.shared.setDisplayed(nil, by: self)
    }

    func resumePendingNavigation() {
        if let suspendedNavigation { navigate(to: suspendedNavigation); return }
        guard let location = suspendedArchiveLocation else { return }
        suspendedArchiveLocation = nil
        // Its ZIP still mounted: the tab is simply shown again, selection and
        // scroll intact. Let go meanwhile: mounted again and listed — or, if
        // the ZIP has moved since, listed as missing rather than left showing
        // a closed session's rows.
        if ArchiveWorkspace.shared.session(for: location) != nil {
            ArchiveWorkspace.shared.setDisplayed(location, by: self)
        } else {
            showHistoryLocation(location, returningTo: history.index)
        }
    }

    func showArchiveError(_ error: Error, archive: URL? = nil, target: URL? = nil) {
        // Failed navigation leaves the existing directory on screen. Persist
        // that location, so a subsequent search keeps its true browsing origin.
        // With no prior directory (startup), retain the requested ZIP to retry.
        if let currentURL { workspaceNavigationURL = ArchiveWorkspace.shared.logicalURL(for: currentURL) }
        if let archive, let target {
            failedArchive = (archive, target)
            archiveNotice.showFailure(archive, error: error)
            mountArchiveNotice()
        } else {
            lastError = error
            errorLabel.stringValue = error.localizedDescription
            errorLabel.isHidden = false
            errorLabel.toolTip = error.localizedDescription
        }
        updateStatus()
        onWorkspaceSessionChanged?()
    }

    func goBack() {
        if isPreparingArchive { cancelArchiveOpening(nil); return }
        if isSearching { closeSearch(); return }
        saveViewState()
        let slot = history.index
        if let url = history.goBack() { showHistoryLocation(url, returningTo: slot) }
    }

    func goForward() {
        // A remount still preparing is cancelled first, so the move starts
        // from the entry actually on screen.
        if isPreparingArchive { cancelArchiveOpening(nil) }
        saveViewState()
        let slot = history.index
        if let url = history.goForward() { showHistoryLocation(url, returningTo: slot) }
    }

    func goUp() {
        guard let location = currentURL ?? failedArchive?.source ?? openingArchive?.source, canGoUp else { return }
        let parent = location.deletingLastPathComponent()
        navigate(to: parent)
        // Coming up out of a folder, the folder we left is the natural selection.
        selectWhenListed([location], in: parent)
    }

    func goHome() { navigate(to: provider.homeURL) }

    /// Jump to any history slot (from the back/forward long-press menus).
    func goToHistory(slot: Int) {
        if isPreparingArchive { cancelArchiveOpening(nil) }
        saveViewState()
        let from = history.index
        if let url = history.go(to: slot) { showHistoryLocation(url, returningTo: from) }
    }

    /// Entries behind (back) or ahead (forward) of the current one, nearest first.
    func historyMenu(back: Bool) -> NSMenu {
        let menu = NSMenu()
        let entries = back ? history.backEntries() : history.forwardEntries()
        for (slot, entry) in entries {
            let item = NSMenuItem(title: provider.displayName(for: entry.url), action: #selector(historyMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = slot
            item.toolTip = (entry.url.path as NSString).abbreviatingWithTildeInPath
            let icon = NSWorkspace.shared.icon(forFile: entry.url.path); icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        return menu
    }

    @objc private func historyMenuItem(_ sender: NSMenuItem) { goToHistory(slot: sender.tag) }

    /// Reload asked for by the user: inside an archive it also forgets the
    /// folder's extraction failures, so they are tried again.
    func reloadForgettingArchiveFailures() {
        if let currentURL, isBrowsingArchive { ArchiveWorkspace.shared.forgetFailures(in: currentURL) }
        reload()
    }

    func reload() {
        if failedArchive != nil { retryArchiveOpening(nil); return }
        if isPreparingArchive { return }
        // The ZIP on screen let go (a reopened tab whose remount failed):
        // Reload mounts it again.
        if let currentURL, ArchiveWorkspace.shared.session(for: currentURL) == nil,
           ArchiveWorkspace.shared.archiveURL(containing: currentURL) != nil {
            showHistoryLocation(currentURL, returningTo: history.index)
            return
        }
        if !isSearching, let currentURL, Self.persistenceKey(for: currentURL) != viewPropertiesKey {
            load(currentURL)
            return
        }
        relist()
    }

    var showsHiddenFiles: Bool {
        get { model.showHidden }
        set { model.showHidden = newValue }
    }

    func openSelection() { fileView.openSelection() }

    // MARK: - Edit a newly created item

    /// The item whose name should open for editing once its listing settles,
    /// as a full URL rather than a name — the pane may move meanwhile.
    private var pendingRenameURL: URL?
    private var pendingRenameWork: DispatchWorkItem?
    private var pendingRenameAttempts = 0
    /// Creating a folder provokes three listings inside ~0.5 s: the explicit
    /// reload, the `DirectoryChanges` broadcast coming back to this pane, and
    /// the pane's own FSEvents watcher. Each one aborts an open editor, so the
    /// attempt is pushed back until they stop arriving — but only so far, or a
    /// folder under continuous external change would never be editable.
    private static let pendingRenameDelay: TimeInterval = 0.3
    private static let pendingRenameAttemptLimit = 5

    /// Reveals a newly created item and waits for listing refreshes before editing.
    func selectAndRenameCreatedFolder(_ url: URL) {
        if isFiltering { nameFilter = "" }
        pendingRenameURL = url.standardizedFileURL
        pendingRenameAttempts = 0
        reloadSelectingURLs([url])
    }

    func cancelPendingRename() {
        pendingRenameWork?.cancel()
        pendingRenameWork = nil
        pendingRenameURL = nil
    }

    /// Visible to the smoke suite, which has to know whether to keep waiting.
    var hasPendingRename: Bool { pendingRenameURL != nil }

    /// The name waits for a listing, however long that takes, and opens once
    /// they stop arriving. One that does not show the item ends the wait. A
    /// listing costs no attempt — only a try that failed to open an editor does.
    func settlePendingRename() {
        guard let url = pendingRenameURL else { return }
        if model.node(for: url) == nil { cancelPendingRename() } else { schedulePendingRename() }
    }

    private func schedulePendingRename() {
        pendingRenameWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startPendingRename() }
        pendingRenameWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pendingRenameDelay, execute: work)
    }

    private func startPendingRename() {
        pendingRenameWork = nil
        guard let url = pendingRenameURL else { return }
        // With something else selected, the user has moved on.
        guard canModifyCurrentLocation, view.window != nil,
              url.deletingLastPathComponent().itemPath == currentURL?.itemPath,
              fileView.selectedItems.map(\.url.itemPath) == [url.itemPath],
              let node = model.node(for: url) else { cancelPendingRename(); return }
        fileView.beginRename(item: node.item)
        if fileView.isRenaming { cancelPendingRename(); return }
        // Without a key window `editColumn` opens no editor at all. Try again
        // rather than leave the folder silently un-editable — but not forever.
        pendingRenameAttempts += 1
        if pendingRenameAttempts >= Self.pendingRenameAttemptLimit { cancelPendingRename() }
        else { schedulePendingRename() }
    }

    /// Optional process-local pacing for packaged-app verification. It never
    /// changes the data path, totals or persisted preferences.
    var transferOptions: TransferOptions = {
        var options = TransferOptions()
        if let raw = ProcessInfo.processInfo.environment["TURSORA_TRANSFER_TEST_DELAY_MS"],
           let milliseconds = Double(raw), milliseconds.isFinite, milliseconds > 0 {
            options.chunkDelay = min(milliseconds, 1000) / 1000
        }
        return options
    }()
    var lastTransferTask: TransferTask?
    /// The last extraction started by this pane, for the smoke suite.
    var lastExtractionTask: TransferTask?
    var lastCompressionTask: TransferTask?
    var compressionOptions = ArchiveCompressionOptions()
    /// Injectable so a test can drive progress without a huge fixture.
    var archiveListing: ArchiveListing = BSDTarArchiveListing()
    var archiveProgressPollInterval: TimeInterval = {
        if let raw = ProcessInfo.processInfo.environment["TURSORA_ARCHIVE_TEST_POLL_MS"],
           let milliseconds = Double(raw), milliseconds.isFinite, milliseconds > 0 {
            return min(milliseconds, 1000) / 1000
        }
        return 0.05
    }()
    /// Allows isolated controller tests to inspect the same recovery error shown
    /// by the application without opening a modal error sheet.
    var transferReplayErrorReporter: ((Error) -> Void)?

    /// Errors go to stdout in smoke-test mode — a modal sheet would hang a
    /// headless run (and hide the message from the log).
    func report(_ error: Error, context: String = "") {
        if SmokeTest.isRequested {
            print("ERROR \(context): \(error)")
        } else {
            presentError(error)
        }
    }

    func updateStatus() {
        statusBar.update(itemCount: model.items.count,
                         totalCount: model.nameFilter.isEmpty ? nil : model.unfilteredCount,
                         selectedCount: fileView.selectedItems.count,
                         archiveStatus: archiveStatus, searchStatus: isSearching ? "Search Results" : nil,
                         locationStatus: trashStatus)
        host?.selectionDidChange(in: self)
    }

    // MARK: - Menu validation for the file operations

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let hasSelection = !fileView.selectedItems.isEmpty
        switch item.action {
        case #selector(deselectAllFiles(_:)):
            return hasFileViewFocus && hasSelection
        case #selector(invertFileSelection(_:)):
            return hasFileViewFocus && !fileView.selectionScopeItems.isEmpty
        case #selector(newFolderWithSelection(_:)):
            return hasFileViewFocus && canCreateFolderWithSelection
        case #selector(showPackageContents(_:)):
            return hasFileViewFocus && canShowPackageContents
        case #selector(moveItemsHere(_:)):
            return hasFileViewFocus && canModifyCurrentLocation && !NSPasteboard.general.fileURLs.isEmpty
                && !NSPasteboard.general.fileURLs.contains(where: isArchiveContent)
        case #selector(copy(_:)), #selector(quickLook(_:)): return canPreviewSelection
        case #selector(cut(_:)), #selector(duplicate(_:)), #selector(moveToTrash(_:)):
            return canModifySelectedItems && hasSelection && !isBrowsingTrash
        case #selector(deletePermanently(_:)):
            return canModifySelectedItems && hasSelection
        case #selector(ctxDeletePermanently(_:)):
            return canModifySelectedItems && !contextTargets(for: item).isEmpty
        case #selector(renameSelection(_:)):
            // Finder switches this row to "Rename N Items…" for a multi-selection.
            let count = fileView.selectedItems.count
            item.title = Self.batchRenameTitle(count: count)
            return canModifySelectedItems && !isBrowsingTrash && count >= 1
        case #selector(ctxRevealEnclosingFolder(_:)):
            return isSearching && contextTargets(for: item).count == 1
        case #selector(compressSelection(_:)):
            item.title = compressionTitle; return canModifyCurrentLocation && hasSelection
        case #selector(extractSelection(_:)): return canExtractSelection
        case #selector(viewAsIcons(_:)):
            item.state = viewMode == .icons ? .on : .off; return true
        case #selector(viewAsList(_:)):
            item.state = viewMode == .details ? .on : .off; return true
        case #selector(viewAsColumns(_:)):
            item.state = viewMode == .columns ? .on : .off; return true
        case #selector(togglePreviews(_:)):
            item.state = showsPreviews ? .on : .off; return true

        case #selector(toggleGroups(_:)):
            item.state = usesGroups ? .on : .off; return true
        case #selector(groupBy(_:)):
            item.state = (item.representedObject as? String) == groupKey.rawValue ? .on : .off; return true
        case #selector(zoomIn(_:)):  return zoomIndex < ZoomLevel.sizes(for: viewMode).count - 1
        case #selector(zoomOut(_:)): return zoomIndex > 0
        case #selector(copyToOtherPane(_:)): return canPreviewSelection && host?.canTransferToOtherPane == true
        case #selector(moveToOtherPane(_:)):
            return canModifySelectedItems && hasSelection && host?.canTransferToOtherPane == true
        case #selector(ctxCopyToOtherPane(_:)):
            return contextTargets(for: item).contains(where: \.canAccess) && host?.canTransferToOtherPane == true
        case #selector(ctxMoveToOtherPane(_:)): return canModifySelectedItems && host?.canTransferToOtherPane == true
        case #selector(getInfo(_:)), #selector(getSummaryInfo(_:)): return !infoTargets.isEmpty
        case #selector(showInspector(_:)): return !isBrowsingArchive
        case #selector(paste(_:)):
            return canModifyCurrentLocation && NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        case #selector(putBackSelection(_:)):
            return applyPutBackEnablement(to: item, urls: fileView.selectedItems.map(\.url))
        case #selector(ctxPutBack(_:)):
            return applyPutBackEnablement(to: item, urls: contextTargets(for: item).map(\.url))
        case #selector(emptyTrash(_:)):
            item.title = TrashLocation.emptyTrashMenuTitle
            return canEmptyTrash
        default:
            return true
        }
    }

    // MARK: - Get Info (⌘I), Show Inspector (⌥⌘I), Get Summary Info (⌃⌘I)

    /// Finder's targets: the selection, or the folder itself when nothing is selected.
    var infoTargets: [URL] {
        guard !isBrowsingArchive else { return [] }
        let selected = selectedURLs
        if !selected.isEmpty { return selected }
        return isSearching ? [] : currentURL.map { [$0] } ?? []
    }

    @objc func getInfo(_ sender: Any?) { InfoWindowController.show(for: infoTargets, relativeTo: view.window) }
    @objc func getSummaryInfo(_ sender: Any?) { InfoWindowController.showSummary(for: infoTargets, relativeTo: view.window) }
    @objc func showInspector(_ sender: Any?) {
        guard !isBrowsingArchive else { return }
        InfoWindowController.showInspector(relativeTo: view.window)
    }
    @objc private func ctxCompress(_ sender: Any?) { compress(contextTargets(for: sender).map(\.url)) }
    @objc private func ctxExtract(_ sender: Any?) { extract(contextTargets(for: sender).map(\.url)) }
    @objc private func ctxGetInfo(_ s: Any?) {
        guard !isBrowsingArchive else { return }
        let targets = contextTargets(for: s).map(\.url)
        InfoWindowController.show(for: targets.isEmpty ? infoTargets : targets, relativeTo: view.window)
    }

    // MARK: - Context menu

    /// A result batch can move rows while a menu tracks. Keep the exact items
    /// used to construct that menu, rather than resolving its clicked row again.
    private var frozenContextTargets: [FileItem]?
    private weak var trackingContextMenu: NSMenu?
    private var contextTargets: [FileItem] { frozenContextTargets ?? fileView.clickedItems }

    private func contextTargets(for sender: Any?) -> [FileItem] {
        var menu = (sender as? NSMenuItem)?.menu
        while let current = menu {
            if let context = current as? FileContextMenu { return context.targetItems }
            menu = current.supermenu
        }
        return contextTargets
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === contextMenu else { return }
        let targets = trackingContextMenu == nil ? fileView.clickedItems
            : (trackingContextMenu as? FileContextMenu)?.targetItems ?? contextTargets
        contextMenu.targetItems = targets
        menu.removeAllItems()
        for item in buildContextMenu(for: targets).items {
            menu.addItem(item.copy() as! NSMenuItem)
        }
    }

    func menuWillOpen(_ menu: NSMenu) { trackingContextMenu = menu }

    func menuDidClose(_ menu: NSMenu) {
        if trackingContextMenu === menu { trackingContextMenu = nil }
        // AppKit closes the menu before dispatching its selected action. The
        // next menu construction replaces this snapshot; closing must not.
    }

    /// Builds a menu and freezes its full-URL action targets for dispatch.
    func buildContextMenu(for items: [FileItem]) -> NSMenu {
        frozenContextTargets = items
        let menu = FileContextMenu()
        menu.targetItems = items
        menu.delegate = self
        func add(_ title: String, _ action: Selector?, _ key: String = "", enabled: Bool = true,
                 state: NSControl.StateValue = .off, symbol: String? = nil) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
            mi.target = self; mi.isEnabled = enabled; mi.state = state
            mi.image = MenuIcons.image(symbol)
            menu.addItem(mi)
        }
        func addOpenInItems(_ folders: [FileItem]) {
            guard !folders.isEmpty else { return }
            add(folders.count == 1 ? "Open in New Tab" : "Open in \(folders.count) New Tabs", #selector(ctxOpenInNewTab(_:)))
            guard folders.count == 1 else { return }
            add("Open in New Window", #selector(ctxOpenInNewWindow(_:)))
            add(host?.isSplit == true ? "Open in Other Pane" : "Open in New Pane", #selector(ctxOpenInOtherPane(_:)))
        }
        func addViewItems() {
            add("Reload", #selector(ctxReload(_:)), symbol: "arrow.clockwise")
            add("Show Hidden Files", #selector(ctxToggleHidden(_:)), state: showsHiddenFiles ? .on : .off)
            menu.addItem(sortMenuItem())
        }
        func addFavouriteItem(for url: URL) {
            guard let host else { return }
            menu.addItem(.separator())
            let fav = host.places.isFavourite(url)
            add(fav ? "Remove from Favourites" : "Add to Favourites", #selector(ctxToggleFavourite(_:)), symbol: fav ? "star.slash" : "star")
        }
        if isBrowsingArchive {
            // Pure: built from the rows, never waiting for bytes (D98).
            let readable = items.contains(where: \.canAccess)
            let folders = items.filter(\.isNavigable)
            if !items.isEmpty {
                add("Open", #selector(ctxOpen(_:)), enabled: readable)
                if let single = items.first, items.count == 1, !single.isNavigable, single.canAccess {
                    menu.addItem(single.publishedContentURL.map(openWithMenuItem(for:))
                                 ?? openWithMenuItem(forType: single.contentType ?? .data))
                }
                addOpenInItems(folders)
                add("Quick Look", #selector(ctxQuickLook(_:)), enabled: readable, symbol: "eye")
                add("Copy", #selector(ctxCopy(_:)), enabled: readable, symbol: "doc.on.doc")
                if host?.isSplit == true { add("Copy to Other Pane", #selector(ctxCopyToOtherPane(_:)), enabled: readable) }
                add(items.count == 1 ? "Copy Path" : "Copy Paths", #selector(ctxCopyPath(_:)))
                menu.addItem(.separator())
            }
            addViewItems()
            return menu
        }
        if isBrowsingTrash { return trashContextMenu(for: items, into: menu) }
        if isSearching, !items.isEmpty {
            add("Reveal in Enclosing Folder", #selector(ctxRevealEnclosingFolder(_:)), enabled: items.count == 1)
            menu.addItem(.separator())
        }
        if items.isEmpty, isSearching {
            add("Search…", #selector(showSearchAction(_:)))
            add("Reload", #selector(ctxReload(_:)))
            add("Close Search", #selector(closeSearchAction(_:)))
            menu.addItem(sortMenuItem())
            return menu
        }
        if items.isEmpty {
            add("New Folder", #selector(ctxNewFolder(_:)), symbol: "folder.badge.plus")
            add("Get Info", #selector(ctxGetInfo(_:)), symbol: "info.circle")
            add("Paste", #selector(paste(_:)), enabled: validateMenuItem(NSMenuItem(title: "", action: #selector(paste(_:)), keyEquivalent: "")),
                symbol: "document.on.clipboard|doc.on.clipboard")
            menu.addItem(.separator())
            addViewItems()
            if let currentURL { addFavouriteItem(for: currentURL) }
            return menu
        }

        let folders = items.filter(\.isNavigable)
        let single = items.count == 1 ? items[0] : nil

        add("Open", #selector(ctxOpen(_:)))
        if let single, single.isPackage, single.isDirectory {
            add("Show Package Contents", #selector(ctxShowPackageContents(_:)))
        }
        if let single, !single.isNavigable {
            menu.addItem(openWithMenuItem(for: single.url))
        }
        addOpenInItems(folders)
        if host?.isSplit == true {
            menu.addItem(.separator())
            add("Copy to Other Pane", #selector(ctxCopyToOtherPane(_:)))
            add("Move to Other Pane", #selector(ctxMoveToOtherPane(_:)))
        }
        menu.addItem(.separator())
        add("Quick Look", #selector(ctxQuickLook(_:)), symbol: "eye")
        add("Get Info", #selector(ctxGetInfo(_:)), symbol: "info.circle")
        if canModifyCurrentLocation {
            add("New Folder with Selection", #selector(ctxNewFolderWithSelection(_:)), symbol: "folder.badge.plus")
        }
        if items.count == 1 { add("Rename", #selector(ctxRename(_:)), symbol: "pencil") }
        else if items.count > 1, canModifySelectedItems {
            add(Self.batchRenameTitle(count: items.count), #selector(ctxBatchRename(_:)), symbol: "pencil")
        }
        add("Duplicate", #selector(ctxDuplicate(_:)), symbol: "plus.square.on.square")
        if canModifyCurrentLocation {
            add(Self.compressionTitle(for: items.map(\.url)), #selector(ctxCompress(_:)), symbol: "doc.zipper")
        }
        if canModifyCurrentLocation, items.allSatisfy({ !$0.isDirectory && FileOperations.canExtractArchive($0.url) }) {
            add("Extract", #selector(ctxExtract(_:)), symbol: "doc.zipper")
        }
        add("Move to Trash", #selector(ctxTrash(_:)), symbol: "trash")
        menu.addItem(.separator())
        add("Cut", #selector(ctxCut(_:)), symbol: "scissors")
        add("Copy", #selector(ctxCopy(_:)), symbol: "document.on.document|doc.on.doc")
        menu.addItem(.separator())
        add(items.count == 1 ? "Copy Path" : "Copy Paths", #selector(ctxCopyPath(_:)), symbol: "document.on.document|doc.on.doc")
        if let single, single.isNavigable { addFavouriteItem(for: single.url) }
        return menu
    }

    private func openWithMenuItem(for url: URL) -> NSMenuItem {
        openWithMenuItem(defaultApp: NSWorkspace.shared.urlForApplication(toOpen: url),
                         apps: NSWorkspace.shared.urlsForApplications(toOpen: url))
    }

    /// For an archive entry not yet extracted, whose logical URL exists
    /// nowhere: the applications are the ones for its type. A package's type
    /// is the one its folder conforms to (`com.apple.rtfd`), which is what
    /// the row already carries.
    private func openWithMenuItem(forType type: UTType) -> NSMenuItem {
        openWithMenuItem(defaultApp: NSWorkspace.shared.urlForApplication(toOpen: type),
                         apps: NSWorkspace.shared.urlsForApplications(toOpen: type))
    }

    private func openWithMenuItem(defaultApp: URL?, apps: [URL]) -> NSMenuItem {
        let item = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        var apps = apps
        if let defaultApp {
            apps.removeAll { $0 == defaultApp }
            apps.insert(defaultApp, at: 0)
        }
        for (i, app) in apps.prefix(20).enumerated() {
            let name = FileManager.default.displayName(atPath: app.path)
            let mi = NSMenuItem(title: i == 0 && defaultApp != nil ? "\(name) (default)" : name,
                                action: #selector(ctxOpenWith(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = app
            let icon = NSWorkspace.shared.icon(forFile: app.path); icon.size = NSSize(width: 16, height: 16)
            mi.image = icon
            sub.addItem(mi)
            if i == 0, defaultApp != nil, apps.count > 1 { sub.addItem(.separator()) }
        }
        if apps.isEmpty {
            let none = NSMenuItem(title: "No Applications", action: nil, keyEquivalent: ""); none.isEnabled = false
            sub.addItem(none)
        }
        item.submenu = sub
        return item
    }

    private func sortMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (title, key) in [("Name", DirectoryModel.SortKey.name), ("Date Modified", .dateModified),
                             ("Date Created", .dateCreated), ("Date Last Opened", .dateLastOpened),
                             ("Date Added", .dateAdded), ("Size", .size), ("Kind", .kind)] {
            let mi = NSMenuItem(title: title, action: #selector(ctxSort(_:)), keyEquivalent: "")
            mi.target = self; mi.representedObject = key.rawValue
            mi.state = model.sortKey == key ? .on : .off
            sub.addItem(mi)
        }
        sub.addItem(.separator())
        let asc = NSMenuItem(title: "Ascending", action: #selector(ctxToggleSortOrder(_:)), keyEquivalent: "")
        asc.target = self; asc.state = model.ascending ? .on : .off
        sub.addItem(asc)
        item.submenu = sub
        return item
    }

    @objc private func ctxRevealEnclosingFolder(_ s: Any?) {
        let targets = contextTargets(for: s)
        if targets.count == 1, let item = targets.first { revealSearchResult(item.url) }
    }

    @objc private func ctxOpen(_ s: Any?) { contextTargets(for: s).forEach(open) }
    @objc private func ctxQuickLook(_ s: Any?) { selectContextTargets(contextTargets(for: s)); toggleQuickLook() }
    @objc private func ctxRename(_ s: Any?) {
        guard canModifySelectedItems else { return }
        if let item = contextTargets(for: s).first { fileView.beginRename(item: item) }
    }
    /// Several clicked items go to the batch sheet, on the clicked items.
    @objc private func ctxBatchRename(_ s: Any?) {
        // A menu built without a clicked row (keyboard, accessibility) acts on
        // the selection, like every other selection-based context action.
        let clicked = contextTargets(for: s)
        let targets = clicked.isEmpty ? fileView.selectedItems : clicked
        selectContextTargets(targets)
        presentBatchRename(for: targets)
    }
    @objc private func ctxDuplicate(_ s: Any?) { selectContextTargets(contextTargets(for: s)); duplicate(nil) }
    @objc private func ctxTrash(_ s: Any?) {
        let targets = contextTargets(for: s)
        guard !targets.isEmpty else { return }
        // `trash` then selects the item after these, not after the old selection.
        selectContextTargets(targets)
        trash(targets.map(\.url))
    }
    @objc private func ctxDeletePermanently(_ s: Any?) { deleteImmediately(contextTargets(for: s).map(\.url)) }
    @objc private func ctxCut(_ s: Any?) { putOnPasteboard(contextTargets(for: s).map(\.url), cut: true) }
    @objc private func ctxCopy(_ s: Any?) {
        if isBrowsingArchive { copyArchiveItems(contextTargets(for: s)); return }
        putOnPasteboard(contextTargets(for: s).map(\.url), cut: false)
    }
    /// Context actions that reuse selection-based commands first make the targets the selection.
    func selectContextTargets(_ items: [FileItem]) {
        fileView.select(urls: items.map(\.url))
    }
    @objc private func ctxOpenWith(_ s: NSMenuItem) {
        guard let app = s.representedObject as? URL else { return }
        let targets = contextTargets(for: s)
        withPublishedURLs(targets, title: Self.readingTitle(targets.map(\.name), from: archiveSourceURL)) { [weak self] found in
            let urls = found.compactMap { self?.handOff($0) }
            if urls.count < found.count { self?.reportHandOffFailure() }
            guard !urls.isEmpty else { return }
            if let opener = self?.openWithOpener { opener(urls, app); return }
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }
    @objc private func ctxOpenInNewTab(_ s: Any?) {
        for f in contextTargets(for: s).filter(\.isNavigable) { host?.openInNewTab(f.url, activate: false) }
    }
    @objc private func ctxOpenInOtherPane(_ s: Any?) {
        if let f = contextTargets(for: s).first(where: \.isNavigable) { host?.openInOtherPane(f.url) }
    }
    // Logical URLs: the transfer brings an archive entry's bytes itself.
    @objc private func ctxCopyToOtherPane(_ s: Any?) {
        host?.transferToOtherPane(contextTargets(for: s).filter(\.canAccess).map(\.url), move: false)
    }
    @objc private func ctxMoveToOtherPane(_ s: Any?) { if canModifySelectedItems { host?.transferToOtherPane(contextTargets(for: s).map(\.url), move: true) } }
    @objc func copyToOtherPane(_ s: Any?) {
        host?.transferToOtherPane(fileView.selectedItems.filter(\.canAccess).map(\.url), move: false)
    }
    @objc func moveToOtherPane(_ s: Any?) { if canModifySelectedItems { host?.transferToOtherPane(selectedURLs, move: true) } }
    @objc private func ctxOpenInNewWindow(_ s: Any?) {
        if let f = contextTargets(for: s).first(where: \.isNavigable) { host?.openInNewWindow(f.url) }
    }
    @objc private func ctxCopyPath(_ s: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(contextTargets(for: s).map(\.url.path).joined(separator: "\n"), forType: .string)
        Self.cutState = nil // A cut has just left the clipboard.
    }
    @objc private func ctxToggleFavourite(_ s: Any?) {
        guard !isBrowsingArchive else { return }
        guard let host else { return }
        let url = contextTargets(for: s).first(where: \.isNavigable)?.url ?? currentURL
        guard let url else { return }
        host.places.isFavourite(url) ? host.places.removeFavourite(url) : host.places.addFavourite(url)
    }
    @objc private func ctxNewFolder(_ s: Any?) { newFolder() }
    @objc private func ctxNewFolderWithSelection(_ s: Any?) {
        createFolder(containing: contextTargets(for: s).map(\.url))
    }
    @objc private func ctxShowPackageContents(_ s: Any?) {
        let items = contextTargets(for: s)
        guard !isBrowsingArchive, !isBrowsingTrash, items.count == 1,
              let item = items.first, item.isPackage, item.isDirectory else { return }
        navigate(to: item.url)
    }
    @objc private func ctxReload(_ s: Any?) { reload() }
    @objc private func ctxToggleHidden(_ s: Any?) { showsHiddenFiles.toggle() }
    @objc private func ctxSort(_ s: NSMenuItem) {
        guard let raw = s.representedObject as? String, let key = DirectoryModel.SortKey(rawValue: raw) else { return }
        fileList.setSort(key: key, ascending: model.ascending)
    }
    @objc private func ctxToggleSortOrder(_ s: Any?) {
        fileList.setSort(key: model.sortKey, ascending: !model.ascending)
    }

    /// Finder's Trash menu: no New Folder, Paste, Rename, Duplicate or
    /// Compress; Put Back and Empty Trash… instead. See UI/TrashBrowser.swift.
    private func trashContextMenu(for items: [FileItem], into menu: NSMenu) -> NSMenu {
        @discardableResult
        func row(_ title: String, _ action: Selector?, enabled: Bool = true, symbol: String? = nil) -> NSMenuItem {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self; mi.isEnabled = enabled
            mi.image = MenuIcons.image(symbol)
            menu.addItem(mi)
            return mi
        }
        if items.isEmpty {
            row("Get Info", #selector(ctxGetInfo(_:)), symbol: "info.circle")
            row(TrashLocation.emptyTrashMenuTitle, #selector(emptyTrash(_:)), enabled: canEmptyTrash, symbol: "trash.slash")
            menu.addItem(.separator())
            row("Reload", #selector(ctxReload(_:)), symbol: "arrow.clockwise")
            row("Show Hidden Files", #selector(ctxToggleHidden(_:))).state = showsHiddenFiles ? .on : .off
            menu.addItem(sortMenuItem())
            return menu
        }
        let verdict = putBackEnablement(for: items.map(\.url))
        row("Open", #selector(ctxOpen(_:)))
        menu.addItem(.separator())
        row(TrashLocation.putBackTitle, #selector(ctxPutBack(_:)), enabled: verdict.enabled,
            symbol: "arrow.uturn.backward").toolTip = verdict.tooltip
        row("Quick Look", #selector(ctxQuickLook(_:)), symbol: "eye")
        row("Get Info", #selector(ctxGetInfo(_:)), symbol: "info.circle")
        row("Copy", #selector(ctxCopy(_:)), symbol: "document.on.document|doc.on.doc")
        row(items.count == 1 ? "Copy Path" : "Copy Paths", #selector(ctxCopyPath(_:)))
        menu.addItem(.separator())
        row("Delete Immediately…", #selector(ctxDeletePermanently(_:)), symbol: "trash")
        row(TrashLocation.emptyTrashMenuTitle, #selector(emptyTrash(_:)), enabled: canEmptyTrash, symbol: "trash.slash")
        return menu
    }

    /// One place decides Put Back's enablement and its "why not" tooltip, for
    /// both the File menu row and the contextual one.
    private func applyPutBackEnablement(to item: NSMenuItem, urls: [URL]) -> Bool {
        let verdict = putBackEnablement(for: urls)
        item.toolTip = verdict.tooltip
        return verdict.enabled
    }

    @objc private func ctxPutBack(_ s: Any?) {
        let targets = contextTargets(for: s)
        selectContextTargets(targets)
        putBack(targets.map(\.url))
    }

    // MARK: - Private

    private func load(_ url: URL) {
        leaveSearchContext()
        navigationGeneration += 1
        stopArchivePreparation()
        clearArchiveNotice()
        suspendedNavigation = nil
        let destinationKey = Self.persistenceKey(for: url)
        let sameLocation = currentURL?.standardizedFileURL == url.standardizedFileURL
        let retargeted = sameLocation && viewPropertiesKey != destinationKey
        let changingDirectory = !sameLocation || retargeted
        if retargeted {
            history.recordViewState(selectedName: nil, scrollOffset: 0)
            model.disownListing()
            restoration = nil
            cancelPendingRename()
        }
        if changingDirectory { pendingRenames = [:] }
        renamedSinceListing = []
        currentURL = url
        // Before the listing starts: a ZIP on screen is never let go (D103).
        ArchiveWorkspace.shared.setDisplayed(url, by: self)
        workspaceNavigationURL = ArchiveWorkspace.shared.logicalURL(for: url)
        if pendingWorkspaceView?.location.standardizedFileURL != workspaceNavigationURL.standardizedFileURL {
            pendingWorkspaceView = nil
        }
        addressBar.url = url
        viewPropertiesKey = destinationKey
        restoreViewProperties()
        syncReadOnly()
        lastError = nil
        errorLabel.isHidden = true
        refreshDebounce?.cancel()
        if changingDirectory, isFiltering { nameFilter = "" }     // Dolphin: clear on directory change
        watcher = isBrowsingArchive ? nil : DirectoryWatcher(directory: url) { [weak self] paths in self?.fileSystemChanged(paths) }
        // Leaving a folder stops fetching its files; the new one's start once
        // it is on screen (D102).
        prefetchRequest?.cancel()
        prefetchRequest = nil
        model.load(url) { [weak self] in
            self?.startArchivePrefetch(for: url)
        }
        onLocationChanged?(url)
        NotificationCenter.default.post(name: .tursoraSelectionChanged, object: self)
    }

    private func open(_ item: FileItem) {
        guard !isPreparingArchive else { return }
        guard item.canAccess else { showArchiveError(ArchiveBrowsingSession.SessionError.unavailableItem); return }
        if item.isArchiveEntry {
            if item.isNavigable { navigate(to: item.url) }
            else if let copy = item.publishedContentURL {
                guard let handed = handOff(copy) else { reportHandOffFailure(); return }
                if !archiveFileOpener(handed) { showArchiveError(ArchiveBrowsingSession.SessionError.unavailableItem) }
            } else { enqueueArchiveOpen(item.url) }
            return
        }
        if item.isNavigable {
            navigate(to: item.url)
        } else {
            if FileOperations.canExtractArchive(item.url) {
                if AppPreferences.experimentalZIPBrowsingEnabled {
                    navigate(to: item.url)
                } else {
                    if isSearching { navigate(to: item.url.deletingLastPathComponent()) }
                    extract([item.url])
                }
            }
            else { _ = fileOpener(item.url) }
        }
    }

    private func saveViewState() {
        guard !isSearching, !model.isSearchResults, isShowingCurrentListing else { return }
        history.recordViewState(selectedName: fileView.selectedItems.first?.name,
                                scrollOffset: fileView.scrollOffset)
    }

    func restoreHistoryView() {
        guard let entry = history.current else { return }
        // Offset first, then the selection. The offset is restored whether or
        // not something was selected — with a selection it used to be skipped,
        // and `select(name:)` only scrolls the row barely into view, so going
        // back to a folder you had scrolled through landed somewhere other than
        // where you left. But the offset must not win outright either: it is
        // recorded against whatever listing was on screen, and a directory
        // change clears the name filter, so a folder left filtered records an
        // offset of ~0 that would replay over a selection thousands of rows
        // down. Selecting last settles it, because both views scroll only when
        // the row is not already visible: the row the user left in view keeps
        // the restored offset, and a row outside it is scrolled to instead.
        fileView.scrollOffset = entry.scrollOffset
        fileView.select(name: entry.selectedName)
    }
}

/// Retaining a built menu also retains its targets, including Open With's
/// submenu actions; constructing another menu cannot retarget an older item.
private final class FileContextMenu: NSMenu {
    var targetItems: [FileItem] = []
}

/// Content view that turns trackpad page-swipes into history navigation.
private final class SwipeView: NSView {
    var onSwipe: ((CGFloat) -> Void)?
    override func swipe(with event: NSEvent) { onSwipe?(event.deltaX) }
    override var acceptsFirstResponder: Bool { false }
}
