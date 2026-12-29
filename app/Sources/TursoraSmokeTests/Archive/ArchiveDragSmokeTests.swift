import AppKit
import UniformTypeIdentifiers
@testable import TursoraKit

/// Dragging and sharing entries not yet extracted (D101): a file promise for
/// other applications, the logical URL for Tursora's own panes.
enum ArchiveDragSmokeTests: SmokeSuite {
    static let name = "Archive drag and share"
    static let checkPrefix = "archive open: drag: "

    private static let entries = [
        ZIPEntry("Box/f.txt", "file"), ZIPEntry("Box/Folder/sub/x.txt", "deep"), ZIPEntry("Box/App.app/Contents/Info.plist", "plist"),
        ZIPEntry("Box/App.app/Contents/MacOS/App", "code"), ZIPEntry("Box/pub.txt", "published"), ZIPEntry("Box/share.txt", "shared"),
    ]

    @MainActor static func run() async throws {
        let files = try SmokeWorkspace("archive-drag")
        ArchiveWorkspace.shared.prefetchesFolders = false
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        defer {
            files.removeWithArchives()
            ArchiveWorkspace.shared.prefetchesFolders = true
        }
        let wc = files.openWindow(key: true)
        await listed(wc.browser, at: files.root)
        wc.tabs.toggleSplit()
        for mode in ViewMode.allCases { try await writerChecks(mode, wc.browser, files.root) }
        try await promiseChecks(wc.browser, files)
        let dropped = try await openBox("Drop.zip", in: wc.browser, files.root)
        try await dropChecks(wc, dropped, files)
        try await shareChecks(wc, dropped)
    }

    /// Shows the folder `Box` of a new archive.
    @MainActor private static func openBox(_ name: String, in pane: BrowserViewController, _ root: URL) async throws -> URL {
        let folder = try SmokeFixtures.writeZip(name, in: root, entries).appendingPathComponent("Box")
        pane.navigate(to: folder)
        await listed(pane, at: folder, names: ["f.txt", "Folder", "App.app", "pub.txt", "share.txt"])
        return folder
    }

    @MainActor private static func extract(_ name: String, in folder: URL) async throws {
        guard let session = ArchiveWorkspace.shared.session(for: folder) else { fail("a session exists") }
        try await SmokeFixtures.materialize(session, ["Box/" + name])
    }

