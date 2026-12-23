import AppKit
import Quartz
@testable import TursoraKit

/// Open, Copy and Copy to Other Pane on ZIP entries that are not extracted yet
/// (D98), through the real pane: all three views, with a split pane and a
/// second tab open, grouping on and a filter applied, and nothing extracted
/// by listing, so every byte these checks see was brought by the action.
enum ArchiveOpenSmokeTests: SmokeSuite {
    static let name = "Archive open"
    static let checkPrefix = "archive open: "

    private static let runner = ArchiveToolRecorder.shared

    @MainActor static func run() async throws {
        let files = try SmokeWorkspace("archive-open")
        ArchiveWorkspace.shared.prefetchesFolders = false
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        defer {
            runner.beforeRun = nil
            files.removeWithArchives()
            ArchiveWorkspace.shared.prefetchesFolders = true
        }
        for (path, text) in [("a.txt", "alpha"), ("b.txt", "bravo"), ("c.txt", "charlie"), ("e.md", "echo"), ("Doc.rtfd/TXT.rtf", "{\\rtf1 doc}"),
                             ("Sub/Never/deep.txt", "deep"), ("Tool.app/Contents/Info.plist", "plist"), ("Tool.app/Contents/MacOS/Tool", "code")] {
            try files.file("Box/" + path, text)
        }
        let source = try await SmokeFixtures.compress([files.root.appendingPathComponent("Box")], to: files.root)

        let wc = files.openWindow(key: true)
        await listed(wc.browser, at: files.root)
        wc.tabs.newTab(at: files.root)
        wc.tabs.selectTab(at: 0)
        wc.tabs.toggleSplit()
        for mode in ViewMode.allCases {
            let page = try await openBox(of: source, mode: mode, in: wc, files)
            enablingChecks(page, wc)
            await openChecks(page)
            await quickLookChecks(page)
            await copyChecks(page)
            try await copyToOtherPaneChecks(page, files)
            try await heldCopyChecks(page, source: source, files)
            page.pane.navigate(to: files.root)
            await listed(page.pane, at: files.root)
        }
        wc.browser.setViewMode(.details)
        wc.browser.viewSettings.useAsDefault()
        try await reloadChecks(wc, root: files.root)
        try await damagedQuickLookChecks(wc.browser, root: files.root)
    }

    /// The folder `Box` of an archive of its own, shown in one view, and the
    /// pane beside it.
    private struct Page {
        let name: String
        let pane: BrowserViewController, other: BrowserViewController
        let archive: URL, session: ArchiveBrowsingSession
        var box: URL { archive.appendingPathComponent("Box") }
    }

    @MainActor private static func openBox(of source: URL, mode: ViewMode, in wc: MainWindowController,
                                           _ files: SmokeWorkspace) async throws -> Page {
        let name = mode.rawValue, pane = wc.browser
        let archive = files.root.appendingPathComponent("Box-\(name).zip")
        try FileManager.default.copyItem(at: source, to: archive)
        guard let other = wc.tabs.currentPage.inactive else { fail("\(name): a split pane is open") }
        // An archive page has no view settings of its own and opens with the
        // default ones, so the mode is made the default while the pane is
        // still on an ordinary folder. Thumbnails have a suite of their own;
        // here they would add runs of the archive tool to every count.
        pane.setViewMode(mode)
        pane.setShowsPreviews(false)
        pane.viewSettings.useAsDefault()
        let box = archive.appendingPathComponent("Box")
        pane.navigate(to: box)
        await listed(pane, at: box, names: ["a.txt", "b.txt", "c.txt", "e.md", "Doc.rtfd", "Sub", "Tool.app"])
        guard let session = ArchiveWorkspace.shared.session(for: archive) else { fail("\(name): a session exists") }
        check("\(name): the archive opens in the \(name) view", pane.viewMode == mode, "\(pane.viewMode)")
        pane.setGroupKey(.kind)
        check("\(name): listing extracted nothing", session.materializer.publishedPaths.isEmpty,
              "\(session.materializer.publishedPaths.sorted())")
        return Page(name: name, pane: pane, other: other, archive: archive, session: session)
    }

