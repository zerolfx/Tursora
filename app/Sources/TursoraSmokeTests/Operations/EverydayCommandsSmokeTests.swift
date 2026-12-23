import AppKit
@testable import TursoraKit

enum EverydayCommandsSmokeTests: SmokeSuite {
    static let checkPrefix = "everyday commands: "

    static func run(completion: @escaping () -> Void) {
        Task { @MainActor in
            do {
                let fixture = try SmokeFixtures.temporaryDirectory("everyday-commands").resolvingSymlinksInPath()
                let previousTrash = TrashLocation.userTrashOverride
                defer {
                    TrashLocation.userTrashOverride = previousTrash
                    try? FileManager.default.removeItem(at: fixture)
                }
                TrashLocation.userTrashOverride = fixture.appendingPathComponent("trash")
                menuBindings()
                try await folderJournal(in: fixture)
                for mode in ViewMode.allCases { try await paneFlow(mode, in: fixture) }
                try await cutMarkers(in: fixture)
                try await cutElsewhereKeepsPlace(in: fixture)
                for mode in ViewMode.allCases { try await newFolderInSlowListing(mode, in: fixture) }
                try await unfinishedPaste(in: fixture)
                for mode in ViewMode.allCases { try await foldersWithoutTrailingSlash(mode, in: fixture) }
                try await backgroundTabGestures(in: fixture)
            } catch { fail("fixtures", error.localizedDescription) }
            completion()
        }
    }

    private static func menuBindings() {
        for (id, key, mods) in [("menu.moveItemsHere", "v", NSEvent.ModifierFlags([.command, .option])),
                                ("menu.deselectAllFiles", "a", [.command, .option]),
                                ("menu.newFolderWithSelection", "n", [.command, .control])] {
            check("\(id) has its default binding", ShortcutCatalog.action(id)?.defaultShortcut == .init(keyEquivalent: key, modifierFlags: mods))
        }
        check("unbound commands are customizable",
              ShortcutCatalog.action("menu.invertFileSelection") != nil && ShortcutCatalog.action("menu.showPackageContents") != nil)
    }