    /// A pasteboard of the suite's own, released by the caller.
    private static func pasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("tursora-drag-\(UUID().uuidString)"))
        pasteboard.clearContents()
        return pasteboard
    }

    /// What each view's own drag source writes for a file not yet extracted and
    /// for one that is.
    @MainActor private static func writerChecks(_ mode: ViewMode, _ pane: BrowserViewController, _ root: URL) async throws {
        pane.navigate(to: root)
        await listed(pane, at: root)
        pane.setViewMode(mode)
        pane.setShowsPreviews(false)
        pane.viewSettings.useAsDefault()
        let folder = try await openBox("Drag-\(mode.rawValue).zip", in: pane, root)
        try await extract("pub.txt", in: folder)
        let written = pasteboard()
        defer { written.releaseGlobally() }
        let names = ["f.txt", "pub.txt"]
        if mode == .columns {
            let columns = pane.columnView
            let rows = IndexSet(pane.model.items.indices.filter {
                (columns.browser.item(atRow: $0, inColumn: 0) as? FileNode).map { names.contains($0.item.name) } == true
            })
            let wrote = columns.browser(columns.browser, writeRowsWith: rows, inColumn: 0, to: written)
            check("the column view writes both rows", wrote && written.pasteboardItems?.count == 2,
                  "\(String(describing: written.pasteboardItems?.count))")
            check("columns: a file not yet extracted is promised with the private type, an extracted one is its file",
                  written.fileURLs.map(\.lastPathComponent).sorted() == names
                  && written.types?.contains(ArchiveEntryPromiseProvider.internalType) == true, "\(written.fileURLs)")
            return
        }
        let writers: [NSPasteboardWriting?] = names.map { name in
            if mode == .details {
                return pane.model.node(for: folder.appendingPathComponent(name)).flatMap {
                    pane.fileList.outlineView(pane.fileList.tableView, pasteboardWriterForItem: $0)
                }
            }
            let grid = pane.iconGrid.collectionView
            return pane.model.groups.first?.nodes.firstIndex { $0.item.name == name }.flatMap {
                pane.iconGrid.collectionView(grid, pasteboardWriterForItemAt: IndexPath(item: $0, section: 0))
            }
        }
        written.writeObjects(writers.compactMap { $0 })
        // Tursora reads both by their logical URLs; another application asking
        // for the extracted one's file gets a hand-off copy.
        let external = written.pasteboardItems?.last?.string(forType: .fileURL).flatMap(URL.init(string:))
        let logical = names.map { folder.appendingPathComponent($0) }
        check("\(mode.rawValue): a file not yet extracted is promised, an extracted one hands out a copy on demand, and Tursora reads both by their place in the ZIP",
              (writers[0] as? ArchiveEntryPromiseProvider)?.logicalURL == logical[0] && writers[1] != nil && written.fileURLs == logical
              && external?.fileText == "published" && external.flatMap(ArchiveHandoffStore.shared.logicalURL(forHandOff:)) == logical[1],
              "\(writers.map { String(describing: type(of: $0)) }) \(written.fileURLs) \(String(describing: external))")
    }

    /// Promises kept: a file, a folder with its whole subtree, a package.
    @MainActor private static func promiseChecks(_ pane: BrowserViewController, _ files: SmokeWorkspace) async throws {
        _ = try await openBox("Promise.zip", in: pane, files.root)
        let target = try files.folder("promised")
        for name in ["f.txt", "Folder", "App.app"] {
            guard let item = pane.model.items.first(where: { $0.name == name }),
                  let provider = ArchiveDragExport.writer(for: item) as? ArchiveEntryPromiseProvider else { fail("\(name) is promised") }
            let error: Error? = await withCheckedContinuation { continuation in
                provider.operationQueue(for: provider).addOperation {
                    provider.filePromiseProvider(provider, writePromiseTo: target.appendingPathComponent(name)) {
                        continuation.resume(returning: $0)
                    }
                }
            }
            check("keeping the promise for \(name) writes it", error == nil, "\(String(describing: error))")
        }
        let arrived = ["f.txt", "Folder/sub/x.txt", "App.app/Contents/MacOS/App", "App.app/Contents/Info.plist"]
            .map { target.appendingPathComponent($0).fileText }
        check("the promised file, folder and package arrive whole", arrived == ["file", "deep", "code", "plist"], "\(arrived)")
    }

    /// Tursora's own panes: the logical URL, copied like Copy to Other Pane.
    @MainActor private static func dropChecks(_ wc: MainWindowController, _ folder: URL, _ files: SmokeWorkspace) async throws {
        guard let other = wc.tabs.currentPage.inactive else { fail("a split pane is open") }
        let destination = try files.folder("dropped")
        other.navigate(to: destination)
        await listed(other, at: destination)
        let dragged = pasteboard()
        defer { dragged.releaseGlobally() }
        let names = ["f.txt", "Folder"]
        dragged.writeObjects(names.compactMap { name in
            wc.browser.model.items.first { $0.name == name }.flatMap(ArchiveDragExport.writer(for:))
        })
        let urls = dragged.fileURLs
        check("a drop in Tursora reads the entries' logical URLs",
              Set(urls.map(\.standardizedFileURL)) == Set(names.map { folder.appendingPathComponent($0).standardizedFileURL }), "\(urls)")
        other.setViewMode(.columns)
        await waitUntil("the other pane shows columns") { other.viewMode == .columns }
        var row = -1, column = 0
        var operation = NSBrowser.DropOperation.on
        let validated = other.columnView.browser(other.columnView.browser, validateDrop: FakeDraggingInfo(pasteboard: dragged),
                                                 proposedRow: &row, column: &column, dropOperation: &operation)
        check("the column view accepts a promised entry through the shared reader", validated == .copy, "\(validated)")
        other.setViewMode(.details)
        let previous = other.lastTask
        other.dropFiles(urls, to: destination, op: .copy)
        let task = other.lastTask
        await waitUntil("the dropped entries are copied") { task !== previous && task?.snapshot.isTerminal == true }
        check("dropping them into the other pane copies their bytes, the folder whole",
              destination.appendingPathComponent("f.txt").fileText == "file"
              && destination.appendingPathComponent("Folder/sub/x.txt").fileText == "deep", "\(destination.childNames ?? [])")
    }

    /// A provider for an entry not yet extracted, a URL for one that is.
    @MainActor private static func shareChecks(_ wc: MainWindowController, _ folder: URL) async throws {
        let runner = ArchiveToolRecorder.shared
        wc.browser.fileView.select(urls: ["share.txt", "pub.txt"].map { folder.appendingPathComponent($0) })
        try await extract("pub.txt", in: folder)
        let runsBefore = runner.invocations
        check("enabling Share never runs the archive tool", wc.toolbar.canShareSelection && runner.invocations == runsBefore)
        let items = wc.toolbar.sharingItems
        let provider = items.compactMap { $0 as? NSItemProvider }.first
        check("Share is handed an item provider for an entry not yet extracted and a URL for one that is",
              items.count == 2 && provider != nil && items.compactMap { $0 as? URL }.map(\.lastPathComponent) == ["pub.txt"],
              "\(items.map { String(describing: type(of: $0)) })")
        // The file is the callback's only while it runs.
        let shared: String? = await withCheckedContinuation { continuation in
            guard let provider else { return continuation.resume(returning: nil) }
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.plainText.identifier) { url, _ in
                continuation.resume(returning: url?.fileText)
            }
        }
        check("loading the provider yields the entry's bytes", shared == "shared", "\(String(describing: shared))")
    }
}
