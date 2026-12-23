import AppKit
@testable import TursoraKit

/// Isolated storage and actual pane navigation checks for remembered folder views.
enum DirectoryViewPropertiesSmokeTests: SmokeSuite {
    static let name = "Directory view properties"

    @MainActor static func run() async throws {
        try await inOwnWorkspaces("directory-views", savedFormat, modelChecks, paneChecks, narrowSplitPolicyLayout, navigationRace,
                                  retargetedSymlink, archiveChecks)
    }

    private static var firstProperties: DirectoryViewProperties {
        var p = DirectoryViewProperties()
        p.viewMode = .icons
        p.detailsZoomIndex = 3
        p.iconsZoomIndex = 5
        p.sortKey = .size
        p.ascending = false
        p.groupKey = .kind
        p.lastGroupKey = .kind
        p.showHidden = true
        p.showPreviews = false
        return p
    }

    private static var secondProperties: DirectoryViewProperties {
        var p = DirectoryViewProperties()
        p.detailsZoomIndex = 1
        p.iconsZoomIndex = 4
        p.sortKey = .dateModified
        p.groupKey = .dateModified
        p.lastGroupKey = .dateModified
        return p
    }

    /// The document as it is on disk, with nothing left at its default. Files
    /// already saved hold these keys and spellings, so they never change.
    @MainActor
    private static func savedFormat(_ workspace: SmokeWorkspace) throws {
        var filled = DirectoryViewProperties()
        filled.viewMode = .columns
        for (index, mode) in ViewMode.allCases.enumerated() { filled.setZoomIndex(index + 2, for: mode) }
        filled.sortKey = .dateLastOpened
        filled.ascending = false
        filled.groupKey = .application
        filled.lastGroupKey = .size
        filled.showHidden = true
        filled.showPreviews = false
        filled.listColumns = ["dateAdded", "size"]
        filled.calculateAllSizes = true
        filled.listColumnWidths = ["name": 240, "size": 90.5]
        filled.columnViewWidths = [200, 300]
        let record = """
            {"viewMode": "columns", "detailsZoomIndex": 2, "iconsZoomIndex": 3, "columnsZoomIndex": 4,
             "sortKey": "dateLastOpened", "ascending": false, "groupKey": "application", "lastGroupKey": "size",
             "showHidden": true, "showPreviews": false, "listColumns": ["dateAdded", "size"], "calculateAllSizes": true,
             "listColumnWidths": {"name": 240, "size": 90.5}, "columnViewWidths": [200, 300]}
            """
        let document = Data("""
            {"version": 1, "policy": "unified", "defaultProperties": \(record), "directories": {"/fixture": \(record)}}
            """.utf8)
        let file = workspace.root.appendingPathComponent("format/written.json")
        let store = DirectoryViewPropertiesStore(fileURL: file)
        store.save(filled, forKey: "/fixture")
        store.setDefault(filled)
        store.setPolicy(.unified)
        try store.flush()
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary
        check("a complete document is written with exactly the keys and values it always had",
              written == (try JSONSerialization.jsonObject(with: document) as? NSDictionary))
        let saved = file.deletingLastPathComponent().appendingPathComponent("saved.json")
        try document.write(to: saved)
        let read = DirectoryViewPropertiesStore(fileURL: saved)
        check("a complete document saved earlier is read in full",
              read.policy == .unified && read.defaultProperties == filled && read.hasOverride(forKey: "/fixture"))
        read.setPolicy(.perDirectory)
        check("so is the record of a folder in it", read.properties(forKey: "/fixture") == filled)
        // Its delayed write would bring the removed workspace back.
        try read.flush()
    }

