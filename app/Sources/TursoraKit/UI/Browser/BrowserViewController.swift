import AppKit
import Quartz

/// One browsing pane: a directory model shown in one of three file views, with
/// its own address bar, search and status bar. A tab owns one or two of them.
///
/// The pane puts the views together and answers for its commands; what it
/// remembers lives with the parts below, each of which has one job.
final class BrowserViewController: NSViewController {
    let provider: FileProvider
    let model: DirectoryModel
    weak var host: BrowserHost?

    /// Where the pane is, and how it got there.
    let navigator: PaneNavigator
    /// How it shows a folder.
    let viewSettings: PaneViewSettings
    /// What is selected and scrolled to when rows are replaced.
    private(set) lazy var restorer = ViewRestorer(pane: self)
    /// When to list again.
    private(set) lazy var refresher = ListingRefresher(pane: self)
    private(set) lazy var quickLook = QuickLookSource(pane: self)
    private(set) lazy var newItemRenamer = NewItemRenamer(pane: self)
    private(set) lazy var archiveReader = ArchiveReader(pane: self)
    let searchSession: SearchSession

    // MARK: Views

    let addressBar = BreadcrumbBar()
    let searchPanel = SearchPanelController()
    var searchPanelHeight: NSLayoutConstraint?
    let notices = PaneNoticeArea()
    let statusBar = StatusBarView()
    /// Marks the active pane of a split.
    let activeIndicator = AdaptiveLayerView()
    private var indicatorHeight: NSLayoutConstraint?
    private lazy var contextMenu = FileContextMenu(pane: self)
    private lazy var listHeaderMenu = ListHeaderMenu(pane: self)
    /// Holds whichever file view is current.
    private let viewHost = NSView()
    /// The file view of the current mode. Each is created on first use.
    private(set) lazy var fileView = view(for: viewMode)
    private(set) lazy var fileList = wired(FileListViewController(model: model))
    private(set) lazy var iconGrid = wired(IconGridViewController(model: model))
    private(set) lazy var columnView = wired(ColumnViewController(model: model))
    var focusView: NSView { fileView.focusView }

    // MARK: What the window wants to know

    var onLocationChanged: ((URL) -> Void)?
    /// Includes pending navigation, before a ZIP has finished preparing.
    var onWorkspaceSessionChanged: (() -> Void)?
    /// The pane took focus or was clicked — the tab page activates it.
    var onFocus: (() -> Void)?
    private var observers: [NotificationToken] = []
    private var showsExtensions = AppPreferences.shared.showFileExtensions

    // MARK: Where the pane is

    var currentURL: URL? { navigator.currentURL }
    var history: NavigationHistory { navigator.history }
    /// Startup panes need a name before loading succeeds. File actions still
    /// use currentURL, and an existing listing keeps its own location on failure.
    var chromeLocationURL: URL { currentURL ?? navigator.requestedURL }
    var isSearching = false
    var isPreparingArchive: Bool { navigator.isOpeningArchive }
    var isBrowsingArchive: Bool { archiveSourceURL != nil }
    /// The folder on disk the pane is in: for a ZIP, the one that holds it. Nil
    /// before anything has been listed.
    var folderOnDisk: URL? { archiveSourceURL?.deletingLastPathComponent() ?? currentURL }
    var archiveSourceURL: URL? { currentURL.flatMap { ArchiveWorkspace.shared.locate($0).mounted?.session.archiveURL } }
    /// Archive locations, browsed or still being prepared, never accept edits,
    /// drops or searches.
    var isReadOnlyLocation: Bool { isBrowsingArchive || isPreparingArchive }
    var canModifySelectedItems: Bool { currentURL != nil && !isReadOnlyLocation }
    var canModifyCurrentLocation: Bool { canModifySelectedItems && !isSearching && !isBrowsingTrash }
    var hasListingError: Bool { notices.hasError }
    /// Whether the pane is in `folder`, however its URL is written.
    func isAt(_ folder: URL) -> Bool { folder.isSameItem(as: currentURL) }

    // MARK: How it shows a folder

    var viewMode: ViewMode { viewSettings.viewMode }
    var zoomIndex: Int { viewSettings.zoomIndex }
    var showsPreviews: Bool { viewSettings.showsPreviews }
    var iconSize: CGFloat { ZoomLevel.sizes(for: viewMode)[zoomIndex] }
    var groupKey: GroupKey { model.groupKey }
    var usesGroups: Bool { model.groupKey != .none }

