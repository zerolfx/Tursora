import AppKit
@testable import TursoraKit

/// Restored view state belongs to one navigation/query, not merely to a URL
/// that a later search happens to reuse.
enum WorkspaceRaceSmokeTests: SmokeSuite {
    static let checkPrefix = "workspace races: "

    static func run(completion: @escaping () -> Void) {
        Task { @MainActor in
            do {
                try await searchRestoration()
                try ancestorBoundaries()
                try await descendantRestoration()
                try await heldHistory()
                for mode in ViewMode.allCases { try await heldRefresh(mode: mode) }
                for mode in ViewMode.allCases { try await heldOperations(mode: mode) }
                for mode in ViewMode.allCases { try await heldBrowsing(mode: mode) }
            } catch { fail("fixture", String(describing: error)) }
            completion()
        }
    }

    private static func paths(_ urls: [URL]) -> [String] { urls.map { $0.standardizedFileURL.path } }

    @MainActor private static func stateDescription(_ pane: BrowserViewController) -> String {
        "status=\(pane.searchSession.status) searching=\(pane.isSearching) mode=\(pane.viewMode) "
            + "location=\(pane.currentURL?.absoluteString ?? "nil") model=\(pane.model.url?.absoluteString ?? "nil") "
            + "listingError=\(pane.hasListingError) pending=\(String(describing: pane.pendingWorkspaceView)) "
            + "rows=\(paths(pane.model.items.map(\.url))) selected=\(paths(pane.fileView.selectedItems.map(\.url))) "
            + "rawSelection=\(pane.fileView.selectedItems.map(\.url))"
    }

    @MainActor private static func close(_ controller: MainWindowController, store: DirectoryViewPropertiesStore) {
        controller.browser.searchSession.cancel()
        for pane in controller.tabs.pages.flatMap(\.panes) {
            pane.model.folderSizes.cancel()
            pane.model.onChange = nil
        }
        controller.close()
        try? store.flush()
    }

