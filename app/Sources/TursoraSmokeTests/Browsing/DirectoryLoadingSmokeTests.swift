import AppKit
@testable import TursoraKit

/// A failed listing must clear what the native views draw and can act on,
/// rather than only the model's primary array. A listing that is out of date
/// must be noticed: a reopened folder, and an outside change to a link.
enum DirectoryLoadingSmokeTests: SmokeSuite {
    static var checkPrefix: String { "directory loading: " }

    static func run(completion: @escaping () -> Void) {
        Task { @MainActor in
            do {
                try await failedListings()
                try await reopenedFolder()
                try await outsideChanges()
                try await reloadKeepsSelection()
            }
            catch { fail("fixture", error.localizedDescription) }
            completion()
        }
    }

    private final class Provider: FileProvider {
        let homeURL: URL
        private let items: [FileItem]
        private let lock = NSLock()
        private var failure = false
        var fails: Bool {
            get { lock.lock(); defer { lock.unlock() }; return failure }
            set { lock.lock(); failure = newValue; lock.unlock() }
        }
        init(root: URL, items: [FileItem]) { homeURL = root; self.items = items }
        func displayName(for url: URL) -> String { url.lastPathComponent }
        func listDirectory(_ url: URL) throws -> [FileItem] {
            if fails { throw CocoaError(.fileReadNoSuchFile) }
            return items
        }
    }

    /// The real filesystem, counting how often each folder is listed.
    private final class CountingProvider: FileProvider {
        private let local = LocalFileProvider()
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        var homeURL: URL { local.homeURL }
        func displayName(for url: URL) -> String { local.displayName(for: url) }
        func listDirectory(_ url: URL) throws -> [FileItem] {
            lock.lock(); counts[url.lastPathComponent, default: 0] += 1; lock.unlock()
            return try local.listDirectory(url)
        }
        func count(of name: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[name] ?? 0 }
    }

    /// Nothing watches a folder while it is closed, so opening it again has
    /// to look. The list is driven without a pane, whose watcher would not
    /// report the change either but would make the listing counts vary.
    @MainActor private static func reopenedFolder() async throws {
        let fm = FileManager.default
        let root = try SmokeFixtures.temporaryDirectory("reopened-folder")
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Folder"), inner = folder.appendingPathComponent("Inner")
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        for url in [folder.appendingPathComponent("0.txt"), inner.appendingPathComponent("deep.txt"), root.appendingPathComponent("top.txt")] {
            try Data().write(to: url)
        }
        let provider = CountingProvider()
        let model = DirectoryModel(provider: provider)
        let list = FileListViewController(model: model)
        _ = list.view
        model.onChange = { [weak list] in list?.reloadData() }
        defer { model.onChange = nil; model.folderSizes.cancel() }
        model.load(root)
        await waitUntil("reopened fixture listed") { model.items.count == 2 }
        func rows() -> [String] { (0..<list.tableView.numberOfRows).compactMap { list.item(atRow: $0)?.name } }
        for (step, key) in [GroupKey.none, .kind].enumerated() {
            model.groupKey = key
            guard let node = model.nodes.first(where: { $0.item.name == "Folder" }) else { check("the folder is listed", false); return }
            list.expand(node)
            if step == 0, let child = node.children.first(where: { $0.item.name == "Inner" }) { list.expand(child) }
            check("group by \(key.rawValue): the open folder shows its contents", rows().contains("\(step).txt"), "\(rows())")
            list.collapse(node)
            try fm.removeItem(at: folder.appendingPathComponent("\(step).txt"))
            try Data().write(to: folder.appendingPathComponent("\(step + 1).txt"))
            let held = Set(try fm.contentsOfDirectory(atPath: folder.path))
            list.expand(node)
            check("group by \(key.rawValue): a reopened folder shows what it holds now",
                  rows().contains("\(step + 1).txt") && !rows().contains("\(step).txt")
                      && Set(node.children.map(\.item.name)) == held,
                  "\(rows())")
            check("group by \(key.rawValue): the folder open inside it stays open", rows().contains("deep.txt"), "\(rows())")
            // Regrouping makes new heading objects, so the list opens every
            // folder again; that is not the user opening one.
            let listings = provider.count(of: "Folder")
            model.setSort(key: .name, ascending: false)
            model.setSort(key: .name, ascending: true)
            check("group by \(key.rawValue): sorting reads no folder again", provider.count(of: "Folder") == listings,
                  "\(provider.count(of: "Folder") - listings) more listings")
            check("group by \(key.rawValue): sorting keeps the folder open", rows().contains("\(step + 1).txt"), "\(rows())")
        }
    }

