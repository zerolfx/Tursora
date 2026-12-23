import AppKit
@testable import TursoraKit

/// Real browser paths, including shared chrome, tabs and both file views.
enum ArchiveBrowserSmokeTests: SmokeSuite {
    static let name = "Archive browser"

    private static let modes: [ViewMode] = [.details, .icons]

    @MainActor static func run() async throws {
        for key in ["experimentalZIPBrowsingEnabled", "experimentalTerminalEnabled"] { AppDefaults.shared.removeObject(forKey: key) }
        NotificationCenter.default.post(name: .tursoraPreferencesChanged, object: AppPreferences.shared)
        check("fresh preferences enable ZIP browsing and the terminal command",
              AppPreferences.shared.experimentalZIPBrowsingEnabled && AppPreferences.shared.experimentalTerminalEnabled)
        let files = try SmokeWorkspace("zip-pane")
        defer { files.removeWithArchives() }
        let sample = try await Sample(in: files)
        let wc = files.openWindow(size: NSSize(width: 1000, height: 650))
        await listed(wc.browser, at: files.root)
        await toolbarBackChecks(wc, sample)
        recoveryNoticeLayoutChecks()
        for mode in modes { await browsingChecks(mode, wc, sample) }
        try await tabAndSplitChecks(wc, sample)
        AppPreferences.shared.experimentalZIPBrowsingEnabled = false
        try await optedOutPageChecks(wc, sample)
        for mode in modes { await optedOutOpenChecks(mode, wc, sample) }
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        try await replacedNavigationChecks(wc.browser, sample)
        for mode in modes {
            try await cancelAndRetryChecks(mode, wc, sample)
            try await startupFailureChecks(mode, wc.browser, sample)
        }
        try await startupCancellationChecks(sample)
        try await closedWaiterChecks(wc, sample)
        try await startupTitleChecks(sample)
        await explicitDestinationChecks(sample)
        check("all browsing and mutations preserve source bytes", sample.isUntouched)
    }

    /// A ZIP of `Docs` and `welcome.txt`, which stay beside it.
    @MainActor private struct Sample {
        let files: SmokeWorkspace
        let source: URL, welcome: URL, archive: URL, bytes: Data
        var root: URL { files.root }
        /// The same folders inside the ZIP.
        var docs: URL { archive.appendingPathComponent("Docs") }
        var inner: URL { docs.appendingPathComponent("Inner Folder") }
        /// Neither the ZIP nor the file it was made from has changed.
        var isUntouched: Bool {
            (try? Data(contentsOf: archive)) == bytes && source.appendingPathComponent("notes.txt").fileText == "original note"
        }

        init(in files: SmokeWorkspace) async throws {
            self.files = files
            source = try files.folder("Docs")
            welcome = try files.file("welcome.txt", "welcome")
            try files.file("Docs/notes.txt", "original note")
            try files.file("Docs/Inner Folder/notes.txt", "nested duplicate name")
            try files.file("Docs/Inner Folder/nested.txt", "nested note")
            try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("outside-link").path,
                                                       withDestinationPath: welcome.path)
            archive = try await SmokeFixtures.compress([source, welcome], to: files.root)
            bytes = try Data(contentsOf: archive)
        }

        /// Another copy of the ZIP, never opened before.
        func copy(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try bytes.write(to: url)
            return url
        }

