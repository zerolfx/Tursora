import AppKit
@testable import TursoraKit

/// The three date sort keys, the optional list columns and folder sizes:
/// the pure comparator and wording first, then the stored column set, then the
/// real list — header menu, Size column text, Size sorting and cancellation.
enum SortColumnSizesSmokeTests: SmokeSuite {
    static let name = "Sort columns and sizes"
    static let checkPrefix = "sort/columns/sizes: "

    @MainActor static func run() async throws {
        comparatorDates()
        sortKeyCatalog()
        itemCountWording()
        menus()
        groupBuckets()
        try await inOwnWorkspaces("sort-columns-sizes", arrangements, columnPersistence, folderMetrics, cancellation, longListing, changeDuringWalk,
                                  nestedFolderCounts, expandedTree, sorting, foldersInterleave, listColumns, sizeColumn,
                                  movedNameColumn, metricsKeepScroll)
    }

    // MARK: - Pure comparator

    /// `Arrangement.compareDates` is the whole rule for the three keys
    /// Finder added after Date Modified: equal dates fall back to the name,
    /// and an item with no date stays at the bottom in *both* directions.
    private static func comparatorDates() {
        let early = Date(timeIntervalSince1970: 1_000)
        let late = Date(timeIntervalSince1970: 2_000)
        func order(_ a: Date?, _ b: Date?, nameAscending: Bool = true, ascending: Bool = true) -> Bool {
            Arrangement.compareDates(a, b, nameAscending: nameAscending, ascending: ascending)
        }
        check("an earlier date leads when ascending", order(early, late))
        check("an earlier date follows when descending", !order(early, late, ascending: false))
        check("a later date leads when descending", order(late, early, ascending: false))
        check("equal dates fall back to the name", order(early, early) && !order(early, early, nameAscending: false))
        check("the name tie-break reverses with the sort direction",
              !order(early, early, ascending: false) && order(early, early, nameAscending: false, ascending: false))
        check("an item with no date never leads an item that has one",
              !order(nil, early) && !order(nil, early, ascending: false))
        check("an item with a date always leads one without",
              order(early, nil) && order(early, nil, ascending: false))
        check("two undated items fall back to the name in both directions",
              order(nil, nil) && !order(nil, nil, ascending: false)
              && !order(nil, nil, nameAscending: false) && order(nil, nil, nameAscending: false, ascending: false))
        check("the comparator is strict: nothing precedes itself under either rule",
              !(order(early, early) && order(early, early, nameAscending: false)))
    }

    /// The raw values are what `DirectoryViewProperties` stores and what the
    /// menus carry, so they must stay stable and match `GroupKey`'s spelling.
    private static func sortKeyCatalog() {
        for raw in ["dateCreated", "dateAdded", "dateLastOpened"] {
            check("\(raw) is a sort key", DirectoryModel.SortKey(rawValue: raw) != nil)
            check("\(raw) is spelled like the group key of the same name", GroupKey(rawValue: raw) != nil)
        }
        check("an unknown sort key is not invented", DirectoryModel.SortKey(rawValue: "dateBurned") == nil)
    }

    /// Finder's `I_ITEMS_V2` / `I_ITEMS_V1` wording.
    private static func itemCountWording() {
        check("an empty folder reads \"0 items\"", FolderSizes.itemCountText(0) == "0 items")
        check("one child reads \"1 item\"", FolderSizes.itemCountText(1) == "1 item")
        check("several children read \"N items\"", FolderSizes.itemCountText(7) == "7 items")
        check("a folder's calculated size uses the file byte formatter",
              FolderSizes.byteSizeText(5_000)
              == ByteCountFormatter.string(fromByteCount: 5_000, countStyle: .file))
    }

    /// What a listing shows and in what order, without a pane around it.
    @MainActor private static func arrangements(_ workspace: SmokeWorkspace) async throws {
        for (name, bytes) in [("a.txt", 9), ("m.txt", 1), (".hidden.txt", 5)] {
            try workspace.file(name, String(repeating: "x", count: bytes))
        }
        try workspace.folder("folder")
        let items = try LocalFileProvider().listDirectory(workspace.root)
        func names(_ arrangement: Arrangement, folderSize: Int64? = nil) -> [String] {
            items.filter(arrangement.includes)
                .sorted { arrangement.areInOrder($0, $1) { $0.isNavigable ? folderSize : $0.size } }.map(\.name)
        }
        check("folders lead under Name in either direction, without hidden items",
              names(.init()) == ["folder", "a.txt", "m.txt"] && names(.init(ascending: false)) == ["folder", "m.txt", "a.txt"])
        check("showing hidden items adds them to the same order",
              names(.init(showHidden: true)) == ["folder", ".hidden.txt", "a.txt", "m.txt"])
        check("a measured folder takes its place under Size, one nothing is known about stays below everything",
              names(.init(sortKey: .size), folderSize: 5) == ["m.txt", "folder", "a.txt"]
              && names(.init(sortKey: .size)) == ["folder", "m.txt", "a.txt"]
              && names(.init(sortKey: .size, ascending: false)) == ["a.txt", "m.txt", "folder"])

        let model = DirectoryModel(provider: LocalFileProvider())
        model.load(workspace.root)
        await waitUntil("the arranged folder is listed") { model.items.count == 3 }
        var changes = 0
        model.onChange = { changes += 1 }
        model.folderSizes.onUpdate = nil
        defer { model.onChange = nil; model.folderSizes.cancel() }
        model.arrangement = Arrangement()
        model.setSort(key: .name, ascending: true)
        check("setting the arrangement a listing already has does not redraw it", changes == 0)
        model.setSort(key: .size, ascending: false)
        check("a new key and direction arrive in one redraw", changes == 1 && model.items.first?.name == "a.txt")
        model.arrangement = .init(showHidden: true, groupKey: .kind)
        check("so does a whole new arrangement",
              changes == 2 && model.isGrouped && model.items.map(\.name) == ["folder", ".hidden.txt", "a.txt", "m.txt"])
        model.nameFilter = "m.txt"
        check("the filter hides items without changing the arrangement or the number it hides them from",
              model.items.map(\.name) == ["m.txt"] && model.unfilteredCount == 4 && model.arrangement == .init(showHidden: true, groupKey: .kind))
    }

    // MARK: - Menus

    @MainActor private static func viewSubmenu(_ title: String) -> NSMenu {
        guard let menu = NSApp.mainMenu?.item(withTitle: "View")?.submenu?.item(withTitle: title)?.submenu else {
            fail("the View menu carries \(title)")
        }
        return menu
    }

    /// Runs a menu item's own action, as choosing it does.
    @MainActor private static func choose(_ title: String, in menu: NSMenu) {
        let index = menu.indexOfItem(withTitle: title)
        guard index >= 0 else { fail("the menu offers \(title)", menu.items.map(\.title).joined(separator: " | ")) }
        menu.performActionForItem(at: index)
    }