    /// FSEvents names the item that changed. Following it when it is a link
    /// leads to the target's folder, and once it is gone nothing resolves it.
    @MainActor private static func outsideChanges() async throws {
        let fm = FileManager.default
        let root = try SmokeFixtures.temporaryDirectory("outside-changes")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("closed"), withIntermediateDirectories: false)
        let regular = root.appendingPathComponent("regular.txt"), link = root.appendingPathComponent("link")
        let moved = root.appendingPathComponent("moved-link"), dangling = root.appendingPathComponent("dangling")
        try Data().write(to: regular)
        let store = DirectoryViewPropertiesStore(fileURL: fm.temporaryDirectory
            .appendingPathComponent("tursora-outside-changes-\(UUID().uuidString)").appendingPathComponent("views.json"))
        let controller = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                              viewPropertiesStore: store)
        defer {
            controller.close(); try? store.flush()
            try? fm.removeItem(at: store.fileURL.deletingLastPathComponent())
        }
        let pane = controller.browser
        func shows(_ url: URL) -> Bool { pane.model.items.contains { $0.name == url.lastPathComponent } }
        await waitUntil("outside-change fixture listed") { shows(regular) }

        // The paths FSEvents reports: /private/var/…, not /var/….
        guard let resolved = realpath(root.path, nil) else { fail("the fixture has a real path") }
        let real = String(cString: resolved)
        free(resolved)
        try fm.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/usr/bin"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("closed/link").path, withDestinationPath: "/usr/bin")
        func refreshesOnLinksAndMissingItems() -> Bool {
            pane.isDisplaying(real + "/link") && pane.isDisplaying(real + "/missing.txt") && pane.isDisplaying(real + "/regular.txt")
        }
        check("a link and a deleted item count as changes of the folder that lists them", refreshesOnLinksAndMissingItems(), real)
        check("a link in a folder not on screen does not", !pane.isDisplaying(real + "/closed/link"))
        await expectEventually("a new link appears by itself", timeout: 8) { shows(link) }
        guard symlink("/nonexistent/target", dangling.path) == 0 else { fail("the dangling link is created") }
        await expectEventually("a new dangling link appears by itself", timeout: 8) { shows(dangling) }
        guard rename(link.path, moved.path) == 0 else { fail("the link is renamed") }
        await expectEventually("a renamed link follows by itself", timeout: 8) { shows(moved) && !shows(link) }
        guard unlink(regular.path) == 0 else { fail("the file is deleted") }
        await expectEventually("a deleted file disappears by itself", timeout: 8) { !shows(regular) }

        pane.startSearch(SearchRequest(rootURL: root, name: "nothing-matches"))
        check("a search notices links and deleted items under its root", pane.isSearching && refreshesOnLinksAndMissingItems())
        check("a search ignores changes outside its root", !pane.isDisplaying((real as NSString).deletingLastPathComponent + "/missing.txt"))
        pane.closeSearch()
    }

    @MainActor private static func failedListings() async throws {
        let root = try SmokeFixtures.temporaryDirectory("failed-listing")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("retained.txt")
        try Data("original".utf8).write(to: file)
        let provider = Provider(root: root, items: [FileItem(url: file)!])
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"))
        let controller = MainWindowController(provider: provider, places: PlacesModel(), initialURL: root,
                                              viewPropertiesStore: store)
        defer { controller.close(); try? store.flush() }
        controller.window?.setContentSize(NSSize(width: 1100, height: 700))
        controller.window?.makeKeyAndOrderFront(nil)
        let pane = controller.browser
        await waitUntil("initial listing") { pane.model.items.count == 1 }
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            pane.model.groupKey = .kind
            pane.fileView.select(urls: [file])
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            check("\(mode) selects the original row", pane.fileView.selectedItems.map(\.name) == ["retained.txt"])
            let generation = pane.model.generation
            provider.fails = true
            pane.reload()
            await waitUntil("\(mode) failed listing settles") { pane.model.generation > generation }
            check("\(mode) exposes the failed listing", pane.hasListingError)
            check("\(mode) clears primary and grouped collections",
                  pane.model.allNodes.isEmpty && pane.model.nodes.isEmpty && pane.model.groups.flatMap(\.nodes).isEmpty)
            switch mode {
            case .details:
                check("grouped details draws no stale file rows",
                      (0..<pane.fileList.tableView.numberOfRows).allSatisfy { pane.fileList.item(atRow: $0) == nil })
            case .icons:
                let collection = pane.iconGrid.collectionView
                check("icons contains no stale native collection items",
                      (0..<collection.numberOfSections).allSatisfy { collection.numberOfItems(inSection: $0) == 0 })
            case .columns:
                check("columns has no stale root row", pane.columnView.rowCountForTesting(0) == 0)
            }
            pane.fileView.select(urls: [file])
            check("\(mode) cannot select the old file after failure", pane.fileView.selectedItems.isEmpty)
            provider.fails = false
            let failedGeneration = pane.model.generation
            pane.reload()
            await waitUntil("\(mode) recovered listing settles") { pane.model.generation > failedGeneration }
            check("\(mode) clears the old error after successful Reload", !pane.hasListingError)
            check("\(mode) restores consistent arrays on recovery",
                  pane.model.items.map(\.name) == ["retained.txt"]
                    && pane.model.groups.flatMap(\.nodes).map(\.item.name) == ["retained.txt"])
        }
        // Icons use groups even when the grouping feature is disabled.
        pane.setViewMode(.icons)
        pane.model.groupKey = .none
        let generation = pane.model.generation
        provider.fails = true
        pane.reload()
        await waitUntil("ungrouped icon failure settles") { pane.model.generation > generation }
        check("ungrouped icons also discard all group-backed rows",
              pane.model.groups.flatMap(\.nodes).isEmpty
                && (0..<pane.iconGrid.collectionView.numberOfSections).allSatisfy {
                    pane.iconGrid.collectionView.numberOfItems(inSection: $0) == 0
                })
    }

    /// An explicit Reload keeps the whole selection, by URL: one name is not
    /// enough for several items, nor for a namesake in an open subfolder.
    @MainActor private static func reloadKeepsSelection() async throws {
        let fm = FileManager.default
        let root = try SmokeFixtures.temporaryDirectory("reload-selection").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Files")
        let sub = folder.appendingPathComponent("sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let picked = ["a.txt", "b.txt", "c.txt"].map { folder.appendingPathComponent($0) }
        let nested = sub.appendingPathComponent("notes.txt")
        for file in picked + [folder.appendingPathComponent("notes.txt"), nested] { try Data(file.path.utf8).write(to: file) }
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"))
        let controller = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: folder,
                                              viewPropertiesStore: store)
        defer { controller.close(); try? store.flush() }
        controller.window?.setContentSize(NSSize(width: 1100, height: 700))
        controller.window?.makeKeyAndOrderFront(nil)
        let pane = controller.browser
        await waitUntil("reload fixture lists") { pane.model.items.count == 5 }
        func selected() -> [String] { pane.fileView.selectedItems.map { $0.url.standardizedFileURL.path }.sorted() }
        func reload(_ label: String) async {
            let generation = pane.model.generation
            pane.reload()
            await waitUntil(label) { pane.model.generation > generation }
        }
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            pane.fileView.select(urls: picked)
            check("\(mode) selects three files", selected() == picked.map(\.path), "\(selected())")
            await reload("\(mode) Reload lists again")
            check("\(mode) Reload keeps all three selected files", selected() == picked.map(\.path), "\(selected())")
            pane.fileView.select(urls: [])
            await reload("\(mode) Reload lists again without a selection")
            check("\(mode) Reload selects nothing by itself", selected().isEmpty, "\(selected())")
        }
        for mode: ViewMode in [.details, .columns] {
            pane.setViewMode(mode)
            if mode == .details, let node = pane.model.node(for: sub) { pane.fileList.tableView.expandItem(node) }
            pane.fileView.select(urls: [nested])
            check("\(mode) selects a file in the open subfolder", selected() == [nested.path], "\(selected())")
            await reload("\(mode) Reload lists the open subfolder again")
            check("\(mode) Reload keeps the nested file, not its namesake", selected() == [nested.path], "\(selected())")
        }
    }
}