    init(provider: FileProvider, initialURL: URL,
         viewPropertiesStore: DirectoryViewPropertiesStore = .shared,
         searchBackend: SearchBackend = LocalSearchBackend()) {
        searchSession = SearchSession(backend: searchBackend)
        viewSettings = PaneViewSettings(store: viewPropertiesStore, initialURL: initialURL)
        navigator = PaneNavigator(initialURL: initialURL)
        let routedProvider = ArchiveFileProvider(base: provider)
        self.provider = routedProvider
        self.model = DirectoryModel(provider: routedProvider)
        super.init(nibName: nil, bundle: nil)
        navigator.pane = self
        viewSettings.attach(to: self)
        addressBar.homeURL = provider.homeURL
        addressBar.url = chromeLocationURL
        addressBar.onNavigate = { [weak self] url in
            guard let self else { return }
            self.onFocus?()
            self.navigate(to: url)
            self.view.window?.makeFirstResponder(self.focusView)
        }
        // Dropping on a breadcrumb segment lands in that ancestor folder.
        addressBar.onDropFiles = { [weak self] urls, dest, op in self?.dropFiles(urls, to: dest, op: op) }
        configureSearch()
        syncFileView()
        contextMenu.followClicks()
        fileList.headerView.menu = listHeaderMenu
        statusBar.onZoomChanged = { [weak self] index in self?.setZoomIndex(index) }
        observers = [
            NotificationCenter.default.observe(FileClipboard.cutDidChange) { [weak self] _ in self?.cutDidChange() },
            NotificationCenter.default.observe(.tursoraPreferencesChanged) { [weak self] _ in self?.preferencesDidChange() },
            NotificationCenter.default.observe(NSView.boundsDidChangeNotification) { [weak self] in self?.viewDidScroll($0.object as? NSClipView) },
        ]

        model.onChange = { [weak self] in
            guard let self else { return }
            // Folder counts and sizes arrive while the user reads. They leave
            // the rows where they are, and columns show neither.
            let metricsOnly = self.model.isApplyingFolderMetrics
            if !metricsOnly || self.viewMode != .columns || self.model.sortKey == .size {
                self.restorer.redrawing(keepingPosition: metricsOnly) { self.fileView.reloadData() }
            }
            self.notices.rowsDidChange()
            self.updateStatus()
            self.viewSettings.save()
        }
        model.onError = { [weak self] error in
            guard let self else { return }
            self.notices.listingFailed(error)
            self.handleListingFailure(error)
        }
        model.onLoadSuccess = { [weak self] in
            guard let self else { return }
            self.notices.clearError()
            self.dismissLocationNotice()
            self.host?.contentsDidChange(in: self)
        }
        model.onListingWillArrive = { [weak self] in self?.restorer.listingWillArrive() }
        model.onListingDidArrive = { [weak self] in self?.restorer.listingDidArrive() }
        // Deferred so the owner can wire onLocationChanged first.
        DispatchQueue.main.async { [weak self] in self?.navigator.startIfIdle() }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        // At once on the main thread: a new pane at the same address must not
        // lose its registration to a late removal.
        let pane = ObjectIdentifier(self)
        if Thread.isMainThread {
            MainActor.assumeIsolated { ArchiveWorkspace.shared.setDisplayed(nil, by: pane) }
        } else {
            DispatchQueue.main.async { ArchiveWorkspace.shared.setDisplayed(nil, by: pane) }
        }
    }