    @MainActor private static func menus() {
        let sort = viewSubmenu("Sort By")
        let titles = sort.items.filter { $0.action == #selector(MainWindowController.sortBy(_:)) }.map(\.title)
        check("View ▸ Sort By offers Finder's seven keys",
              titles == ["Name", "Date Modified", "Date Created", "Date Last Opened", "Date Added", "Size", "Kind"],
              titles.joined(separator: ", "))
        for (title, raw) in [("Date Created", "dateCreated"), ("Date Last Opened", "dateLastOpened"),
                             ("Date Added", "dateAdded")] {
            check("Sort By ▸ \(title) carries \(raw)",
                  sort.item(withTitle: title)?.representedObject as? String == raw)
        }
        let settings = viewSubmenu("Folder View Settings")
        check("Folder View Settings carries Finder's \"Calculate all sizes\"",
              settings.items.contains { $0.title == "Calculate all sizes"
                  && $0.action == #selector(MainWindowController.toggleCalculateAllSizes(_:)) },
              settings.items.map(\.title).joined(separator: ", "))
        let columns = ListColumn.optional.map(\.title)
        check("the optional columns are Finder's, in Finder's Show Columns order",
              columns == ["Date Modified", "Date Created", "Date Last Opened", "Date Added", "Size", "Kind"],
              columns.joined(separator: ", "))
    }

    // MARK: - Stored columns

    @MainActor private static func columnPersistence(_ workspace: SmokeWorkspace) throws {
        var properties = DirectoryViewProperties()
        check("a folder starts with Finder's three default columns beside Name",
              properties.listColumns == ["dateModified", "kind", "size"], properties.listColumns.joined(separator: ", "))
        check("\"Calculate all sizes\" is off by default", !properties.calculateAllSizes)

        let store = workspace.viewProperties
        properties.listColumns = ["size", "dateAdded", "dateCreated"]
        properties.calculateAllSizes = true
        properties.sortKey = .dateLastOpened
        properties.ascending = false
        store.save(properties, forKey: "/fixture")
        try store.flush()

        let read = DirectoryViewPropertiesStore(fileURL: store.fileURL).properties(forKey: "/fixture")
        check("the visible column set survives a store round-trip",
              read.listColumns == ["dateAdded", "dateCreated", "size"], read.listColumns.joined(separator: ", "))
        check("\"Calculate all sizes\" survives a store round-trip", read.calculateAllSizes)
        check("a new sort key survives a store round-trip",
              read.sortKey == .dateLastOpened && !read.ascending, read.sortKey.rawValue)
        var reordered = properties
        reordered.listColumns = ["dateCreated", "size", "dateAdded"]
        store.save(reordered, forKey: "/fixture")
        check("a column set is stored the same however it was ordered",
              store.properties(forKey: "/fixture") == read,
              store.properties(forKey: "/fixture").listColumns.joined(separator: ", "))

        // A record written before columns were optional carries neither key.
        var object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(properties)) as? [String: Any] ?? [:]
        object.removeValue(forKey: "listColumns")
        object.removeValue(forKey: "calculateAllSizes")
        let legacy = try JSONDecoder().decode(
            DirectoryViewProperties.self, from: JSONSerialization.data(withJSONObject: object))
        check("a record written by the current version still loads",
              legacy.sortKey == .dateLastOpened && !legacy.ascending && legacy.viewMode == properties.viewMode)
        check("it falls back to the default columns and no size calculation",
              legacy.listColumns == DirectoryViewProperties.defaultListColumns && !legacy.calculateAllSizes,
              legacy.listColumns.joined(separator: ", "))

        object["listColumns"] = ["dateCreated", "tags", "dateCreated"]
        object["sortKey"] = "dateInvented"
        let tolerant = try JSONDecoder().decode(
            DirectoryViewProperties.self, from: JSONSerialization.data(withJSONObject: object))
        check("an unknown sort key falls back to Name", tolerant.sortKey == .name)
        check("a duplicated column is stored once", tolerant.listColumns == ["dateCreated", "tags"],
              tolerant.listColumns.joined(separator: ", "))
    }

    // MARK: - Fixtures

    @MainActor private struct SizeFixture {
        let root: URL
        let empty: URL
        let wide: URL
        let deep: URL
        /// Bytes the recursive walk must report for `wide` and `deep`.
        let wideBytes: Int64 = 6
        let deepBytes: Int64 = 5_000

        init(in workspace: SmokeWorkspace) throws {
            empty = try workspace.folder("sizes/Empty")
            wide = try workspace.folder("sizes/Wide")
            deep = try workspace.folder("sizes/Deep")
            root = try workspace.folder("sizes")
            for index in 1...4 { try workspace.file("sizes/Wide/a\(index).txt", "b") }
            try workspace.file("sizes/Wide/.hidden", "cc")
            let big = try workspace.file("sizes/Deep/inner/big.bin", String(repeating: "d", count: 5_000))
            // A symlink is counted as an entry but contributes no bytes.
            try FileManager.default.createSymbolicLink(at: wide.appendingPathComponent("link"), withDestinationURL: big)
            try workspace.file("sizes/zfile.bin", String(repeating: "e", count: 9_000))
        }
    }

    /// Access and creation times are set explicitly; `addedToDirectoryDate` is
    /// the kernel's and cannot be, so every expectation below is computed from
    /// the items the model actually listed.
    private static func setTimes(_ url: URL, created: Date, accessed: Date) throws {
        var times = [timeval(tv_sec: Int(accessed.timeIntervalSince1970), tv_usec: 0),
                     timeval(tv_sec: Int(accessed.timeIntervalSince1970), tv_usec: 0)]
        _ = utimes(url.path, &times)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
    }

    @MainActor private static func makeDateFolder(_ workspace: SmokeWorkspace) throws -> URL {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Creation and access order deliberately disagree with the name order.
        let plan: [(String, Bool, TimeInterval, TimeInterval)] = [
            ("Alpha", true, 3_000, 1_000),
            ("Beta", true, 1_000, 3_000),
            ("delta.txt", false, 4_000, 1_000),
            ("epsilon.txt", false, 1_000, 3_000),
            ("gamma.txt", false, 2_000, 4_000),
        ]
        for (name, isDirectory, created, accessed) in plan {
            let url = try isDirectory ? workspace.folder("dates/" + name) : workspace.file("dates/" + name, "contents")
            try setTimes(url, created: base.addingTimeInterval(created),
                         accessed: base.addingTimeInterval(accessed))
        }
        return try workspace.folder("dates")
    }

    // MARK: - The calculator on its own

    @MainActor private static func folderMetrics(_ workspace: SmokeWorkspace) async throws {
        let fixture = try SizeFixture(in: workspace)
        guard let empty = FileItem(url: fixture.empty), let wide = FileItem(url: fixture.wide),
              let deep = FileItem(url: fixture.deep) else { fail("the size fixture lists") }

        let counts = FolderSizes()
        var updates = 0
        counts.onUpdate = { updates += 1 }
        counts.request([empty, wide, deep], allowsRecursiveSizes: true)
        await expectEventually("item counts arrive for every folder", detail: {
            "empty=\(String(describing: counts.metrics(for: empty)))"
        }) {
            counts.metrics(for: empty)?.itemCount != nil && counts.metrics(for: wide)?.itemCount != nil
                && counts.metrics(for: deep)?.itemCount != nil
        }
        check("an empty folder counts nothing", counts.metrics(for: empty)?.itemCount == 0)
        check("a count skips dotfiles and includes symlinks",
              counts.metrics(for: wide)?.itemCount == 5, "\(counts.metrics(for: wide)?.itemCount ?? -1)")
        check("a folder holding one subfolder counts one item", counts.metrics(for: deep)?.itemCount == 1)
        check("counts arrive without calculating sizes",
              counts.metrics(for: wide)?.byteSize == nil && counts.metrics(for: deep)?.byteSize == nil)
        check("the Size column shows the count while sizes are off",
              counts.displaySize(for: wide) == "5 items" && counts.displaySize(for: deep) == "1 item"
              && counts.displaySize(for: empty) == "0 items")
        check("counts alone order a Size sort", counts.sortValue(for: empty) == 0
              && counts.sortValue(for: deep) == 1 && counts.sortValue(for: wide) == 5)
        // Metrics land before their coalesced notification runs on main.
        // Wait for the callback itself so ready values cannot race this check.
        await expectEventually("the calculator reported its results at least once", detail: {
            "\(updates) updates after all folder counts arrived"
        }) {
            updates > 0
        }

        // Turning the option on measures the same folders recursively.
        counts.calculatesAllSizes = true
        await expectEventually("recursive sizes arrive once \"Calculate all sizes\" is on", detail: {
            "wide=\(String(describing: counts.metrics(for: wide)?.byteSize)), "
            + "deep=\(String(describing: counts.metrics(for: deep)?.byteSize))"
        }) {
            counts.metrics(for: wide)?.byteSize != nil && counts.metrics(for: deep)?.byteSize != nil
                && counts.metrics(for: empty)?.byteSize != nil
        }
        check("the walk skips symlinks and counts hidden bytes",
              counts.metrics(for: wide)?.byteSize == fixture.wideBytes,
              "\(counts.metrics(for: wide)?.byteSize ?? -1)")
        check("the walk descends into subfolders",
              counts.metrics(for: deep)?.byteSize == fixture.deepBytes,
              "\(counts.metrics(for: deep)?.byteSize ?? -1)")
        check("an empty folder measures zero bytes", counts.metrics(for: empty)?.byteSize == 0)
        check("the Size column switches to the calculated size",
              counts.displaySize(for: deep) == FolderSizes.byteSizeText(fixture.deepBytes),
              counts.displaySize(for: deep))
        check("a Size sort now compares bytes, not counts",
              counts.sortValue(for: wide) == fixture.wideBytes && counts.sortValue(for: deep) == fixture.deepBytes)
        check("a file keeps its own size in both modes",
              counts.displaySize(for: FileItem(url: fixture.root.appendingPathComponent("zfile.bin"))!)
              == ByteCountFormatter.string(fromByteCount: 9_000, countStyle: .file))

        // ZIP listings and search results get counts only.
        let listing = FolderSizes()
        listing.calculatesAllSizes = true
        listing.allowsRecursiveSizes = false
        listing.request([deep], allowsRecursiveSizes: true)
        await expectEventually("a refused listing still counts its folders") {
            listing.metrics(for: deep)?.itemCount == 1
        }
        check("a ZIP listing never walks a folder recursively", listing.metrics(for: deep)?.byteSize == nil)
        check("it still shows Finder's item count", listing.displaySize(for: deep) == "1 item")

        let results = FolderSizes()
        results.calculatesAllSizes = true
        results.request([deep], allowsRecursiveSizes: false)
        await expectEventually("search results count their folders") {
            results.metrics(for: deep)?.itemCount == 1
        }
        check("search results never walk a folder recursively", results.metrics(for: deep)?.byteSize == nil)
    }

    /// Navigating away must stop the walk, and the result it was about to
    /// deliver must never land in the directory the user moved to.
    @MainActor private static func cancellation(_ workspace: SmokeWorkspace) async throws {
        let fixture = try SizeFixture(in: workspace)
        guard let deep = FileItem(url: fixture.deep), let wide = FileItem(url: fixture.wide) else {
            fail("the size fixture lists for cancellation")
        }
        let sizes = FolderSizes()
        sizes.calculatesAllSizes = true
        // The option's own "redraw the column" notification is not a result;
        // let it land before counting what the cancelled walk delivers.
        await drainMainQueue()
        var updates = 0
        sizes.onUpdate = { updates += 1 }
        sizes.request([deep], allowsRecursiveSizes: true)
        sizes.cancel()
        // Long enough for the worker to finish the small fixture and try to
        // deliver; the generation check is what must drop it.
        try await Task.sleep(nanoseconds: 400_000_000)
        await drainMainQueue()
        check("a cancelled walk delivers no metrics", sizes.metrics(for: deep) == nil)
        check("a cancelled walk reports no update", updates == 0, "\(updates) updates")

        sizes.request([wide], allowsRecursiveSizes: true)
        await expectEventually("the next directory's folders still get measured") {
            sizes.metrics(for: wide)?.byteSize == fixture.wideBytes
        }
        check("the cancelled folder never arrives late in the new listing", sizes.metrics(for: deep) == nil)
    }

    /// The cache limit is about folders left behind. Dropping the ones on
    /// screen left them at "--", and under a Size sort asked for them again
    /// without end.
    @MainActor private static func longListing(_ workspace: SmokeWorkspace) async throws {
        let count = 45
        let roots = try ["long-a", "long-b"].map { name in
            for index in 0..<count { try workspace.folder("\(name)/folder-\(index)") }
            return try workspace.folder(name)
        }
        for key: DirectoryModel.SortKey in [.name, .size] {
            let model = DirectoryModel(provider: LocalFileProvider())
            model.folderSizes.cacheLimit = 20
            model.setSort(key: key, ascending: true)
            var changes = 0
            model.onChange = { changes += 1 }
            func missing(_ items: [FileItem]) -> Int { items.filter { model.folderSizes.metrics(for: $0)?.itemCount == nil }.count }
            model.load(roots[0])
            await expectEventually("\(key.rawValue) sort: a listing longer than the cache limit is counted in full", timeout: 6, detail: {
                "\(missing(model.items)) of \(model.items.count) missing after \(changes) changes"
            }) { model.items.count == count && missing(model.items) == 0 }
            await drainMainQueue()
            await drainMainQueue()
            let settled = changes
            try await Task.sleep(nanoseconds: 300_000_000)
            check("\(key.rawValue) sort: a counted listing stops refreshing",
                  changes == settled && missing(model.items) == 0,
                  "\(changes - settled) more changes, \(missing(model.items)) missing")

            let left = model.items
            model.load(roots[1])
            await expectEventually("\(key.rawValue) sort: the next folder is counted in full too", timeout: 6) {
                model.items.first?.url.deletingLastPathComponent().lastPathComponent == "long-b" && missing(model.items) == 0
            }
            check("\(key.rawValue) sort: folders no longer listed are what the limit drops", missing(left) > 0)
            model.onChange = nil
            model.folderSizes.cancel()
        }
    }

    /// A change reported while a folder is being walked must not be lost: the
    /// walk may already have passed the place that changed, and nothing else
    /// alters the folder's cache key.
    @MainActor private static func changeDuringWalk(_ workspace: SmokeWorkspace) async throws {
        let outer = try workspace.folder("walked"), nested = try workspace.folder("walked/a/b")
        try workspace.file("walked/a/b/first.bin", String(repeating: "f", count: 100))
        guard let item = FileItem(url: outer) else { fail("the walked fixture lists") }
        let sizes = FolderSizes()
        sizes.calculatesAllSizes = true
        var shown: [Int64] = []
        sizes.onUpdate = { if let bytes = sizes.metrics(for: item)?.byteSize { shown.append(bytes) } }
        sizes.request([item], allowsRecursiveSizes: true)
        // The walk is over, and its result is queued behind this block.
        sizes.queue.sync {}
        try workspace.file("walked/a/b/second.bin", String(repeating: "g", count: 900))
        sizes.invalidate([nested])
        await expectEventually("a change during the walk is measured again", timeout: 5, detail: {
            "\(sizes.metrics(for: item)?.byteSize ?? -1) bytes"
        }) { sizes.metrics(for: item)?.byteSize == 1_000 }
        await drainMainQueue()
        check("the total from before the change is never shown", shown == [1_000], "\(shown)")
    }

    /// Folders inside an expanded folder are listed after the root's folders
    /// were counted, and need asking for by themselves. The list is driven
    /// without a pane, whose watcher would refresh it a second time.
    @MainActor private static func nestedFolderCounts(_ workspace: SmokeWorkspace) async throws {
        let inner = try workspace.folder("outer/inner")
        for name in ["one", "two"] { try workspace.file("outer/inner/" + name) }
        let model = DirectoryModel(provider: LocalFileProvider())
        let list = FileListViewController(model: model)
        _ = list.view
        model.onChange = { [weak list] in list?.reloadData() }
        defer { model.onChange = nil; model.folderSizes.cancel() }
        func text(_ url: URL) -> String { model.node(for: url).map { model.folderSizes.displaySize(for: $0.item) } ?? "not listed" }
        model.load(workspace.root)
        await waitUntil("nested count fixture listed") { model.items.count == 1 }
        list.expand(model.nodes[0])
        await expectEventually("a folder inside an expanded folder shows its item count", timeout: 5,
                               detail: { text(inner) }) { text(inner) == "2 items" }

        // Both changes give the folder a new row or a new date: a new key.
        let later = try workspace.folder("outer/later")
        try workspace.file("outer/inner/three")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: inner.path)
        model.reload()
        await expectEventually("one refresh counts a nested folder that appeared and one that changed", timeout: 5,
                               detail: { "later \(text(later)), inner \(text(inner))" }) {
            text(later) == "0 items" && text(inner) == "3 items"
        }
    }

