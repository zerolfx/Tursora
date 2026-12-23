import AppKit

/// Finder's Get Info window (⌘I), the floating Inspector that follows the
/// selection (⌥⌘I) and the Summary window for several items (⌃⌘I). Sections,
/// labels and wording come from Finder's own InfoWindow*.nib; Tags, ACLs and
/// owner changes are out of scope.
final class InfoWindowController: NSWindowController, NSWindowDelegate {

    enum Mode { case item, summary, inspector }

    let mode: Mode
    private(set) var urls: [URL]
    private var url: URL { urls[0] }
    /// Several items shown as one window: a Summary, and the Inspector while
    /// more than one item is selected.
    var isSummary: Bool { urls.count > 1 }

    static let width: CGFloat = 300

    // MARK: - Registry

    private(set) static var openWindows: [InfoWindowController] = []
    private(set) static weak var inspector: InfoWindowController?

    /// ⌘I — one window per item; an item that already has one just comes to
    /// the front. Past ten items Finder shows one summary window instead.
    static func show(for urls: [URL], relativeTo parent: NSWindow?) {
        guard !urls.isEmpty else { return }
        if urls.count > 10 { showSummary(for: urls, relativeTo: parent); return }
        for url in urls {
            if let existing = openWindows.first(where: { $0.mode == .item && $0.url.isSameItem(as: url) }) {
                existing.window?.makeKeyAndOrderFront(nil)
                continue
            }
            InfoWindowController(mode: .item, urls: [url]).present(relativeTo: parent)
        }
    }