    /// Enabling reads the rows alone: no menu, toolbar or palette query may run
    /// the archive tool (D98).
    @MainActor private static func enablingChecks(_ page: Page, _ wc: MainWindowController) {
        let pane = page.pane, name = page.name
        let runsBefore = runner.invocations
        pane.fileView.select(urls: ["a.txt", "Sub", "Tool.app"].map { page.box.appendingPathComponent($0) })
        var enabled = pane.canRun(.open) && pane.canRun(.quickLook) && pane.fileView.selectedItems.contains(where: \.canAccess)
        for action: FileCommand in [.open, .quickLook, .copy] {
            let item = NSMenuItem(title: "", action: #selector(MainWindowController.performFileAction(_:)), keyEquivalent: "")
            item.representedObject = action.rawValue
            enabled = enabled && wc.validateMenuItem(item)
        }
        for selector in [#selector(BrowserViewController.copy(_:)), #selector(BrowserViewController.copyToOtherPane(_:))] {
            enabled = enabled && pane.validateMenuItem(NSMenuItem(title: "", action: selector, keyEquivalent: ""))
        }
        enabled = enabled && KeyCommand.open.isEnabled(wc) && KeyCommand.quickLook.isEnabled(wc)
        let menu = pane.buildContextMenu(for: pane.fileView.selectedItems)
        _ = wc.toolbar.sharingItems
        let never = page.box.appendingPathComponent("Sub/Never"), root = page.archive.deletingLastPathComponent()
        let resolved = PathCompleter.resolveDirectory(never.path, cwd: root, home: root)
        check("\(name): enabling, the context menu and path resolution never run the archive tool",
              enabled && menu.items.first { $0.title == "Copy" }?.isEnabled == true
              && resolved?.standardizedFileURL == never.standardizedFileURL
              && runner.invocations == runsBefore && page.session.materializer.publishedPaths.isEmpty,
              "enabled=\(enabled) resolved \(resolved?.path ?? "nil") Quick Look open=\(QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible) \(runs(since: runsBefore))")

        // Open With is built from the type, before any byte exists.
        for entry in ["a.txt", "Doc.rtfd"] {
            guard let item = pane.model.items.first(where: { $0.name == entry }) else { fail("\(name): \(entry) is listed") }
            let openWith = pane.buildContextMenu(for: [item]).items.first { $0.title == "Open With" }
            let apps = openWith?.submenu?.items.filter { $0.action != nil && $0.isEnabled } ?? []
            check("\(name): Open With lists applications for \(entry) before it is extracted",
                  !apps.isEmpty && item.publishedContentURL == nil, "\(apps.map(\.title))")
        }
    }

    /// One request for the whole selection, one launch each.
    @MainActor private static func openChecks(_ page: Page) async {
        let pane = page.pane, name = page.name, texts: Set = ["a.txt", "b.txt", "c.txt"]
        var opened: [URL] = []
        pane.archiveReader.opener = { opened.append($0); return true }
        // The filter would leave a.txt selected alone, and the column view's
        // preview column extracts a single selected file by itself: finished
        // before Open, it makes each Open launch a.txt at once.
        pane.fileView.select(urls: [])
        pane.nameFilter = "*.txt"
        await waitUntil("\(name): the filter narrows to the text files") { Set(pane.model.items.map(\.name)) == texts }
        pane.fileView.select(urls: texts.map { page.box.appendingPathComponent($0) })
        let runsBefore = runner.invocations
        pane.fileView.openSelection()
        pane.fileView.openSelection()
        await expectEventually("\(name): Open on three files not yet extracted launches each once", detail: {
            "opened=\(opened.map(\.lastPathComponent)) selected=\(pane.fileView.selectedItems.map(\.name).sorted()) "
                + "\(runs(since: runsBefore)) published=\(page.session.materializer.publishedPaths.sorted())"
        }) { opened.count == 3 }
        await drainMainQueue()
        check("\(name): a double Open launches each file once, with its real bytes, from one run",
              opened.count == 3 && opened.compactMap(\.fileText).sorted() == ["alpha", "bravo", "charlie"]
              && runner.invocations == runsBefore + 1,
              "opened=\(opened.map(\.lastPathComponent)) \(runs(since: runsBefore))")
        pane.nameFilter = ""
        await listed(pane, at: page.box, names: texts.union(["e.md", "Doc.rtfd", "Sub", "Tool.app"]))
    }

    /// Quick Look waits for the bytes, then shows them.
    @MainActor private static func quickLookChecks(_ page: Page) async {
        let pane = page.pane, name = page.name
        pane.fileView.select(urls: [page.box.appendingPathComponent("e.md")])
        check("\(name): Quick Look has nothing to show before the file is extracted", pane.fileView.selectedItems.compactMap(\.previewContentURL).isEmpty)
        pane.toggleQuickLook()
        await expectEventually("\(name): Quick Look brings the file and then shows it") {
            page.session.isPublished("Box/e.md") && pane.fileView.selectedItems.compactMap(\.previewContentURL).first?.fileText == "echo"
        }
        await drainMainQueue()
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            // Quick Look can ignore an order to close given while it is still
            // opening, and an open panel fetches what later checks select. A
            // second apart, since each order starts the closing over.
            await waitUntil("\(name): the Quick Look panel closes", interval: 1_000_000_000) {
                if panel.isVisible { panel.orderOut(nil) }
                return !panel.isVisible
            }
        }
    }