        /// A file with a ZIP's name and nothing readable in it.
        func broken(_ name: String) throws -> URL { try files.file(name, "invalid ZIP") }
    }

    // MARK: Browsing

    @MainActor private static func toolbarBackChecks(_ wc: MainWindowController, _ sample: Sample) async {
        let browser = wc.browser
        let terminalItem = NSApp.mainMenu?.firstItem(action: #selector(MainWindowController.toggleTerminal(_:)))
        check("the default terminal command is visible and enabled without creating a panel",
              terminalItem.map { !$0.isHidden && wc.validateMenuItem($0) } == true && wc.terminal.panel == nil)
        guard let back = wc.toolbarButton("back") else { fail("the toolbar has a Back button") }
        check("a first directory disables the actual toolbar Back button", !browser.canGoBack && !back.isEnabled)
        browser.fileView.select(urls: [sample.archive])
        wc.openSelection(nil)
        check("opening a ZIP enables toolbar Back even with no directory history",
              browser.isPreparingArchive && browser.canGoBack && back.isEnabled)
        dispatch(back)
        check("toolbar Back cancels ZIP opening and disables itself without adding history",
              !browser.isPreparingArchive && !browser.canGoBack && !back.isEnabled && samePath(browser.currentURL, sample.root)
              && isOnlySelection(sample.archive, in: browser) && browser.notices.archive.superview == nil,
              "preparing=\(browser.isPreparingArchive) canBack=\(browser.canGoBack) enabled=\(back.isEnabled) "
              + "current=\(browser.currentURL?.path ?? "nil") selection=\(browser.fileView.selectedItems.map(\.url.path)) "
              + "notice=\(browser.notices.archive.superview != nil)")
        await waitUntil("toolbar cancellation cleans its ZIP worker") { !ArchiveWorkspace.shared.hasPendingPreparation(for: sample.archive) }
        check("toolbar cancellation retains the first listing after worker cleanup",
              samePath(browser.currentURL, sample.root) && ArchiveWorkspace.shared.session(for: sample.archive) == nil)
    }

    @MainActor private static func isOnlySelection(_ url: URL, in browser: BrowserViewController) -> Bool {
        browser.fileView.selectedItems.count == 1 && samePath(browser.fileView.selectedItems.first?.url, url)
    }

    @MainActor private static func browsingChecks(_ mode: ViewMode, _ wc: MainWindowController, _ sample: Sample) async {
        let browser = wc.browser, originalWindow = wc.window, archive = sample.archive
        var opened: [URL] = []
        browser.archiveReader.opener = { opened.append($0); return true }
        browser.navigate(to: sample.root)
        await listed(browser, at: sample.root)
        browser.setViewMode(mode)
        browser.setGroupKey(.kind)
        // Virtual pages start from the explicit default on entry.
        browser.viewSettings.useAsDefault()
        browser.nameFilter = "*.zip"
        browser.fileView.select(urls: [archive])
        check("\(mode): select source ZIP before Open", browser.fileView.selectedItems.count == 1)
        let windowsBefore = NSApp.windows
        browser.fileView.openSelection()
        await listed(browser, at: archive)
        let windowsAfter = NSApp.windows
        check("\(mode): default Open reuses the current browser and window",
              wc.browser === browser && wc.tabs.count == 1 && wc.window === originalWindow && browser.view.window === originalWindow
              && addedWindows(before: windowsBefore, after: windowsAfter).isEmpty,
              "sameBrowser=\(wc.browser === browser), tabs=\(wc.tabs.count), sameWindow=\(wc.window === originalWindow), "
              + "paneWindow=\(browser.view.window === originalWindow); " + windowChanges(before: windowsBefore, after: windowsAfter))
        check("\(mode): archive root retains original structure and presentation",
              Set(browser.model.items.map(\.name)) == ["Docs", "welcome.txt"] && browser.viewMode == mode
              && browser.groupKey == .kind && !browser.isFiltering)
        check("\(mode): archive URLs never expose snapshot paths",
              browser.currentURL == archive
              && browser.model.items.allSatisfy { $0.url.path.hasPrefix(archive.path + "/") && $0.url != $0.contentURL })
        check("\(mode): chrome identifies the archive and read-only state",
              wc.tabs.addressBar.url == archive && wc.tabs.addressBar.segmentTitles.last == archive.lastPathComponent
              && wc.window?.representedURL == archive && browser.statusBar.statusText.contains("ZIP · Read-only"))
        check("\(mode): normal listing and opening ZIP do not launch members", opened.isEmpty)
        if mode == .details { await expandedTreeChecks(browser, sample) }

        browser.fileView.select(name: "Docs")
        browser.fileView.openSelection()
        await listed(browser, at: sample.docs)
        check("\(mode): folder opening stays inside the same pane",
              wc.browser === browser && browser.fileView.isReadOnly && browser.canGoBack && browser.canGoUp)
        await navigationChecks(mode, wc, sample)
        browser.fileView.select(name: "notes.txt")
        let note = browser.fileView.selectedItems[0]
        // The folder on screen is prefetched in the background (D102).
        await waitUntil("\(mode): the folder's files are prefetched") { note.publishedContentURL != nil }
        readChecks(mode, wc, sample, note, opened: { opened })
        writeChecks(mode, wc, sample, note)
        browser.fileView.select(name: "outside-link")
        let beforeBlocked = opened.count
        browser.fileView.openSelection()
        check("\(mode): escaped links cannot open, preview or share",
              opened.count == beforeBlocked && browser.fileView.selectedItems.compactMap(\.publishedContentURL).isEmpty && !browser.canRun(.quickLook) && wc.toolbar.sharingItems.isEmpty)

        browser.goUp()
        await listed(browser, at: archive)
        browser.goUp()
        await listed(browser, at: sample.root)
        check("\(mode): Up exits ZIP and selects the original archive",
              isOnlySelection(archive, in: browser) && browser.canModifyCurrentLocation && !browser.fileView.isReadOnly)
        browser.copy(nil)
        let shared = wc.toolbar.sharingItems.compactMap { $0 as? URL }
        check("\(mode): copying a previously browsed ZIP copies the ZIP file",
              [pasteboardFiles, shared].allSatisfy { $0?.map(\.standardizedFileURL) == [archive.standardizedFileURL] })
        await explicitExtractionChecks(mode, wc, sample)
        check("\(mode): ordinary and ZIP navigation leave the default terminal uncreated", wc.terminal.panel == nil)
    }

    private static var pasteboardFiles: [URL]? {
        NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    }

    @MainActor private static func expandedTreeChecks(_ browser: BrowserViewController, _ sample: Sample) async {
        for folder in [sample.docs, sample.inner] {
            guard let node = browser.model.node(for: folder) else { fail("\(folder.lastPathComponent) is in the ZIP tree") }
            browser.fileList.expand(node)
        }
        let url = sample.inner.appendingPathComponent("notes.txt")
        guard let child = browser.model.node(for: url)?.item else { fail("the nested file is in the ZIP tree") }
        browser.fileView.select(urls: [child.url])
        check("expanded ZIP tree keeps same-name context targets distinct",
              browser.fileView.selectedItems.map(\.url) == [url] && browser.fileView.isReadOnly)
        // An expanded folder's files are not prefetched: Copy extracts the
        // member and fills the pasteboard when it is ready (D98, D102).
        browser.copy(nil)
        await waitUntil("expanded ZIP member reaches the pasteboard") { NSPasteboard.general.externalFileURLs.count == 1 }
        let copied = NSPasteboard.general.externalFileURLs
        check("expanded ZIP tree copies the selected nested member",
              copied.compactMap(ArchiveHandoffStore.shared.logicalURL(forHandOff:)) == [child.url]
              && copied.first?.fileText == "nested duplicate name")
    }

    @MainActor private static func navigationChecks(_ mode: ViewMode, _ wc: MainWindowController, _ sample: Sample) async {
        let browser = wc.browser, addressBar = wc.tabs.addressBar
        check("\(mode): breadcrumbs and completion use archive member names",
              addressBar.segmentTitles.suffix(2) == [sample.archive.lastPathComponent, "Docs"]
              && PathCompleter.completions(for: "In", cwd: sample.docs, home: sample.root) == ["Inner Folder/"])
        check("\(mode): CmdL accepts an archive folder and rejects a member file",
              addressBar.textField.commit(sample.inner.path) && !addressBar.textField.commit(sample.docs.appendingPathComponent("notes.txt").path))
        await listed(browser, at: sample.inner)
        browser.goBack()
        await listed(browser, at: sample.docs)
        browser.goForward()
        await listed(browser, at: sample.inner)
        browser.goUp()
        await listed(browser, at: sample.docs)
        check("\(mode): Up selects the enclosed folder just left", browser.fileView.selectedItems.map(\.name) == ["Inner Folder"])
        browser.nameFilter = "notes*"
        check("\(mode): archive members use the normal filter", browser.model.items.map(\.name) == ["notes.txt"])
        browser.nameFilter = ""
    }

    /// What Open, Share, Quick Look and Copy hand outside: a copy of the
    /// extracted file (D103).
    @MainActor private static func readChecks(_ mode: ViewMode, _ wc: MainWindowController, _ sample: Sample, _ note: FileItem,
                                              opened: () -> [URL]) {
        let browser = wc.browser, extracted = note.publishedContentURL
        func handedOff(_ url: URL?) -> Bool {
            guard let url else { return false }
            return ArchiveHandoffStore.shared.logicalURL(forHandOff: url) == note.url && url.fileText == "original note" && url != extracted
        }
        let before = opened().count
        browser.fileView.openSelection()
        check("\(mode): deliberate Open launches a hand-off copy of the validated temporary copy",
              opened().count == before + 1 && handedOff(opened().last) && opened().last != sample.source.appendingPathComponent("notes.txt"))
        check("\(mode): Share and Quick Look receive the hand-off copy",
              (wc.toolbar.sharingItems as? [URL]).map { $0.count == 1 && handedOff($0.first) } == true
              && browser.quickLook.numberOfPreviewItems(in: nil) == 1 && handedOff(browser.quickLook.previewPanel(nil, previewItemAt: 0)?.previewItemURL))
        browser.copy(nil)
        check("\(mode): Copy exports the snapshot member as a hand-off copy",
              pasteboardFiles?.count == 1 && handedOff(pasteboardFiles?.first))
    }

    @MainActor private static func writeChecks(_ mode: ViewMode, _ wc: MainWindowController, _ sample: Sample, _ note: FileItem) {
        let browser = wc.browser
        let changeCount = NSPasteboard.general.changeCount
        browser.cut(nil)
        check("\(mode): Cut is inert in an archive", NSPasteboard.general.changeCount == changeCount)
        browser.fileView.beginRename(item: note)
        browser.rename(note, to: "changed.txt")
        browser.duplicate(nil)
        browser.moveToTrash(nil)
        browser.deletePermanently(nil)
        browser.paste(nil)
        check("\(mode): write actions cannot modify archive contents",
              browser.newFolder() == nil && note.contentURL.fileText == "original note" && sample.isUntouched)
        check("\(mode): a refused New Folder arms no inline edit", !browser.newItemRenamer.isPending && !browser.fileView.isRenaming)
        let titles = browser.buildContextMenu(for: [note]).items.map(\.title)
        check("\(mode): archive context menu offers reads without mutations",
              titles.contains("Copy")
              && !titles.contains { ["Rename", "Duplicate", "Paste", "Move to Trash", "Cut", "Get Info"].contains($0) }, "\(titles)")
        for action: FileCommand in [.rename, .duplicate, .trash, .paste, .compress, .extract, .getInfo, .newFolder] {
            let item = NSMenuItem(title: "", action: #selector(MainWindowController.performFileAction(_:)), keyEquivalent: "")
            item.representedObject = action.rawValue
            check("\(mode): More disables \(action.rawValue) in ZIP", !wc.validateMenuItem(item))
        }
        // The File menu reaches the pane first, then the window.
        for action in [#selector(BrowserViewController.getInfo(_:)), #selector(BrowserViewController.getSummaryInfo(_:)),
                       #selector(BrowserViewController.showInspector(_:))] {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            check("\(mode): \(action) is unavailable in ZIP", !browser.validateMenuItem(item) && !wc.validateMenuItem(item),
                  "pane=\(browser.validateMenuItem(item)) window=\(wc.validateMenuItem(item))")
        }
    }

    /// Extract stays a command of its own while Open browses.
    @MainActor private static func explicitExtractionChecks(_ mode: ViewMode, _ wc: MainWindowController, _ sample: Sample) async {
        let fm = FileManager.default, browser = wc.browser, undo = wc.window?.undoManager
        guard let extractItem = MainMenu.actionsMenu(target: wc).items
            .first(where: { ($0.representedObject as? String) == FileCommand.extract.rawValue }) else { fail("More offers Extract") }
        check("\(mode): default browsing keeps explicit Extract in both menus",
              wc.validateMenuItem(extractItem)
              && browser.buildContextMenu(for: browser.fileView.selectedItems).items.contains { $0.title == "Extract" })
        wc.performFileAction(extractItem)
        let extracted = sample.root.appendingPathComponent("Archive"), note = extracted.appendingPathComponent("Docs/notes.txt")
        await waitUntil("\(mode): explicit extraction with default browsing") {
            fm.fileExists(atPath: note.path) && undo?.undoActionName == "Extract"
        }
        check("\(mode): explicit Extract publishes files without entering ZIP",
              !browser.isBrowsingArchive && samePath(browser.currentURL, sample.root) && note.fileText == "original note" && sample.isUntouched)
        undo?.undo()
        await waitUntil("\(mode): undo explicit extraction") { !fm.fileExists(atPath: extracted.path) }
        check("\(mode): undo explicit Extract preserves the ZIP and original files", sample.isUntouched)
    }

    @MainActor private static func tabAndSplitChecks(_ wc: MainWindowController, _ sample: Sample) async throws {
        let fm = FileManager.default, browser = wc.browser, originalWindow = wc.window
        browser.navigate(to: sample.inner)
        await listed(browser, at: sample.inner)
        let tab = wc.tabs.newTab(at: sample.inner)
        await listed(tab, at: sample.inner)
        check("new tab preserves the logical archive folder",
              tab !== browser && tab.isBrowsingArchive && wc.tabs.addressBar.segmentTitles.last == "Inner Folder")
        let windowsBefore = NSApp.windows
        wc.tabs.toggleSplit()
        let split = wc.browser
        await listed(split, at: sample.inner)
        let windowsAfter = NSApp.windows
        check("splitting an archive clones its location without a new window",
              split !== tab && wc.tabs.isSplit && split.isBrowsingArchive && wc.window === originalWindow
              && split.view.window === originalWindow && addedWindows(before: windowsBefore, after: windowsAfter).isEmpty,
              "newPane=\(split !== tab), split=\(wc.tabs.isSplit), archive=\(split.isBrowsingArchive), sameWindow=\(wc.window === originalWindow), "
              + "paneWindow=\(split.view.window === originalWindow); " + windowChanges(before: windowsBefore, after: windowsAfter))
        split.navigate(to: sample.root)
        await listed(split, at: sample.root)
        guard let archived = wc.tabs.currentPage.inactive else { fail("the tab is split") }
        check("archive state stays independent across split panes",
              !split.isBrowsingArchive && archived.isBrowsingArchive && archived.currentURL == sample.inner)

        archived.fileView.select(name: "nested.txt")
        wc.tabs.focusOtherPane()
        let output = sample.root.appendingPathComponent("nested.txt")
        wc.browser.copyToOtherPane(nil)
        await waitUntil("copy out to sibling pane") { fm.fileExists(atPath: output.path) }
        check("copying out uses a writable destination and preserves ZIP", output.fileText == "nested note" && sample.isUntouched)
        let namesBefore = archived.model.items.map(\.name)
        archived.dropFiles([sample.welcome], to: sample.inner, op: .copy)
        let physicalInner = try ArchiveWorkspace.shared.physicalURL(for: sample.inner)
        check("drop into archive is inert", archived.model.items.map(\.name) == namesBefore
              && !fm.fileExists(atPath: physicalInner.appendingPathComponent("welcome.txt").path))
        wc.toggleTerminal(nil)
        check("terminal uses the original archive parent", samePath(wc.terminal.panel?.folders.destination, sample.root))
        wc.terminal.hide()
    }

    /// Turning ZIP browsing off leaves the page that is open as it was.
    @MainActor private static func optedOutPageChecks(_ wc: MainWindowController, _ sample: Sample) async throws {
        let archived = wc.browser
        archived.goUp()
        await listed(archived, at: sample.docs)
        check("opting out leaves existing ZIP pages read-only", archived.isBrowsingArchive && archived.fileView.isReadOnly)
        let retained = try ArchiveWorkspace.shared.physicalURL(for: sample.docs.appendingPathComponent("notes.txt"))
        _ = wc.tabs.closeCurrentTab()
        check("closing archive tabs retains externally readable copies", FileManager.default.fileExists(atPath: retained.path))
        check("closed archive tab can be reopened with its location",
              wc.tabs.reopenClosedTab() && wc.browser.currentURL == sample.docs && wc.browser.isBrowsingArchive)
    }

    @MainActor private static func optedOutOpenChecks(_ mode: ViewMode, _ wc: MainWindowController, _ sample: Sample) async {
        let fm = FileManager.default, browser = wc.browser, undo = wc.window?.undoManager
        browser.navigate(to: sample.root)
        await listed(browser, at: sample.root)
        browser.setViewMode(mode)
        browser.setGroupKey(.none)
        browser.fileView.select(urls: [sample.archive])
        wc.openSelection(nil)
        let extracted = sample.root.appendingPathComponent("Archive")
        await waitUntil("\(mode): opt-out Open extracts") {
            fm.fileExists(atPath: extracted.path) && undo?.undoActionName == "Extract" && isOnlySelection(extracted, in: browser)
        }
        check("\(mode): ZIP browsing opt-out routes normal Open to extraction",
              wc.browser === browser && !browser.isBrowsingArchive
              && extracted.appendingPathComponent("Docs/notes.txt").fileText == "original note" && sample.isUntouched)
        undo?.undo()
        await waitUntil("\(mode): undo opt-out extraction") { !fm.fileExists(atPath: extracted.path) }
    }

    // MARK: Opening that is cancelled, replaced or fails

    @MainActor private static func isOrdinaryPage(_ browser: BrowserViewController, at url: URL) -> Bool {
        samePath(browser.currentURL, url) && !browser.isPreparingArchive && !browser.fileView.isReadOnly && browser.canModifyCurrentLocation
    }

    @MainActor private static func replacedNavigationChecks(_ browser: BrowserViewController, _ sample: Sample) async throws {
        let workspace = ArchiveWorkspace.shared
        let second = try sample.copy("Second.zip")
        browser.navigate(to: second)
        browser.navigate(to: sample.root)
        await listed(browser, at: sample.root)
        await waitUntil("cancelled preparation finishes cleanup") { !workspace.hasPendingPreparation(for: second) }
        check("late archive preparation cannot replace a newer navigation or retain a snapshot",
              isOrdinaryPage(browser, at: sample.root) && workspace.session(for: second) == nil)
        let nested = try sample.copy("Third.zip").appendingPathComponent("Docs/Inner Folder")
        browser.navigate(to: nested)
        await listed(browser, at: nested)
        check("typed unprepared ZIP child enters the requested folder", Set(browser.model.items.map(\.name)) == ["nested.txt", "notes.txt"])
        browser.navigate(to: sample.root)
        await listed(browser, at: sample.root)
        let cancelled = try sample.copy("Cancelled.zip")
        browser.navigate(to: cancelled)
        browser.navigate(to: sample.archive.appendingPathComponent("missing-folder"))
        await waitUntil("cancelled archive snapshot finishes cleanup") { !workspace.hasPendingPreparation(for: cancelled) }
        check("failed replacement navigation clears pending read-only state without a cancelled snapshot",
              isOrdinaryPage(browser, at: sample.root) && workspace.session(for: cancelled) == nil)
    }

    @MainActor private static func cancelAndRetryChecks(_ mode: ViewMode, _ wc: MainWindowController, _ sample: Sample) async throws {
        let workspace = ArchiveWorkspace.shared, browser = wc.browser, notice = browser.notices.archive
        let cancelZIP = try sample.copy("Cancel-\(mode.rawValue).zip"), badZIP = try sample.broken("Broken-\(mode.rawValue).zip")
        let package = try sample.files.folder("Demo.app")
        browser.navigate(to: sample.root)
        await listed(browser, at: sample.root)
        await waitUntil("\(mode): recovery files appear") {
            [cancelZIP, badZIP, package].allSatisfy { url in browser.model.items.contains { samePath($0.url, url) } }
        }
        func showPackageContents() -> NSMenuItem? {
            browser.buildContextMenu(for: browser.model.items.filter { samePath($0.url, package) }).item(withTitle: "Show Package Contents")
        }
        check("\(mode): a package's menu offers Show Package Contents", showPackageContents()?.isEnabled == true)
        browser.setViewMode(mode)
        browser.setGroupKey(.none)
        browser.fileView.select(urls: [cancelZIP])
        wc.openSelection(nil)
        check("\(mode): opening a ZIP names the file and exposes Cancel",
              browser.isPreparingArchive && notice.superview != nil && notice.messageLabel.stringValue.contains(cancelZIP.lastPathComponent)
              && !notice.cancelButton.isHidden && notice.retryButton.isHidden)
        check("\(mode): pending ZIP preserves the old listing while protecting it from writes",
              samePath(browser.currentURL, sample.root) && isOnlySelection(cancelZIP, in: browser) && browser.fileView.isReadOnly
              && !browser.canModifyCurrentLocation && samePath(browser.workspacePaneState.url, cancelZIP))
        check("\(mode): and dims Show Package Contents without leaving it out", showPackageContents()?.isEnabled == false)
        if mode == .details { dispatch(notice.cancelButton) } else { browser.cancelOperation(nil) }
        check("\(mode): Cancel or Escape restores the old directory and selection immediately",
              isOrdinaryPage(browser, at: sample.root) && notice.superview == nil && isOnlySelection(cancelZIP, in: browser)
              && samePath(browser.workspacePaneState.url, sample.root))
        await waitUntil("\(mode): cancelled opening cleans its worker") { !workspace.hasPendingPreparation(for: cancelZIP) }
        check("\(mode): cancelled opening leaves no snapshot or late navigation",
              workspace.session(for: cancelZIP) == nil && samePath(browser.currentURL, sample.root) && browser.navigator.failedURL == nil)

        browser.fileView.select(urls: [badZIP])
        wc.openSelection(nil)
        await waitUntil("\(mode): invalid ZIP reports failure") { !browser.isPreparingArchive && samePath(browser.navigator.failedURL, badZIP) }
        check("\(mode): failed ZIP offers a named inline error and recovery actions",
              notice.superview != nil && notice.messageLabel.stringValue.contains(badZIP.lastPathComponent)
              && !notice.detailLabel.stringValue.isEmpty && !notice.retryButton.isHidden && !notice.enclosingFolderButton.isHidden
              && notice.cancelButton.isHidden && NSApp.modalWindow == nil && wc.window?.attachedSheet == nil)
        check("\(mode): failed ZIP preserves the previous writable listing and selection",
              isOrdinaryPage(browser, at: sample.root) && isOnlySelection(badZIP, in: browser))
        await searchAfterFailureChecks(mode, browser, sample)

        browser.navigate(to: sample.root)
        await listed(browser, at: sample.root)
        await waitUntil("\(mode): leaving search restores the ordinary ZIP listing") { browser.model.items.contains { samePath($0.url, badZIP) } }
        browser.fileView.select(urls: [badZIP])
        wc.openSelection(nil)
        await waitUntil("\(mode): invalid ZIP can be retried after leaving search") {
            !browser.isPreparingArchive && samePath(browser.navigator.failedURL, badZIP)
        }
        try sample.bytes.write(to: badZIP, options: .atomic)
        if mode == .details { dispatch(notice.retryButton) } else { browser.reload() }
        check("\(mode): Retry or Reload targets the failed ZIP",
              browser.isPreparingArchive && browser.navigator.failedURL == nil && samePath(browser.workspacePaneState.url, badZIP))
        await listed(browser, at: badZIP)
        check("\(mode): retry opens the repaired ZIP and removes recovery controls",
              browser.isBrowsingArchive && notice.superview == nil && Set(browser.model.items.map(\.name)) == ["Docs", "welcome.txt"])
    }

    @MainActor private static func searchAfterFailureChecks(_ mode: ViewMode, _ browser: BrowserViewController, _ sample: Sample) async {
        let search = SearchRequest(rootURL: sample.root, name: "welcome")
        func found(_ name: String) async {
            await searched(browser, "\(mode): \(name)")
            await waitUntil("\(mode): \(name) with its result") { browser.model.items.contains { samePath($0.url, sample.welcome) } }
        }
        browser.startSearch(search)
        await found("search after failed ZIP completes")
        check("\(mode): starting a search clears failed ZIP recovery controls",
              browser.isSearching && browser.navigator.failedURL == nil && browser.notices.archive.superview == nil
              && browser.workspacePaneState.search == search)
        browser.reload()
        check("\(mode): Reload restarts the search instead of retrying the previous ZIP",
              browser.isSearching && !browser.isPreparingArchive && browser.searchSession.request == search
              && browser.navigator.failedURL == nil && browser.notices.archive.superview == nil)
        await found("reloaded search after failed ZIP completes")
        check("\(mode): completed Reload keeps the search and its original browsing folder",
              browser.isSearching && samePath(browser.currentURL, sample.root) && browser.workspacePaneState.search == search
              && browser.notices.archive.superview == nil)
    }

    /// A pane whose first location is inside a ZIP that cannot be read.
    @MainActor private static func startupFailureChecks(_ mode: ViewMode, _ browser: BrowserViewController, _ sample: Sample) async throws {
        let archive = try sample.broken("Startup-\(mode.rawValue).zip"), target = archive.appendingPathComponent("Docs/Inner Folder")
        let fresh = BrowserViewController(provider: LocalFileProvider(), initialURL: target, viewPropertiesStore: sample.files.viewProperties)
        _ = fresh.view
        await waitUntil("\(mode): startup ZIP reports failure") { !fresh.isPreparingArchive && fresh.navigator.failedURL?.path == target.path }
        fresh.setViewMode(mode)
        check("\(mode): startup ZIP failure retains its requested logical folder without inventing a location",
              fresh.currentURL == nil && fresh.workspacePaneState.url.path == target.path && fresh.notices.archive.superview != nil
              && !fresh.notices.archive.retryButton.isHidden)
        try sample.bytes.write(to: archive, options: .atomic)
        if mode == .details { fresh.reload() } else { dispatch(fresh.notices.archive.retryButton) }
        await listed(fresh, at: target)
        check("\(mode): a startup failure can retry its exact nested location",
              fresh.currentURL?.path == target.path && fresh.isBrowsingArchive && fresh.notices.archive.superview == nil
              && Set(fresh.model.items.map(\.name)) == ["notes.txt", "nested.txt"])

        browser.navigate(to: sample.root)
        await listed(browser, at: sample.root)
        browser.navigate(to: archive.appendingPathComponent("missing-folder"))
        await waitUntil("\(mode): missing member reports failure") { browser.navigator.failedURL != nil }
        dispatch(browser.notices.archive.enclosingFolderButton)
        await listed(browser, at: sample.root)
        check("\(mode): Open Enclosing Folder returns to the original archive's parent",
              samePath(browser.currentURL, sample.root) && browser.navigator.failedURL == nil && browser.notices.archive.superview == nil
              && browser.canModifyCurrentLocation)
    }

    @MainActor private static func startupCancellationChecks(_ sample: Sample) async throws {
        let workspace = ArchiveWorkspace.shared
        let archive = try sample.copy("Cancel-Startup.zip")
        let fresh = BrowserViewController(provider: LocalFileProvider(), initialURL: archive, viewPropertiesStore: sample.files.viewProperties)
        _ = fresh.view
        fresh.navigate(to: archive)
        check("startup cancellation fixture is preparing without a previous directory", fresh.currentURL == nil && fresh.isPreparingArchive)
        dispatch(fresh.notices.archive.cancelButton)
        await listed(fresh, at: sample.root)
        await waitUntil("startup cancellation cleans its worker") { !workspace.hasPendingPreparation(for: archive) }
        check("cancelling initial ZIP navigation opens its enclosing folder",
              samePath(fresh.currentURL, sample.root) && workspace.session(for: archive) == nil && fresh.notices.archive.superview == nil)
    }

    /// Closing a pane or a tab that waits for a ZIP, alone and beside another
    /// that waits for the same one.
    @MainActor private static func closedWaiterChecks(_ wc: MainWindowController, _ sample: Sample) async throws {
        let workspace = ArchiveWorkspace.shared
        let closedPaneZIP = try sample.copy("Closed-Pane.zip"), sharedZIP = try sample.copy("Shared-Panes.zip")
        let closedTabZIP = try sample.copy("Closed-Tab.zip")
        let pane = wc.tabs.newTab(at: sample.root)
        await listed(pane, at: sample.root)
        let page = wc.tabs.currentPage
        let closing = page.split(with: sample.root)
        await listed(closing, at: sample.root)
        closing.navigate(to: closedPaneZIP)
        check("closing-pane fixture starts ZIP preparation", closing.isPreparingArchive)
        page.closePane(closing)
        await waitUntil("closed pane cancels its ZIP worker") { !workspace.hasPendingPreparation(for: closedPaneZIP) }
        check("closing a pane cancels its preparation and preserves the surviving pane",
              !closing.isPreparingArchive && workspace.session(for: closedPaneZIP) == nil && !page.isSplit
              && wc.browser === pane && samePath(pane.currentURL, sample.root))

        let peer = page.split(with: sample.root)
        await listed(peer, at: sample.root)
        let sharedTarget = sharedZIP.appendingPathComponent("Docs/Inner Folder")
        pane.navigate(to: sharedTarget)
        peer.navigate(to: sharedZIP)
        check("split panes can request the same unprepared archive concurrently", pane.isPreparingArchive && peer.isPreparingArchive)
        page.closePane(peer)
        check("closing one archive waiter leaves its peer preparing", !peer.isPreparingArchive && pane.isPreparingArchive)
        await listed(pane, at: sharedTarget)
        check("the surviving pane finishes its shared ZIP request",
              pane.isBrowsingArchive && workspace.session(for: sharedZIP) != nil
              && Set(pane.model.items.map(\.name)) == ["notes.txt", "nested.txt"])

        pane.navigate(to: sample.root)
        await listed(pane, at: sample.root)
        let closedTabTarget = closedTabZIP.appendingPathComponent("Docs/Inner Folder")
        pane.navigate(to: closedTabTarget)
        check("closing-tab fixture starts ZIP preparation", pane.isPreparingArchive)
        check("pending archive tab closes normally", wc.tabs.closeCurrentTab())
        await waitUntil("closed tab cancels its ZIP worker") { !workspace.hasPendingPreparation(for: closedTabZIP) }
        check("closed tab retains no background worker or snapshot", !pane.isPreparingArchive && workspace.session(for: closedTabZIP) == nil)
        check("reopening a cancelled tab resumes its requested ZIP",
              wc.tabs.reopenClosedTab() && wc.browser === pane && pane.isPreparingArchive)
        await listed(pane, at: closedTabTarget)
        check("reopened tab finishes at its requested nested archive folder",
              pane.isBrowsingArchive && Set(pane.model.items.map(\.name)) == ["notes.txt", "nested.txt"])
        _ = wc.tabs.closeCurrentTab()
    }

    @MainActor private static func startupTitleChecks(_ sample: Sample) async throws {
        let archive = try sample.broken("Title-Startup.zip"), member = archive.appendingPathComponent("Notes")
        let window = sample.files.openWindow(at: archive)
        defer { sample.files.close(window) }
        window.restoreWorkspaceSession(WorkspaceWindowState(tabs: [
            WorkspaceTabState(panes: [WorkspacePaneState(url: archive)]),
            WorkspaceTabState(panes: [WorkspacePaneState(url: member)]),
        ], selectedTabIndex: 1))
        let panes = window.tabs.pages.map(\.active)
        let titles = [archive.lastPathComponent, member.lastPathComponent]
        func names(_ url: URL) -> Bool {
            window.window?.title == url.lastPathComponent && window.window?.representedURL?.path == url.path
        }
        check("restored ZIP tabs name their requested archive or member while opening",
              panes.allSatisfy { $0.currentURL == nil && $0.isPreparingArchive } && window.tabs.tabBar.titles == titles && names(member))
        await waitUntil("startup title fixtures report ZIP failure") {
            panes.allSatisfy { !$0.isPreparingArchive && $0.navigator.failedURL != nil }
        }
        check("failed startup ZIP tabs retain named chrome without inventing a current folder",
              panes.allSatisfy { $0.currentURL == nil && $0.notices.archive.superview != nil } && window.tabs.tabBar.titles == titles
              && window.tabs.currentPage.tabToolTip == member.path && names(member))
        window.tabs.selectTab(at: 0)
        check("switching to a failed archive root updates the window title", names(archive))
        window.tabs.selectTab(at: 1)
        check("switching back to a failed member restores its window title and path", names(member) && window.browser.currentURL == nil)
    }

    /// A pane sent somewhere before its first location has loaded.
    @MainActor private static func explicitDestinationChecks(_ sample: Sample) async {
        let fresh = BrowserViewController(provider: LocalFileProvider(), initialURL: sample.root,
                                          viewPropertiesStore: sample.files.viewProperties)
        _ = fresh.view
        fresh.navigate(to: sample.inner)
        await listed(fresh, at: sample.inner)
        check("deferred initial navigation cannot replace an explicit destination",
              fresh.currentURL == sample.inner && fresh.isBrowsingArchive)
    }

    @MainActor private static func recoveryNoticeLayoutChecks() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: window.contentView!.bounds)
        window.contentView = host
        let notice = ArchiveNavigationNotice()
        notice.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(notice)
        NSLayoutConstraint.activate([
            notice.topAnchor.constraint(equalTo: host.topAnchor),
            notice.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            notice.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])
        let reason = "This ZIP could not be read. Try a different archive."
        notice.showFailure(URL(fileURLWithPath: "/tmp/An archive with a long filename.zip"),
                           error: NSError(domain: "ArchiveNoticeLayout", code: 1, userInfo: [NSLocalizedDescriptionKey: reason]))
        // Resize the same mounted notice in both directions, as a user would
        // when moving the split divider while an archive error is visible.
        for width: CGFloat in [160, 560, 160] {
            window.setContentSize(NSSize(width: width, height: 300))
            host.layoutSubtreeIfNeeded()
            let controls: [NSView] = [notice.messageLabel, notice.detailLabel, notice.retryButton, notice.enclosingFolderButton]
            let frames = controls.map { $0.convert($0.bounds, to: notice) }
            let detail = "notice=\(notice.bounds), controls=\(frames)"
            check("ZIP recovery controls fit a \(Int(width))-point pane", abs(notice.bounds.width - width) < 1
                  && frames.allSatisfy { $0.width > 0 && $0.height > 0 && notice.bounds.insetBy(dx: -0.5, dy: -0.5).contains($0) }, detail)
            let overlaps = frames.indices.contains { left in
                frames.indices.contains { right in right > left && frames[left].intersects(frames[right]) }
            }
            check("ZIP recovery controls do not overlap at \(Int(width)) points", !overlaps, detail)
            check("ZIP recovery action labels remain fully visible at \(Int(width)) points",
                  [notice.retryButton, notice.enclosingFolderButton].allSatisfy { $0.bounds.width + 0.5 >= $0.intrinsicContentSize.width }, detail)
            let sameRow = abs(frames[2].midY - frames[3].midY) < 1
            check("ZIP recovery actions adapt when the pane is resized to \(Int(width)) points", width < 300 ? !sameRow : sameRow, detail)
        }
    }

    /// Windows that came between the two lists. Pane-local navigators allocate
    /// completion panels, which are harmless while hidden, and a window closed
    /// earlier can be released meanwhile, so counting windows proves nothing.
    @MainActor private static func addedWindows(before: [NSWindow], after: [NSWindow]) -> [NSWindow] {
        after.filter { window in
            !before.contains { $0 === window }
                && !(window is FloatingPickList.Panel && !window.canBecomeKey && !window.isVisible)
        }
    }

    @MainActor private static func windowChanges(before: [NSWindow], after: [NSWindow]) -> String {
        func describe(_ windows: [NSWindow]) -> String {
            windows.map { window in
                "\(ObjectIdentifier(window)) \(type(of: window)) title=\(window.title.debugDescription) "
                    + "controller=\(window.windowController.map { "\(type(of: $0))" } ?? "nil")"
            }.joined(separator: "; ")
        }
        return "windows before=\(before.count) after=\(after.count), added=[\(describe(addedWindows(before: before, after: after)))], "
            + "removed=[\(describe(addedWindows(before: after, after: before)))]"
    }
}