    /// ⌃⌘I — one window for all of them.
    static func showSummary(for urls: [URL], relativeTo parent: NSWindow?) {
        guard !urls.isEmpty else { return }
        if urls.count == 1 { show(for: urls, relativeTo: parent); return }
        if let existing = openWindows.first(where: { $0.mode == .summary && $0.urls.map(\.itemPath) == urls.map(\.itemPath) }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        InfoWindowController(mode: .summary, urls: urls).present(relativeTo: parent)
    }

    /// ⌥⌘I — a single floating panel that tracks the main window's selection.
    static func showInspector(relativeTo parent: NSWindow?) {
        if let inspector {
            inspector.syncWithMainWindow()
            inspector.window?.orderFront(nil)
            return
        }
        let wc = InfoWindowController(mode: .inspector, urls: [URL(fileURLWithPath: NSHomeDirectory())])
        inspector = wc
        wc.syncWithMainWindow()
        wc.present(relativeTo: parent)
    }

    static func closeAll() {
        for wc in openWindows { wc.close() }
    }

    private func present(relativeTo parent: NSWindow?) {
        Self.openWindows.append(self)
        if let w = window {
            if let last = Self.openWindows.dropLast().last?.window, last.isVisible {
                w.setFrameTopLeftPoint(last.cascadeTopLeft(from: NSPoint(x: last.frame.minX, y: last.frame.maxY)))
            } else if let parent {
                w.setFrameTopLeftPoint(NSPoint(x: parent.frame.minX + 60, y: parent.frame.maxY - 60))
            } else {
                w.center()
            }
        }
        showWindow(nil)
        if mode == .inspector { window?.orderFront(nil) } else { window?.makeKeyAndOrderFront(nil) }
        window?.makeFirstResponder(nil)          // Finder opens with nothing focused, not the name field
    }

    // MARK: - Setup

    private let stack = NSStackView.column([], spacing: 0)
    private let disclosureDefaults: UserDefaults
    private(set) var header: InfoHeaderView!
    private(set) var panes: [InfoPane] = []
    var sections: [InfoSection] { stack.arrangedSubviews.compactMap { $0 as? InfoSection } }
    /// A rebuild asked for while a field is being edited waits for the edit to end.
    private var rebuildDeferred = false
    private var rebuildWork: DispatchWorkItem?
    /// Inodes of the items, to follow renames made outside the app.
    private var fileIDs: [URL: UInt64] = [:]
    private var sizeCalculation: CancellationFlag?
    private var watcher: DirectoryWatcher?
    private var observers: [NotificationToken] = []

    init(mode: Mode, urls: [URL], disclosureDefaults: UserDefaults = AppDefaults.shared) {
        self.mode = mode
        self.urls = urls
        self.disclosureDefaults = disclosureDefaults
        let rect = NSRect(x: 0, y: 0, width: Self.width, height: 520)
        let window: NSWindow
        if mode == .inspector {
            let panel = InfoPanel(contentRect: rect, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.hidesOnDeactivate = true
            window = panel
        } else {
            window = InfoWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: false)
        }
        window.minSize = NSSize(width: Self.width, height: 160)
        window.maxSize = NSSize(width: 520, height: 4000)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let document = FlippedView()
        document.pinToEdges(stack)
        window.contentView = NSScrollView.vertical(document, fillsViewport: false)
        rebuild()
        let center = NotificationCenter.default
        observers = [DirectoryChanges.observe { [weak self] in self?.directoriesChanged($0) }]
        if mode == .inspector {
            observers += [center.observe(.tursoraSelectionChanged) { [weak self] in self?.selectionChanged($0) },
                          center.observe(NSWindow.didBecomeMainNotification) { [weak self] in self?.mainWindowChanged($0) }]
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Building the sections

    /// True while the name field or the comments are being typed in.
    var isEditing: Bool { panes.contains(where: \.isEditing) }

    func pane<Pane: InfoPane>(_ type: Pane.Type) -> Pane? { panes.lazy.compactMap { $0 as? Pane }.first }

    /// One pane per section, in Finder's order.
    private func makePanes() -> [InfoPane] {
        let general = InfoGeneralPane(urls: urls, window: window)
        if isSummary { return [general] }
        var panes: [InfoPane] = [general]
        let more = FileInfo.moreInfo(for: url)
        if !more.isEmpty { panes.append(InfoFactsPane(key: "moreInfo", title: "More Info:", facts: more, url: url, window: window)) }
        panes.append(InfoNamePane(url: url, window: window) { [weak self] in self?.rename($0, to: $1) ?? false })
        panes.append(InfoCommentsPane(url: url, window: window))
        if FileItem(url: url)?.isNavigable != true {
            panes.append(InfoOpenWithPane(url: url, window: window) { [weak self] in
                self?.pane(InfoOpenWithPane.self)?.listApplications()
            })
        }
        return panes + [InfoPreviewPane(url: url, window: window), InfoPermissionsPane(url: url, window: window)]
    }

    /// Tears everything down and builds it again for the current urls.
    private func rebuild() {
        // Never tear the fields down under the user's cursor: a half-typed
        // name must not be committed, nor the edit lost. Resumes on end-editing.
        if isEditing { rebuildDeferred = true; return }
        rebuildDeferred = false
        tearDown()
        // A menu that is open meanwhile delivers its choice to the pane it belongs to:
        // the panes live until the run loop is back in the default mode.
        let replaced = panes
        RunLoop.main.perform(inModes: [.default]) { withExtendedLifetime(replaced) {} }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        window?.title = isSummary ? "Multiple Item Info" : "\(url.lastPathComponent) Info"
        header = InfoHeaderView(urls: urls)
        panes = makePanes()
        var rows: [NSView] = [header, NSBox.separator()]
        for pane in panes {
            pane.onEndEditing = { [weak self] in self?.resumeDeferredRebuild() }
            let section = InfoSection(key: pane.key, title: pane.title, content: pane.content, defaults: disclosureDefaults)
            section.onToggle = { [weak self] in self?.fitWindow(animate: true) }
            rows += [section, NSBox.separator()]
        }
        rows.forEach(stack.addArrangedSubview)
        stack.stretch(rows)
        fileIDs = Dictionary(urls.compactMap { u in FileInfo.fileID(of: u).map { (u, $0) } }, uniquingKeysWith: { first, _ in first })
        startSizeCalculation()
        watchParents()
        updateWrappingWidths()
        fitWindow(animate: false)
    }

    /// Saves what was typed and stops everything the contents have running.
    private func tearDown() {
        sizeCalculation?.cancel()
        for pane in panes {
            pane.saveEdits()
            pane.close()
        }
    }

    private func resumeDeferredRebuild() {
        guard rebuildDeferred else { return }
        rebuildDeferred = false
        scheduleRebuild()
    }

    /// Ends any editing so its result is committed to the item it belongs to
    /// (Finder commits a typed name when the selection moves on).
    private func endEditing() {
        if isEditing { window?.makeFirstResponder(nil) }
    }

    private func scheduleRebuild() {
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rebuild() }
        rebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func updateWrappingWidths() {
        let width = window?.contentView?.frame.width ?? Self.width
        for pane in panes { pane.wrapTexts(inWindowOfWidth: width) }
    }

    func windowDidResize(_ notification: Notification) { updateWrappingWidths() }

    /// Renames `target`, follows it if it is one of ours, and registers the
    /// reverse rename with the Info window's undo manager.
    private func rename(_ target: URL, to newName: String, restoring: Bool = false) -> Bool {
        let oldName = target.lastPathComponent
        do {
            let newURL = try FileOperations.rename(target, to: newName, restoring: restoring)
            follow([target.path: newURL])
            if let undo = window?.undoManager {
                undo.registerUndo(withTarget: self) { me in _ = me.rename(newURL, to: oldName, restoring: true) }
                undo.setActionName("Rename")
            }
            DirectoryChanges.post([target.deletingLastPathComponent()], renames: [(from: target, to: newURL)])
            scheduleRebuild()
            return true
        } catch {
            Alerts.report(error, context: "info window", on: window)
            return false
        }
    }

    // MARK: - Size, watching, fitting

    private func startSizeCalculation() {
        if !isSummary, let used = FileInfo.volumeInfo(for: url).first(where: { $0.0 == "Used" }) {
            // A whole volume: the General section already shows Used; no walk.
            header.size.stringValue = used.1.components(separatedBy: " (")[0]
            return
        }
        sizeCalculation = FileInfo.computeSize(of: urls, countingChildren: !isSummary) { [weak self] size in
            self?.pane(InfoGeneralPane.self)?.show(size)
            self?.header.size.stringValue = FileInfo.headerSizeString(size)
        }
    }

    /// Outside changes (a rename in Finder, a deleted item) reach the window
    /// through FSEvents; in-app ones through DirectoryChanges as well.
    private func watchParents() {
        let parent = url.deletingLastPathComponent()
        if watcher?.directory != parent {
            watcher = DirectoryWatcher(directory: parent) { [weak self] paths in self?.watchedPathsChanged(paths) }
        }
    }

    /// FSEvents streams the whole subtree of the parent; only the items
    /// themselves and their siblings matter here (not, say, every cache write
    /// under ~ while showing ~/Downloads/x).
    private func watchedPathsChanged(_ paths: [String]) {
        let mine = Set(urls.map { $0.resolvingSymlinksInPath().path })
        let parents = Set(urls.map { $0.deletingLastPathComponent().resolvingSymlinksInPath().path })
        let hit = paths.contains { p in
            let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
            return mine.contains(real) || parents.contains((real as NSString).deletingLastPathComponent)
        }
        if hit { parentsChanged() }
    }

    private func directoriesChanged(_ change: DirectoryChange) {
        follow(change.renames)
        let parents = Set(urls.map { $0.deletingLastPathComponent().itemPath })
        guard change.directories.contains(where: { parents.contains($0.itemPath) }) else { return }
        parentsChanged()
    }

    /// Items were renamed (here or elsewhere): keep showing them under their
    /// new names. Each URL moves once, from the name it had before the renames.
    private func follow(_ new: [String: URL]) {
        guard urls.contains(where: { new[$0.path] != nil }) else { return }
        func moved(_ url: URL) -> URL { new[url.path] ?? url }
        urls = urls.map(moved)
        for pane in panes { pane.url = moved(pane.url) }
        fileIDs = Dictionary(fileIDs.map { (moved($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    private func parentsChanged() {
        // A missing item may just have been renamed outside the app: look for
        // its inode. One already shown is another item here — a file that took
        // this one's place, or a second hard link — so this one is gone.
        for u in urls where !FileOperations.itemExists(u) {
            if let id = fileIDs[u], let moved = FileInfo.sibling(of: u, withFileID: id), !urls.contains(moved) { follow([u.path: moved]) }
        }
        if urls.contains(where: { !FileOperations.itemExists($0) }) {
            // Finder closes the Info window of an item that is gone; the Inspector moves on.
            if mode == .inspector { syncWithMainWindow(force: true) } else { close() }
            return
        }
        scheduleRebuild()
    }

    private func fitWindow(animate: Bool) {
        guard let window else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        stack.superview?.layoutSubtreeIfNeeded()
        let contentHeight = stack.frame.height
        let screenHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let target = min(max(contentHeight, window.minSize.height), screenHeight - 40)
        var frame = window.frame
        let current = window.contentRect(forFrameRect: frame).height
        let delta = target - current
        guard abs(delta) > 0.5 else { return }
        frame.size.height += delta
        frame.origin.y -= delta
        window.setFrame(frame, display: true, animate: animate)
    }

    // MARK: - Inspector: follow the main window's selection

    private func selectionChanged(_ note: Notification) {
        // The main window's active pane; with the app inactive there is no
        // main window, so then any browser window counts.
        guard let browser = note.object as? BrowserViewController, let w = browser.view.window,
              w.isMainWindow || w.isKeyWindow || NSApp.mainWindow == nil,
              let mwc = w.windowController as? MainWindowController, mwc.browser === browser else { return }
        sync(with: browser)
    }

    private func mainWindowChanged(_ note: Notification) {
        guard let w = note.object as? NSWindow, let mwc = w.windowController as? MainWindowController else { return }
        sync(with: mwc.browser)
    }

    func syncWithMainWindow(force: Bool = false) {
        let mwc = (NSApp.mainWindow?.windowController as? MainWindowController)
            ?? NSApp.windows.compactMap { $0.windowController as? MainWindowController }.first
        guard let mwc else { return }
        sync(with: mwc.browser, force: force)
    }

    /// The selection, or the folder itself when nothing is selected — Finder's rule.
    func sync(with browser: BrowserViewController, force: Bool = false) {
        if browser.isBrowsingArchive {
            window?.orderOut(nil)
            return
        }
        let targets = browser.infoTargets
        guard !targets.isEmpty, force || targets != urls else { return }
        endEditing()                 // commits a typed name / comment to the item it belongs to
        panes.forEach { $0.saveEdits() }
        urls = targets
        scheduleRebuild()
    }

    // MARK: - Window delegate

    func windowWillClose(_ notification: Notification) {
        tearDown()
        rebuildWork?.cancel()
        watcher = nil
        Self.openWindows.removeAll { $0 === self }
        if Self.inspector === self { Self.inspector = nil }
    }
}

/// Info windows take key (for the name field) but never main, so the
/// Inspector and "Go" commands keep following the browser window.
private final class InfoWindow: NSWindow {
    override var canBecomeMain: Bool { false }
}

private final class InfoPanel: NSPanel {
    override var canBecomeMain: Bool { false }
}
