import AppKit
@testable import TursoraKit

/// A failed listing must clear what the native views draw and can act on,
/// rather than only the model's primary array. A listing that is out of date
/// must be noticed: a reopened folder, and an outside change to a link.
enum DirectoryLoadingSmokeTests: SmokeSuite {
    static let name = "Directory loading"
    static let checkPrefix = "directory loading: "

    @MainActor static func run() async throws {
        containment()
        try await inOwnWorkspaces("directory-loading", failedListings, reopenedFolder, outsideChanges, reloadKeepsSelection)
    }

    private static func containment() {
        check("a path is inside every folder above it, the root of the disk included",
              "/work/a/b.txt".isPath(inside: "/work") && "/work".isPath(inside: "/"))
        check("a folder is not inside itself, nor in a sibling whose name begins alike",
              !"/work".isPath(inside: "/work") && !"/".isPath(inside: "/") && !"/workshop".isPath(inside: "/work"))
        check("a folder and every path inside it are at or inside the folder, the root of the disk included",
              "/work".isPath(atOrInside: "/work") && "/work/a".isPath(atOrInside: "/work") && "/".isPath(atOrInside: "/")
              && "/work".isPath(atOrInside: "/") && !"/workshop".isPath(atOrInside: "/work"))
        let root = URL(fileURLWithPath: "/work"), deep = URL(fileURLWithPath: "/work/a/b/c.txt")
        check("the folders to open on the way to an item are the ones below the listing, outermost first",
              ViewRestorer.ancestors(of: deep, under: root).map(\.path) == ["/work/a", "/work/a/b"]
              && ViewRestorer.ancestors(of: root, under: root).isEmpty
              && ViewRestorer.ancestors(of: URL(fileURLWithPath: "/other/x"), under: root).isEmpty)
    }

    /// One listing for every folder, until told to fail.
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

    /// Nothing watches a folder while it is closed, so opening it again has
    /// to look. The list is driven without a pane, whose watcher would not
    /// report the change either but would make the listing counts vary.
    @MainActor private static func reopenedFolder(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("Folder")
        for file in ["Folder/0.txt", "Folder/Inner/deep.txt", "top.txt"] { try workspace.file(file) }
        let provider = SmokeFixtures.RecordingProvider(home: workspace.root)
        let model = DirectoryModel(provider: provider)
        let list = FileListViewController(model: model)
        _ = list.view
        model.onChange = { [weak list] in list?.reloadData() }
        defer { model.onChange = nil; model.folderSizes.cancel() }
        model.load(workspace.root)
        await waitUntil("reopened fixture listed") { model.items.count == 2 }
        func rows() -> [String] { (0..<list.tableView.numberOfRows).compactMap { list.item(atRow: $0)?.name } }
        for (step, key) in [GroupKey.none, .kind].enumerated() {
            model.groupKey = key
            guard let node = model.nodes.first(where: { $0.item.name == "Folder" }) else { fail("the folder is listed") }
            list.expand(node)
            if step == 0, let child = node.children.first(where: { $0.item.name == "Inner" }) { list.expand(child) }
            check("group by \(key.rawValue): the open folder shows its contents", rows().contains("\(step).txt"), "\(rows())")
            list.collapse(node)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("\(step).txt"))
            try workspace.file("Folder/\(step + 1).txt")
            let held = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
            list.expand(node)
            check("group by \(key.rawValue): a reopened folder shows what it holds now",
                  rows().contains("\(step + 1).txt") && !rows().contains("\(step).txt")
                      && Set(node.children.map(\.item.name)) == held,
                  "\(rows())")
            check("group by \(key.rawValue): the folder open inside it stays open", rows().contains("deep.txt"), "\(rows())")
            // Regrouping makes new heading objects, so the list opens every
            // folder again; that is not the user opening one.
            let listings = provider.count(at: folder)
            model.setSort(key: .name, ascending: false)
            model.setSort(key: .name, ascending: true)
            check("group by \(key.rawValue): sorting reads no folder again", provider.count(at: folder) == listings,
                  "\(provider.count(at: folder) - listings) more listings")
            check("group by \(key.rawValue): sorting keeps the folder open", rows().contains("\(step + 1).txt"), "\(rows())")
        }
    }

    /// FSEvents names the item that changed. Following it when it is a link
    /// leads to the target's folder, and once it is gone nothing resolves it.
    @MainActor private static func outsideChanges(_ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let root = workspace.root
        let closed = try workspace.folder("closed"), regular = try workspace.file("regular.txt")
        let link = root.appendingPathComponent("link")
        let moved = root.appendingPathComponent("moved-link"), dangling = root.appendingPathComponent("dangling")
        let pane = workspace.openWindow().browser
        func shows(_ url: URL) -> Bool { pane.model.items.contains { $0.name == url.lastPathComponent } }
        await listed(pane, at: root, names: ["closed", "regular.txt"])

        // The paths FSEvents reports: /private/var/…, not /var/….
        let real = SmokeFixtures.physicalPath(root)
        try fm.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/usr/bin"))
        try fm.createSymbolicLink(atPath: closed.appendingPathComponent("link").path, withDestinationPath: "/usr/bin")
        func refreshesOnLinksAndMissingItems() -> Bool {
            pane.refresher.isDisplaying(real + "/link") && pane.refresher.isDisplaying(real + "/missing.txt") && pane.refresher.isDisplaying(real + "/regular.txt")
        }
        check("a link and a deleted item count as changes of the folder that lists them", refreshesOnLinksAndMissingItems(), real)
        check("a link in a folder not on screen does not", !pane.refresher.isDisplaying(real + "/closed/link"))
        await expectEventually("a new link appears by itself", timeout: 8) { shows(link) }
        guard symlink("/nonexistent/target", dangling.path) == 0 else { fail("the dangling link is created") }
        await expectEventually("a new dangling link appears by itself", timeout: 8) { shows(dangling) }
        guard rename(link.path, moved.path) == 0 else { fail("the link is renamed") }
        await expectEventually("a renamed link follows by itself", timeout: 8) { shows(moved) && !shows(link) }
        guard unlink(regular.path) == 0 else { fail("the file is deleted") }
        await expectEventually("a deleted file disappears by itself", timeout: 8) { !shows(regular) }

        pane.startSearch(SearchRequest(rootURL: root, name: "nothing-matches"))
        check("a search notices links and deleted items under its root", pane.isSearching && refreshesOnLinksAndMissingItems())
        check("a search ignores changes outside its root", !pane.refresher.isDisplaying((real as NSString).deletingLastPathComponent + "/missing.txt"))
        pane.closeSearch()
    }

    @MainActor private static func failedListings(_ workspace: SmokeWorkspace) async throws {
        let file = try workspace.file("retained.txt", "original")
        let provider = Provider(root: workspace.root, items: [FileItem(url: file)!])
        let controller = workspace.openWindow(provider: provider, key: true)
        let pane = controller.browser
        await listed(pane, at: workspace.root, names: ["retained.txt"])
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
                check("columns has no stale root row", pane.columnView.rowCount(inColumn: 0) == 0)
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
    @MainActor private static func reloadKeepsSelection(_ workspace: SmokeWorkspace) async throws {
        let picked = try ["a.txt", "b.txt", "c.txt"].map { try workspace.file($0, $0) }
        let nested = try workspace.file("sub/notes.txt", "nested"), sub = nested.deletingLastPathComponent()
        try workspace.file("notes.txt", "top")
        let pane = workspace.openWindow(key: true).browser
        await listed(pane, at: workspace.root, names: ["a.txt", "b.txt", "c.txt", "notes.txt", "sub"])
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