    /// Hooks a file view up to the pane.
    private func wired<View: FileViewController>(_ v: View) -> View {
        v.onOpen = { [weak self] item in self?.open(item) }
        v.onOpenInNewTab = { [weak self] item in
            guard item.isNavigable else { return }
            self?.host?.openInNewTab(item.url, activate: false)
        }
        v.onRenameCommitted = { [weak self] item, name in self?.rename(item, to: name) }
        v.onSelectionChanged = { [weak self] in
            self?.updateStatus()
            if let self, !self.restorer.isRestoringSnapshot { self.onWorkspaceSessionChanged?() }
            if let self { NotificationCenter.default.post(name: .tursoraSelectionChanged, object: self) }
            self?.quickLook.selectionChanged()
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
        v.onColumnsResized = { [weak self] edit in self?.viewSettings.change(edit) }
        v.contextMenu = contextMenu
        return v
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
        notices.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(notices)
        notices.archive.cancelButton.target = self
        notices.archive.cancelButton.action = #selector(cancelArchiveOpening(_:))
        notices.archive.retryButton.target = self
        notices.archive.retryButton.action = #selector(retryArchiveOpening(_:))
        notices.archive.enclosingFolderButton.target = self
        notices.archive.enclosingFolderButton.action = #selector(openArchiveEnclosingFolder(_:))
        view.addSubview(viewHost)
        view.addSubview(statusBar)
        let h = activeIndicator.heightAnchor.constraint(equalToConstant: 0)
        indicatorHeight = h
        NSLayoutConstraint.activate([
            activeIndicator.topAnchor.constraint(equalTo: view.topAnchor),
            activeIndicator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            activeIndicator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            h,
            notices.topAnchor.constraint(equalTo: searchPanel.view.bottomAnchor),
            notices.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            notices.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            viewHost.topAnchor.constraint(equalTo: notices.bottomAnchor),
            viewHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            viewHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            viewHost.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: StatusBarView.height),
        ])

        let errorLabel = notices.errorLabel
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.7),
        ])
        mount(fileView)
    }

    private func mount(_ v: FileViewController) {
        addChild(v)
        viewHost.pinToEdges(v.view)
    }

    // MARK: - View mode, zoom, previews

    private func view(for mode: ViewMode) -> FileViewController {
        switch mode {
        case .icons: return iconGrid
        case .details: return fileList
        case .columns: return columnView
        }
    }

    func setViewMode(_ mode: ViewMode) {
        guard mode != viewMode else { return }
        viewSettings.choose { $0.viewMode = mode }
        showFileView()
        host?.viewModeDidChange(in: self)
        viewSettings.save()
    }

    /// Puts the file view of the current mode on screen in place of the last one.
    func showFileView() {
        let selected = selectedURLs, hadFocus = fileView.hasKeyboardFocus
        fileView.view.removeFromSuperview()
        fileView.removeFromParent()
        fileView = view(for: viewMode)
        syncFileView()
        if isViewLoaded { mount(fileView) }
        fileView.reloadData()
        fileView.select(urls: selected)
        if hadFocus { view.window?.makeFirstResponder(fileView.focusView) }
    }

    /// Hands the view on screen everything the pane decides for it. A change of
    /// any of these ends here, and so does a change of view: a view that was
    /// away catches up on all of them at once.
    func syncFileView() {
        fileView.isReadOnly = isReadOnlyLocation
        // Search results are where the search was started from.
        fileView.allowsRenaming = currentURL.map(TrashLocation.isInTrash) != true
        fileView.cutURLs = FileClipboard.cutURLs
        fileView.arrangeColumns(as: viewSettings.properties)
        fileView.setIconSize(iconSize, showPreviews: showsPreviews)
        statusBar.setZoom(index: zoomIndex, count: ZoomLevel.sizes(for: viewMode).count)
    }

    private func preferencesDidChange() {
        guard showsExtensions != AppPreferences.shared.showFileExtensions else { return }
        showsExtensions.toggle()
        restorer.redrawing { fileView.reloadData() }
    }

    // MARK: - Quick Look

    func toggleQuickLook() {
        if canRun(.quickLook) { quickLook.toggle() }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = quickLook; panel.delegate = quickLook }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil; panel.delegate = nil
        quickLook.cancelRequest()
    }

    // MARK: - In its tab

    /// nil = not in a split (no indicator); true/false = active/inactive pane.
    func setActiveIndicator(_ active: Bool?) {
        _ = view
        indicatorHeight?.constant = active == nil ? 0 : 3
        activeIndicator.semanticBackgroundColor = active == true ? .controlAccentColor : .clear
    }

    override func cancelOperation(_ sender: Any?) {
        if isPreparingArchive { navigator.cancelOpening() }
        // NSResponder declares cancelOperation: without implementing it, so a
        // direct super call is an unrecognized selector. Pass it on only to
        // a responder that actually implements it.
        else { nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender) }
    }

    /// The tab is being closed, or the pane. Called while it is still one of the
    /// window's: taking its view out would commit a name being typed when its
    /// tab is already gone. Commit it while indices and window are valid.
    func leaveWindow() {
        fileView.endRename(commit: true)
        addressBar.endEditing(returnFocus: false)
        suspend()
    }

    /// Nothing goes on behind a closed tab, pane or window. A closed tab keeps
    /// its panes for Reopen Closed Tab.
    func suspend() {
        navigator.suspend()
        archiveReader.cancelAll()
        quickLook.cancelRequest()
        searchPanel.cancelPendingSearch()
    }
    func resume() { navigator.resume() }

    // MARK: - Status bar

    private func viewDidScroll(_ clip: NSClipView?) {
        guard !restorer.isRestoringSnapshot, isViewLoaded, let clip, clip.isDescendant(of: fileView.view) else { return }
        onWorkspaceSessionChanged?()
    }

    private var statusContext: StatusBarView.Context? {
        if isBrowsingArchive { return .archive }
        if isSearching { return .search }
        return isBrowsingTrash ? .trash : nil
    }

    func updateStatus() {
        statusBar.update(itemCount: model.items.count,
                         totalCount: model.nameFilter.isEmpty ? nil : model.unfilteredCount,
                         selectedCount: fileView.selectedItems.count, context: statusContext)
        host?.selectionDidChange(in: self)
    }

    // MARK: - File operation settings

    var fileOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// The last task this pane started, for the smoke suite.
    var lastTask: TransferTask?
    var transferOptions = TransferOptions()
    var compressionOptions = ArchiveCompressionOptions()
    var extractionOptions = ArchiveExtractionOptions()
    /// Allows isolated controller tests to inspect the same recovery error shown
    /// by the application without opening a modal error sheet.
    var undoErrorReporter: ((Error) -> Void)?
}

/// Content view that turns trackpad page-swipes into history navigation.
private final class SwipeView: NSView {
    var onSwipe: ((CGFloat) -> Void)?
    override func swipe(with event: NSEvent) { onSwipe?(event.deltaX) }
    override var acceptsFirstResponder: Bool { false }
}
