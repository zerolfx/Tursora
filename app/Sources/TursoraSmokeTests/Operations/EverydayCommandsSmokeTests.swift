import AppKit
@testable import TursoraKit

@MainActor
enum EverydayCommandsSmokeTests: FileSuite {
    nonisolated static let name = "Everyday commands"
    nonisolated static let checkPrefix = "everyday commands: "

    static func run() async throws {
        // None of these commands trashes anything. One that did would reach this Trash.
        let trash = try TrashFixture("everyday-trash")
        defer { trash.remove() }
        menuBindings()
        try await folderJournal()
        for mode in ViewMode.allCases { try await paneFlow(mode) }
        try await cutMarkers()
        try await cutElsewhereKeepsPlace()
        for mode in ViewMode.allCases { try await newFolderInSlowListing(mode) }
        try await unfinishedPaste()
        for mode in ViewMode.allCases { try await foldersWithoutTrailingSlash(mode) }
        try await backgroundTabGestures()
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

    private static func folderJournal() async throws {
        let workspace = try SmokeWorkspace("folder-journal")
        defer { workspace.remove() }
        let source = try workspace.file("original.txt", "original")
        let folder = try FileOperations.createFolder(in: workspace.root)
        let inside = folder.appendingPathComponent(source.lastPathComponent)
        let result: FileOperations.TransferResult = await withCheckedContinuation { continuation in
            FileOperations.transfer(TransferTask(sources: [source], destination: folder, kind: .move),
                                    conflict: { $1(.init(resolution: .cancel)) }) {
                continuation.resume(returning: $0)
            }
        }
        try require("folder fixture transfer succeeds", result.failures.isEmpty && result.moved.count == 1)
        let journal = try TransferJournal.includingCreatedDirectory(folder, after: result.journal)
        let redo = try journal.replay()
        try require("one journal restores the source and removes the empty folder",
                    exists(source) && !exists(folder))
        let undo = try redo.replay()
        try require("one journal re-creates the folder and moves its contents back",
                    !exists(source) && text(inside) == "original")
        let foreign = folder.appendingPathComponent("new-work.txt")
        try Data("keep".utf8).write(to: foreign)
        do {
            _ = try undo.replay()
            try require("foreign contents prevent folder undo", false)
        } catch let error as TransferReplayError {
            defer { for directory in error.recoveryDirectories { try? FileManager.default.removeItem(at: directory) } }
            try require("failed folder undo rolls back its earlier file moves",
                        !exists(source) && text(inside) == "original" && text(foreign) == "keep")
        }
    }

    private static func paneFlow(_ mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("everyday-pane")
        defer { workspace.remove() }
        let root = try workspace.folder("Files"), other = try workspace.folder("Other")
        let package = try workspace.folder("Files/Demo.app")
        let first = try workspace.file("Files/a.txt"), second = try workspace.file("Files/b.txt")
        for path in ["Files/hidden.dat", "Files/Demo.app/inside.txt"] { try workspace.file(path) }
        let incoming = try workspace.file("Other/incoming.txt")
        let wc = workspace.openWindow(at: root, key: true)
        let pane = wc.browser
        await listed(pane, at: root, names: ["a.txt", "b.txt", "hidden.dat", "Demo.app"])
        pane.setViewMode(mode)
        let peer = wc.tabs.currentPage.split(with: other)
        await listed(peer, at: other, names: ["incoming.txt"])
        wc.tabs.newTab(at: other)
        let background = wc.browser
        await listed(background, at: other, names: ["incoming.txt"])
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
        let deselect = menuItem(#selector(BrowserViewController.deselectAllFiles(_:)))
        let move = menuItem(#selector(BrowserViewController.moveItemsHere(_:)))
        try require("\(mode) file commands decline text-input focus", !pane.validateMenuItem(deselect) && !pane.validateMenuItem(move))
        pane.deselectAllFiles(nil)
        try require("\(mode) text focus cannot clear the file selection", pane.fileView.selectedItems.count == 2)
        wc.window?.makeFirstResponder(pane.focusView)

        let undo = wc.window!.undoManager!
        undo.removeAllActions()
        guard let empty = pane.newFolder() else { throw SmokeFailure("new folder failed") }
        pane.newItemRenamer.cancel()
        try require("\(mode) New Folder registers its own undo", undo.undoActionName == "New Folder")
        undo.undo()
        try require("\(mode) New Folder undo removes only its folder", !exists(empty) && exists(first))
        undo.redo()
        try require("\(mode) New Folder redo restores its folder", exists(empty))
        undo.undo()
        undo.removeAllActions()
        pane.nameFilter = "*.txt"
        let sourceGeneration = pane.model.generation
        pane.reload()
        await listed(pane, at: root, after: sourceGeneration, names: ["a.txt", "b.txt"])
        pane.fileView.select(names: ["a.txt", "b.txt"])
        wc.window?.makeFirstResponder(pane.focusView)
        let previousGroupingTask = pane.lastTask?.id
        pane.newFolderWithSelection(nil)
        try await requireEventually("\(mode) folder transfer completes", detail: { transferDetail(pane) }) {
            pane.lastTask?.id != previousGroupingTask
                && pane.lastTask?.snapshot.isTerminal == true
                && undo.undoActionName == "New Folder with Selection"
        }
        pane.newItemRenamer.cancel()
        pane.fileView.endRename(commit: false)
        let grouped = root.appendingPathComponent("untitled folder")
        try require("\(mode) New Folder with Selection moves the chosen files",
                    !exists(first) && names(in: grouped) == ["a.txt", "b.txt"])
        try require("\(mode) folder grouping clears only the active pane filter",
                    pane.nameFilter.isEmpty && samePath(peer.currentURL, other) && samePath(background.currentURL, other),
                    "filter \(pane.nameFilter); peer \(peer.currentURL?.path ?? "nil"); background \(background.currentURL?.path ?? "nil")")
        undo.undo()
        try require("\(mode) grouping undoes as one action", !exists(grouped) && exists(second))
        undo.redo()
        try require("\(mode) grouping redoes as one action", exists(grouped.appendingPathComponent("a.txt")))
        undo.undo()
        undo.removeAllActions()

        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([incoming as NSURL])
        wc.window?.makeFirstResponder(pane.focusView)
        try require("\(mode) Move Items Here accepts a copied file", pane.validateMenuItem(move))
        let previousMoveTask = pane.lastTask?.id
        pane.moveItemsHere(nil)
        let moved = root.appendingPathComponent(incoming.lastPathComponent)
        try await requireEventually("\(mode) Move Items Here completes", detail: { transferDetail(pane) }) {
            pane.lastTask?.id != previousMoveTask
                && pane.lastTask?.snapshot.isTerminal == true
                && exists(moved) && undo.undoActionName == "Move"
        }
        try require("\(mode) Move Items Here moves without a preceding Cut",
                    !exists(incoming) && NSPasteboard.general.fileURLs.isEmpty)
        undo.undo()
        try require("\(mode) Move Items Here can be undone", exists(incoming) && !exists(moved))
        undo.removeAllActions()

        pane.nameFilter = ""
        let unfilteredGeneration = pane.model.generation
        pane.reload()
        await listed(pane, at: root, after: unfilteredGeneration, names: ["a.txt", "b.txt", "hidden.dat", "Demo.app"])
        try require("\(mode) package appears at its full path",
                    pane.model.items.contains { samePath($0.url, package) }, "\(pane.model.items.map(\.url.path))")
        pane.fileView.select(urls: [package])
        wc.window?.makeFirstResponder(pane.focusView)
        let show = menuItem(#selector(BrowserViewController.showPackageContents(_:)))
        try require("\(mode) package command validates", pane.validateMenuItem(show))
        let packageGeneration = pane.model.generation
        pane.showPackageContents(nil)
        await listed(pane, at: package, after: packageGeneration, names: ["inside.txt"])
        try require("\(mode) package contents open inside the active pane",
                    pane.model.items.map(\.name) == ["inside.txt"]
                        && samePath(peer.currentURL, other) && samePath(background.currentURL, other),
                    "peer \(peer.currentURL?.path ?? "nil"); background \(background.currentURL?.path ?? "nil")")
    }

    /// The cut is app-wide, so every pane that shows the item dims it, and
    /// every one of them stops when the cut ends.
    private static func cutMarkers() async throws {
        let workspace = try SmokeWorkspace("cut-markers")
        defer { clearClipboard(); workspace.remove() }
        let root = workspace.root
        for name in ["one.txt", "two.txt"] { try workspace.file(name) }
        let wc = workspace.openWindow(key: true)
        let pane = wc.browser
        await listed(pane, at: root, names: ["one.txt", "two.txt"])
        let peer = wc.tabs.currentPage.split(with: root)
        await listed(peer, at: root, names: ["one.txt", "two.txt"])
        let background = wc.tabs.newTab(at: root, activate: false)
        await listed(background, at: root, names: ["one.txt", "two.txt"])
        for mode in ViewMode.allCases {
            for shown in [pane, peer, background] { shown.setViewMode(mode) }
            peer.fileView.select(names: ["two.txt"])
            pane.fileView.select(names: ["one.txt"])
            let cut = Set(pane.selectedURLs)
            pane.cut(nil)
            func marked(_ shown: BrowserViewController) -> Bool { shown.fileView.cutURLs == cut }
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
                  [pane, peer, background, late].allSatisfy { $0.fileView.cutURLs.isEmpty })

            // Something copied in another application ends the cut as well.
            pane.cut(nil)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("copied elsewhere", forType: .string)
            let after = wc.tabs.newTab(at: root, activate: false)
            check("\(mode) a tab opened after the clipboard was replaced dims nothing",
                  after.viewMode == mode && after.fileView.cutURLs.isEmpty,
                  "\(after.fileView.cutURLs.map(\.lastPathComponent))")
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
                      && [pane, peer, background].allSatisfy { $0.fileView.cutURLs.isEmpty },
                  NSPasteboard.general.string(forType: .string) ?? "no text")
        }
    }

    /// Another pane may be scrolled anywhere when a cut is made or ends. It
    /// stays there, in every direction and every column, with the cut item in
    /// it or not.
    private static func cutElsewhereKeepsPlace() async throws {
        let workspace = try SmokeWorkspace("cut-place")
        defer { clearClipboard(); workspace.remove() }
        let root = try workspace.folder("Place"), sub = try workspace.folder("Place/Sub"), away = try workspace.folder("Away")
        for name in (0..<200).map({ String(format: "f%03d.txt", $0) }) {
            try workspace.file("Place/\(name)")
            try workspace.file("Place/Sub/\(name)")
        }
        try workspace.file("Away/away.txt")
        let all = Set(names(in: root))
        // Wide enough for both columns of the other pane.
        let wc = workspace.openWindow(at: root, size: NSSize(width: 1300, height: 700), key: true)
        let pane = wc.browser
        await listed(pane, at: root, names: all)
        let peer = wc.tabs.currentPage.split(with: root)
        await listed(peer, at: root, names: all)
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
                    if !samePath(pane.currentURL, folder) {
                        await navigate(pane, to: folder, names: folder == away ? ["away.txt"] : all)
                    }
                    pane.fileView.select(names: [name])
                    pane.cut(nil)
                    check("\(mode) \(selection): cutting \(name) in one pane leaves the other scrolled where it was",
                          pane.fileView.cutURLs.count == 1 && peer.fileView.cutURLs == pane.fileView.cutURLs
                              && peer.scrollPosition.isClose(to: before), "\(peer.scrollPosition) instead of \(before)")
                    pane.copy(nil)
                    check("\(mode) \(selection): and so does the end of that cut",
                          peer.fileView.cutURLs.isEmpty && peer.scrollPosition.isClose(to: before),
                          "\(peer.scrollPosition) instead of \(before)")
                }
                check("\(mode) \(selection): the other pane's selection stays", peer.fileView.selectedItems.map(\.name) == selection)
            }
        }

