import AppKit
@testable import TursoraKit

/// Cross-feature regressions: search stays transient while directory defaults,
/// ordinary peers and cancellable file transfers retain their own identities.
@MainActor
enum IntegratedSearchSmokeTests: FileSuite {
    nonisolated static let name = "Integrated search"
    nonisolated static let checkPrefix = "integrated search: "

    static func run() async throws {
        defer { TransferTasksWindowController.shared.clearFinished(nil) }
        for policy: DirectoryViewPropertiesStore.Policy in [.perDirectory, .unified] { try await transientViews(policy: policy) }
        try await linkedSources()
        for mode: ViewMode in [.details, .icons] { try await resultTransfers(mode: mode) }
        try await commandTargets()
    }

    private static var folderProperties: DirectoryViewProperties {
        var value = DirectoryViewProperties()
        value.viewMode = .details
        value.detailsZoomIndex = 1
        value.iconsZoomIndex = 2
        value.sortKey = .dateModified
        value.ascending = true
        value.groupKey = .none
        value.lastGroupKey = .kind
        value.showHidden = false
        value.showPreviews = true
        return value
    }

    private static var searchProperties: DirectoryViewProperties {
        var value = DirectoryViewProperties()
        value.viewMode = .icons
        value.detailsZoomIndex = 3
        value.iconsZoomIndex = 4
        value.sortKey = .size
        value.ascending = false
        value.groupKey = .kind
        value.lastGroupKey = .kind
        value.showHidden = true
        value.showPreviews = false
        return value
    }