    /// Copy claims the pasteboard at once and writes it when ready.
    @MainActor private static func copyChecks(_ page: Page) async {
        let pane = page.pane, name = page.name, pasteboard = NSPasteboard.general
        // Two items, so the column view shows no preview column, which would
        // extract a single selected file by itself.
        pane.fileView.select(urls: ["Tool.app", "Sub"].map { page.box.appendingPathComponent($0) })
        let before = pasteboard.changeCount
        pane.copy(nil)
        check("\(name): Copy of entries not yet extracted clears the pasteboard at once",
              pasteboard.changeCount != before && pasteboard.externalFileURLs.isEmpty)
        await expectEventually("\(name): the copied package and folder are on the pasteboard once extracted") {
            pasteboard.externalFileURLs.count == 2
        }
        func copied(_ item: String, _ path: String) -> String? {
            pasteboard.externalFileURLs.first { $0.lastPathComponent == item }?.appendingPathComponent(path).fileText
        }
        check("\(name): the pasteboard holds the whole package and the whole folder",
              copied("Tool.app", "Contents/MacOS/Tool") == "code" && copied("Sub", "Never/deep.txt") == "deep")

        /// The copies of the document made for other applications, each in a
        /// folder of its own beside those just copied.
        let store = pasteboard.externalFileURLs[0].deletingLastPathComponent().deletingLastPathComponent()
        func handedOut() -> Int {
            store.childNames?.filter { store.appendingPathComponent($0).childNames == ["Doc.rtfd"] }.count ?? -1
        }
        let copies = handedOut()
        // Not selected first: the preview column would extract the document by
        // itself, and Share make a copy of it, before Copy has begun.
        pane.copyItems(pane.model.items.filter { $0.name == "Doc.rtfd" })
        pasteboard.clearContents()
        pasteboard.setString("copied meanwhile", forType: .string)
        await waitUntil("\(name): the document finishes extracting") {
            page.session.isPublished("Box/Doc.rtfd") && !pane.archiveReader.isReading
        }
        check("\(name): a Copy still being prepared never overwrites what was copied after it",
              pasteboard.string(forType: .string) == "copied meanwhile" && pasteboard.externalFileURLs.isEmpty)
        check("\(name): nor copies files for a pasteboard it has lost", handedOut() == copies, "\(copies), then \(handedOut())")
    }

    /// The whole tree arrives, never-entered folders and the package included.
    @MainActor private static func copyToOtherPaneChecks(_ page: Page, _ files: SmokeWorkspace) async throws {
        let pane = page.pane, name = page.name
        let destination = try files.folder("out-\(name)")
        page.other.navigate(to: destination)
        await listed(page.other, at: destination)
        pane.navigate(to: page.archive)
        await listed(pane, at: page.archive, names: ["Box"])
        pane.fileView.select(urls: [page.box])
        let previousTask = pane.lastTask
        pane.copyToOtherPane(nil)
        let task = pane.lastTask
        check("\(name): Copy to Other Pane starts a transfer", task != nil && task !== previousTask)
        await waitUntil("\(name): the folder is copied to the other pane") { task?.snapshot.isTerminal == true }
        let copied = tree(at: destination.appendingPathComponent("Box")), expected = tree(at: files.root.appendingPathComponent("Box"))
        check("\(name): Copy to Other Pane copies a folder byte for byte, subfolders never entered and the package included",
              copied == expected && !expected.isEmpty, "\(copied.keys.sorted()) vs \(expected.keys.sorted())")
    }

    /// A copy still waiting for the archive tool: preparing, no Pause, and
    /// Cancel leaves the destination untouched.
    @MainActor private static func heldCopyChecks(_ page: Page, source: URL, _ files: SmokeWorkspace) async throws {
        let pane = page.pane, name = page.name
        let held = files.root.appendingPathComponent("Held-\(name).zip")
        try FileManager.default.copyItem(at: source, to: held)
        let destination = try files.folder("held-out-\(name)")
        page.other.navigate(to: destination)
        await listed(page.other, at: destination)
        pane.navigate(to: held)
        await listed(pane, at: held, names: ["Box"])
        let gate = WorkerGate()
        runner.beforeRun = { gate.arriveAndWait() }
        pane.fileView.select(urls: [held.appendingPathComponent("Box")])
        let previousTask = pane.lastTask
        pane.copyToOtherPane(nil)
        await waitUntil("\(name): the copy reaches the archive tool") { gate.arrived }
        let task = pane.lastTask, snapshot = task?.snapshot
        check("\(name): the held copy is a new transfer", task != nil && task !== previousTask)
        check("\(name): a copy waiting for the archive tool is preparing and cannot pause",
              snapshot?.state == .preparing && snapshot?.canPause == false,
              "\(String(describing: snapshot?.state)) canPause=\(String(describing: snapshot?.canPause))")
        task?.cancel()
        runner.beforeRun = nil
        gate.release()
        await waitUntil("\(name): the cancelled copy ends") { task?.snapshot.isTerminal == true }
        check("\(name): cancelling it leaves nothing in the destination",
              task?.snapshot.state == .cancelled && destination.childNames == [],
              "\(String(describing: task?.snapshot.state)) \(destination.childNames ?? ["?"])")
    }