    /// Option-click opens a whole tree inside one event, and opening its top
    /// folder again reopens all of it. The work has to grow with the tree, not
    /// with its square, so this counts requests and comparisons.
    @MainActor private static func expandedTree(_ workspace: SmokeWorkspace) async throws {
        let groups = 20, leaves = 14, folders = 1 + groups * (1 + leaves)
        for group in 0..<groups {
            for leaf in 0..<leaves { try workspace.file("top/group-\(group)/leaf-\(leaf)/file") }
        }
        let model = DirectoryModel(provider: LocalFileProvider())
        let list = FileListViewController(model: model)
        _ = list.view
        model.onChange = { [weak list] in list?.reloadData() }
        defer { model.onChange = nil; model.folderSizes.cancel() }
        /// Item counts of every folder listed, by its own and its parent's name.
        func counts(_ nodes: [FileNode]) -> [String: Int?] {
            nodes.filter(\.item.isNavigable).reduce(into: [:]) { out, node in
                out[node.url.pathComponents.suffix(2).joined(separator: "/")] = model.folderSizes.metrics(for: node.item)?.itemCount
                out.merge(counts(node.children)) { first, _ in first }
            }
        }
        func uncounted() -> Int { counts(model.nodes).values.filter { $0 == nil }.count }
        model.load(workspace.root)
        await waitUntil("the tree fixture is listed and counted") { model.nodes.count == 1 && uncounted() == 0 }

        var before = model.folderSizes.requestCount
        list.tableView.expandItem(model.nodes[0], expandChildren: true)
        await waitUntil("every folder of the opened tree is counted", detail: { "\(uncounted()) left" }) {
            list.expandedFolderURLs.count == folders && counts(model.nodes).count == folders && uncounted() == 0
        }
        await drainMainQueue()
        check("opening a tree asks for its item counts once",
              model.folderSizes.requestCount == before + 1, "\(model.folderSizes.requestCount - before) requests, \(folders) folders")

        let rows = list.tableView.numberOfRows
        let steps = model.lookupSteps
        list.reloadData()
        check("a reload finds the open folders in one pass over the rows",
              model.lookupSteps - steps <= rows, "\(model.lookupSteps - steps) comparisons, \(rows) rows")
        check("and keeps them open", list.tableView.numberOfRows == rows && list.expandedFolderURLs.count == folders,
              "\(list.tableView.numberOfRows) of \(rows) rows")

        list.collapse(model.nodes[0])
        check("closing the top folder closes the tree", list.tableView.numberOfRows == 1)
        for name in ["one", "two"] { try workspace.file("top/group-\(groups - 1)/late/\(name)") }
        before = model.folderSizes.requestCount
        list.expand(model.nodes[0])
        check("opening it again opens what was open inside", list.isExpanded(model.nodes[0].children[0]))
        await waitUntil("the folder that appeared in the last subfolder is counted", detail: { "\(uncounted()) left" }) {
            counts(model.nodes)["group-\(groups - 1)/late"] == 2 && uncounted() == 0
        }
        await drainMainQueue()
        check("opening it again asks once too",
              model.folderSizes.requestCount == before + 1, "\(model.folderSizes.requestCount - before) requests")
    }