        // Another application's Copy ends a cut without a word, so the pane
        // learns of it at its next change: here, on its way into a ZIP.
        let archive = try SmokeFixtures.writeZip("later.zip", in: workspace.root, [ZIPEntry("inside.txt")])
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        defer { AppPreferences.shared.experimentalZIPBrowsingEnabled = false }
        for mode in ViewMode.allCases {
            peer.setViewMode(mode)
            peer.fileView.select(names: ["f002.txt"])
            peer.cut(nil)
            wc.window?.contentView?.layoutSubtreeIfNeeded()
            var position = peer.scrollPosition
            if mode == .columns { position.columns = position.columns.mapValues { _ in 900 } } else { position.offset = 900 }
            peer.scrollPosition = position
            let before = peer.scrollPosition, marked = !peer.fileView.cutURLs.isEmpty
            NSPasteboard.general.clearContents()
            peer.navigate(to: archive)
            check("\(mode): a cut ended by another application leaves the rows in place while a ZIP opens",
                  marked && peer.isPreparingArchive && peer.fileView.cutURLs.isEmpty && peer.scrollPosition.isClose(to: before),
                  "\(peer.scrollPosition) instead of \(before)")
            peer.cancelArchiveOpening(nil)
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
                          && exists(item.url),
                      "renaming \(peer.fileView.isRenaming), \((wc.window?.firstResponder as? NSTextView)?.string ?? "no editor")")
            }
            peer.fileView.endRename(commit: false)
            check("\(mode): and the file keeps its name", exists(item.url))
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
    private static func newFolderInSlowListing(_ mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("slow-listing")
        defer { workspace.remove() }
        let root = workspace.root
        try workspace.file("one.txt")
        let provider = SmokeFixtures.HeldProvider(root: root)
        let wc = workspace.openWindow(provider: provider, key: true)
        let pane = wc.browser
        await listed(pane, at: root, names: ["one.txt"])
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
                               detail: { "pending \(pane.newItemRenamer.isPending), selected \(pane.fileView.selectedItems.map(\.name))" }) {
            pane.fileView.isRenaming
        }
        check("\(mode) the editor holds that name", (wc.window?.firstResponder as? NSTextView)?.string == created.lastPathComponent
              && pane.fileView.selectedItems.map(\.name) == [created.lastPathComponent])
    }

    /// Cancelling at the conflict question moves nothing, so what was cut or
    /// copied can still be pasted.
    private static func unfinishedPaste() async throws {
        let workspace = try SmokeWorkspace("unfinished-paste")
        defer { clearClipboard(); workspace.remove() }
        let source = try workspace.folder("Source"), occupied = try workspace.folder("Occupied")
        let empty = try workspace.folder("Empty")
        let file = try workspace.file("Source/one.txt", "source")
        try workspace.file("Occupied/one.txt", "occupied")
        let wc = workspace.openWindow(at: source, key: true)
        let pane = wc.browser
        await listed(pane, at: source, names: ["one.txt"])
        let peer = wc.tabs.currentPage.split(with: occupied)
        await listed(peer, at: occupied, names: ["one.txt"])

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
            guard let task = peer.lastTask, let row = TransferTasksWindowController.shared.row(for: task.id) else {
                fail("\(context) starts a task")
            }
            await waitUntil("\(context) asks about the taken name") { row.hasPendingConflict }
            row.conflictButtons[.cancel]?.performClick(nil)
            await waitUntil("\(context) settles") { task.snapshot.isTerminal && settled > 0 }
            check("\(context) was cancelled", task.snapshot.state == .cancelled && exists(file))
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
              !FileClipboard.cutURLs.isEmpty && NSPasteboard.general.fileURLs.map(\.lastPathComponent) == ["one.txt"]
              && pane.fileView.cutURLs.count == 1)

        await navigate(peer, to: empty, names: [])
        peer.paste(nil)
        await expectEventually("the kept cut can be pasted elsewhere", timeout: 5) {
            exists(empty.appendingPathComponent("one.txt")) && !exists(file) && NSPasteboard.general.fileURLs.isEmpty
        }
        check("a finished move ends the cut", FileClipboard.cutURLs.isEmpty && pane.fileView.cutURLs.isEmpty)
    }

    /// A listing ends a folder's URL in a slash. A pane's location may lack it,
    /// as an archive's root does, and so may the URL of an item that did not
    /// exist when it was made. Both must still find their row.
    private static func foldersWithoutTrailingSlash(_ mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("bare-folder")
        defer { workspace.remove() }
        let root = try workspace.folder("Typed")
        let bare = URL(fileURLWithPath: root.path, isDirectory: false)
        let source = URL(fileURLWithPath: try workspace.folder("Elsewhere/Pasted").path, isDirectory: false)
        try workspace.file("Elsewhere/Pasted/inside.txt")
        let wc = workspace.openWindow(at: bare, key: true)
        let pane = wc.browser
        await listed(pane, at: root, names: [])
        pane.setViewMode(mode)
        func selected(_ pane: BrowserViewController) -> [String] { pane.fileView.selectedItems.map(\.name) }

        guard let created = pane.newFolder() else { fail("\(mode) New Folder works at a bare location") }
        await expectEventually("\(mode) New Folder at a bare location opens its name", timeout: 5,
                               detail: { "pending \(pane.newItemRenamer.isPending), selected \(selected(pane))" }) { pane.fileView.isRenaming }
        check("\(mode) the model finds the folder it just created", pane.model.node(for: created) != nil)
        pane.newItemRenamer.cancel()
        pane.fileView.endRename(commit: false)

        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([source as NSURL])
        pane.paste(nil)
        await expectEventually("\(mode) a pasted folder is selected", timeout: 5, detail: { "selected \(selected(pane))" }) {
            pane.lastTask?.snapshot.isTerminal == true && selected(pane) == ["Pasted"]
        }
        NSPasteboard.general.clearContents()

        pane.fileView.openSelection()
        await listed(pane, at: root.appendingPathComponent("Pasted"), names: ["inside.txt"])
        pane.goBack()
        await expectEventually("\(mode) Back to a bare location selects the folder that was left", timeout: 5,
                               detail: { "selected \(selected(pane))" }) {
            pane.model.items.count == 2 && selected(pane) == ["Pasted"]
        }

        // The other pane is told where its selected folder went, also by Undo.
        let peer = wc.tabs.currentPage.split(with: bare)
        await listed(peer, at: root, names: ["Pasted", "untitled folder"])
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
    private static func backgroundTabGestures() async throws {
        let workspace = try SmokeWorkspace("tab-gestures")
        defer { workspace.remove() }
        try workspace.folder("Folder")
        try workspace.file("file.txt", "x")
        let wc = workspace.openWindow(key: true)
        let pane = wc.browser
        await listed(pane, at: workspace.root, names: ["Folder", "file.txt"])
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
                fail("a synthetic middle click lands where it is aimed", "\(point)")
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

    /// The cut is app-wide, so it outlives the window it was made in.
    private static func clearClipboard() {
        FileClipboard.clear()
    }

    private static func transferDetail(_ pane: BrowserViewController) -> String {
        "task \(String(describing: pane.lastTask?.snapshot.state)); undo \(pane.view.window?.undoManager?.undoActionName ?? "nil"); "
            + "items \(pane.model.items.map(\.name))"
    }
}