    /// A member that fails is sticky and shows unavailable; Reload forgets
    /// the failure so it is tried again.
    @MainActor private static func reloadChecks(_ wc: MainWindowController, root: URL) async throws {
        let archive = try SmokeFixtures.writeZip("Broken.zip", in: root, [
            ZIPEntry("r/good.txt", "fine"), ZIPEntry("r/bad.txt", "corrupt me", damaged: true),
        ])
        let folder = archive.appendingPathComponent("r"), pane = wc.browser
        pane.navigate(to: folder)
        await listed(pane, at: folder, names: ["bad.txt", "good.txt"])
        guard let session = ArchiveWorkspace.shared.session(for: archive) else { fail("a session exists") }
        var opened: [URL] = []
        pane.archiveReader.opener = { opened.append($0); return true }
        pane.fileView.select(urls: [folder.appendingPathComponent("bad.txt")])
        pane.fileView.openSelection()
        await waitUntil("the damaged member is tried") { hasFailed("r/bad.txt", in: session) }
        await expectEventually("a member that failed to extract turns unavailable in the pane") { canAccess("bad.txt", in: pane) == false }
        check("its damaged bytes were never opened", opened.isEmpty)
        wc.reload(nil)
        await expectEventually("Reload forgets the failure, so the member can be tried again") {
            session.materializer.state(of: "r/bad.txt") == .absent && canAccess("bad.txt", in: pane) == true
        }
        pane.navigate(to: root)
        await listed(pane, at: root)
    }

    /// Quick Look on an entry that cannot be extracted. Refreshing the panel
    /// when a request brought nothing asks for the same entry again, without
    /// end, and starves the refresh that would mark its row unavailable.
    @MainActor private static func damagedQuickLookChecks(_ pane: BrowserViewController, root: URL) async throws {
        let archive = try SmokeFixtures.writeZip("Damaged.zip", in: root, [ZIPEntry("r/bad.txt", "corrupt", damaged: true)])
        let folder = archive.appendingPathComponent("r")
        pane.navigate(to: folder)
        await listed(pane, at: folder, names: ["bad.txt"])
        guard let session = ArchiveWorkspace.shared.session(for: archive) else { fail("Quick Look: a session exists") }
        pane.fileView.select(urls: [folder.appendingPathComponent("bad.txt")])
        let refreshes = pane.quickLook.refreshes
        let shown = pane.quickLook.previewPanel(nil, previewItemAt: 0)
        check("Quick Look asks for the damaged entry behind a placeholder",
              shown is ArchivePendingPreviewItem && pane.quickLook.request != nil)
        await waitUntil("Quick Look's request for the damaged entry ends") { pane.quickLook.request == nil }
        let failed = hasFailed("r/bad.txt", in: session)
        check("a request that brought nothing does not refresh Quick Look, which would ask again",
              failed && pane.quickLook.refreshes == refreshes,
              "failed=\(failed) refreshes=\(pane.quickLook.refreshes - refreshes)")
        await expectEventually("and the damaged entry's row turns unavailable") { canAccess("bad.txt", in: pane) == false }
        pane.navigate(to: root)
        await listed(pane, at: root)
    }

    private static func hasFailed(_ path: String, in session: ArchiveBrowsingSession) -> Bool {
        if case .failed = session.materializer.state(of: path) { return true } else { return false }
    }

    @MainActor private static func canAccess(_ name: String, in pane: BrowserViewController) -> Bool? {
        pane.model.items.first { $0.name == name }?.canAccess
    }

    /// The runs of the archive tool since a count and what each asked for, for
    /// a failure's detail.
    private static func runs(since start: Int) -> String {
        let asked = runner.members(after: start).map { names in
            "[" + names.prefix(8).joined(separator: ", ") + (names.count > 8 ? ", …" : "") + "]"
        }
        return "runs=\(runner.invocations - start) asked for \(asked.joined(separator: " "))"
    }

    /// Every file under a folder, by relative path, with its bytes; folders
    /// as empty entries so an empty one still counts.
    private static func tree(at folder: URL) -> [String: Data] {
        let fm = FileManager.default
        var result: [String: Data] = [:]
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents.count
        let urls = (fm.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        for url in urls {
            let relative = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.dropFirst(base).joined(separator: "/")
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            result[relative + (isDirectory.boolValue ? "/" : "")] = isDirectory.boolValue ? Data() : (try? Data(contentsOf: url)) ?? Data()
        }
        return result
    }
}