    // MARK: - Sorting in both views

    /// Reported as a bug: with Date Modified selected, folders stayed in a block
    /// at the top instead of being ordered with the files. Finder keeps folders on
    /// top only "In windows when sorting by name" (PreferencesWindow.nib), so a
    /// folder modified between two files must land between them. The fixture is
    /// built so that a folders-first comparator cannot produce the right answer.
    @MainActor private static func foldersInterleave(_ workspace: SmokeWorkspace) async throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Names deliberately disagree with the dates, so a name sort cannot pass by luck.
        let plan: [(String, Bool, TimeInterval)] = [
            ("zulu.txt", false, 0),          // oldest
            ("middle", true, 100),           // a folder between the two files
            ("alpha.txt", false, 200),       // newest
        ]
        for (name, isDirectory, offset) in plan {
            let url = try isDirectory ? workspace.folder(name) : workspace.file(name, "text")
            try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(offset)], ofItemAtPath: url.path)
        }
        let browser = workspace.openWindow(key: true).browser
        await listed(browser, at: workspace.root)
        for mode: ViewMode in [.details, .icons] {
            browser.setViewMode(mode)
            browser.setSort(key: .dateModified, ascending: true)
            await drainMainQueue()
            check("\(mode): a folder modified between two files sorts between them",
                  browser.model.items.map(\.name) == ["zulu.txt", "middle", "alpha.txt"],
                  browser.model.items.map(\.name).joined(separator: ", "))
            browser.setSort(key: .dateModified, ascending: false)
            await drainMainQueue()
            check("\(mode): reversing the date order reverses the folder with it",
                  browser.model.items.map(\.name) == ["alpha.txt", "middle", "zulu.txt"],
                  browser.model.items.map(\.name).joined(separator: ", "))
            browser.setSort(key: .name, ascending: true)
            await drainMainQueue()
            check("\(mode): the folder still leads when sorting by name",
                  browser.model.items.map(\.name) == ["middle", "alpha.txt", "zulu.txt"],
                  browser.model.items.map(\.name).joined(separator: ", "))
        }
    }

    @MainActor private static func sorting(_ workspace: SmokeWorkspace) async throws {
        let root = try makeDateFolder(workspace)
        let wc = workspace.openWindow(at: root, key: true)
        let browser = wc.browser
        await listed(browser, at: root)
        check("the date fixture listed every entry", browser.model.items.count == 5,
              browser.model.items.map(\.name).joined(separator: ", "))

        // Every view shares this model comparator; cover its permutations once.
        for (key, date) in dateKeys {
            for ascending in [true, false] {
                browser.setSort(key: key, ascending: ascending)
                let shown = browser.model.items
                let expected = expectedOrder(browser.model.allNodes.map(\.item), date: date, ascending: ascending)
                check("\(key.rawValue)/\(ascending ? "ascending" : "descending"): the listing follows the key",
                      shown.map(\.name) == expected.map(\.name),
                      "got \(shown.map(\.name)) want \(expected.map(\.name))")
            }
        }

        // The integration check reads native rows/cells, not the shared model.
        // Reverse the sort while each view is active to exercise its reload path.
        let expectedNames = expectedOrder(browser.model.allNodes.map(\.item), date: \.creationDate,
                                          ascending: true).map(\.displayName)
        for mode in ViewMode.allCases {
            browser.setViewMode(mode)
            browser.setSort(key: .dateCreated, ascending: false)
            await drainMainQueue()
            browser.setSort(key: .dateCreated, ascending: true)
            await expectEventually("\(mode): native file rows follow the changed date order", detail: {
                "got \(displayedNames(in: browser)) want \(expectedNames)"
            }) {
                wc.window?.contentView?.layoutSubtreeIfNeeded()
                return displayedNames(in: browser) == expectedNames
            }
        }

        browser.setViewMode(.details)
        browser.setSort(key: .dateCreated, ascending: true)
        await drainMainQueue()
        check("the fixture's creation dates really were set apart",
              Set(browser.model.items.map { $0.creationDate?.timeIntervalSince1970 ?? 0 }).count >= 3,
              browser.model.items.map { "\($0.name)=\($0.creationDate?.description ?? "nil")" }.joined(separator: ", "))
        check("Date Created is not the same order as Name",
              browser.model.items.map(\.name) != browser.model.items.map(\.name).sorted(),
              browser.model.items.map(\.name).joined(separator: ", "))
        check("the header indicator follows the model's key",
              browser.fileList.tableView.sortDescriptors.first?.key == "dateCreated")

        // The header itself drives the same change, as a real click would.
        guard let column = browser.fileList.tableView.tableColumn(
            withIdentifier: ListColumn.dateAdded.id) else {
            fail("the Date Added column exists")
        }
        browser.fileList.tableView.sortDescriptors = [NSSortDescriptor(key: column.identifier.rawValue, ascending: false)]
        await drainMainQueue()
        check("clicking a date header re-sorts the model",
              browser.model.sortKey == .dateAdded && !browser.model.ascending,
              "\(browser.model.sortKey.rawValue) ascending=\(browser.model.ascending)")

        // The context menu offers the same keys and dispatches through the pane.
        let menu = browser.buildContextMenu(for: [])
        guard let sort = menu.item(withTitle: "Sort By")?.submenu else { fail("the context menu carries Sort By") }
        let titles = sort.items.filter { $0.action != nil && $0.title != "Ascending" }.map(\.title)
        check("the context menu offers the same seven keys",
              titles == ["Name", "Date Modified", "Date Created", "Date Last Opened", "Date Added", "Size", "Kind"],
              titles.joined(separator: ", "))
        choose("Date Last Opened", in: sort)
        await drainMainQueue()
        check("the context menu's Date Last Opened reaches the model",
              browser.model.sortKey == .dateLastOpened, browser.model.sortKey.rawValue)

        // The window menu's own Sort By command, through its real validation.
        let windowSort = viewSubmenu("Sort By")
        guard let created = windowSort.item(withTitle: "Date Created"), let action = created.action else {
            fail("View ▸ Sort By ▸ Date Created exists")
        }
        let validated = windowSort.items
            .filter { $0.action == #selector(MainWindowController.sortBy(_:)) }
            .allSatisfy { wc.validateMenuItem($0) }
        check("View ▸ Sort By checks the model's current key and nothing else",
              validated && windowSort.item(withTitle: "Date Last Opened")?.state == .on
              && windowSort.item(withTitle: "Name")?.state == .off,
              windowSort.items.filter { $0.state == .on }.map(\.title).joined(separator: ", "))
        check("View ▸ Sort By ▸ Date Created dispatches to the window",
              NSApp.sendAction(action, to: wc, from: created))
        await drainMainQueue()
        check("it changes the model's key", browser.model.sortKey == .dateCreated)
    }

    /// The three keys this suite adds, with the field each one reads.
    private static let dateKeys: [(DirectoryModel.SortKey, KeyPath<FileItem, Date?>)] = [
        (.dateCreated, \FileItem.creationDate),
        (.dateAdded, \FileItem.addedDate),
        (.dateLastOpened, \FileItem.accessDate),
    ]

    /// The order the model should produce under a date key: folders take part in
    /// the sort like files (D76), undated items last, the name as the tie-break.
    private static func expectedOrder(_ items: [FileItem], date: KeyPath<FileItem, Date?>,
                                      ascending: Bool) -> [FileItem] {
        items.sorted { a, b in
            let nameOrder = a.name.localizedStandardCompare(b.name)
            let nameAscending = nameOrder == .orderedSame
                ? a.url.path.compare(b.url.path) == .orderedAscending : nameOrder == .orderedAscending
            return Arrangement.compareDates(a[keyPath: date], b[keyPath: date],
                                            nameAscending: nameAscending, ascending: ascending)
        }
    }

    // MARK: - The header menu and the stored column set

    @MainActor private static func listColumns(_ workspace: SmokeWorkspace) async throws {
        let root = try makeDateFolder(workspace), store = workspace.viewProperties
        let browser = workspace.openWindow(at: root, key: true).browser
        await listed(browser, at: root)
        let list = browser.fileList

        func isHidden(_ column: ListColumn) -> Bool {
            list.tableView.tableColumn(withIdentifier: column.id)?.isHidden ?? true
        }
        check("the list still has a header to right-click", list.tableView.headerView != nil)
        check("the header's menu is its own, not the file context menu",
              list.tableView.headerView?.menu is ListHeaderMenu && list.tableView.headerView?.menu !== list.tableView.menu)
        check("Name, Date Modified, Size and Kind start visible",
              !isHidden(.name) && !isHidden(.dateModified) && !isHidden(.size) && !isHidden(.kind))
        check("the three new date columns start hidden",
              isHidden(.dateCreated) && isHidden(.dateAdded) && isHidden(.dateLastOpened))
        check("Location stays hidden outside search results", isHidden(.location))

        let menu = list.headerView.menu as! ListHeaderMenu
        menu.menuNeedsUpdate(menu)
        check("the header menu lists every optional column plus the size option",
              menu.items.map(\.title) == ["Date Modified", "Date Created", "Date Last Opened", "Date Added",
                                          "Size", "Kind", "", "Calculate all sizes"],
              menu.items.map(\.title).joined(separator: " | "))
        check("Name and Location are never offered",
              !menu.items.contains { $0.title == "Name" || $0.title == "Location" })
        check("a shown column is checked and a hidden one is not",
              menu.item(withTitle: "Size")?.state == .on && menu.item(withTitle: "Date Created")?.state == .off)

        choose("Date Created", in: menu)
        check("choosing Date Created shows the column",
              !isHidden(.dateCreated) && list.visibleColumns.contains(.dateCreated))
        menu.menuNeedsUpdate(menu)
        check("reopening the menu shows its checkmark",
              menu.item(withTitle: "Date Created")?.state == .on)

        choose("Kind", in: menu)
        check("choosing a shown column hides it",
              isHidden(.kind) && !list.visibleColumns.contains(.kind))
        menu.menuNeedsUpdate(menu)
        check("its checkmark clears", menu.item(withTitle: "Kind")?.state == .off)

        func remembered() -> [String] { store.properties(forKey: DirectoryViewPropertiesStore.directoryKey(for: root)).listColumns }
        await expectEventually("the column set is remembered for this folder", detail: { remembered().joined(separator: ", ") }) {
            remembered() == ["dateCreated", "dateModified", "size"]
        }

        // Navigating away and back restores it; a sibling keeps the default.
        browser.navigate(to: workspace.root)
        await listed(browser, at: workspace.root)
        check("a folder with no record keeps the default columns",
              isHidden(.dateCreated) && !isHidden(.kind),
              list.visibleColumns.map(\.rawValue).sorted().joined(separator: ", "))
        browser.navigate(to: root)
        await listed(browser, at: root)
        check("returning restores the remembered columns",
              !isHidden(.dateCreated) && isHidden(.kind),
              list.visibleColumns.map(\.rawValue).sorted().joined(separator: ", "))

        browser.viewSettings.change { $0.listColumns = ["size", "tags"] }
        check("a stored set with an unknown identifier is ignored, not obeyed",
              list.visibleColumns == [.size], list.visibleColumns.map(\.rawValue).sorted().joined(separator: ", "))
        check("and kept for the version that knows it", remembered() == ["size", "tags"], "\(remembered())")
        browser.viewSettings.setColumn(.name, visible: false)
        check("the Name column can never be hidden", !isHidden(.name))

        // "Use Current Settings as Default" carries the columns to new folders.
        browser.viewSettings.change { $0.listColumns = ["dateAdded", "size"] }
        browser.viewSettings.useAsDefault()
        check("the default view now carries the column set",
              store.defaultProperties.listColumns == ["dateAdded", "size"],
              store.defaultProperties.listColumns.joined(separator: ", "))
        browser.viewSettings.resetToDefault()
        await drainMainQueue()
        check("restoring this folder to the default applies them",
              !isHidden(.dateAdded) && isHidden(.dateCreated) && isHidden(.kind),
              list.visibleColumns.map(\.rawValue).sorted().joined(separator: ", "))
    }

    // MARK: - The Size column in the real list

    @MainActor private static func sizeColumn(_ workspace: SmokeWorkspace) async throws {
        let sizes = try SizeFixture(in: workspace), dates = try makeDateFolder(workspace), store = workspace.viewProperties
        let wc = workspace.openWindow(at: sizes.root, key: true)
        let browser = wc.browser, list = browser.fileList
        await listed(browser, at: sizes.root)

        func remembered() -> DirectoryViewProperties {
            store.properties(forKey: DirectoryViewPropertiesStore.directoryKey(for: sizes.root))
        }
        func sizeText(_ name: String) -> String? {
            let column = list.tableView.column(withIdentifier: ListColumn.size.id)
            guard column >= 0 else { return nil }
            for row in 0..<list.tableView.numberOfRows
            where (list.tableView.item(atRow: row) as? FileNode)?.item.name == name {
                return (list.tableView.view(atColumn: column, row: row, makeIfNecessary: true)
                    as? NSTableCellView)?.textField?.stringValue
            }
            return nil
        }

        await expectEventually("folders show Finder's item count instead of \"--\"", detail: {
            "Empty=\(sizeText("Empty") ?? "nil") Wide=\(sizeText("Wide") ?? "nil") Deep=\(sizeText("Deep") ?? "nil")"
        }) {
            sizeText("Empty") == "0 items" && sizeText("Wide") == "5 items" && sizeText("Deep") == "1 item"
        }
        check("a file still shows its byte size",
              sizeText("zfile.bin") == ByteCountFormatter.string(fromByteCount: 9_000, countStyle: .file),
              sizeText("zfile.bin") ?? "nil")

        browser.setSort(key: .size, ascending: true)
        await drainMainQueue()
        check("sorting by Size orders folders by their item count",
              browser.model.items.map(\.name) == ["Empty", "Deep", "Wide", "zfile.bin"],
              browser.model.items.map(\.name).joined(separator: ", "))

        // "Calculate all sizes" from the header menu, the way a user reaches it.
        let menu = list.headerView.menu as! ListHeaderMenu
        menu.menuNeedsUpdate(menu)
        let option = menu.item(withTitle: "Calculate all sizes")
        check("it is off and available in an ordinary folder",
              option?.state == .off && option?.isEnabled == true && browser.viewSettings.canCalculateAllSizes)
        choose("Calculate all sizes", in: menu)
        menu.menuNeedsUpdate(menu)
        check("choosing it turns the option on",
              browser.model.folderSizes.calculatesAllSizes
              && menu.item(withTitle: "Calculate all sizes")?.state == .on)

        await expectEventually("recursive sizes replace the counts as they arrive", detail: {
            "Wide=\(sizeText("Wide") ?? "nil") Deep=\(sizeText("Deep") ?? "nil")"
        }) {
            sizeText("Wide") == FolderSizes.byteSizeText(sizes.wideBytes)
                && sizeText("Deep") == FolderSizes.byteSizeText(sizes.deepBytes)
                && sizeText("Empty") == FolderSizes.byteSizeText(0)
        }
        await expectEventually("the Size sort reorders itself once the sizes are known", detail: {
            browser.model.items.map(\.name).joined(separator: ", ")
        }) {
            browser.model.items.map(\.name) == ["Empty", "Wide", "Deep", "zfile.bin"]
        }
        check("the option is remembered for this folder",
              remembered().calculateAllSizes)

        // The View menu shows and toggles the same state.
        guard let item = viewSubmenu("Folder View Settings").item(withTitle: "Calculate all sizes"), let action = item.action else {
            fail("View ▸ Folder View Settings ▸ Calculate all sizes exists")
        }
        check("the menu item reports the folder's current state",
              wc.validateMenuItem(item) && item.state == .on)
        check("the menu item dispatches to the window", NSApp.sendAction(action, to: wc, from: item))
        await drainMainQueue()
        check("turning it off returns the Size column to item counts",
              !browser.model.folderSizes.calculatesAllSizes && sizeText("Deep") == "1 item",
              sizeText("Deep") ?? "nil")
        await expectEventually("and the Size sort returns to count order", detail: {
            browser.model.items.map(\.name).joined(separator: ", ")
        }) {
            browser.model.items.map(\.name) == ["Empty", "Deep", "Wide", "zfile.bin"]
        }

        // Navigating away mid-calculation must not deliver into the new folder.
        menu.menuNeedsUpdate(menu)
        choose("Calculate all sizes", in: menu)
        check("the option is on again before navigating away",
              browser.model.folderSizes.calculatesAllSizes)
        browser.navigate(to: dates)
        await listed(browser, at: dates)
        await drainMainQueue()
        check("the new listing survives the cancelled walk",
              browser.model.items.count == 5 && browser.currentURL?.standardizedFileURL == dates.standardizedFileURL,
              browser.model.items.map(\.name).joined(separator: ", "))
        check("the new folder starts from its own settings, not the previous one's",
              !browser.model.folderSizes.calculatesAllSizes)
        await expectEventually("its own folders are counted instead", detail: {
            "Alpha=\(sizeText("Alpha") ?? "nil") Beta=\(sizeText("Beta") ?? "nil")"
        }) {
            sizeText("Alpha") == "0 items" && sizeText("Beta") == "0 items"
        }
        check("no row from the previous folder is left behind",
              sizeText("Wide") == nil && sizeText("Deep") == nil)

        // A split pane and a second tab keep their own column and size state.
        let right = wc.tabs.currentPage.split(with: sizes.root)
        await listed(right, at: sizes.root)
        check("the other pane restored its own remembered size option",
              right.model.folderSizes.calculatesAllSizes
              && right !== browser, "\(right.model.folderSizes.calculatesAllSizes)")
        right.viewSettings.change { $0.listColumns = ["dateLastOpened", "size"] }
        check("each pane keeps its own column set",
              right.fileList.visibleColumns == [.dateLastOpened, .size]
              && !browser.fileList.visibleColumns.contains(.dateLastOpened),
              browser.fileList.visibleColumns.map(\.rawValue).sorted().joined(separator: ", "))
        check("the split pane's final column set is saved before teardown",
              remembered().listColumns == ["dateLastOpened", "size"])
    }

    // MARK: - Columns the user has reordered

    /// Dragging a header moves Name away from the first place; renaming must
    /// follow the column, not the place.
    @MainActor private static func movedNameColumn(_ workspace: SmokeWorkspace) async throws {
        let manager = FileManager.default
        let file = try workspace.file("a.txt", "a"), renamed = workspace.root.appendingPathComponent("renamed.txt")
        let wc = workspace.openWindow(size: NSSize(width: 1300, height: 640), key: true)
        await listed(wc.browser, at: workspace.root)
        let list = wc.browser.fileList, table = list.tableView
        table.moveColumn(0, toColumn: 2)
        let name = table.column(withIdentifier: ListColumn.name.id)
        check("the Name column has moved", name == 2, "\(name)")
        guard let window = wc.window, table.numberOfRows == 1,
              let cell = table.view(atColumn: name, row: 0, makeIfNecessary: true) as? NSTableCellView,
              let first = table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField, let firstField = first.textField else { fail("the moved row has cells") }
        await waitUntil("the cells follow their columns") {
            table.rect(ofColumn: name).contains(table.convert(cell.bounds, from: cell))
                && table.rect(ofColumn: 0).contains(table.convert(first.bounds, from: first))
        }

        table.selectRowIndexes([0], byExtendingSelection: false)
        func startsRename(on field: NSTextField, in cell: NSView) -> Bool {
            let point = table.convert(NSPoint(x: field.frame.minX + 8, y: field.frame.midY), from: cell)
            guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: table.convert(point, to: nil), modifierFlags: [],
                                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
            return table.renameCandidate(row: 0, point: point, event: event)
        }
        check("a click on the moved name can start a rename", startsRename(on: field, in: cell))
        check("a click on the column now in front cannot", !startsRename(on: firstField, in: first))
        check("Quick Look zooms from the moved name",
              list.frameOnScreen(for: file) == window.convertToScreen(table.convert(table.frameOfCell(atColumn: name, row: 0), to: nil)),
              "\(list.frameOnScreen(for: file))")

        list.beginRename(item: wc.browser.model.items[0])
        check("the editor opens in the moved Name cell",
              list.isRenaming && field.currentEditor() != nil && firstField.currentEditor() == nil,
              "renaming \(list.isRenaming), first column edited \(firstField.currentEditor() != nil)")
        (window.firstResponder as? NSTextView)?.string = renamed.lastPathComponent
        list.endRename(commit: true)
        check("the typed name reaches the disk",
              manager.fileExists(atPath: renamed.path) && !manager.fileExists(atPath: file.path) && !list.isRenaming)
        list.endRename(commit: false)
    }

    // MARK: - Group headings

    /// The heading and place of extreme sizes, and of years in a calendar
    /// whose numbering starts again with every era.
    private static func groupBuckets() {
        var calendar = Calendar(identifier: .japanese)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo") ?? .current
        let parser = ISO8601DateFormatter()
        func date(_ day: String) -> Date { parser.date(from: day + "T03:00:00Z") ?? .distantPast }
        let now = date("2026-12-22")
        func bucket(_ day: String) -> (title: String, order: Int) { Grouping.dateBucket(date(day), now: now, calendar: calendar) }
        // Heisei 8 and Reiwa 8, then Heisei 7 and Reiwa 7, share a number.
        let years = ["2025-05-01", "2019-08-01", "2018-05-01", "1996-05-01", "1995-05-01"].map(bucket)
        check("a year of an earlier era is not this year",
              bucket("2026-05-01").order < 1_000 && years.allSatisfy { $0.order >= 1_000 }, "\(years)")
        check("years stay newest first across an era",
              zip(years, years.dropFirst()).allSatisfy { $0.order < $1.order }, "\(years.map(\.order))")
        check("years of two eras with one number keep separate groups", Set(years.map(\.title)).count == years.count,
              "\(years.map(\.title))")
        check("a year of the current era reads as its number", years[0].title == "7", years[0].title)
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let plain = Grouping.dateBucket(date("1996-05-01"), now: now, calendar: gregorian)
        check("a Gregorian year keeps its number and place", plain.title == "1996" && plain.order == 1_030, "\(plain)")

        let huge = [Int64.max, 2_000_000_000_000_000_000, 1_000_000_000_000_000_000].map(Grouping.sizeBucket(bytes:))
        let below = Grouping.sizeBucket(bytes: 999_999_999_999_999_999)
        check("the largest sizes share the last group", Set(huge.map(\.title)).count == 1 && huge.allSatisfy { !$0.title.isEmpty },
              "\(huge.map(\.title))")
        check("the last group still sorts ahead of the one below it", huge.allSatisfy { $0.order < below.order },
              "\(huge.map(\.order)) before \(below)")
    }

    /// Folder counts and sizes keep arriving while the user reads: showing them
    /// must not scroll back to the selection, or to the top.
    @MainActor private static func metricsKeepScroll(_ workspace: SmokeWorkspace) async throws {
        let folders = try (0..<120).map { try workspace.folder(String(format: "folder%03d", $0)) }
        let window = workspace.openWindow(size: NSSize(width: 700, height: 500), key: true)
        let pane = window.browser
        await listed(pane, at: workspace.root)
        for key: DirectoryModel.SortKey in [.name, .size] {
            pane.model.setSort(key: key, ascending: true)
            for mode in ViewMode.allCases {
                pane.setViewMode(mode)
                window.window?.contentView?.layoutSubtreeIfNeeded()
                let label = "\(mode) sorted by \(key.rawValue)"
                await waitUntil("\(label): folder counts arrive") {
                    pane.model.items.allSatisfy { pane.model.folderSizes.metrics(for: $0)?.itemCount != nil }
                }
                pane.fileView.select(urls: [folders[0]])
                // A column scrolls vertically by itself; the view's own offset
                // is the horizontal one there.
                func offset() -> CGFloat {
                    mode == .columns ? CGFloat(pane.columnView.columnScrollOffsets.values.max() ?? -1) : pane.fileView.scrollOffset
                }
                if mode == .columns { pane.columnView.columnScrollOffsets = [workspace.root.path: 400] }
                else { pane.fileView.scrollOffset = 400 }
                let before = offset()
                check("\(label): the listing scrolls", before > 300, "\(before)")
                if mode == .details { pane.fileList.horizontalScrollOffset = 40 }
                let horizontal = pane.fileList.horizontalScrollOffset
                pane.model.folderSizes.onUpdate?()
                check("\(label): new folder metrics leave the scroll position alone", abs(offset() - before) < 1,
                      "\(offset()) instead of \(before)")
                if mode == .details {
                    check("\(label): and the horizontal position", abs(pane.fileList.horizontalScrollOffset - horizontal) < 1,
                          "\(pane.fileList.horizontalScrollOffset) instead of \(horizontal)")
                }
                check("\(label): new folder metrics keep the selection",
                      pane.fileView.selectedItems.map(\.name) == [folders[0].lastPathComponent])
            }
        }
    }

    // MARK: - Helpers

    @MainActor private static func displayedNames(in pane: BrowserViewController) -> [String] {
        switch pane.viewMode {
        case .details:
            let table = pane.fileList.tableView
            let nameColumn = table.column(withIdentifier: ListColumn.name.id)
            guard nameColumn >= 0 else { return [] }
            return (0..<table.numberOfRows).compactMap {
                (table.view(atColumn: nameColumn, row: $0, makeIfNecessary: true) as? NSTableCellView)?
                    .textField?.stringValue
            }
        case .icons:
            let collection = pane.iconGrid.collectionView
            collection.layoutSubtreeIfNeeded()
            return (0..<collection.numberOfSections).flatMap { section in
                (0..<collection.numberOfItems(inSection: section)).compactMap { item in
                    let cell = collection.item(at: IndexPath(item: item, section: section)) as? FileCollectionItem
                    return cell?.label.stringValue
                }
            }
        case .columns:
            let columns = pane.columnView
            return (0..<columns.rowCount(inColumn: 0)).compactMap {
                (columns.browser.loadedCell(atRow: $0, column: 0) as? NSCell)?
                    .attributedStringValue.string.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFC} "))
            }
        }
    }
}