    @MainActor
    private static func modelChecks(_ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let root = workspace.root
        let file = root.appendingPathComponent("model/view-properties.json")
        let a = try workspace.folder("model-a"), b = try workspace.folder("model-b")
        let aKey = DirectoryViewPropertiesStore.directoryKey(for: a)!
        let bKey = DirectoryViewPropertiesStore.directoryKey(for: b)!
        let defaults = DirectoryViewProperties()
        let store = DirectoryViewPropertiesStore(fileURL: file, initialDefaults: defaults)
        check("unrecorded folders and virtual locations use the explicit defaults",
              store.properties(forKey: aKey) == defaults && store.properties(forKey: nil) == defaults
              && !store.hasOverride(forKey: aKey) && store.policy == .perDirectory)
        store.save(firstProperties, forKey: aKey)
        store.save(secondProperties, forKey: bKey)
        check("different folders retain independent properties without replacing defaults",
              store.properties(forKey: aKey) == firstProperties && store.properties(forKey: bKey) == secondProperties
              && store.defaultProperties == defaults)
        try store.flush()
        let restarted = DirectoryViewPropertiesStore(fileURL: file, initialDefaults: secondProperties)
        check("reconstructed store restores every field and persisted defaults",
              restarted.properties(forKey: aKey) == firstProperties && restarted.properties(forKey: bKey) == secondProperties
              && restarted.defaultProperties == defaults && restarted.policy == .perDirectory)
        restarted.setDefault(secondProperties)
        check("new defaults apply to unrecorded folders and preserve existing overrides",
              restarted.properties(forKey: "unrecorded") == secondProperties
              && restarted.properties(forKey: aKey) == firstProperties)
        restarted.reset(key: aKey)
        check("reset removes only the requested folder override",
              !restarted.hasOverride(forKey: aKey) && restarted.properties(forKey: aKey) == secondProperties
              && restarted.hasOverride(forKey: bKey))
        restarted.save(firstProperties, forKey: aKey)
        restarted.setPolicy(.unified)
        check("unified policy reads defaults while retaining remembered folder records",
              restarted.properties(forKey: aKey) == secondProperties && restarted.hasOverride(forKey: aKey))
        restarted.save(firstProperties, forKey: bKey)
        check("unified changes update the shared default", restarted.defaultProperties == firstProperties)
        restarted.setPolicy(.perDirectory)
        check("returning to per-directory policy revives retained overrides",
              restarted.properties(forKey: aKey) == firstProperties && restarted.properties(forKey: bKey) == secondProperties)
        for index in 0..<30 {
            var properties = firstProperties
            properties.iconsZoomIndex = index % ZoomLevel.iconSizes.count
            restarted.save(properties, forKey: aKey)
        }
        try restarted.flush()
        let coalesced = DirectoryViewPropertiesStore(fileURL: file)
        check("flush persists the last change after a burst of saves",
              coalesced.properties(forKey: aKey).iconsZoomIndex == 29 % ZoomLevel.iconSizes.count
              && coalesced.policy == .perDirectory && coalesced.defaultProperties == firstProperties)

        let link = root.appendingPathComponent("model-alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: a)
        let dotted = a.appendingPathComponent("../model-a/./", isDirectory: true)
        check("directory keys normalize path components and resolve symlinks",
              DirectoryViewPropertiesStore.directoryKey(for: dotted) == aKey
              && DirectoryViewPropertiesStore.directoryKey(for: link) == aKey)
        var decorated = URLComponents(url: a, resolvingAgainstBaseURL: false)!
        decorated.query = "display=icons"
        decorated.fragment = "selection"
        check("directory identity excludes URL query and fragment",
              DirectoryViewPropertiesStore.directoryKey(for: decorated.url!) == aKey)
        check("virtual archive and non-file URLs cannot produce persistent folder keys",
              DirectoryViewPropertiesStore.directoryKey(for: a, isVirtual: true) == nil
              && DirectoryViewPropertiesStore.directoryKey(for: URL(string: "tursora-search:///query")!) == nil
              && DirectoryViewPropertiesStore.directoryKey(for: URL(string: "file://remote.example/share")!) == nil)
        let moved = root.appendingPathComponent("model-renamed", isDirectory: true)
        try fm.moveItem(at: a, to: moved)
        check("path identity deliberately treats a renamed directory as a new location",
              DirectoryViewPropertiesStore.directoryKey(for: moved) != aKey)

        let invalidDocuments: [Data] = [Data("not JSON".utf8), Data("{\"version\":0}".utf8),
                                        Data("{\"version\":999}".utf8), Data("{}".utf8)]
        for (index, data) in invalidDocuments.enumerated() {
            let damagedFile = root.appendingPathComponent("damaged-\(index).json")
            try data.write(to: damagedFile)
            let damaged = DirectoryViewPropertiesStore(fileURL: damagedFile, initialDefaults: secondProperties)
            check("invalid or unsupported store \(index) falls back safely",
                  damaged.defaultProperties == secondProperties && damaged.policy == .perDirectory
                  && !damaged.hasOverride(forKey: aKey))
            try damaged.flush()
            check("fallback \(index) preserves the original document until an explicit edit",
                  try Data(contentsOf: damagedFile) == data)
        }
        let repairedFile = root.appendingPathComponent("repairable.json")
        let repairable: [String: Any] = ["version": 1, "policy": "perDirectory",
            "defaultProperties": ["viewMode": "icons", "detailsZoomIndex": -20, "iconsZoomIndex": 100,
                                  "sortKey": "unknown", "ascending": "invalid", "showHidden": true],
            "directories": [aKey: ["viewMode": "icons", "showPreviews": false], bKey: "invalid"]]
        try JSONSerialization.data(withJSONObject: repairable).write(to: repairedFile)
        let repaired = DirectoryViewPropertiesStore(fileURL: repairedFile)
        check("valid fields survive damaged or missing property fields",
              repaired.defaultProperties.viewMode == .icons && repaired.defaultProperties.showHidden
              && repaired.defaultProperties.sortKey == .name && repaired.defaultProperties.ascending)
        check("decoded zoom values clamp to each view's supported ladder",
              repaired.defaultProperties.detailsZoomIndex == 0
              && repaired.defaultProperties.iconsZoomIndex == ZoomLevel.iconSizes.count - 1)
        check("malformed directory records do not discard valid sibling records",
              repaired.hasOverride(forKey: aKey) && !repaired.hasOverride(forKey: bKey)
              && repaired.properties(forKey: aKey).viewMode == .icons
              && !repaired.properties(forKey: aKey).showPreviews)

        let blockedParent = try workspace.file("blocked-parent", "file blocks directory creation")
        let blocked = DirectoryViewPropertiesStore(fileURL: blockedParent.appendingPathComponent("views.json"))
        let settings = SettingsWindowController(viewPropertiesStore: blocked)
        defer { settings.close() }
        check("Settings initially hides the view-property Retry action", settings.generalController.retryFolderViewSave.isHidden)
        blocked.save(firstProperties, forKey: aKey)
        var rejected = false
        do { try blocked.flush() } catch { rejected = true }
        check("storage failures are reported without losing the in-memory view",
              rejected && blocked.lastWriteError != nil && blocked.properties(forKey: aKey) == firstProperties)
        await expectEventually("a save failure reaches the already-open Settings window") {
            !settings.generalController.retryFolderViewSave.isHidden
        }
        check("save failures appear inline without presenting a modal window",
              settings.generalController.folderViewSaveMessage.stringValue.contains("could not be saved")
              && settings.window?.attachedSheet == nil && NSApp.modalWindow == nil)
        try fm.removeItem(at: blockedParent)
        settings.generalController.retryFolderViewSave.performClick(nil)
        check("a later flush recovers after the storage obstruction is removed",
              blocked.lastWriteError == nil
              && DirectoryViewPropertiesStore(fileURL: blockedParent.appendingPathComponent("views.json"))
                .properties(forKey: aKey) == firstProperties)
        check("Settings Retry clears the inline failure and hides itself after saving",
              settings.generalController.retryFolderViewSave.isHidden && !settings.generalController.folderViewSaveMessage.stringValue.contains("could not be saved"))
    }

    @MainActor
    private static func apply(_ properties: DirectoryViewProperties, to pane: BrowserViewController) {
        pane.setViewMode(.details)
        pane.setZoomIndex(properties.detailsZoomIndex)
        pane.setViewMode(.icons)
        pane.setZoomIndex(properties.iconsZoomIndex)
        pane.setViewMode(properties.viewMode)
        pane.setSort(key: properties.sortKey, ascending: properties.ascending)
        pane.setGroupKey(properties.groupKey)
        pane.showsHiddenFiles = properties.showHidden
        pane.setShowsPreviews(properties.showPreviews)
    }

    /// Two folders holding the same files.
    @MainActor
    private static func folders(_ first: String, _ second: String, _ files: [String: String],
                                in workspace: SmokeWorkspace) throws -> (URL, URL) {
        for folder in [first, second] {
            for (name, contents) in files { try workspace.file("\(folder)/\(name)", contents) }
        }
        return (try workspace.folder(first), try workspace.folder(second))
    }

    @MainActor
    private static func paneChecks(_ workspace: SmokeWorkspace) async throws {
        let (a, b) = try folders("Folder A", "Folder B", ["alpha.txt": "one", "bravo.txt": "longer content", ".secret.txt": "hidden"],
                                 in: workspace)
        let defaults = DirectoryViewProperties(), store = workspace.viewProperties
        let controller = workspace.openWindow(at: a)
        let pane = controller.browser
        let settings = SettingsWindowController(viewPropertiesStore: store)
        defer { settings.close() }
        await opened(pane, at: a)
        check("Settings exposes both folder-view policies and reflects the stored selection",
              settings.generalController.folderViewPolicy.numberOfItems == 2 && settings.generalController.folderViewPolicy.indexOfSelectedItem == 0)
        check("new pane begins with defaults and a directory key",
              pane.viewSettings.properties == defaults && pane.viewSettings.key == DirectoryViewPropertiesStore.directoryKey(for: a))
        apply(firstProperties, to: pane)
        check("real view controls save all folder properties", pane.viewSettings.properties == firstProperties
              && store.properties(forKey: pane.viewSettings.key) == firstProperties)
        check("hidden files and grouping affect the actual icon listing",
              pane.model.items.contains { $0.name == ".secret.txt" } && pane.model.isGrouped
              && pane.fileView === pane.iconGrid)
        checkChrome(controller, expected: firstProperties, name: "configured A")
        let oldGeneration = pane.model.generation
        pane.navigate(to: b)
        await opened(pane, at: b, after: oldGeneration)
        check("visiting an unrecorded folder restores defaults instead of the prior folder's view",
              pane.viewSettings.properties == defaults && !pane.model.items.contains { $0.name == ".secret.txt" })
        apply(secondProperties, to: pane)
        checkChrome(controller, expected: secondProperties, name: "configured B")
        let bGeneration = pane.model.generation
        pane.goBack()
        await opened(pane, at: a, after: bGeneration)
        check("back navigation restores A's complete independent configuration", pane.viewSettings.properties == firstProperties)
        checkChrome(controller, expected: firstProperties, name: "restored A")
        let aGeneration = pane.model.generation
        pane.goForward()
        await opened(pane, at: b, after: aGeneration)
        check("forward navigation restores B's complete independent configuration", pane.viewSettings.properties == secondProperties)
        checkChrome(controller, expected: secondProperties, name: "restored B")
        pane.nameFilter = "alpha"
        pane.fileView.select(name: "alpha.txt")
        pane.fileView.scrollOffset = 25
        let newTab = controller.tabs.newTab(at: b)
        await opened(newTab, at: b)
        check("a new tab restores directory properties without filter, selection or history",
              newTab.viewSettings.properties == secondProperties && newTab.nameFilter.isEmpty
              && newTab.fileView.selectedItems.isEmpty && newTab.history.entries.count == 1
              && newTab.fileView.scrollOffset == 0)
        controller.tabs.toggleSplit()
        let peer = controller.browser
        await opened(peer, at: b)
        check("a new split pane restores the same folder properties", peer !== newTab
              && peer.viewSettings.properties == secondProperties && peer.nameFilter.isEmpty)
        apply(firstProperties, to: peer)
        check("ordinary folder edits leave already-open peers and temporary filters independent",
              peer.viewSettings.properties == firstProperties && newTab.viewSettings.properties == secondProperties
              && pane.viewSettings.properties == secondProperties && pane.nameFilter == "alpha")
        controller.tabs.focusOtherPane()
        checkChrome(controller, expected: secondProperties, name: "inactive peer activated")
        let peerGeneration = newTab.model.generation
        newTab.navigate(to: a)
        await opened(newTab, at: a, after: peerGeneration)
        let returnGeneration = newTab.model.generation
        newTab.navigate(to: b)
        await opened(newTab, at: b, after: returnGeneration)
        check("re-entering a folder picks up the most recent peer's saved properties",
              newTab.viewSettings.properties == firstProperties)
        checkChrome(controller, expected: firstProperties, name: "peer re-entered B")
        dispatchMenu(#selector(MainWindowController.useCurrentViewAsDefault(_:)), to: controller)
        check("Use Current View as Default changes defaults without navigating",
              store.defaultProperties == firstProperties && newTab.currentURL == b && newTab.history.currentURL == b)
        dispatchMenu(#selector(MainWindowController.restoreFolderViewDefaults(_:)), to: controller)
        check("Reset This Folder removes its override and refreshes open peers",
              !store.hasOverride(forKey: newTab.viewSettings.key!)
              && newTab.viewSettings.properties == firstProperties && peer.viewSettings.properties == firstProperties)
        apply(secondProperties, to: newTab)
        settings.generalController.folderViewPolicy.selectItem(at: 1)
        check("Settings policy popup dispatches its real action",
              settings.generalController.folderViewPolicy.sendAction(settings.generalController.folderViewPolicy.action, to: settings.generalController.folderViewPolicy.target))
        check("unified policy immediately applies the default to all open panes",
              [pane, newTab, peer].allSatisfy { $0.viewSettings.properties == firstProperties })
        check("View menu marks unified policy and disables folder reset under it",
              menuState(#selector(MainWindowController.useUnifiedFolderView(_:)), controller: controller) == .on
              && menuState(#selector(MainWindowController.rememberFolderViews(_:)), controller: controller) == .off
              && !controller.validateMenuItem(requiredMenuItem(#selector(MainWindowController.restoreFolderViewDefaults(_:)))))
        apply(secondProperties, to: newTab)
        check("unified view edits synchronize the other panes without changing their locations",
              [pane, newTab, peer].allSatisfy { $0.viewSettings.properties == secondProperties && $0.currentURL == b }
              && pane.nameFilter == "alpha" && store.defaultProperties == secondProperties)
        checkChrome(controller, expected: secondProperties, name: "unified changed")
        dispatchMenu(#selector(MainWindowController.rememberFolderViews(_:)), to: controller)
        check("switching back to remembered folders restores their retained records",
              store.policy == .perDirectory && newTab.viewSettings.properties == secondProperties)
        check("Settings follows a policy change made from the View menu",
              settings.generalController.folderViewPolicy.indexOfSelectedItem == 0
              && menuState(#selector(MainWindowController.rememberFolderViews(_:)), controller: controller) == .on)
        try store.flush()
        let restarted = DirectoryViewPropertiesStore(fileURL: store.fileURL)
        let restartedPane = BrowserViewController(provider: LocalFileProvider(), initialURL: a, viewPropertiesStore: restarted)
        _ = restartedPane.view
        await opened(restartedPane, at: a)
        check("a pane using a reconstructed store restores A after simulated restart",
              restartedPane.viewSettings.properties == firstProperties && restartedPane.fileView === restartedPane.iconGrid)
        restartedPane.setViewMode(.details)
        check("restored list zoom stays independent of the remembered icon zoom",
              restartedPane.zoomIndex == firstProperties.detailsZoomIndex
              && restartedPane.statusBar.zoomSlider.integerValue == firstProperties.detailsZoomIndex)
        restartedPane.setViewMode(.icons)
        check("returning to icons restores their own remembered zoom", restartedPane.zoomIndex == firstProperties.iconsZoomIndex)
        try restarted.flush()
    }

    @MainActor
    private static func narrowSplitPolicyLayout(_ workspace: SmokeWorkspace) async throws {
        let (artwork, documents) = try folders("Narrow Artwork", "Narrow Documents",
                                               ["alpha.txt": "small", "bravo.txt": "larger document"], in: workspace)
        var listProperties = DirectoryViewProperties()
        listProperties.detailsZoomIndex = 1
        listProperties.sortKey = .size
        listProperties.showHidden = true
        let store = workspace.viewProperties
        store.save(firstProperties, forKey: DirectoryViewPropertiesStore.directoryKey(for: artwork)!)
        store.save(listProperties, forKey: DirectoryViewPropertiesStore.directoryKey(for: documents)!)
        let controller = workspace.openWindow(at: artwork, size: NSSize(width: 1270, height: 610))
        let left = controller.browser
        await opened(left, at: artwork)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        check("narrow-layout source initially mounts grouped icons", left.viewMode == .icons && left.groupKey == .kind)
        controller.tabs.openInOtherPane(documents)
        let right = controller.browser
        await opened(right, at: documents)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        check("layout fixture has an inactive icon pane and an active narrow list pane",
              right !== left && right.viewSettings.properties == listProperties
              && left.view.bounds.width > 160 && left.view.bounds.width < 600,
              "left=\(left.view.bounds), right=\(right.view.bounds)")
        dispatchMenu(#selector(MainWindowController.useCurrentViewAsDefault(_:)), to: controller)
        let settings = SettingsWindowController(viewPropertiesStore: store)
        defer { settings.close() }
        settings.generalController.folderViewPolicy.selectItem(at: 1)
        check("narrow-layout unified policy uses the real Settings action",
              settings.generalController.folderViewPolicy.sendAction(settings.generalController.folderViewPolicy.action, to: settings.generalController.folderViewPolicy.target))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 20_000_000)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let table = left.fileList.tableView
        let scrollView = left.fileList.scrollView
        let visible = scrollView.documentVisibleRect
        let nameColumn = table.rect(ofColumn: 0)
        check("unified policy changes the previously inactive grouped icon pane to the default list",
              left.viewSettings.properties == listProperties && left.fileView === left.fileList)
        check("first list mount in a narrow pane keeps the Name column visible without horizontal scrolling",
              abs(scrollView.contentView.bounds.minX) < 0.5 && visible.width > 0
              && nameColumn.intersection(visible).width >= 160,
              "clip=\(scrollView.contentView.bounds), visible=\(visible), name=\(nameColumn), table=\(table.frame)")
        let clip = scrollView.contentView
        var manuallyScrolled = clip.bounds
        manuallyScrolled.origin.x = 70
        clip.scroll(to: clip.constrainBoundsRect(manuallyScrolled).origin)
        scrollView.reflectScrolledClipView(clip)
        let savedHorizontalOffset = clip.bounds.minX
        check("narrow-layout fixture permits an explicit user horizontal scroll", savedHorizontalOffset > 0)
        left.viewSettings.follow(left.currentURL!)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        check("restoring properties in the same list mode preserves the user's horizontal position",
              abs(clip.bounds.minX - savedHorizontalOffset) < 0.5,
              "before=\(savedHorizontalOffset), after=\(clip.bounds.minX)")
    }

    @MainActor
    private static func checkChrome(_ controller: MainWindowController, expected: DirectoryViewProperties, name: String) {
        let pane = controller.browser
        let zoom = expected.zoomIndex(for: expected.viewMode)
        check("\(name): toolbar mode and zoom slider match the active pane",
              controller.toolbarViewMode == expected.viewMode && pane.zoomIndex == zoom
              && pane.statusBar.zoomSlider.integerValue == zoom
              && pane.statusBar.zoomSlider.numberOfTickMarks == ZoomLevel.sizes(for: expected.viewMode).count)
        // A list that is not on screen takes the sort up as it comes back, which reloads it.
        if pane.fileView !== pane.fileList { pane.fileList.reloadData() }
        let arrow = pane.fileList.tableView.sortDescriptors.first
        check("\(name): list sort direction matches the restored model",
              arrow?.ascending == expected.ascending && arrow?.key == expected.sortKey.rawValue && pane.model.sortKey == expected.sortKey)
        let icons = requiredMenuItem(#selector(BrowserViewController.viewAsIcons(_:)))
        let previews = requiredMenuItem(#selector(BrowserViewController.togglePreviews(_:)))
        _ = pane.validateMenuItem(icons)
        _ = pane.validateMenuItem(previews)
        check("\(name): View menu checks match restored mode, hidden files and previews",
              icons.state == (expected.viewMode == .icons ? .on : .off)
              && previews.state == (expected.showPreviews ? .on : .off)
              && menuState(#selector(MainWindowController.toggleHiddenFiles(_:)), controller: controller)
                == (expected.showHidden ? .on : .off)
              && menuState(#selector(MainWindowController.toggleSortOrder(_:)), controller: controller)
                == (expected.ascending ? .on : .off))
    }

    @MainActor
    private static func navigationRace(_ workspace: SmokeWorkspace) async throws {
        let slow = try workspace.folder("Slow A"), fast = try workspace.folder("Fast B")
        try workspace.file("Fast B/only-B.txt", "B")
        let store = workspace.viewProperties
        store.save(firstProperties, forKey: DirectoryViewPropertiesStore.directoryKey(for: slow)!)
        store.save(secondProperties, forKey: DirectoryViewPropertiesStore.directoryKey(for: fast)!)
        let provider = SmokeFixtures.RecordingProvider(home: slow)
        let gate = provider.holdNext(slow)
        let pane = BrowserViewController(provider: provider, initialURL: slow, viewPropertiesStore: store)
        _ = pane.view
        await expectEventually("slow navigation starts") { gate.arrived }
        pane.navigate(to: fast)
        await opened(pane, at: fast)
        check("fast navigation restores B while A's listing is still pending", pane.viewSettings.properties == secondProperties)
        gate.release()
        await expectEventually("stale listing returns") { provider.completedCount(at: slow) == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        check("late A listing cannot apply properties or contents to B",
              pane.currentURL == fast && pane.viewSettings.properties == secondProperties
              && pane.model.items.map(\.name) == ["only-B.txt"]
              && pane.viewSettings.key == DirectoryViewPropertiesStore.directoryKey(for: fast))
        pane.setZoomIndex(2)
        check("edits after a navigation race target B's record only",
              store.properties(forKey: DirectoryViewPropertiesStore.directoryKey(for: slow)) == firstProperties
              && store.properties(forKey: DirectoryViewPropertiesStore.directoryKey(for: fast)).detailsZoomIndex == 2)
    }

    @MainActor
    private static func retargetedSymlink(_ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let a = try workspace.folder("Symlink A"), b = try workspace.folder("Symlink B")
        for file in ["Symlink A/only-A.txt", "Symlink A/same-name.txt", "Symlink B/only-B.txt", "Symlink B/same-name.txt"] {
            try workspace.file(file, file)
        }
        let link = workspace.root.appendingPathComponent("Changing Alias", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: a)
        let aKey = DirectoryViewPropertiesStore.directoryKey(for: a)!
        let bKey = DirectoryViewPropertiesStore.directoryKey(for: b)!
        let store = workspace.viewProperties
        store.save(firstProperties, forKey: aKey)
        store.save(secondProperties, forKey: bKey)
        let pane = BrowserViewController(provider: LocalFileProvider(), initialURL: link, viewPropertiesStore: store)
        _ = pane.view
        await opened(pane, at: link)
        check("a symlink starts with its resolved directory's properties and contents",
              pane.viewSettings.key == aKey && pane.viewSettings.properties == firstProperties
              && Set(pane.model.items.map(\.name)) == Set(["only-A.txt", "same-name.txt"]),
              "key=\(pane.viewSettings.key ?? "nil"), expected=\(aKey), properties=\(pane.viewSettings.properties), items=\(pane.model.items.map(\.name))")
        pane.nameFilter = "same-name"
        pane.fileView.select(name: "same-name.txt")
        check("symlink source has a temporary filter and a selected same-name file",
              pane.nameFilter == "same-name" && pane.fileView.selectedItems.map(\.name) == ["same-name.txt"])
        let generation = pane.model.generation
        let historyCount = pane.history.entries.count
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: b)
        pane.setZoomIndex(6)
        check("an edit before reload keeps the displayed directory's captured identity",
              pane.viewSettings.key == aKey && store.properties(forKey: aKey).iconsZoomIndex == 6
              && store.properties(forKey: bKey) == secondProperties)
        pane.reload()
        await opened(pane, at: link, after: generation)
        check("reload after symlink retargeting restores the new target without adding history",
              pane.viewSettings.key == bKey && pane.viewSettings.properties == secondProperties
              && Set(pane.model.items.map(\.name)) == Set(["only-B.txt", "same-name.txt"])
              && pane.history.entries.count == historyCount)
        check("retargeting clears the previous directory's filter and same-name selection",
              pane.nameFilter.isEmpty && pane.fileView.selectedItems.isEmpty && pane.history.current?.selectedURL == nil)
    }

    @MainActor
    private static func archiveChecks(_ workspace: SmokeWorkspace) async throws {
        let archive = workspace.root.appendingPathComponent("view-boundary.zip")
        try (Data([0x50, 0x4b, 0x05, 0x06]) + Data(repeating: 0, count: 18)).write(to: archive)
        let session: ArchiveBrowsingSession = try await withCheckedThrowingContinuation { continuation in
            ArchiveWorkspace.shared.prepare(archive: archive) { continuation.resume(with: $0) }
        }
        defer { session.close() }
        let store = workspace.viewProperties
        store.setDefault(secondProperties)
        let pane = BrowserViewController(provider: LocalFileProvider(), initialURL: session.rootURL, viewPropertiesStore: store)
        _ = pane.view
        await opened(pane, at: archive)
        check("archive snapshots navigate through the logical ZIP path and use defaults",
              pane.currentURL == archive && pane.viewSettings.key == nil && pane.viewSettings.properties == secondProperties
              && pane.isBrowsingArchive && !pane.canModifyCurrentLocation)
        apply(firstProperties, to: pane)
        let editable = ViewMode.allCases.filter { mode in
            pane.setViewMode(mode)
            return !pane.fileView.isReadOnly
        }
        pane.setViewMode(firstProperties.viewMode)
        check("archive view changes stay transient and keep both views read-only",
              store.defaultProperties == secondProperties && editable.isEmpty
              && !store.hasOverride(forKey: archive.path) && !store.hasOverride(forKey: session.rootURL.path))
        store.setPolicy(.unified)
        check("global policy changes leave virtual pages' current transient views alone",
              pane.viewSettings.properties == firstProperties)
        apply(firstProperties, to: pane)
        check("virtual pages never overwrite unified defaults", store.defaultProperties == secondProperties)
        pane.viewSettings.useAsDefault()
        pane.viewSettings.resetToDefault()
        check("directory default commands cannot persist an archive view",
              pane.viewSettings.properties == firstProperties && store.defaultProperties == secondProperties)
        try store.flush()
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        check("persisted views never contain archive snapshot paths", !text.contains(session.rootURL.path))
    }

    @MainActor
    private static func requiredMenuItem(_ action: Selector) -> NSMenuItem {
        guard let item = NSApp.mainMenu?.firstItem(action: action) else {
            fail("View menu contains \(NSStringFromSelector(action))")
        }
        return item
    }

    @MainActor
    private static func menuState(_ action: Selector, controller: MainWindowController) -> NSControl.StateValue {
        let item = requiredMenuItem(action)
        _ = controller.validateMenuItem(item)
        return item.state
    }

    @MainActor
    private static func dispatchMenu(_ action: Selector, to controller: MainWindowController) {
        let item = requiredMenuItem(action)
        check("View menu action \(item.title) is enabled and dispatches",
              controller.validateMenuItem(item) && NSApp.sendAction(action, to: controller, from: item))
    }

    /// The listing arrives, and the pane keeps the location it was asked for:
    /// a link does not turn into its target.
    @MainActor
    private static func opened(_ pane: BrowserViewController, at url: URL, after generation: Int = 0) async {
        await listed(pane, at: url, after: generation)
        check("directory view listing: \(url.lastPathComponent)",
              pane.currentURL?.standardizedFileURL == url.standardizedFileURL
                  && pane.model.url?.standardizedFileURL == url.standardizedFileURL)
    }
}