    @MainActor private static func searchRestoration() async throws {
        let fm = FileManager.default
        let root = try SmokeFixtures.temporaryDirectory("workspace-races").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Files")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let a = folder.appendingPathComponent("a.md")
        let b = folder.appendingPathComponent("b.md")
        try Data("# A".utf8).write(to: a)
        try Data("# B".utf8).write(to: b)
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: folder, viewPropertiesStore: store)
        defer { close(wc, store: store) }
        wc.window?.setContentSize(NSSize(width: 1100, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let pane = wc.browser
        try await requireEventually("the ordinary folder is loaded") { pane.model.items.count == 2 }
        let snapshot = WorkspacePaneViewState(mode: .details, selectedURLs: [a], scrollOffset: 120)
        let restored = WorkspacePaneState(url: folder, search: SearchRequest(rootURL: folder, name: "a.md"), viewState: snapshot)

        // Search events are delivered on a later main-queue turn. Replacing
        // A with B here deterministically supersedes it before completion.
        restored.restoreWorkspacePane(in: pane)
        try require("the original search has a pending view snapshot", pane.pendingWorkspaceView != nil)
        pane.startSearch(SearchRequest(rootURL: folder, name: ".md"))
        try require("a new query discards the old selection immediately", pane.pendingWorkspaceView == nil)
        try await requireEventually("the replacement query finishes") { !pane.searchSession.status.isSearching }
        try require("overlapping replacement results do not select an old saved item",
                    pane.model.items.count == 2 && pane.fileView.selectedItems.isEmpty)

        let missing = root.appendingPathComponent("Offline")
        let recovered = missing.appendingPathComponent("return.md")
        WorkspacePaneState(url: missing, search: SearchRequest(rootURL: missing, name: "return.md"),
            viewState: WorkspacePaneViewState(mode: .details, selectedURLs: [recovered]))
            .restoreWorkspacePane(in: pane)
        try await requireEventually("the offline restored search fails") {
            if case .failed = pane.searchSession.status { return true }
            return false
        }
        try require("failure preserves its snapshot for Retry", paths(pane.pendingWorkspaceView?.state.selectedURLs ?? []) == paths([recovered]))
        try fm.createDirectory(at: missing, withIntermediateDirectories: false)
        try Data("# Back online".utf8).write(to: recovered)
        pane.reload()
        try await requireEventually("a successful retry restores the selected result", detail: { stateDescription(pane) }) {
            pane.pendingWorkspaceView == nil && paths(pane.fileView.selectedItems.map(\.url)) == paths([recovered])
        }

        restored.restoreWorkspacePane(in: pane)
        pane.searchPanel.onCancel?()
        try require("intentional Cancel abandons the saved view state",
                    pane.pendingWorkspaceView == nil && pane.searchSession.status == .cancelled)
        restored.restoreWorkspacePane(in: pane)
        pane.navigate(to: root)
        try require("a navigation abandons the pending query view immediately", pane.pendingWorkspaceView == nil)
        try await requireEventually("navigation wins over queued search completions", detail: { stateDescription(pane) }) {
            !pane.isSearching && pane.model.url?.standardizedFileURL.path == root.path
                && pane.model.items.contains { $0.url.standardizedFileURL.path == folder.path }
        }

        pane.navigate(to: folder)
        pane.startSearch(SearchRequest(rootURL: folder, name: "b.md"))
        try await requireEventually("the preview search completes", detail: { stateDescription(pane) }) {
            !pane.searchSession.status.isSearching && paths(pane.model.items.map(\.url)) == paths([b])
        }
        wc.togglePreviewPane(nil)
        pane.fileView.select(urls: [b])
        try require("the selected search result has a Markdown preview", wc.previewPanel?.renderedTextForTesting.contains("B") == true)
        let generation = pane.searchSession.generation
        try Data("# Changed externally in a search result".utf8).write(to: b, options: .atomic)
        try await requireEventually("external edits refresh an unchanged search result preview", timeout: 8, detail: {
            stateDescription(pane) + " preview=\(wc.previewPanel?.renderedTextForTesting ?? "nil") "
                + "disk=\((try? String(contentsOf: b)) ?? "unreadable")"
        }) {
            wc.previewPanel?.renderedTextForTesting.contains("Changed externally in a search result") == true
        }
        try require("preview invalidation does not rerun the recursive search", pane.searchSession.generation == generation)
    }

    @MainActor private static func ancestorBoundaries() throws {
        func ancestors(_ selected: String, _ root: String) -> [String] {
            BrowserViewController.workspaceSelectionAncestors(
                of: URL(fileURLWithPath: selected), under: URL(fileURLWithPath: root)).map(\.path)
        }
        try require("filesystem root includes every selected descendant ancestor",
            ancestors("/Users/owner/Folder/file.txt", "/") == ["/Users", "/Users/owner", "/Users/owner/Folder"])
        try require("restoration excludes its listing root from expansion",
            ancestors("/Root/Outer/Inner/file.txt", "/Root") == ["/Root/Outer", "/Root/Outer/Inner"])
        try require("a sibling with a shared path prefix is outside the listing",
            ancestors("/Rootly/file.txt", "/Root").isEmpty)
        try require("a direct child needs no ancestor expansion",
            ancestors("/file.txt", "/").isEmpty && ancestors("/Root/file.txt", "/Root").isEmpty)
    }

    @MainActor private static func descendantRestoration() async throws {
        // The native outline expands ordinary directories. macOS's /var is a
        // symlink and cannot stand in for an expandable root-level fixture.
        let root = try SmokeFixtures.temporaryDirectory("workspace-descendant-selection").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let outer = root.appendingPathComponent("Outer", isDirectory: true)
        let inner = outer.appendingPathComponent("Inner", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let leaf = inner.appendingPathComponent("selected.txt")
        try Data("selection".utf8).write(to: leaf)
        var defaults = DirectoryViewProperties()
        defaults.viewMode = .details
        defaults.showHidden = true
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"), initialDefaults: defaults)
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root, viewPropertiesStore: store)
        defer { close(wc, store: store) }
        wc.window?.makeKeyAndOrderFront(nil)
        WorkspacePaneState(url: root,
            viewState: WorkspacePaneViewState(mode: .details, selectedURLs: [leaf])).restoreWorkspacePane(in: wc.browser)
        try await requireEventually("restoration selects the exact nested descendant", detail: { stateDescription(wc.browser) }) {
            wc.browser.pendingWorkspaceView == nil && paths(wc.browser.fileView.selectedItems.map(\.url)) == paths([leaf])
        }
        try require("the native outline expands both selected descendant ancestors",
            Set(paths(wc.browser.fileList.expandedFolderURLs)) == Set(paths([outer, inner])))
        try require("descendant restoration does not navigate away", wc.browser.currentURL?.standardizedFileURL.path == root.path)
    }

    private struct HeldFixture {
        let root: URL
        let folders: [URL]
        let store: DirectoryViewPropertiesStore
        let provider: SmokeFixtures.HeldProvider
        let controller: MainWindowController
    }

    /// `names` become folders of 200 files f000.txt…f199.txt; the window opens
    /// on the first one.
    @MainActor private static func heldFixture(_ suite: String, names: [String], mode: ViewMode = .details) async throws -> HeldFixture {
        let root = try SmokeFixtures.temporaryDirectory(suite).resolvingSymlinksInPath()
        let folders = names.map { root.appendingPathComponent($0) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for index in 0..<200 {
                try Data().write(to: folder.appendingPathComponent(String(format: "f%03d.txt", index)))
            }
        }
        var defaults = DirectoryViewProperties()
        defaults.viewMode = mode
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"), initialDefaults: defaults)
        let provider = SmokeFixtures.HeldProvider(root: root)
        let controller = MainWindowController(provider: provider, places: PlacesModel(), initialURL: folders[0],
                                              viewPropertiesStore: store)
        controller.window?.setContentSize(NSSize(width: 1100, height: 700))
        controller.window?.makeKeyAndOrderFront(nil)
        try await shown(folders[0], in: controller.browser)
        return HeldFixture(root: root, folders: folders, store: store, provider: provider, controller: controller)
    }

    @MainActor private static func rows(_ pane: BrowserViewController, belongTo folder: URL) -> Bool {
        !pane.model.items.isEmpty && pane.model.items.allSatisfy {
            $0.url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
        }
    }

    @MainActor private static func shown(_ folder: URL, in pane: BrowserViewController) async throws {
        try await requireEventually("\(folder.lastPathComponent) is listed", detail: { stateDescription(pane) }) {
            pane.currentURL?.standardizedFileURL.path == folder.path && rows(pane, belongTo: folder)
        }
    }

    /// Back and Forward while a listing is still on its way: the rows on screen
    /// are not the location's, so neither its view state nor its selection may
    /// come from them.
    @MainActor private static func heldHistory() async throws {
        let fixture = try await heldFixture("held-history", names: ["A", "B", "C"])
        defer { close(fixture.controller, store: fixture.store); try? FileManager.default.removeItem(at: fixture.root) }
        let pane = fixture.controller.browser
        let (a, b, c) = (fixture.folders[0], fixture.folders[1], fixture.folders[2])
        let target = b.appendingPathComponent("f100.txt")
        pane.navigate(to: b)
        try await shown(b, in: pane)
        pane.fileView.select(urls: [target])
        let offset = pane.fileView.scrollOffset
        try require("the remembered row is scrolled to", offset > 0)
        pane.navigate(to: c)
        try await shown(c, in: pane)
        pane.fileView.select(urls: [c.appendingPathComponent("f005.txt")])

        let gate = fixture.provider.hold(b)
        defer { gate.release() }
        pane.goBack()
        try await requireEventually("the listing of B is held") { gate.arrived }
        pane.goBack()
        try await shown(a, in: pane)
        gate.release()
        pane.goForward()
        try await shown(b, in: pane)
        try require("passing through a folder that never appeared keeps its remembered selection",
                    paths(pane.fileView.selectedItems.map(\.url)) == paths([target]), stateDescription(pane))
        try require("and its remembered scroll position", abs(pane.fileView.scrollOffset - offset) < 1,
                    "\(pane.fileView.scrollOffset) instead of \(offset)")

        // Going up leaves a selection to make in the parent. Going back before
        // the parent is listed must not make it here instead.
        let parent = fixture.provider.hold(fixture.root)
        defer { parent.release() }
        pane.goUp()
        try await requireEventually("the listing of the parent is held") { parent.arrived }
        let generation = pane.model.generation
        pane.goBack()
        try await requireEventually("B is listed again") { pane.model.generation > generation }
        parent.release()
        try require("going back before the parent appears selects what was selected here",
                    paths(pane.fileView.selectedItems.map(\.url)) == paths([target]), stateDescription(pane))
    }

    /// A change broadcast while a listing is in flight refreshes the pane after
    /// 0.15 s. That refresh must not take the place of the listing's own completion.
    @MainActor private static func heldRefresh(mode: ViewMode) async throws {
        let fixture = try await heldFixture("held-refresh", names: ["A", "B"], mode: mode)
        defer { close(fixture.controller, store: fixture.store); try? FileManager.default.removeItem(at: fixture.root) }
        let pane = fixture.controller.browser
        let b = fixture.folders[1]
        func selected() -> [String] { paths(pane.fileView.selectedItems.map(\.url)) }

        let gate = fixture.provider.hold(b)
        defer { gate.release() }
        let revealed = b.appendingPathComponent("f100.txt")
        pane.reveal([revealed], in: b)
        try await requireEventually("\(mode): the revealed folder's listing is held") { gate.arrived }
        // On rows of the folder being left, so not instead of the reveal.
        pane.fileView.select(names: ["f007.txt"])
        DirectoryChanges.post([b])
        // Past the refresh delay: nothing else tells that the refresh had its turn.
        try await Task.sleep(nanoseconds: 300_000_000)
        gate.release()
        try await shown(b, in: pane)
        try require("\(mode): the revealed folder opens in this view", pane.viewMode == mode)
        try await requireEventually("\(mode): a change during the listing leaves the reveal in place", timeout: 3,
                                    detail: { stateDescription(pane) }) { selected() == paths([revealed]) }
        // Let the postponed refresh happen too.
        try await Task.sleep(nanoseconds: 400_000_000)
        try require("\(mode): the refresh that follows keeps the revealed item", selected() == paths([revealed]),
                    "\(selected())")
        let other = b.appendingPathComponent("f003.txt")
        pane.fileView.select(urls: [other])
        let generation = pane.model.generation
        pane.reload()
        try await requireEventually("\(mode): Reload lists the revealed folder again") { pane.model.generation > generation }
        try require("\(mode): Reload does not go back to the revealed item", selected() == paths([other]), "\(selected())")

        // New Folder reloads the folder already on screen, and broadcasts.
        let reload = fixture.provider.hold(b)
        defer { reload.release() }
        guard let created = pane.newFolder() else { throw SmokeFailure("\(checkPrefix)\(mode): New Folder creates a folder") }
        try await requireEventually("\(mode): the listing after New Folder is held") { reload.arrived }
        try await Task.sleep(nanoseconds: 300_000_000)
        // Longer than the rename waits after a listing.
        await timersFired(within: 0.35)
        try require("\(mode): the new folder's name waits for its listing", pane.hasPendingRename)
        reload.release()
        try await requireEventually("\(mode): New Folder selects its folder although a refresh came first", timeout: 3,
                                    detail: { "\(selected())" }) { selected() == paths([created]) }
        try require("\(mode): and its name opens after that listing", pane.hasPendingRename || pane.fileView.isRenaming)
        pane.cancelPendingRename()
        pane.fileView.endRename(commit: false)

        // Renames made while a refresh lists: that listing may show either set
        // of names, and in a chain a name alone does not tell which file it is.
        // As in the app, the renames carry the rows' own URLs.
        let names = ["f003.txt", "f004.txt"].compactMap { name in pane.model.items.first { $0.name == name }?.url }
        try require("\(mode): both files are listed", names.count == 2)
        pane.fileView.select(urls: [names[0]])
        let refresh = fixture.provider.hold(b)
        defer { refresh.release() }
        pane.refreshPreservingSelection()
        try await requireEventually("\(mode): the refresh is held") { refresh.arrived }
        let pairs = try FileOperations.renameBatch([.init(url: names[0], newName: "f004.txt"), .init(url: names[1], newName: "f500.txt")])
        DirectoryChanges.postRenames(pairs)
        refresh.release()
        try await requireEventually("\(mode): the renamed files are listed") { pane.model.items.contains { $0.name == "f500.txt" } }
        try await Task.sleep(nanoseconds: 400_000_000)
        try require("\(mode): a rename during a refresh keeps its file selected", selected() == paths([names[1]]), "\(selected())")
    }

    /// Runs `start` while the folder's listings are held, waits until `listings`
    /// of them are under way — each takes the place of the one before — then
    /// lets them go and returns when the last one is on screen.
    @MainActor private static func held(_ name: String, listings: Int, of folder: URL, in fixture: HeldFixture,
                                        start: () throws -> Void, meanwhile: (WorkerGate) async throws -> Void = { _ in }) async throws {
        let pane = fixture.controller.browser
        let gate = fixture.provider.hold(folder)
        defer { gate.release() }
        try start()
        try await requireEventually("\(name): \(listings) listings are held", timeout: 8, detail: { "\(gate.arrivals)" }) {
            gate.arrivals >= listings
        }
        try await meanwhile(gate)
        let generation = pane.model.generation
        gate.release()
        try await requireEventually("\(name): the last listing arrives") { pane.model.generation > generation }
    }

    /// Late FSEvents of the step before would be counted among the listings held next.
    @MainActor private static func quiet(_ pane: BrowserViewController) async throws {
        var generation = pane.model.generation, since = Date()
        try await requireEventually("the folder is quiet") {
            if pane.model.generation != generation { generation = pane.model.generation; since = Date() }
            return Date().timeIntervalSince(since) > 0.6
        }
    }

    /// What an operation selects waits for its item through every refresh that
    /// takes the place of its own listing, unless the user selects something else.
    @MainActor private static func heldOperations(mode: ViewMode) async throws {
        let fixture = try await heldFixture("held-operations", names: ["A"], mode: mode)
        TrashLocation.userTrashOverride = fixture.root.appendingPathComponent("Trash")
        defer {
            TrashLocation.userTrashOverride = nil
            close(fixture.controller, store: fixture.store)
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let pane = fixture.controller.browser, a = fixture.folders[0]
        guard let undo = fixture.controller.window?.undoManager else { throw SmokeFailure("\(checkPrefix)the window has an undo manager") }
        func selected() -> [String] { pane.fileView.selectedItems.map(\.name) }
        func onDisk() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: a.path)) ?? []) }
        func select(_ name: String) throws {
            pane.fileView.select(names: [name])
            try require("\(mode): \(name) is selected to begin with", selected() == [name], "\(selected())")
        }
        /// The one item `start` adds to the folder.
        func made(by name: String, _ start: () -> Void, meanwhile: () async throws -> Void = {}) async throws -> String {
            try await quiet(pane)
            let before = onDisk()
            try await held("\(mode): \(name)", listings: 2, of: a, in: fixture, start: start) { _ in try await meanwhile() }
            let new = onDisk().subtracting(before)
            guard new.count == 1, let item = new.first else { throw SmokeFailure("\(checkPrefix)\(mode): \(name) makes one item — \(new)") }
            return item
        }

        try select("f005.txt")
        let copy = try await made(by: "Duplicate") { pane.duplicate(nil) }
        try require("\(mode): Duplicate selects the copy although a refresh came first", selected() == [copy], "\(selected())")

        // From the far end of the folder, so the result has to be scrolled to.
        let source = fixture.root.appendingPathComponent("a-first.txt")
        try Data().write(to: source)
        try select("f199.txt")
        let far = pane.scrollPosition
        let pasted = try await made(by: "Paste") { pane.dropFiles([source], to: a, op: .copy) }
        try require("\(mode): a pasted file is selected although a refresh came first", selected() == [pasted], "\(selected())")
        try require("\(mode): and scrolled to", !pane.scrollPosition.isClose(to: far)
                    && (mode == .columns ? pane.scrollPosition.columns.values.allSatisfy { $0 < 30 } : pane.scrollPosition.offset < 30),
                    "\(pane.scrollPosition), from \(far)")

        try select("f020.txt")
        let archive = try await made(by: "Compress") { pane.compressSelection(nil) }
        try require("\(mode): Compress selects the archive although a refresh came first", selected() == [archive], "\(selected())")
        try select(archive)
        let extracted = try await made(by: "Extract") { pane.extractSelection(nil) }
        try require("\(mode): Extract selects the result although a refresh came first", selected() == [extracted], "\(selected())")

        try select("f010.txt")
        try await held("\(mode): Move to Trash", listings: 2, of: a, in: fixture) { pane.moveToTrash(nil) }
        try require("\(mode): Move to Trash selects the next item although a refresh came first", selected() == ["f011.txt"], "\(selected())")
        try await held("\(mode): Undo", listings: 2, of: a, in: fixture) { undo.undo() }
        try require("\(mode): Undo selects the restored item although a refresh came first", selected() == ["f010.txt"], "\(selected())")

        // Typing a filter hides the old selection; that is not a new one.
        try select("f005.txt")
        let second = try await made(by: "Duplicate while filtering", { pane.duplicate(nil) }) { pane.nameFilter = "copy" }
        try require("\(mode): a filter typed meanwhile leaves the copy to be selected", selected() == [second], "\(selected())")
        pane.nameFilter = ""

        try select("f005.txt")
        let other = "f150.txt"
        _ = try await made(by: "Duplicate while selecting", { pane.duplicate(nil) }) { pane.fileView.select(names: [other]) }
        try require("\(mode): a selection made meanwhile replaces the copy", selected() == [other], "\(selected())")
        try await held("\(mode): the refresh after that", listings: 1, of: a, in: fixture) { DirectoryChanges.post([a]) }
        try require("\(mode): and the copy is not selected later either", selected() == [other], "\(selected())")

        // New Folder's name is edited only while the folder is what is selected.
        try await held("\(mode): New Folder while selecting", listings: 2, of: a, in: fixture, start: { _ = pane.newFolder() }) { _ in
            pane.fileView.select(names: ["f003.txt"])
        }
        try require("\(mode): a selection made meanwhile replaces the new folder", selected() == ["f003.txt"], "\(selected())")
        try await requireEventually("\(mode): and its name does not open", timeout: 5) { !pane.hasPendingRename }
        try require("\(mode): nor is anything else renamed", !pane.fileView.isRenaming && selected() == ["f003.txt"], "\(selected())")
        var created: URL?
        try await held("\(mode): New Folder removed at once", listings: 2, of: a, in: fixture, start: { created = pane.newFolder() }) { _ in
            if let created { try FileManager.default.removeItem(at: created) }
        }
        try require("\(mode): a listing without the new folder ends the wait for its name", !pane.hasPendingRename)

        // Another pane renames the selected file, and a second change follows
        // before the first refresh is through.
        guard let file = pane.model.items.first(where: { $0.name == "f030.txt" })?.url else { throw SmokeFailure("\(checkPrefix)f030.txt is listed") }
        pane.fileView.select(urls: [file])
        try await held("\(mode): a rename elsewhere", listings: 1, of: a, in: fixture, start: {
            DirectoryChanges.postRenames(try FileOperations.renameBatch([.init(url: file, newName: "f530.txt")]))
        }) { gate in
            DirectoryChanges.post([a])
            try await requireEventually("\(mode): a second refresh takes the first one's place") { gate.arrivals >= 2 }
        }
        try require("\(mode): the selection follows the renamed file through both", selected() == ["f530.txt"], "\(selected())")

        // A listing read before a rename still has the old names, one of them
        // now the new name of the selected file.
        let chain = ["f060.txt", "f061.txt"].compactMap { name in pane.model.items.first { $0.name == name }?.url }
        try require("\(mode): the chain is listed", chain.count == 2)
        pane.fileView.select(urls: [chain[0]])
        try await quiet(pane)
        let stale = fixture.provider.hold(a, listsFirst: true)
        defer { stale.release() }
        pane.refreshPreservingSelection()
        try await requireEventually("\(mode): a stale listing is held") { stale.arrived }
        DirectoryChanges.postRenames(try FileOperations.renameBatch([.init(url: chain[0], newName: "f061.txt"),
                                                                      .init(url: chain[1], newName: "f561.txt")]))
        let generation = pane.model.generation
        stale.release()
        try await requireEventually("\(mode): a listing arrives after the renames") { pane.model.generation > generation }
        try require("\(mode): a stale listing does not select another file under the new name",
                    selected().isEmpty || pane.model.items.contains { $0.name == "f561.txt" }, "\(selected())")
        try await requireEventually("\(mode): the listing that follows selects the renamed file", timeout: 5, detail: { "\(selected())" }) {
            selected() == ["f061.txt"] && pane.model.items.contains { $0.name == "f561.txt" }
        }

        // A listing that failed has shown nothing.
        let aside = fixture.root.appendingPathComponent("Aside")
        try await held("\(mode): a listing that fails", listings: 1, of: a, in: fixture,
                       start: { pane.reloadSelectingURLs([a.appendingPathComponent("f040.txt")]) }) { _ in
            try FileManager.default.moveItem(at: a, to: aside)
        }
        try require("\(mode): the folder cannot be listed", pane.hasListingError)
        try FileManager.default.moveItem(at: aside, to: a)
        try await held("\(mode): its retry", listings: 1, of: a, in: fixture, start: pane.reload)
        try require("\(mode): the retry selects what the failed listing was to select", selected() == ["f040.txt"], "\(selected())")
    }

    /// Without an operation's result to show, a listing leaves the selection
    /// and the scroll position as they are when it arrives, not as they were
    /// when it was asked for.
    @MainActor private static func heldBrowsing(mode: ViewMode) async throws {
        let fixture = try await heldFixture("held-browsing", names: ["A"], mode: mode)
        defer { close(fixture.controller, store: fixture.store); try? FileManager.default.removeItem(at: fixture.root) }
        let pane = fixture.controller.browser, a = fixture.folders[0]
        func selected() -> [String] { pane.fileView.selectedItems.map(\.name) }
        func scroll(to y: Double) {
            var position = pane.scrollPosition
            if mode == .columns { position.columns = position.columns.mapValues { _ in y } } else { position.offset = y }
            pane.scrollPosition = position
        }
        for arrangement in ["", " grouped", " filtered"] {
            pane.setGroupKey(arrangement == " grouped" ? .kind : .none)
            pane.nameFilter = arrangement == " filtered" ? "f1" : ""
            fixture.controller.window?.contentView?.layoutSubtreeIfNeeded()
            for (command, start) in [("a refresh", pane.refreshPreservingSelection), ("Reload", pane.reload)] {
                let name = "\(mode)\(arrangement): \(command)"
                pane.fileView.select(names: ["f101.txt"])
                scroll(to: 0)
                let top = pane.scrollPosition
                var chosen = top
                try await held(name, listings: 1, of: a, in: fixture, start: start) { _ in
                    pane.fileView.select(names: ["f150.txt"])
                    scroll(to: 500)
                    chosen = pane.scrollPosition
                }
                try require("\(name): the fixture scrolls", !chosen.isClose(to: top), "\(chosen)")
                try require("\(name) keeps the selection made while it listed", selected() == ["f150.txt"], "\(selected())")
                try require("\(name) keeps the scroll position chosen while it listed", pane.scrollPosition.isClose(to: chosen),
                            "\(pane.scrollPosition) instead of \(chosen)")
                try await held("\(name) again", listings: 1, of: a, in: fixture, start: start)
                try require("\(name) leaves both alone when nothing is touched",
                            selected() == ["f150.txt"] && pane.scrollPosition.isClose(to: chosen),
                            "\(selected()) at \(pane.scrollPosition) instead of \(chosen)")
            }
        }
        guard mode == .columns else { return }
        // A change in the chain leaves every open column where it is.
        pane.nameFilter = ""
        let sub = a.appendingPathComponent("Sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        for index in 0..<200 { try Data().write(to: sub.appendingPathComponent("s\(index).txt")) }
        try await requireEventually("columns: the subfolder is listed") { pane.model.node(for: sub) != nil }
        try await quiet(pane)
        pane.fileView.select(urls: [sub])
        fixture.controller.window?.contentView?.layoutSubtreeIfNeeded()
        scroll(to: 700)
        let chain = pane.scrollPosition
        try require("columns: two columns are scrolled", chain.columns.count == 2 && chain.columns.values.allSatisfy { $0 > 500 }, "\(chain)")
        try Data().write(to: sub.appendingPathComponent("z.txt"))
        try await requireEventually("columns: a file added to the open subfolder appears") {
            pane.model.node(for: sub)?.children.contains { $0.item.name == "z.txt" } == true
        }
        try require("columns: and neither column scrolls", selected() == ["Sub"] && pane.scrollPosition.isClose(to: chain),
                    "\(selected()) at \(pane.scrollPosition) instead of \(chain)")
    }
}