    @MainActor private static func folderJournal(in fixture: URL) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("journal")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("original.txt")
        try Data("original".utf8).write(to: source)
        let folder = try FileOperations.createFolder(in: root)
        let result: FileOperations.TransferResult = await withCheckedContinuation { continuation in
            FileOperations.transfer([source], to: folder, kind: .move, conflict: { _ in .init(resolution: .cancel) }) {
                continuation.resume(returning: $0)
            }
        }
        try require("folder fixture transfer succeeds", result.failures.isEmpty && result.moved.count == 1)
        let journal = try FileOperations.journalIncludingCreatedDirectory(folder, after: result.journal)
        let redo = try FileOperations.replay(journal)
        try require("one journal restores the source and removes the empty folder",
                    fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: folder.path))
        let undo = try FileOperations.replay(redo)
        try require("one journal re-creates the folder and moves its contents back",
                    !fm.fileExists(atPath: source.path) && (try? String(contentsOf: folder.appendingPathComponent(source.lastPathComponent))) == "original")
        let foreign = folder.appendingPathComponent("new-work.txt")
        try Data("keep".utf8).write(to: foreign)
        do {
            _ = try FileOperations.replay(undo)
            try require("foreign contents prevent folder undo", false)
        } catch let error as TransferReplayError {
            defer { for directory in error.recoveryDirectories { try? fm.removeItem(at: directory) } }
            try require("failed folder undo rolls back its earlier file moves",
                        !fm.fileExists(atPath: source.path)
                        && (try? String(contentsOf: folder.appendingPathComponent(source.lastPathComponent))) == "original"
                        && (try? String(contentsOf: foreign)) == "keep")
        }
    }

    @MainActor private static func paneFlow(_ mode: ViewMode, in fixture: URL) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("pane-\(mode)")
        let other = fixture.appendingPathComponent("other-\(mode)")
        let package = root.appendingPathComponent("Demo.app")
        for directory in [root, other, package] { try fm.createDirectory(at: directory, withIntermediateDirectories: false) }
        for name in ["a.txt", "b.txt", "hidden.dat"] { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        try Data("package".utf8).write(to: package.appendingPathComponent("inside.txt"))
        let incoming = other.appendingPathComponent("incoming.txt")
        try Data("incoming".utf8).write(to: incoming)
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("\(mode)-views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                      viewPropertiesStore: store)
        defer {
            for page in wc.tabs.pages { for pane in page.panes {
                pane.cancelPendingRename(); pane.fileView.endRename(commit: false)
                pane.model.folderSizes.cancel(); pane.model.folderSizes.onUpdate = nil
                pane.model.onChange = nil; pane.model.onLoadSuccess = nil
                pane.onWorkspaceSessionChanged = nil
            } }
            wc.window?.undoManager?.removeAllActions()
            wc.close()
            try? store.flush()
        }
        wc.window?.setContentSize(NSSize(width: 1100, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let pane = wc.browser
        try await listed(pane, at: root, names: ["a.txt", "b.txt", "hidden.dat", "Demo.app"])
        pane.setViewMode(mode)
        let peer = wc.tabs.currentPage.split(with: other)
        try await listed(peer, at: other, names: ["incoming.txt"])
        wc.tabs.newTab(at: other)
        let background = wc.browser
        try await listed(background, at: other, names: ["incoming.txt"])
        wc.tabs.selectTab(at: 0)
        wc.tabs.currentPage.activate(pane)
        wc.window?.makeFirstResponder(pane.focusView)
        pane.nameFilter = "*.txt"
        pane.setGroupKey(.kind)
        pane.fileView.select(names: ["a.txt"])
        try require("\(mode) filtered selection domain excludes hidden rows and group headings",
                    Set(pane.fileView.selectionScopeItems.map(\.name)) == ["a.txt", "b.txt"])
        pane.invertFileSelection(nil)
        try require("\(mode) inversion selects only the visible complement", pane.fileView.selectedItems.map(\.name) == ["b.txt"])
        pane.deselectAllFiles(nil)
        try require("\(mode) Deselect All empties the actual view selection", pane.fileView.selectedItems.isEmpty)
        pane.invertFileSelection(nil)
        try require("\(mode) inversion from empty selects every visible file", pane.fileView.selectedItems.count == 2)
        wc.focusFilter(nil)
        let deselect = NSMenuItem(title: "", action: #selector(BrowserViewController.deselectAllFiles(_:)), keyEquivalent: "")
        let move = NSMenuItem(title: "", action: #selector(BrowserViewController.moveItemsHere(_:)), keyEquivalent: "")
        try require("\(mode) file commands decline text-input focus", !pane.validateMenuItem(deselect) && !pane.validateMenuItem(move))
        pane.deselectAllFiles(nil)
        try require("\(mode) text focus cannot clear the file selection", pane.fileView.selectedItems.count == 2)
        wc.window?.makeFirstResponder(pane.focusView)

        let undo = wc.window!.undoManager!
        undo.removeAllActions()
        guard let empty = pane.newFolder() else { throw SmokeFailure("new folder failed") }
        pane.cancelPendingRename()
        try require("\(mode) New Folder registers its own undo", undo.undoActionName == "New Folder")
        undo.undo()
        try require("\(mode) New Folder undo removes only its folder", !fm.fileExists(atPath: empty.path) && fm.fileExists(atPath: root.appendingPathComponent("a.txt").path))
        undo.redo()
        try require("\(mode) New Folder redo restores its folder", fm.fileExists(atPath: empty.path))
        undo.undo()
        undo.removeAllActions()
        pane.nameFilter = "*.txt"
        let sourceGeneration = pane.model.generation
        pane.reload()
        try await listed(pane, at: root, after: sourceGeneration, names: ["a.txt", "b.txt"])
        pane.fileView.select(names: ["a.txt", "b.txt"])
        wc.window?.makeFirstResponder(pane.focusView)
        let previousGroupingTask = pane.lastTransferTask?.id
        pane.newFolderWithSelection(nil)
        try await requireEventually("\(mode) folder transfer completes",
                                    detail: { "\(listingDetail(pane)); undo \(undo.undoActionName)" }) {
            pane.lastTransferTask?.id != previousGroupingTask
                && pane.lastTransferTask?.snapshot.isTerminal == true
                && undo.undoActionName == "New Folder with Selection"
        }
        pane.cancelPendingRename()
        pane.fileView.endRename(commit: false)
        let grouped = root.appendingPathComponent("untitled folder")
        try require("\(mode) New Folder with Selection moves the chosen files",
                    !fm.fileExists(atPath: root.appendingPathComponent("a.txt").path)
                    && (try? fm.contentsOfDirectory(atPath: grouped.path).sorted()) == ["a.txt", "b.txt"])
        try require("\(mode) folder grouping clears only the active pane filter",
                    pane.nameFilter.isEmpty
                        && peer.currentURL?.standardizedFileURL.path == other.standardizedFileURL.path
                        && background.currentURL?.standardizedFileURL.path == other.standardizedFileURL.path,
                    "filter \(pane.nameFilter); peer \(peer.currentURL?.path ?? "nil"); background \(background.currentURL?.path ?? "nil")")
        undo.undo()
        try require("\(mode) grouping undoes as one action", !fm.fileExists(atPath: grouped.path) && fm.fileExists(atPath: root.appendingPathComponent("b.txt").path))
        undo.redo()
        try require("\(mode) grouping redoes as one action", fm.fileExists(atPath: grouped.appendingPathComponent("a.txt").path))
        undo.undo()
        undo.removeAllActions()

        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([incoming as NSURL])
        wc.window?.makeFirstResponder(pane.focusView)
        try require("\(mode) Move Items Here accepts a copied file", pane.validateMenuItem(move))
        let previousMoveTask = pane.lastTransferTask?.id
        pane.moveItemsHere(nil)
        let moved = root.appendingPathComponent(incoming.lastPathComponent)
        try await requireEventually("\(mode) Move Items Here completes",
                                    detail: { "\(listingDetail(pane)); destination exists \(fm.fileExists(atPath: moved.path)); undo \(undo.undoActionName)" }) {
            pane.lastTransferTask?.id != previousMoveTask
                && pane.lastTransferTask?.snapshot.isTerminal == true
                && fm.fileExists(atPath: moved.path) && undo.undoActionName == "Move"
        }
        try require("\(mode) Move Items Here moves without a preceding Cut",
                    !fm.fileExists(atPath: incoming.path) && NSPasteboard.general.fileURLs.isEmpty)
        undo.undo()
        try require("\(mode) Move Items Here can be undone", fm.fileExists(atPath: incoming.path) && !fm.fileExists(atPath: moved.path))
        undo.removeAllActions()

        pane.nameFilter = ""
        let unfilteredGeneration = pane.model.generation
        pane.reload()
        try await listed(pane, at: root, after: unfilteredGeneration,
                         names: ["a.txt", "b.txt", "hidden.dat", "Demo.app"])
        try require("\(mode) package appears at its full path",
                    pane.model.items.contains { $0.url.standardizedFileURL.path == package.standardizedFileURL.path },
                    "expected \(package.standardizedFileURL.path); \(listingDetail(pane))")
        pane.fileView.select(urls: [package])
        wc.window?.makeFirstResponder(pane.focusView)
        let show = NSMenuItem(title: "", action: #selector(BrowserViewController.showPackageContents(_:)), keyEquivalent: "")
        try require("\(mode) package command validates", pane.validateMenuItem(show))
        let packageGeneration = pane.model.generation
        pane.showPackageContents(nil)
        try await listed(pane, at: package, after: packageGeneration, names: ["inside.txt"])
        try require("\(mode) package contents open inside the active pane",
                    pane.model.items.map(\.name) == ["inside.txt"]
                        && peer.currentURL?.standardizedFileURL.path == other.standardizedFileURL.path
                        && background.currentURL?.standardizedFileURL.path == other.standardizedFileURL.path,
                    "\(listingDetail(pane)); peer \(peer.currentURL?.path ?? "nil"); background \(background.currentURL?.path ?? "nil")")
    }

    /// The cut is app-wide, so every pane that shows the item dims it, and
    /// every one of them stops when the cut ends.
    @MainActor private static func cutMarkers(in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("markers")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for name in ["one.txt", "two.txt"] { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("markers-views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                      viewPropertiesStore: store)
        defer { NSPasteboard.general.clearContents(); BrowserViewController.cutState = nil; wc.close(); try? store.flush() }
        wc.window?.setContentSize(NSSize(width: 1100, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let pane = wc.browser
        try await listed(pane, at: root, names: ["one.txt", "two.txt"])
        let peer = wc.tabs.currentPage.split(with: root)
        try await listed(peer, at: root, names: ["one.txt", "two.txt"])
        let background = wc.tabs.newTab(at: root, activate: false)
        try await listed(background, at: root, names: ["one.txt", "two.txt"])
        for mode in ViewMode.allCases {
            for shown in [pane, peer, background] { shown.setViewMode(mode) }
            peer.fileView.select(names: ["two.txt"])
            pane.fileView.select(names: ["one.txt"])
            let cut = Set(pane.selectedURLs)
            pane.cut(nil)
            func marked(_ shown: BrowserViewController) -> Bool { shown.fileList.cutURLs == cut && shown.fileView.cutURLs == cut }
            check("\(mode) a cut dims the item in the other pane and in another tab",
                  cut.count == 1 && marked(pane) && marked(peer) && marked(background),
                  "\([pane, peer, background].map(marked))")
            check("\(mode) the other pane keeps its selection",
                  peer.fileView.selectedItems.map(\.name) == ["two.txt"] && pane.fileView.selectedItems.map(\.name) == ["one.txt"])
            let late = wc.tabs.newTab(at: root, activate: false)
            check("\(mode) a tab opened while a cut is pending dims it too", late.viewMode == mode && marked(late))
            wc.tabs.closeTab(at: wc.tabs.count - 1)
            // Another pane replaces the clipboard, which ends the cut.
            peer.copy(nil)
            check("\(mode) no pane keeps a marker once the cut has ended",
                  [pane, peer, background, late].allSatisfy { $0.fileList.cutURLs.isEmpty && $0.fileView.cutURLs.isEmpty })

            // Something copied in another application ends the cut as well.
            pane.cut(nil)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("copied elsewhere", forType: .string)
            let after = wc.tabs.newTab(at: root, activate: false)
            check("\(mode) a tab opened after the clipboard was replaced dims nothing",
                  after.viewMode == mode && after.fileList.cutURLs.isEmpty && after.fileView.cutURLs.isEmpty,
                  "\(after.fileList.cutURLs.map(\.lastPathComponent))")
            wc.tabs.closeTab(at: wc.tabs.count - 1)
            peer.copy(nil)

            // So does Copy Path, which puts text there.
            pane.cut(nil)
            check("\(mode) a second cut dims it again", marked(pane) && marked(peer))
            let menu = peer.buildContextMenu(for: peer.fileView.selectedItems)
            let copyPath = menu.indexOfItem(withTitle: "Copy Path")
            if copyPath >= 0 { menu.performActionForItem(at: copyPath) }
            check("\(mode) Copy Path ends a cut in every pane",
                  NSPasteboard.general.string(forType: .string)?.hasSuffix("two.txt") == true
                      && [pane, peer, background].allSatisfy { $0.fileList.cutURLs.isEmpty && $0.fileView.cutURLs.isEmpty },
                  NSPasteboard.general.string(forType: .string) ?? "no text")
        }
    }

    /// Another pane may be scrolled anywhere when a cut is made or ends. It
    /// stays there, in every direction and every column, with the cut item in
    /// it or not.
    @MainActor private static func cutElsewhereKeepsPlace(in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("cut-place"), sub = root.appendingPathComponent("Sub")
        let away = fixture.appendingPathComponent("cut-away")
        for folder in [root, sub, away] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let names = (0..<200).map { String(format: "f%03d.txt", $0) }
        for name in names {
            try Data().write(to: root.appendingPathComponent(name))
            try Data().write(to: sub.appendingPathComponent(name))
        }
        try Data().write(to: away.appendingPathComponent("away.txt"))
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("cut-place-views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                      viewPropertiesStore: store)
        defer { NSPasteboard.general.clearContents(); BrowserViewController.cutState = nil; wc.close(); try? store.flush() }
        wc.window?.setContentSize(NSSize(width: 1300, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let pane = wc.browser
        try await listed(pane, at: root, names: Set(names + ["Sub"]))
        let peer = wc.tabs.currentPage.split(with: root)
        try await listed(peer, at: root, names: Set(names + ["Sub"]))
        for mode in ViewMode.allCases {
            peer.setViewMode(mode)
            for selection in [[], ["f002.txt"], ["Sub"]] {
                peer.fileView.deselectAllItems()
                if !selection.isEmpty { peer.fileView.select(names: selection) }
                wc.window?.contentView?.layoutSubtreeIfNeeded()
                var position = peer.scrollPosition
                if mode == .columns { position.columns = position.columns.mapValues { _ in 900 } } else { position.offset = 900 }
                if mode == .details { position.listHorizontal = 60 }
                peer.scrollPosition = position
                let before = peer.scrollPosition
                check("\(mode) \(selection): the other pane is scrolled",
                      mode == .columns ? before.columns.count == (selection == ["Sub"] ? 2 : 1) && before.columns.values.allSatisfy { $0 > 500 }
                                       : before.offset > 500, "\(before)")
                for (folder, name) in [(root, "f001.txt"), (away, "away.txt")] {
                    if pane.currentURL?.standardizedFileURL.path != folder.standardizedFileURL.path {
                        pane.navigate(to: folder)
                        try await listed(pane, at: folder, names: folder == away ? ["away.txt"] : Set(names + ["Sub"]))
                    }
                    pane.fileView.select(names: [name])
                    pane.cut(nil)
                    check("\(mode) \(selection): cutting \(name) in one pane leaves the other scrolled where it was",
                          pane.fileList.cutURLs.count == 1 && peer.fileView.cutURLs == pane.fileList.cutURLs
                              && peer.scrollPosition.isClose(to: before), "\(peer.scrollPosition) instead of \(before)")
                    pane.copy(nil)
                    check("\(mode) \(selection): and so does the end of that cut",
                          peer.fileView.cutURLs.isEmpty && peer.scrollPosition.isClose(to: before),
                          "\(peer.scrollPosition) instead of \(before)")
                }
                check("\(mode) \(selection): the other pane's selection stays", peer.fileView.selectedItems.map(\.name) == selection)
            }
        }

        // A name being typed there is not the cut's business either.
        for mode in ViewMode.allCases {
            peer.setViewMode(mode)
            peer.fileView.select(names: ["f002.txt"])
            wc.window?.contentView?.layoutSubtreeIfNeeded()
            wc.window?.makeFirstResponder(peer.focusView)
            guard let item = peer.model.items.first(where: { $0.name == "f002.txt" }) else { fail("\(mode): the file to rename is listed") }
            peer.fileView.beginRename(item: item)
            guard peer.fileView.isRenaming, let editor = wc.window?.firstResponder as? NSTextView else { fail("\(mode): a rename opens beside a cut") }
            editor.string = "half"
            pane.fileView.select(names: ["away.txt"])
            for (step, change) in [("made", { pane.cut(nil) }), ("ended", { pane.copy(nil) })] {
                change()
                check("\(mode): a cut \(step) elsewhere leaves a half-typed name open",
                      peer.fileView.isRenaming && (wc.window?.firstResponder as? NSTextView)?.string == "half"
                          && FileManager.default.fileExists(atPath: item.url.path),
                      "renaming \(peer.fileView.isRenaming), \((wc.window?.firstResponder as? NSTextView)?.string ?? "no editor")")
            }
            peer.fileView.endRename(commit: false)
            check("\(mode): and the file keeps its name", FileManager.default.fileExists(atPath: item.url.path))
        }

        // Only panes that show one of the items are drawn again.
        peer.setViewMode(.columns)
        peer.fileView.select(names: ["Sub"])
        await drainMainQueue()
        func lists(_ urls: URL...) -> Bool { peer.model.lists(anyOf: Set(urls)) }
        let inRoot = root.appendingPathComponent("f001.txt"), elsewhere = away.appendingPathComponent("f001.txt")
        check("a pane finds its own rows, a folder's with or without its slash", lists(inRoot) && lists(elsewhere, inRoot)
              && lists(URL(fileURLWithPath: sub.path, isDirectory: false)) && lists(URL(fileURLWithPath: sub.path, isDirectory: true)))
        check("and those in a folder opened in place", lists(sub.appendingPathComponent("f001.txt")))
        check("but no item of another folder with the same name", !lists(elsewhere) && !lists(away) && !lists())
        peer.nameFilter = "f002"
        check("nor one that its filter hides", !lists(inRoot))
        peer.nameFilter = ""
    }

    /// A folder too slow to list before the rename delay is over. Its name
    /// opens once the listing shows it.
    @MainActor private static func newFolderInSlowListing(_ mode: ViewMode, in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("slow-\(mode)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("one.txt"))
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("slow-\(mode).json"))
        let provider = SmokeFixtures.HeldProvider(root: root)
        let wc = MainWindowController(provider: provider, places: PlacesModel(), initialURL: root, viewPropertiesStore: store)
        let pane = wc.browser
        defer {
            pane.cancelPendingRename(); pane.fileView.endRename(commit: false)
            wc.window?.undoManager?.removeAllActions()
            wc.close()
            try? store.flush()
        }
        wc.window?.setContentSize(NSSize(width: 1100, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        try await listed(pane, at: root, names: ["one.txt"])
        pane.setViewMode(mode)
        pane.fileView.select(names: ["one.txt"])
        let gate = provider.hold(root)
        defer { gate.release() }
        guard let created = pane.newFolder() else { fail("\(mode) New Folder works in a slow folder") }
        await waitUntil("\(mode) a refresh takes the place of the new folder's listing") { gate.arrivals >= 2 }
        await timersFired(within: 0.35)
        check("\(mode) no name opens before the folder is listed", !pane.fileView.isRenaming && pane.model.node(for: created) == nil)
        gate.release()
        await expectEventually("\(mode) the new folder's name opens after a slow listing", timeout: 5,
                               detail: { "pending \(pane.hasPendingRename), selected \(pane.fileView.selectedItems.map(\.name))" }) {
            pane.fileView.isRenaming
        }
        check("\(mode) the editor holds that name", (wc.window?.firstResponder as? NSTextView)?.string == created.lastPathComponent
              && pane.fileView.selectedItems.map(\.name) == [created.lastPathComponent])
    }

    /// Cancelling at the conflict question moves nothing, so what was cut or
    /// copied can still be pasted.
    @MainActor private static func unfinishedPaste(in fixture: URL) async throws {
        let fm = FileManager.default
        let source = fixture.appendingPathComponent("paste-source")
        let occupied = fixture.appendingPathComponent("paste-occupied"), empty = fixture.appendingPathComponent("paste-empty")
        for directory in [source, occupied, empty] { try fm.createDirectory(at: directory, withIntermediateDirectories: false) }
        let file = source.appendingPathComponent("one.txt")
        try Data("source".utf8).write(to: file)
        try Data("occupied".utf8).write(to: occupied.appendingPathComponent("one.txt"))
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("paste-views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: source,
                                      viewPropertiesStore: store)
        defer { NSPasteboard.general.clearContents(); BrowserViewController.cutState = nil; wc.close(); try? store.flush() }
        wc.window?.setContentSize(NSSize(width: 1100, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let pane = wc.browser
        try await listed(pane, at: source, names: ["one.txt"])
        let peer = wc.tabs.currentPage.split(with: occupied)
        try await listed(peer, at: occupied, names: ["one.txt"])

        // A transfer announces its folders last, after the paste has settled.
        var settled = 0
        let observer = NotificationCenter.default.addObserver(forName: .tursoraDirectoriesChanged, object: nil, queue: nil) { note in
            let directories = note.userInfo?["directories"] as? [URL] ?? []
            if directories.contains(where: { $0.standardizedFileURL.path == source.standardizedFileURL.path }) { settled += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        func cancelledTransfer(_ context: String, _ start: () -> Void) async {
            settled = 0
            start()
            guard let task = peer.lastTransferTask, let row = TransferTasksWindowController.shared.row(for: task.id) else {
                check("\(context) starts a task", false); return
            }
            await waitUntil("\(context) asks about the taken name") { row.hasPendingConflict }
            row.conflictButtons[.cancel]?.performClick(nil)
            await waitUntil("\(context) settles") { task.snapshot.isTerminal && settled > 0 }
            check("\(context) was cancelled", task.snapshot.state == .cancelled && fm.fileExists(atPath: file.path))
        }

        pane.fileView.select(names: ["one.txt"])
        pane.copy(nil)
        wc.tabs.currentPage.activate(peer)
        wc.window?.makeFirstResponder(peer.focusView)
        await cancelledTransfer("Move Items Here") { peer.moveItemsHere(nil) }
        check("a cancelled Move Items Here leaves the clipboard", NSPasteboard.general.fileURLs.map(\.lastPathComponent) == ["one.txt"])

        pane.cut(nil)
        await cancelledTransfer("a cut paste") { peer.paste(nil) }
        check("a cancelled paste keeps the cut",
              BrowserViewController.cutState != nil && NSPasteboard.general.fileURLs.map(\.lastPathComponent) == ["one.txt"]
              && pane.fileList.cutURLs.count == 1)

        peer.navigate(to: empty)
        try await listed(peer, at: empty, names: [])
        peer.paste(nil)
        await expectEventually("the kept cut can be pasted elsewhere", timeout: 5) {
            fm.fileExists(atPath: empty.appendingPathComponent("one.txt").path) && !fm.fileExists(atPath: file.path)
                && NSPasteboard.general.fileURLs.isEmpty
        }
        check("a finished move ends the cut", BrowserViewController.cutState == nil && pane.fileList.cutURLs.isEmpty)
    }

    /// A listing ends a folder's URL in a slash. A pane's location may lack it,
    /// as an archive's root does, and so may the URL of an item that did not
    /// exist when it was made. Both must still find their row.
    @MainActor private static func foldersWithoutTrailingSlash(_ mode: ViewMode, in fixture: URL) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("typed-\(mode)")
        let source = fixture.appendingPathComponent("typed-source-\(mode)").appendingPathComponent("Pasted")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: source.appendingPathComponent("inside.txt"))
        let bare = URL(fileURLWithPath: root.path, isDirectory: false)
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("typed-\(mode).json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: bare,
                                      viewPropertiesStore: store)
        defer {
            for pane in wc.tabs.pages.flatMap(\.panes) { pane.cancelPendingRename(); pane.fileView.endRename(commit: false) }
            wc.window?.undoManager?.removeAllActions()
            wc.close()
            try? store.flush()
        }
        wc.window?.setContentSize(NSSize(width: 1100, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let pane = wc.browser
        try await listed(pane, at: root, names: [])
        pane.setViewMode(mode)
        func selected(_ pane: BrowserViewController) -> [String] { pane.fileView.selectedItems.map(\.name) }

        guard let created = pane.newFolder() else { fail("\(mode) New Folder works at a bare location") }
        await expectEventually("\(mode) New Folder at a bare location opens its name", timeout: 5,
                               detail: { "pending \(pane.hasPendingRename), selected \(selected(pane))" }) { pane.fileView.isRenaming }
        check("\(mode) the model finds the folder it just created", pane.model.node(for: created) != nil)
        pane.cancelPendingRename()
        pane.fileView.endRename(commit: false)

        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([source as NSURL])
        pane.paste(nil)
        await expectEventually("\(mode) a pasted folder is selected", timeout: 5, detail: { "selected \(selected(pane))" }) {
            pane.lastTransferTask?.snapshot.isTerminal == true && selected(pane) == ["Pasted"]
        }
        NSPasteboard.general.clearContents()

        pane.openSelection()
        try await listed(pane, at: root.appendingPathComponent("Pasted"), names: ["inside.txt"])
        pane.goBack()
        await expectEventually("\(mode) Back to a bare location selects the folder that was left", timeout: 5,
                               detail: { "selected \(selected(pane))" }) {
            pane.model.items.count == 2 && selected(pane) == ["Pasted"]
        }

        // The other pane is told where its selected folder went, also by Undo.
        let peer = wc.tabs.currentPage.split(with: bare)
        try await listed(peer, at: root, names: ["Pasted", "untitled folder"])
        peer.setViewMode(mode)
        guard let item = pane.model.items.first(where: { $0.name == "Pasted" }) else { fail("\(mode) the pasted folder is listed") }
        peer.fileView.select(urls: [item.url])
        pane.rename(item, to: "Renamed")
        await expectEventually("\(mode) the other pane's selection follows a renamed folder", timeout: 5,
                               detail: { "selected \(selected(peer))" }) { selected(peer) == ["Renamed"] }
        wc.window?.undoManager?.undo()
        await expectEventually("\(mode) and follows it back on Undo", timeout: 5,
                               detail: { "selected \(selected(peer))" }) { selected(peer) == ["Pasted"] }
    }

    /// Middle-click and ⌘-double-click open a folder in a background tab from
    /// every file view, and only a folder.
    @MainActor private static func backgroundTabGestures(in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("tab-gestures")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("file.txt"))
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("tab-gestures.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                      viewPropertiesStore: store)
        defer { wc.close(); try? store.flush() }
        wc.window?.setContentSize(NSSize(width: 1100, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let pane = wc.browser
        try await listed(pane, at: root, names: ["Folder", "file.txt"])
        guard let window = wc.window, let content = window.contentView else { fail("the gesture fixture has a window") }
        func hit(_ point: NSPoint) -> NSView? { content.hitTest(content.superview?.convert(point, from: nil) ?? point) }
        // NSEvent cannot make a middle-button press. One made from a CGEvent
        // belongs to no window, so its window location is its screen location.
        func middleClick(_ point: NSPoint) {
            let height = NSScreen.screens.first?.frame.height ?? 0
            guard let press = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                      mouseCursorPosition: CGPoint(x: point.x, y: height - point.y), mouseButton: .center),
                  let event = NSEvent(cgEvent: press), event.buttonNumber == 2,
                  hypot(event.locationInWindow.x - point.x, event.locationInWindow.y - point.y) < 1 else {
                check("a synthetic middle click lands where it is aimed", false, "\(point)"); return
            }
            hit(point)?.otherMouseDown(with: event)
        }
        func commandDoubleClick(_ point: NSPoint, clicks: ClosedRange<Int>) {
            for count in clicks {
                func event(_ type: NSEvent.EventType) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: point, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: count, pressure: 1)
                }
                guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
                // A cell that acts on the press leaves the release queued, and
                // the next control to track the mouse would take it for its own.
                if clicks.count == 2 { NSApp.postEvent(up, atStart: false) }
                hit(point)?.mouseDown(with: down)
            }
        }
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            content.layoutSubtreeIfNeeded()
            var opened: [String] = [], tabs: [String] = []
            pane.fileView.onOpen = { opened.append($0.name) }
            pane.fileView.onOpenInNewTab = { tabs.append($0.name) }
            func center(_ name: String) -> NSPoint? {
                guard let index = pane.model.items.firstIndex(where: { $0.name == name }) else { return nil }
                switch mode {
                case .details:
                    let table = pane.fileList.tableView, rect = table.rect(ofRow: index)
                    return table.convert(NSPoint(x: 120, y: rect.midY), to: nil)
                case .icons:
                    let cell = pane.iconGrid.collectionView.item(at: IndexPath(item: index, section: 0))
                    return cell.map { $0.view.convert(NSPoint(x: $0.view.bounds.midX, y: 20), to: nil) }
                case .columns:
                    let browser = pane.columnView.browser, rect = browser.frame(ofRow: index, inColumn: 0)
                    return browser.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
                }
            }
            guard let folder = center("Folder"), let file = center("file.txt") else { fail("\(mode) draws the gesture fixture") }
            let view = pane.fileView.focusView
            let blank: NSPoint = mode == .columns
                ? { let area = pane.columnView.browser.frame(ofColumn: 0), browser = pane.columnView.browser
                    return browser.convert(NSPoint(x: area.midX, y: browser.isFlipped ? area.maxY - 40 : area.minY + 40), to: nil) }()
                : view.convert(NSPoint(x: view.visibleRect.midX, y: view.visibleRect.maxY - 40), to: nil)
            middleClick(folder)
            check("\(mode) middle-click opens a folder in a background tab", tabs == ["Folder"] && opened.isEmpty,
                  "tabs \(tabs), opened \(opened)")
            middleClick(blank)
            check("\(mode) middle-click on blank space opens nothing", tabs == ["Folder"] && opened.isEmpty,
                  "tabs \(tabs), opened \(opened)")
            tabs = []
            // The grid acts on the second press by itself; its first press
            // belongs to the collection view's own selection tracking.
            let clicks = mode == .icons ? 2...2 : 1...2
            commandDoubleClick(folder, clicks: clicks)
            check("\(mode) ⌘-double-click opens a folder in a background tab", tabs == ["Folder"] && opened.isEmpty,
                  "tabs \(tabs), opened \(opened)")
            // The list hands a file to the pane as well, which opens no tab for it.
            guard mode != .details else { continue }
            tabs = []; opened = []
            commandDoubleClick(file, clicks: clicks)
            check("\(mode) ⌘-double-click still opens a file", tabs.isEmpty && opened == ["file.txt"],
                  "tabs \(tabs), opened \(opened)")
        }
    }

    @MainActor private static func listed(_ pane: BrowserViewController, at url: URL,
                                         after generation: Int = 0, names: Set<String>) async throws {
        try await requireEventually("directory listing arrives",
                                    detail: { "expected \(url.standardizedFileURL.path), generation > \(generation), names \(names.sorted()); \(listingDetail(pane))" }) {
            pane.currentURL?.standardizedFileURL.path == url.standardizedFileURL.path
                && pane.model.url?.standardizedFileURL.path == url.standardizedFileURL.path
                && pane.model.generation > generation && !pane.hasListingError
                && !pane.isPreparingArchive && !pane.model.isSearchResults
                && Set(pane.model.items.map(\.name)) == names
        }
    }

    @MainActor private static func listingDetail(_ pane: BrowserViewController) -> String {
        "current \(pane.currentURL?.standardizedFileURL.path ?? "nil"); model \(pane.model.url?.standardizedFileURL.path ?? "nil"); generation \(pane.model.generation); error \(pane.hasListingError); items \(pane.model.items.map { $0.url.standardizedFileURL.path }); selected \(pane.fileView.selectedItems.map { $0.url.standardizedFileURL.path }); task \(String(describing: pane.lastTransferTask?.snapshot.state))"
    }
}