    private static func transientViews(policy: DirectoryViewPropertiesStore.Policy) async throws {
        let workspace = try SmokeWorkspace("integrated-search-views")
        defer { workspace.remove() }
        let root = try workspace.folder("Root")
        try workspace.folder("Root/Nested")
        try workspace.file("Root/Nested/needle.txt", "nested search result")
        try workspace.file("Root/ordinary.txt", "ordinary source selection")
        let store = workspace.viewProperties
        let key = DirectoryViewPropertiesStore.directoryKey(for: root)!
        store.setDefault(folderProperties)
        store.save(folderProperties, forKey: key)
        store.setPolicy(policy)
        let wc = workspace.openWindow(at: root)
        let browser = wc.browser
        await listed(browser, at: root)
        wc.tabs.toggleSplit()
        let peer = wc.browser
        await listed(peer, at: root)
        wc.tabs.currentPage.activate(browser)
        browser.fileView.select(name: "ordinary.txt")
        let request = SearchRequest(rootURL: root, name: "needle")
        browser.startSearch(request)
        await searched(browser)
        apply(searchProperties, to: browser)
        check("\(policy): changing every search view property stays temporary",
              browser.viewSettings.properties == searchProperties
              && store.properties(forKey: key) == folderProperties
              && store.defaultProperties == folderProperties
              && peer.viewSettings.properties == folderProperties
              && browser.isSearching && !peer.isSearching)
        check("\(policy): search disables directory default and reset menu entries",
              !wc.validateMenuItem(menuItem(#selector(MainWindowController.useCurrentViewAsDefault(_:))))
              && !wc.validateMenuItem(menuItem(#selector(MainWindowController.restoreFolderViewDefaults(_:)))))
        // Direct dispatch checks the action guard independently of menu validation.
        wc.useCurrentViewAsDefault(nil)
        wc.restoreFolderViewDefaults(nil)
        check("\(policy): search default and reset actions cannot change stored folders",
              store.defaultProperties == folderProperties && store.hasOverride(forKey: key)
              && store.properties(forKey: key) == folderProperties)
        browser.reload()
        await searched(browser)
        browser.refreshPreservingSelection()
        await searched(browser)
        check("\(policy): explicit and notification refreshes preserve search context and temporary view",
              browser.isSearching && browser.model.isSearchResults && browser.model.url == nil
              && browser.searchSession.request == request && browser.viewSettings.properties == searchProperties)
        browser.closeSearch()
        await listed(browser, at: root)
        check("\(policy): closing search restores the folder view and original selection",
              browser.viewSettings.properties == folderProperties
              && browser.fileView.selectedItems.map(\.name) == ["ordinary.txt"]
              && peer.viewSettings.properties == folderProperties)

        // An explicit Settings/default change may update ordinary panes, but it
        // must not overwrite a search view or persist that view in response.
        browser.startSearch(request)
        await searched(browser)
        apply(searchProperties, to: browser)
        var newDefault = folderProperties
        newDefault.sortKey = .name
        newDefault.ascending = false
        store.setDefault(newDefault)
        if policy == .perDirectory { store.reset(key: key) }
        check("\(policy): global default and folder reset notifications leave search views untouched",
              browser.viewSettings.properties == searchProperties && browser.isSearching
              && peer.viewSettings.properties == newDefault && store.defaultProperties == newDefault)
        browser.closeSearch()
        await listed(browser, at: root)
        check("\(policy): leaving search picks up the newly chosen directory default",
              browser.viewSettings.properties == newDefault && store.properties(forKey: key) == newDefault)
        try store.flush()
    }

    private static func linkedSources() async throws {
        let fm = FileManager.default
        let workspace = try SmokeWorkspace("integrated-search-links")
        defer { workspace.remove() }
        let root = workspace.root
        let folder = try workspace.folder("target")
        let destination = try workspace.folder("destination")
        let bytes = Data("explicit linked child must be copied separately".utf8)
        let file = folder.appendingPathComponent("child.txt")
        try bytes.write(to: file)
        let link = root.appendingPathComponent("linked-folder")
        let linkedChild = link.appendingPathComponent(file.lastPathComponent)
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let task = TransferTask(sources: [link, linkedChild, link], destination: destination, kind: .copy)
        check("task normalization retains a symbolic link and its explicit child as separate sources",
              task.sources.map(\.standardizedFileURL) == [link, linkedChild].map(\.standardizedFileURL))
        var result: FileOperations.TransferResult?
        FileOperations.transfer(task, conflict: { $1(.init(resolution: .cancel)) }) { result = $0 }
        await waitUntil("linked source transfer completes") { result != nil }
        let copiedLink = destination.appendingPathComponent(link.lastPathComponent)
        let copiedChild = destination.appendingPathComponent(file.lastPathComponent)
        check("the real worker copies a link once plus its separately selected child",
              task.snapshot.state == .completed && result?.failures.isEmpty == true
              && paths(result?.created ?? []) == paths([copiedLink, copiedChild])
              && (try? fm.destinationOfSymbolicLink(atPath: copiedLink.path)) == folder.path
              && (try? Data(contentsOf: copiedChild)) == bytes && (try? Data(contentsOf: file)) == bytes)

        let container = try workspace.folder("container")
        let secondDestination = try workspace.folder("intermediate-link-destination")
        let ordinaryChild = try workspace.file("container/ordinary.txt", "included by the selected directory")
        let intermediateLink = container.appendingPathComponent("external")
        let externalChild = intermediateLink.appendingPathComponent(file.lastPathComponent)
        try fm.createSymbolicLink(at: intermediateLink, withDestinationURL: folder)
        let inputs = [container, ordinaryChild, externalChild, container, externalChild]
        let intermediateTask = TransferTask(sources: inputs, destination: secondDestination, kind: .copy)
        check("a selected directory retains an explicit child reached through an intermediate symlink",
              intermediateTask.sources == [container, externalChild].map(\.standardizedFileURL))
        check("intermediate-link source filtering preserves surviving input order",
              FileOperations.mutationSources([externalChild, ordinaryChild, container, externalChild]) == [externalChild, container])
        var intermediateResult: FileOperations.TransferResult?
        FileOperations.transfer(intermediateTask, conflict: { $1(.init(resolution: .cancel)) }) { intermediateResult = $0 }
        await waitUntil("intermediate linked child transfer completes") { intermediateResult != nil }
        let copiedContainer = secondDestination.appendingPathComponent(container.lastPathComponent)
        let standaloneChild = secondDestination.appendingPathComponent(file.lastPathComponent)
        check("the worker publishes the directory tree and its separately selected external child",
              intermediateTask.snapshot.state == .completed && intermediateResult?.failures.isEmpty == true
              && paths(intermediateResult?.created ?? []) == paths([copiedContainer, standaloneChild])
              && text(copiedContainer.appendingPathComponent(ordinaryChild.lastPathComponent)) == "included by the selected directory"
              && (try? fm.destinationOfSymbolicLink(atPath: copiedContainer.appendingPathComponent(intermediateLink.lastPathComponent).path)) == folder.path
              && (try? Data(contentsOf: standaloneChild)) == bytes && (try? Data(contentsOf: file)) == bytes)

        // A selected real directory below a symlink still covers its own ordinary
        // children: only the path between that selection and its child matters.
        try workspace.file("target/nested/nested.txt", "covered by its folder")
        let linkedNested = intermediateLink.appendingPathComponent("nested")
        let nestedChild = linkedNested.appendingPathComponent("nested.txt")
        check("a selected actual directory below a link still deduplicates its direct child",
              FileOperations.mutationSources([nestedChild, linkedNested]) == [linkedNested])
    }

    private static func resultTransfers(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("integrated-search-transfers")
        defer { workspace.remove() }
        let root = try workspace.folder("source")
        let firstParent = try workspace.folder("source/First")
        let secondParent = try workspace.folder("source/Second")
        let tree = try workspace.folder("source/needle-tree")
        let destination = try workspace.folder("destination")
        let first = firstParent.appendingPathComponent("needle.bin")
        let second = secondParent.appendingPathComponent("needle.bin")
        let child = tree.appendingPathComponent("needle-child.bin")
        let firstBytes = Data(repeating: 0x35, count: 2 * 1024 * 1024)
        let secondBytes = Data(repeating: 0xA7, count: firstBytes.count)
        try firstBytes.write(to: first)
        try secondBytes.write(to: second)
        try firstBytes.write(to: child)
        let wc = workspace.openWindow(at: root)
        let browser = wc.browser
        await listed(browser, at: root)
        wc.tabs.openInOtherPane(destination)
        let peer = wc.browser
        await listed(peer, at: destination)
        wc.tabs.currentPage.activate(browser)
        browser.startSearch(SearchRequest(rootURL: root, name: "needle"))
        await searched(browser)
        browser.setViewMode(mode)
        browser.setGroupKey(.kind)
        browser.nameFilter = "needle"
        browser.transferOptions.blockSize = 32 * 1024
        browser.transferOptions.chunkDelay = 0.004
        browser.fileView.select(urls: [first, second])
        check("\(mode): recursive same-name selection keeps both exact source URLs",
              paths(browser.fileView.selectedItems.map(\.url)) == paths([first, second]))
        browser.duplicate(nil)
        guard let task = browser.lastTask,
              let row = TransferTasksWindowController.shared.row(for: task.id),
              let undo = wc.window?.undoManager else {
            fail("\(mode): search Duplicate starts the shared task controls")
        }
        await waitUntil("\(mode) duplicate reaches interior bytes") { task.snapshot.completedBytes >= 64 * 1024 && !task.snapshot.isTerminal }
        TransferTaskCenter.shared.refresh()
        row.pauseButton.performClick(nil)
        await waitUntil("\(mode) duplicate pause is acknowledged") { task.snapshot.state == .paused }
        TransferTaskCenter.shared.refresh()
        let pausedBytes = task.snapshot.completedBytes
        try await Task.sleep(nanoseconds: 80_000_000)
        check("\(mode): search Duplicate pauses inside a file without changing the query",
              task.snapshot.completedBytes == pausedBytes && browser.isSearching && row.pauseButton.title == "Resume")
        row.pauseButton.performClick(nil)
        let firstCopy = firstParent.appendingPathComponent("needle copy.bin")
        let secondCopy = secondParent.appendingPathComponent("needle copy.bin")
        await waitUntil("\(mode) duplicate publishes beside each real source and registers undo") {
            task.snapshot.isTerminal && undo.canUndo && exists(firstCopy) && exists(secondCopy)
                && !browser.searchSession.status.isSearching
        }
        check("\(mode): completed same-name Duplicate preserves bytes and full-URL result selection",
              task.snapshot.state == .completed
              && (try? Data(contentsOf: firstCopy)) == firstBytes && (try? Data(contentsOf: secondCopy)) == secondBytes
              && paths(browser.fileView.selectedItems.map(\.url)) == paths([firstCopy, secondCopy])
              && browser.isSearching && browser.viewMode == mode && browser.groupKey == .kind && browser.nameFilter == "needle")
        undo.undo()
        await waitUntil("\(mode) duplicate undo refreshes recursive results") {
            !exists(firstCopy) && !exists(secondCopy) && !browser.searchSession.status.isSearching
                && !browser.model.items.contains { paths([firstCopy, secondCopy]).contains($0.url.standardizedFileURL.path) }
        }
        check("\(mode): search Duplicate undo preserves both original same-name files",
              (try? Data(contentsOf: first)) == firstBytes && (try? Data(contentsOf: second)) == secondBytes && browser.isSearching)
        undo.removeAllActions()

        // Copy a selected parent and child through the actual other-pane action.
        // Cancellation must remove its staged subtree without touching sources.
        browser.fileView.select(urls: [tree, child])
        browser.copyToOtherPane(nil)
        guard let cancelled = browser.lastTask, cancelled.id != task.id,
              let cancelRow = TransferTasksWindowController.shared.row(for: cancelled.id) else {
            fail("\(mode): search parent/child Copy starts an independent task")
        }
        await waitUntil("\(mode) subtree copy reaches interior bytes") { cancelled.snapshot.completedBytes >= 64 * 1024 && !cancelled.snapshot.isTerminal }
        cancelRow.cancelButton.performClick(nil)
        await waitUntil("\(mode) cancelled subtree is cleaned") { cancelled.snapshot.isTerminal }
        await searched(browser)
        check("\(mode): cancelling parent/child search Copy preserves sources and publishes no partial tree",
              cancelled.snapshot.state == .cancelled
              && exists(destination) && names(in: destination).isEmpty
              && (try? Data(contentsOf: child)) == firstBytes && !undo.canUndo && browser.isSearching)

        browser.fileView.select(urls: [tree, child])
        browser.copyToOtherPane(nil)
        guard let copied = browser.lastTask, copied.id != cancelled.id else {
            fail("\(mode): second parent/child Copy starts a new task")
        }
        let copiedTree = destination.appendingPathComponent(tree.lastPathComponent)
        let copiedChild = copiedTree.appendingPathComponent(child.lastPathComponent)
        await waitUntil("\(mode) parent/child Copy completes once") {
            copied.snapshot.isTerminal && undo.canUndo && exists(copiedChild)
        }
        await waitUntil("\(mode) destination pane sees copied tree") { peer.model.items.contains { $0.url.standardizedFileURL == copiedTree.standardizedFileURL } }
        check("\(mode): overlapping recursive Copy publishes one complete subtree with a single byte total",
              copied.snapshot.state == .completed && copied.snapshot.totalBytes == Int64(firstBytes.count)
              && copied.snapshot.completedBytes == Int64(firstBytes.count)
              && names(in: destination) == [tree.lastPathComponent]
              && (try? Data(contentsOf: copiedChild)) == firstBytes && browser.isSearching)
        undo.undo()
        await waitUntil("\(mode) subtree Copy undo refreshes the destination") {
            !exists(copiedTree) && peer.model.items.isEmpty && !browser.searchSession.status.isSearching
        }
        check("\(mode): subtree Copy Undo retains recursive source identity and active query",
              (try? Data(contentsOf: child)) == firstBytes && exists(tree) && browser.isSearching)
    }

    /// A command with nothing to act on, or nowhere to put it, is unavailable
    /// rather than silently doing nothing.
    private static func commandTargets() async throws {
        let workspace = try SmokeWorkspace("integrated-search-commands")
        defer { workspace.remove() }
        let root = try workspace.folder("source"), destination = try workspace.folder("destination")
        for folder in ["source", "destination"] { try workspace.file("\(folder)/needle.txt", "needle") }
        let wc = workspace.openWindow(at: root)
        let browser = wc.browser
        await listed(browser, at: root)
        wc.tabs.openInOtherPane(destination)
        let peer = wc.browser
        await listed(peer, at: destination)
        wc.tabs.currentPage.activate(browser)
        func infoStates() -> [Bool] {
            let more = menuItem(#selector(MainWindowController.performFileAction(_:)))
            more.representedObject = FileCommand.getInfo.rawValue
            return [browser.validateMenuItem(menuItem(#selector(BrowserViewController.getInfo(_:)))),
                    browser.validateMenuItem(menuItem(#selector(BrowserViewController.getSummaryInfo(_:)))),
                    wc.validateMenuItem(menuItem(#selector(MainWindowController.getInfo(_:)))),
                    wc.validateMenuItem(menuItem(#selector(MainWindowController.getSummaryInfo(_:)))),
                    wc.validateMenuItem(more)]
        }
        func transferStates() -> [Bool] {
            let menu = browser.buildContextMenu(for: browser.fileView.selectedItems)
            menu.update()
            return [browser.validateMenuItem(menuItem(#selector(BrowserViewController.copyToOtherPane(_:)))),
                    browser.validateMenuItem(menuItem(#selector(BrowserViewController.moveToOtherPane(_:))))]
                + ["Copy to Other Pane", "Move to Other Pane"].map { title in menu.items.first { $0.title == title }?.isEnabled ?? false }
        }
        /// The results lie in the folder itself, so rows alone do not tell its
        /// listing from the search that was just closed.
        func closeSearch(in pane: BrowserViewController, at url: URL) async {
            pane.closeSearch()
            await waitUntil("the folder is listed after its search") { samePath(pane.model.listedURL, url) }
        }
        for mode in ViewMode.allCases {
            browser.startSearch(SearchRequest(rootURL: root, name: "needle"))
            await searched(browser)
            browser.setViewMode(mode)
            browser.fileView.select(urls: [])
            check("\(mode): Get Info is unavailable in search results with nothing selected",
                  infoStates() == Array(repeating: false, count: 5), "\(infoStates())")
            check("\(mode): Show Inspector stays available in search results",
                  browser.validateMenuItem(menuItem(#selector(BrowserViewController.showInspector(_:))))
                    && wc.validateMenuItem(menuItem(#selector(MainWindowController.showInspector(_:)))))
            browser.fileView.select(urls: [root.appendingPathComponent("needle.txt")])
            check("\(mode): Get Info is available for a selected result",
                  infoStates() == Array(repeating: true, count: 5), "\(infoStates())")
            await closeSearch(in: browser, at: root)
            browser.setViewMode(mode)
            browser.fileView.select(urls: [])
            check("\(mode): Get Info is available for the folder itself",
                  infoStates() == Array(repeating: true, count: 5), "\(infoStates())")

            browser.fileView.select(urls: [root.appendingPathComponent("needle.txt")])
            check("\(mode): the other pane's folder accepts Copy and Move",
                  transferStates() == Array(repeating: true, count: 4), "\(transferStates())")
            peer.startSearch(SearchRequest(rootURL: destination, name: "needle"))
            await searched(peer)
            check("\(mode): search results in the other pane accept neither Copy nor Move",
                  transferStates() == Array(repeating: false, count: 4), "\(transferStates())")
            await closeSearch(in: peer, at: destination)
            wc.tabs.currentPage.activate(browser)
            check("\(mode): Copy and Move return with the other pane's folder",
                  transferStates() == Array(repeating: true, count: 4), "\(transferStates())")
        }
    }

    private static func apply(_ properties: DirectoryViewProperties, to browser: BrowserViewController) {
        browser.setViewMode(.details)
        browser.setZoomIndex(properties.detailsZoomIndex)
        browser.setViewMode(.icons)
        browser.setZoomIndex(properties.iconsZoomIndex)
        browser.setViewMode(properties.viewMode)
        browser.setSort(key: properties.sortKey, ascending: properties.ascending)
        browser.setGroupKey(properties.groupKey)
        browser.showsHiddenFiles = properties.showHidden
        browser.setShowsPreviews(properties.showPreviews)
    }
}
