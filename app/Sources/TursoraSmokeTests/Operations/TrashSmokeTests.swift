import AppKit
@testable import TursoraKit

/// Trash: the pure location and journal helpers first, then the real pane in
/// both file views — trashing through the browser, browsing the Trash with a
/// split pane, a second tab, a filter and grouping, Put Back with undo/redo,
/// the disabled reasons, Empty Trash through the injected confirmation hook,
/// and the refused-listing banner.
///
/// Every check runs against a `TrashFixture`, never the real `~/.Trash`.
@MainActor
enum TrashSmokeTests: FileSuite {
    nonisolated static let name = "Trash"
    nonisolated static let checkPrefix = "trash: "

    static func run() async throws {
        try pureLocations()
        pureWording()
        menuBinding()
        purePutBackRules()
        try journalFile()
        try linkOrigins()
        for mode: ViewMode in [.details, .icons] { try await paneFlow(mode: mode) }
        for mode in ViewMode.allCases { try await contextTargets(mode: mode) }
        try await dropsOnTrash()
        try await emptyTrashSurvivors()
        try await closedTabPutBack()
        try await accessBanner()
    }

    // MARK: - Pure: where the Trash is

    private static func pureLocations() throws {
        let fixture = try TrashFixture("trash-locations")
        defer { fixture.remove() }
        let trash = fixture.trash, other = fixture.root.appendingPathComponent("Trash elsewhere")

        check("canonical path drops a trailing slash",
              TrashLocation.canonicalPath(URL(fileURLWithPath: "/var/tmp/", isDirectory: true))
              == TrashLocation.canonicalPath(URL(fileURLWithPath: "/var/tmp")))
        check("canonical path resolves a symlinked prefix Foundation leaves alone",
              TrashLocation.canonicalPath(URL(fileURLWithPath: "/tmp/a/b")) == "/private/tmp/a/b",
              TrashLocation.canonicalPath(URL(fileURLWithPath: "/tmp/a/b")))
        check("canonical path resolves an existing symlinked directory",
              TrashLocation.canonicalPath(URL(fileURLWithPath: "/tmp")) == "/private/tmp",
              TrashLocation.canonicalPath(URL(fileURLWithPath: "/tmp")))
        check("canonical path removes dot segments",
              TrashLocation.canonicalPath(URL(fileURLWithPath: "/private/tmp/a/./b")) == "/private/tmp/a/b")

        check("the trash root is a trash directory", TrashLocation.isTrashDirectory(trash))
        check("a folder inside the trash is not the trash directory itself",
              !TrashLocation.isTrashDirectory(trash.appendingPathComponent("inner")))
        check("the root contains itself", TrashLocation.isInTrash(trash))
        check("a descendant resolves to its root", TrashLocation.isInTrash(trash.appendingPathComponent("inner/leaf.txt")))
        check("a sibling sharing the path prefix is outside the trash", !TrashLocation.isInTrash(other))
        check("an unrelated folder is outside the trash", !TrashLocation.isInTrash(fixture.root))

        check("the override replaces the user trash", TrashLocation.userTrash()?.path == trash.standardizedFileURL.path)
        TrashLocation.userTrashOverride = nil
        check("membership follows the override", !TrashLocation.isTrashDirectory(trash) && !TrashLocation.isInTrash(trash))
        check("without an override the user trash is ~/.Trash",
              TrashLocation.userTrash()?.lastPathComponent == ".Trash",
              TrashLocation.userTrash()?.path ?? "nil")
        check("the path compared without looking the Trash up is the same one",
              TrashLocation.userTrash()?.path == TrashLocation.userTrashPath().path, TrashLocation.userTrashPath().path)

        check("EACCES is a permission failure",
              TrashLocation.isPermissionDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        check("EPERM is a permission failure",
              TrashLocation.isPermissionDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))
        check("Cocoa's no-permission error counts",
              TrashLocation.isPermissionDenied(CocoaError(.fileReadNoPermission)))
        check("a wrapped POSIX denial counts",
              TrashLocation.isPermissionDenied(NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                                                       userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])))
        check("a missing folder is not a permission failure",
              !TrashLocation.isPermissionDenied(CocoaError(.fileNoSuchFile))
              && !TrashLocation.isPermissionDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
        check("the privacy target is Full Disk Access",
              TrashLocation.privacySettingsURL.absoluteString
              == "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
    }

    /// NSMenu ignores Shift for a ⌫ key equivalent, so Empty Trash ships unbound
    /// (D74). Probed with a standalone AppKit program; kept here so the reason
    /// fails loudly if someone gives the destructive command a shortcut again.
    private static func menuBinding() {
        guard let empty = NSApp.mainMenu?.firstItem(action: #selector(BrowserViewController.emptyTrash(_:))) else {
            fail("the Empty Trash menu item exists")
        }
        check("Empty Trash ships without a key equivalent", empty.keyEquivalent.isEmpty,
              "keyEquivalent=\(empty.keyEquivalent.unicodeScalars.map { "U+\(String($0.value, radix: 16))" }.joined())")
        let probe = NSMenu()
        probe.autoenablesItems = false
        let shifted = NSMenuItem(title: "probe", action: nil, keyEquivalent: "\u{8}")
        shifted.keyEquivalentModifierMask = [.command, .shift]
        probe.addItem(shifted)
        let plainBackspace = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                             timestamp: 0, windowNumber: 0, context: nil,
                                             characters: "\u{8}", charactersIgnoringModifiers: "\u{8}",
                                             isARepeat: false, keyCode: 51)!
        check("AppKit still ignores Shift for a Backspace key equivalent",
              probe.performKeyEquivalent(with: plainBackspace),
              "if this fails AppKit changed and D74 can be revisited")
    }

    /// Finder's own strings, from Localizable (see docs/research/trash.md).
    private static func pureWording() {
        check("the place uses Finder's name", TrashLocation.placeName == "Trash")
        check("the File menu row is Finder's A3 wording", TrashLocation.emptyTrashMenuTitle == "Empty Trash…")
        check("the confirmation is Finder's A15 wording",
              TrashLocation.emptyTrashMessageText == "Are you sure you want to permanently erase the items in the Trash?")
        check("the informative text is Finder's A16 wording",
              TrashLocation.emptyTrashInformativeText == "You can’t undo this action.")
        check("the confirm button is Finder's N157 wording", TrashLocation.emptyTrashButtonTitle == "Empty Trash")
        check("Put Back is Finder's N153.1 wording", TrashLocation.putBackTitle == "Put Back")
        check("the status context matches the pane label", TrashLocation.statusContext == "Trash")
    }

    // MARK: - Pure: the Put Back rule

    private static func purePutBackRules() {
        let origin = URL(fileURLWithPath: "/parent/report.pdf")
        // deletingLastPathComponent keeps the directory URL's trailing slash,
        // so the expectation is built the same way the rule builds it.
        let parent = origin.deletingLastPathComponent()
        check("a known origin with a live parent and a free name can go back",
              TrashOrigins.putBack(origin: origin, parentExists: true, destinationOccupied: false)
              == .available(origin))
        check("no journal entry means an unknown origin",
              TrashOrigins.putBack(origin: nil, parentExists: true, destinationOccupied: false) == .unknownOrigin)
        check("a vanished parent blocks Put Back",
              TrashOrigins.putBack(origin: origin, parentExists: false, destinationOccupied: false)
              == .missingParent(parent))
        check("a taken name blocks Put Back",
              TrashOrigins.putBack(origin: origin, parentExists: true, destinationOccupied: true)
              == .nameTaken(origin))
        check("a vanished parent wins over a taken name",
              TrashOrigins.putBack(origin: origin, parentExists: false, destinationOccupied: true)
              == .missingParent(parent))
        check("only the available case carries a destination",
              TrashOrigins.putBack(origin: origin, parentExists: true, destinationOccupied: false).destination == origin
              && TrashOrigins.PutBack.unknownOrigin.destination == nil)
        check("available has no reason and every refusal explains itself",
              TrashOrigins.PutBack.available(origin).reason == nil
              && TrashOrigins.PutBack.unknownOrigin.reason?.contains("Tursora moved to the Trash") == true
              && TrashOrigins.PutBack.missingParent(parent).reason?.contains("“parent”") == true
              && TrashOrigins.PutBack.nameTaken(origin).reason?.contains("“report.pdf”") == true)
    }

    // MARK: - The journal file

    private static func journalFile() throws {
        let fm = FileManager.default
        let fixture = try TrashFixture("trash-journal")
        defer { fixture.remove() }
        let origin = fixture.origin, trash = fixture.trash
        let file = fixture.root.appendingPathComponent("TrashOrigins.json")
        let journal = TrashOrigins(fileURL: file)
        check("a fresh journal is empty and writes nothing", journal.entries.count == 0 && !exists(file))

        let trashedA = try fixture.file("Trash/a.txt"), trashedB = try fixture.file("Trash/b.txt")
        journal.record([(original: origin.appendingPathComponent("a.txt"), trashed: trashedA),
                        (original: origin.appendingPathComponent("b.txt"), trashed: trashedB)])
        check("recording keeps one entry per trashed item", journal.entries.count == 2)
        check("the journal answers with the original path",
              journal.origin(ofTrashed: trashedA)?.path == origin.appendingPathComponent("a.txt").path,
              journal.origin(ofTrashed: trashedA)?.path ?? "nil")
        check("an item Tursora never trashed has no origin",
              journal.origin(ofTrashed: trash.appendingPathComponent("stranger.txt")) == nil)
        check("the journal is written to its injected file", exists(file))

        let reloaded = TrashOrigins(fileURL: file)
        check("a new instance reads the same entries back",
              reloaded.entries.count == 2 && reloaded.origin(ofTrashed: trashedB)?.lastPathComponent == "b.txt")
        check("entries sort newest first and carry both paths",
              Set(reloaded.entries.map(\.trashedPath))
              == Set([TrashLocation.canonicalPath(trashedA), TrashLocation.canonicalPath(trashedB)]))

        check("a live parent with a free name is available",
              journal.putBack(for: trashedA) == .available(origin.appendingPathComponent("a.txt")))
        try fixture.file("origin/b.txt")
        check("an occupied original path is refused",
              journal.putBack(for: trashedB) == .nameTaken(origin.appendingPathComponent("b.txt")))
        check("an item with no entry is refused as unknown",
              journal.putBack(for: trash.appendingPathComponent("stranger.txt")) == .unknownOrigin)

        journal.forget([trashedA])
        check("forgetting one entry leaves the other", journal.entries.count == 1 && journal.origin(ofTrashed: trashedA) == nil)

        journal.record([(original: origin.appendingPathComponent("a.txt"), trashed: trashedA)])
        try fm.removeItem(at: trashedA)
        journal.pruneMissing(under: trash)
        check("pruning drops entries whose trashed item is gone", journal.entries.map(\.trashedPath) == [TrashLocation.canonicalPath(trashedB)])

        try fm.removeItem(at: trashedB)
        journal.pruneMissing(under: trash)
        check("emptying the trash forgets every entry under it", journal.entries.count == 0)

        let limitJournal = TrashOrigins(fileURL: fixture.root.appendingPathComponent("limit.json"))
        let overflow = TrashOrigins.entryLimit + 10
        limitJournal.record((0..<overflow).map {
            (original: origin.appendingPathComponent("o\($0)"), trashed: trash.appendingPathComponent("t\($0)"))
        })
        check("the journal never grows past its entry limit", limitJournal.entries.count == TrashOrigins.entryLimit,
              "\(limitJournal.entries.count)")
    }

    /// A symbolic link in the Trash is the item that was trashed. Two links to
    /// one target, or a link beside its target, are separate items.
    private static func linkOrigins() throws {
        let fm = FileManager.default
        let fixture = try TrashFixture("trash-links")
        defer { fixture.remove() }
        let target = try fixture.file("target.txt"), real = try fixture.file("A/real.txt")
        let links = [try fixture.folder("A").appendingPathComponent("l1"), try fixture.folder("B").appendingPathComponent("l2")]
        let beside = fixture.root.appendingPathComponent("A/zlink.txt")
        for link in links { try fm.createSymbolicLink(at: link, withDestinationURL: target) }
        try fm.createSymbolicLink(atPath: beside.path, withDestinationPath: "real.txt")

        let journal = TrashOrigins(fileURL: fixture.root.appendingPathComponent("TrashOrigins.json"))
        guard case .trashed(let moved) = FileOperations.trash(links + [real, beside]).change else { fail("the links are trashed") }
        journal.record(moved)
        func verdicts() -> [String] { moved.map { journal.putBack(for: $0.trashed).destination?.path ?? "none" } }
        let expected = (links + [real, beside]).map(\.path)
        check("each trashed link keeps its own entry", journal.entries.count == 4, "\(journal.entries.map(\.trashedPath))")
        check("each link and its target go back to their own paths", verdicts() == expected, "\(verdicts())")
        try fm.removeItem(at: target)
        journal.pruneMissing(under: fixture.trash)
        check("a link keeps its origin when its target is gone",
              verdicts() == expected, "\(verdicts())")
        journal.forget([moved[0].trashed])
        check("forgetting a link forgets nothing else", journal.entries.count == 3 && journal.origin(ofTrashed: moved[0].trashed) == nil
              && Array(verdicts().dropFirst()) == Array(expected.dropFirst()), "\(verdicts())")
    }

    // MARK: - The pane, in both views

    private static func paneFlow(mode: ViewMode) async throws {
        let fixture = try TrashFixture("trash-pane")
        defer { fixture.remove() }
        let origin = fixture.origin, trash = fixture.trash, keep = try fixture.folder("keep")
        let originalA = try fixture.file("origin/a.txt"), originalB = try fixture.file("origin/b.txt")
        let originalC = try fixture.file("keep/c.txt")
        let trashedA = trash.appendingPathComponent("a.txt"), trashedB = trash.appendingPathComponent("b.txt")
        let trashedC = trash.appendingPathComponent("c.txt")
        // Trashed outside Tursora: no journal entry, so no Put Back.
        let stranger = try fixture.file("Trash/stranger.txt")

        let wc = fixture.workspace.openWindow(at: origin, key: true)
        let browser = wc.browser
        await listed(browser, at: origin, names: ["a.txt", "b.txt"])
        browser.setViewMode(mode)

        // The sidebar offers the Trash at the end of Locations.
        let locations = wc.places.sections.first { $0.title == "Locations" }
        check("\(mode): Locations ends with a non-removable Trash place",
              locations?.places.last?.name == "Trash"
              && locations?.places.last?.url.path == trash.standardizedFileURL.path
              && locations?.places.last?.symbolName == "trash"
              && locations?.places.last?.isRemovable == false,
              locations?.places.map(\.name).joined(separator: ",") ?? "nil")

        // 1. Trash two files through the browser; the journal records both.
        browser.fileView.select(names: ["a.txt", "b.txt"])
        browser.moveToTrash(nil)
        await waitUntil("\(mode) both files reach the fixture trash") { exists(trashedA) && exists(trashedB) }
        check("\(mode): trashing moved both files into the injected trash",
              names(in: origin).isEmpty && Set(names(in: trash)).isSuperset(of: ["a.txt", "b.txt"]),
              "\(names(in: trash))")
        check("\(mode): the journal recorded both origins",
              fixture.recordedOrigin(of: "a.txt") == originalA.path && fixture.recordedOrigin(of: "b.txt") == originalB.path)

        // A file whose original name is taken again once it is restored.
        let keepBrowser = wc.tabs.newTab(at: keep, activate: false)
        await listed(keepBrowser, at: keep, names: ["c.txt"])
        keepBrowser.fileView.select(names: ["c.txt"])
        keepBrowser.moveToTrash(nil)
        await waitUntil("\(mode) the second tab's file reaches the trash") { exists(trashedC) }
        try fixture.file("keep/c.txt", "new c")
        check("\(mode): a second tab trashes into the same journal", fixture.recordedOrigin(of: "c.txt") == originalC.path)

        // 2. Browse the trash: an ordinary listing, with its own status context.
        await navigate(browser, to: trash, names: ["a.txt", "b.txt", "c.txt", "stranger.txt"])
        check("\(mode): the pane knows it is in the Trash",
              browser.isBrowsingTrash && browser.currentURL.map(TrashLocation.isInTrash) == true)
        check("\(mode): the trash lists its items",
              Set(browser.model.items.map(\.name)) == ["a.txt", "b.txt", "c.txt", "stranger.txt"],
              "\(browser.model.items.map(\.name))")
        check("\(mode): the status bar shows the Trash context",
              browser.statusBar.statusText.hasPrefix("Trash — "), browser.statusBar.statusText)

        // Split pane, filter and grouping all keep working.
        let peer = wc.tabs.currentPage.split(with: trash)
        await listed(peer, at: trash, names: ["a.txt", "b.txt", "c.txt", "stranger.txt"])
        check("\(mode): the other pane also reports the Trash", peer.isBrowsingTrash)
        wc.tabs.currentPage.activate(browser)
        browser.nameFilter = "*.txt"
        browser.setGroupKey(.kind)
        await waitUntil("\(mode) the filtered, grouped trash listing settles") { browser.model.items.count == 4 }
        check("\(mode): filtering and grouping work inside the Trash",
              browser.isFiltering && browser.groupKey == .kind && browser.model.items.count == 4)

        // 3. What Finder allows and refuses in the Trash.
        browser.fileView.select(names: ["a.txt"])
        await waitUntil("\(mode) the trashed item is selected") { browser.fileView.selectedItems.map(\.name) == ["a.txt"] }
        func validates(_ selector: Selector) -> Bool {
            browser.validateMenuItem(menuItem(selector))
        }
        check("\(mode): New Folder, Paste and Compress are refused in the Trash",
              !browser.canModifyCurrentLocation && !validates(#selector(BrowserViewController.paste(_:)))
              && !validates(#selector(MainWindowController.compressSelection(_:)))
              && !wc.validateMenuItem(menuItem(#selector(MainWindowController.newFolder(_:)))))
        check("\(mode): Rename, Duplicate, Cut and Move to Trash are refused",
              !validates(#selector(BrowserViewController.renameSelection(_:)))
              && !validates(#selector(BrowserViewController.duplicate(_:)))
              && !validates(#selector(BrowserViewController.cut(_:)))
              && !validates(#selector(BrowserViewController.moveToTrash(_:))))
        func offers(_ action: FileCommand) -> Bool {
            let item = menuItem(#selector(MainWindowController.performFileAction(_:)))
            item.representedObject = action.rawValue
            return wc.validateMenuItem(item)
        }
        check("\(mode): the Actions menu refuses Rename, Duplicate and Move to Trash",
              !offers(.rename) && !offers(.duplicate) && !offers(.trash) && offers(.copy) && offers(.getInfo),
              "rename=\(offers(.rename)) duplicate=\(offers(.duplicate)) trash=\(offers(.trash))")
        check("\(mode): the command palette refuses Rename in the Trash",
              !KeyCommand.rename.isEnabled(wc))
        check("\(mode): Copy, Quick Look, Get Info and Delete Immediately stay available",
              validates(#selector(BrowserViewController.copy(_:)))
              && validates(#selector(BrowserViewController.quickLook(_:)))
              && validates(#selector(BrowserViewController.deletePermanently(_:)))
              && wc.validateMenuItem(menuItem(#selector(MainWindowController.getInfo(_:)))))
        check("\(mode): the view refuses to start an inline rename", !browser.fileView.allowsRenaming)
        check("\(mode): New Folder is refused in the Trash", browser.newFolder() == nil)
        check("\(mode): a refused New Folder arms no inline edit", !browser.newItemRenamer.isPending && !browser.fileView.isRenaming)
        browser.duplicate(nil)
        check("\(mode): the refused commands changed nothing on disk",
              Set(names(in: trash)) == ["a.txt", "b.txt", "c.txt", "stranger.txt"], "\(names(in: trash))")

        // 4. The Trash's context menus.
        let itemMenu = browser.buildContextMenu(for: browser.fileView.selectedItems)
        let itemTitles = itemMenu.items.map(\.title)
        check("\(mode): the item menu offers Put Back, Delete Immediately… and Empty Trash…",
              itemTitles.contains("Put Back") && itemTitles.contains("Delete Immediately…")
              && itemTitles.contains("Empty Trash…"), itemTitles.joined(separator: ","))
        check("\(mode): the item menu drops Rename, Duplicate, Compress and Move to Trash",
              !itemTitles.contains { $0.hasPrefix("Rename") || $0.hasPrefix("Compress") }
              && !itemTitles.contains("Duplicate") && !itemTitles.contains("Move to Trash"),
              itemTitles.joined(separator: ","))
        let backgroundTitles = browser.buildContextMenu(for: []).items.map(\.title)
        check("\(mode): the background menu offers Empty Trash… and no New Folder or Paste",
              backgroundTitles.contains("Empty Trash…") && !backgroundTitles.contains("New Folder")
              && !backgroundTitles.contains("Paste"), backgroundTitles.joined(separator: ","))

        // 5. Put Back, with undo and redo.
        check("\(mode): Put Back is enabled for a recorded item",
              browser.putBackEnablement(for: [trashedA]).enabled)
        browser.putBackSelection(nil)
        await waitUntil("\(mode) a.txt returns to its original folder") { exists(originalA) }
        check("\(mode): Put Back restored the item to its original path",
              names(in: origin) == ["a.txt"] && !exists(trashedA),
              "\(names(in: origin)) / \(names(in: trash))")
        check("\(mode): the journal entry is gone once the item is back", fixture.recordedOrigin(of: "a.txt") == nil)

        guard let undo = wc.window?.undoManager else { fail("\(mode): the window has an undo manager") }
        check("\(mode): undo names the operation Put Back", undo.canUndo && undo.undoActionName == "Put Back",
              undo.undoActionName)
        undo.undo()
        await waitUntil("\(mode) undo returns a.txt to the trash") { exists(trashedA) }
        check("\(mode): ⌘Z puts the item back in the Trash at the same path",
              names(in: origin).isEmpty && exists(trashedA))
        check("\(mode): undo restores the journal entry", fixture.recordedOrigin(of: "a.txt") == originalA.path)
        check("\(mode): redo is available", undo.canRedo)
        undo.redo()
        await waitUntil("\(mode) redo restores a.txt again") { exists(originalA) }
        check("\(mode): redo puts the item back again and drops the entry",
              names(in: origin) == ["a.txt"] && fixture.recordedOrigin(of: "a.txt") == nil)

        // 6. The three reasons Put Back is disabled.
        await waitUntil("\(mode) the trash listing settles after the restore") { browser.model.items.count == 3 }
        browser.fileView.select(names: ["stranger.txt"])
        await waitUntil("\(mode) the stranger is selected") { browser.fileView.selectedItems.map(\.name) == ["stranger.txt"] }
        let unknown = browser.putBackEnablement(for: [stranger])
        check("\(mode): an item Tursora never trashed has Put Back disabled with a reason",
              !unknown.enabled && unknown.tooltip?.contains("Only items Tursora moved to the Trash") == true,
              unknown.tooltip ?? "nil")
        let taken = browser.putBackEnablement(for: [trashedC])
        check("\(mode): a retaken name disables Put Back with its own reason",
              !taken.enabled && taken.tooltip?.contains("already in the folder it came from") == true,
              taken.tooltip ?? "nil")
        try FileManager.default.removeItem(at: origin)
        let orphan = browser.putBackEnablement(for: [trashedB])
        check("\(mode): a vanished original folder disables Put Back with its own reason",
              !orphan.enabled && orphan.tooltip?.contains("no longer exists") == true, orphan.tooltip ?? "nil")
        let disabledRow = browser.buildContextMenu(for: browser.fileView.selectedItems)
            .items.first { $0.title == "Put Back" }
        check("\(mode): the contextual Put Back row is disabled and carries the reason",
              disabledRow?.isEnabled == false && disabledRow?.toolTip?.isEmpty == false,
              disabledRow?.toolTip ?? "nil")
        browser.putBack([trashedB])
        check("\(mode): a refused Put Back moves nothing", exists(trashedB))

        // 7. Empty Trash — Cancel first, then confirm.
        let menuRow = menuItem(#selector(BrowserViewController.emptyTrash(_:)))
        check("\(mode): File ▸ Empty Trash… is enabled and uses Finder's wording",
              browser.validateMenuItem(menuRow) && menuRow.title == "Empty Trash…", menuRow.title)
        BrowserViewController.emptyTrashConfirmation = { _ in false }
        await emptied(browser)
        check("\(mode): cancelling the confirmation keeps every item",
              Set(names(in: trash)) == ["b.txt", "c.txt", "stranger.txt"], "\(names(in: trash))")
        BrowserViewController.emptyTrashConfirmation = { _ in true }
        await emptied(browser)
        check("\(mode): Empty Trash removed every top-level item", names(in: trash).isEmpty, "\(names(in: trash))")
        check("\(mode): Empty Trash forgot every journal entry under it",
              fixture.recordedOrigin(of: "b.txt") == nil && fixture.recordedOrigin(of: "c.txt") == nil)
        await waitUntil("\(mode) the emptied trash shows no rows") { browser.model.items.isEmpty }
        check("\(mode): the pane shows the empty Trash and dims Empty Trash…",
              browser.model.items.isEmpty && !browser.canEmptyTrash)

        // Leaving the Trash restores the ordinary rules.
        try fixture.folder("origin")
        await navigate(browser, to: origin)
        check("\(mode): leaving the Trash restores New Folder, renaming and the plain status bar",
              browser.canModifyCurrentLocation && browser.fileView.allowsRenaming && !browser.isBrowsingTrash
              && !browser.statusBar.statusText.contains("Trash"), browser.statusBar.statusText)

        // The view a pane had in the Trash may be away when it leaves, and the
        // next one may never have been there.
        await navigate(browser, to: trash)
        for other in ViewMode.allCases {
            browser.setViewMode(other)
            check("\(mode): switching to \(other) in the Trash refuses renaming too", !browser.fileView.allowsRenaming)
        }
        browser.setViewMode(mode)
        // What a search from there finds is in the Trash too.
        browser.startSearch(SearchRequest(rootURL: trash, name: "a"))
        browser.zoom(by: 1)
        check("\(mode): zooming the results of a search in the Trash refuses renaming too",
              browser.isSearching && !browser.fileView.allowsRenaming)
        await navigate(browser, to: origin)
        for other in ViewMode.allCases {
            browser.setViewMode(other)
            check("\(mode): switching to \(other) outside the Trash can rename", browser.fileView.allowsRenaming)
        }
    }

    /// A right-click outside the selection leaves the selection alone in the
    /// list and the columns, so a command has to use the clicked item.
    private static func contextTargets(mode: ViewMode) async throws {
        let fixture = try TrashFixture("trash-context")
        defer { fixture.remove() }
        let origin = fixture.origin, trash = fixture.trash
        let files = ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt"]
        for name in files { try fixture.file("origin/\(name)") }
        try fixture.folder("origin/folder")
        for name in ["A.txt", "B.txt", "C.txt"] { try fixture.file("Trash/\(name)") }
        let browser = fixture.workspace.openWindow(at: origin, key: true).browser
        await listed(browser, at: origin, names: Set(files + ["folder"]))
        browser.setViewMode(mode)

        /// Builds the menu for `names` and performs one of its rows.
        func perform(_ title: String, on names: [String]) {
            let menu = browser.buildContextMenu(for: browser.model.items.filter { names.contains($0.name) })
            guard let row = menu.items.first(where: { $0.title == title }), let action = row.action else {
                fail("\(mode): the context menu has \(title)", menu.items.map(\.title).joined(separator: ","))
            }
            check("\(mode): \(title) is enabled for \(names.joined(separator: ", "))", row.isEnabled)
            NSApp.sendAction(action, to: row.target, from: row)
        }
        func selection() -> [String] { browser.fileView.selectedItems.map(\.name).sorted() }

        browser.fileView.select(names: ["a.txt"])
        perform("Move to Trash", on: ["d.txt"])
        check("\(mode): the clicked item is trashed",
              names(in: origin) == (files + ["folder"]).filter { $0 != "d.txt" }.sorted(), "\(names(in: origin))")
        await expectEventually("\(mode): the item after the clicked one is selected", timeout: 5, detail: { "\(selection())" }) {
            browser.model.items.count == files.count && selection() == ["e.txt"]
        }
        // In columns, making the folder the selection opens it first.
        let order = browser.model.items.map(\.name)
        let next = order.firstIndex(of: "folder").flatMap { order.indices.contains($0 + 1) ? order[$0 + 1] : nil }
        perform("Move to Trash", on: ["folder"])
        await expectEventually("\(mode): the item after a clicked folder is selected", timeout: 5, detail: { "\(selection()), expected \(next ?? "nothing")" }) {
            !names(in: origin).contains("folder") && browser.model.items.count == files.count - 1 && selection() == [next].compactMap { $0 }
        }

        await navigate(browser, to: trash, names: ["A.txt", "B.txt", "C.txt", "d.txt", "folder"])
        var asked: [[String]] = []
        BrowserViewController.deleteConfirmation = { asked.append($0.map(\.lastPathComponent).sorted()); return false }
        browser.fileView.select(names: ["A.txt"])
        perform("Delete Immediately…", on: ["B.txt"])
        check("\(mode): Delete Immediately asks about the clicked item, not the selection", asked == [["B.txt"]], "\(asked)")
        browser.fileView.select(names: ["A.txt", "B.txt"])
        perform("Delete Immediately…", on: ["A.txt", "B.txt"])
        check("\(mode): Delete Immediately asks about a clicked selection", asked.last == ["A.txt", "B.txt"], "\(asked)")
        browser.fileView.select(names: ["C.txt"])
        browser.deletePermanently(nil)
        check("\(mode): the menu-bar command keeps acting on the selection", asked.last == ["C.txt"], "\(asked)")
        check("\(mode): Cancel deletes nothing", names(in: trash) == ["A.txt", "B.txt", "C.txt", "d.txt", "folder"], "\(names(in: trash))")
        BrowserViewController.deleteConfirmation = { _ in true }
        browser.fileView.select(names: ["A.txt"])
        perform("Delete Immediately…", on: ["B.txt"])
        check("\(mode): only the clicked item is deleted", names(in: trash) == ["A.txt", "C.txt", "d.txt", "folder"], "\(names(in: trash))")
    }

    /// Dropping on the Trash is Move to Trash, whichever view it lands on.
    private static func dropsOnTrash() async throws {
        let fixture = try TrashFixture("trash-drops")
        defer { fixture.remove() }
        let trash = fixture.trash, leaf = try fixture.file("Trash/inner/leaf.txt")
        let wc = fixture.workspace.openWindow(at: fixture.origin, key: true)
        await listed(wc.browser, at: fixture.origin)
        guard let undo = wc.window?.undoManager else { fail("the drop window has an undo manager") }

        let first = try fixture.file("origin/first.txt")
        wc.sidebar.actions.dropFiles([first], trash, .move)
        await expectEventually("a file dropped on the sidebar's Trash can be put back", timeout: 5,
                               detail: { "\(names(in: trash)), origin \(fixture.recordedOrigin(of: "first.txt") ?? "nil")" }) {
            !exists(first) && fixture.recordedOrigin(of: "first.txt") == first.path
        }
        check("the drop is one Move to Trash", undo.undoActionName == "Move to Trash", undo.undoActionName)
        undo.undo()
        await expectEventually("undoing the drop restores the file and drops its entry", timeout: 5) {
            exists(first) && fixture.recordedOrigin(of: "first.txt") == nil
        }

        // A pane that shows the Trash takes the drop too, in every view.
        let pane = wc.tabs.currentPage.split(with: trash)
        await listed(pane, at: trash)
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            let dropped = try fixture.file("origin/dropped-\(mode).txt")
            pane.fileView.onDropFiles?([dropped], trash, .move)
            await expectEventually("\(mode): a drop into the listed Trash can be put back", timeout: 5) {
                pane.model.items.contains { $0.name == dropped.lastPathComponent } && fixture.recordedOrigin(of: dropped.lastPathComponent) == dropped.path
            }
            check("\(mode): Put Back is offered for the dropped file",
                  pane.putBackEnablement(for: [trash.appendingPathComponent(dropped.lastPathComponent)]).enabled)
        }

        // Moving out of a folder inside the Trash is not trashing, and ⌥ still
        // copies: a source may offer its file for copying only.
        pane.dropFiles([leaf], to: trash, op: .move)
        await waitUntil("an item inside the Trash moves to its top") { exists(trash.appendingPathComponent("leaf.txt")) }
        check("moving within the Trash records no origin", fixture.recordedOrigin(of: "leaf.txt") == nil)
        let copied = try fixture.file("origin/copied.txt")
        wc.sidebar.actions.dropFiles([copied], trash, .copy)
        await waitUntil("a copy reaches the Trash") { exists(trash.appendingPathComponent("copied.txt")) }
        check("a copy dropped on the Trash leaves the original", exists(copied) && fixture.recordedOrigin(of: "copied.txt") == nil)

        // A name the Trash already holds needs no question, as with ⌘⌫.
        let taken = try fixture.file("Trash/same.txt", "already trashed")
        let same = try fixture.file("origin/same.txt")
        wc.sidebar.actions.dropFiles([same], trash, .move)
        await expectEventually("a taken name gets a free one in the Trash", timeout: 5, detail: { "\(names(in: trash))" }) {
            !exists(same) && fixture.recordedOrigin(of: "same 2.txt") == same.path
        }
        check("the item already in the Trash is untouched", text(taken) == "already trashed")
    }

    /// An item Empty Trash could not erase is still in the Trash, and still
    /// has somewhere to go back to.
    private static func emptyTrashSurvivors() async throws {
        let fixture = try TrashFixture("trash-survivors")
        defer { fixture.remove() }
        let trash = fixture.trash, locked = trash.appendingPathComponent("locked.txt")
        let files = [try fixture.file("origin/gone.txt"), try fixture.file("origin/locked.txt")]
        let wc = fixture.workspace.openWindow(at: fixture.origin)
        let browser = wc.browser
        await listed(browser, at: fixture.origin)
        browser.trash(files)
        check("both files reach the Trash with an origin",
              fixture.recordedOrigin(of: "gone.txt") != nil && fixture.recordedOrigin(of: "locked.txt") != nil)
        BrowserViewController.emptyTrashConfirmation = { _ in true }
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        await emptied(browser)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        check("Empty Trash leaves only the locked item", names(in: trash) == ["locked.txt"], "\(names(in: trash))")
        check("an item Empty Trash could not erase keeps its origin", fixture.recordedOrigin(of: "locked.txt") == files[1].path)
        check("an erased item's origin is forgotten", fixture.recordedOrigin(of: "gone.txt") == nil)

        // The pane that asked may be closed before the erasing ends.
        var announced = false, finished = false
        let observer = NotificationCenter.default.addObserver(forName: .tursoraDirectoriesChanged, object: nil, queue: nil) { note in
            let directories = note.userInfo?["directories"] as? [URL] ?? []
            if directories.contains(where: { TrashLocation.canonicalPath($0) == trash.path }) { announced = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        autoreleasepool {
            wc.tabs.currentPage.split(with: trash).emptyTrash { finished = true }
            wc.tabs.toggleSplit()
        }
        await waitUntil("Empty Trash ends after its pane closed") { finished }
        check("other panes hear about it even so", announced && names(in: trash).isEmpty, "\(names(in: trash))")
    }

    /// Undo belongs to the window, so a Put Back made in a closed tab can be
    /// undone and then redone.
    private static func closedTabPutBack() async throws {
        let fixture = try TrashFixture("trash-closed-tab")
        defer { fixture.remove() }
        let trash = fixture.trash, trashed = trash.appendingPathComponent("a.txt")
        let file = try fixture.file("origin/a.txt")
        let wc = fixture.workspace.openWindow(at: fixture.origin)
        await listed(wc.browser, at: fixture.origin)
        wc.browser.trash([file])
        let tab = wc.tabs.newTab(at: trash)
        await listed(tab, at: trash)
        guard let undo = wc.window?.undoManager else { fail("the closed-tab window has an undo manager") }
        tab.putBack([trashed])
        check("the tab puts the item back", exists(file) && undo.undoActionName == "Put Back")
        check("its tab closes", wc.tabs.closeCurrentTab() && tab.view.window == nil)
        undo.undo()
        check("Undo works after the tab closed", exists(trashed) && !exists(file))
        check("Undo leaves a Redo after the tab closed", undo.canRedo && undo.redoActionName == "Put Back", undo.redoActionName)
        undo.redo()
        check("Redo works after the tab closed", exists(file) && fixture.recordedOrigin(of: "a.txt") == nil)
    }

    /// Runs Empty Trash and waits for its background pass to report back.
    private static func emptied(_ browser: BrowserViewController) async {
        await withCheckedContinuation { continuation in
            browser.emptyTrash { continuation.resume() }
        }
    }

    // MARK: - A Trash that cannot be listed

    private static func accessBanner() async throws {
        let fm = FileManager.default
        let fixture = try TrashFixture("trash-denied")
        let trash = fixture.trash
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: trash.path)
            fixture.remove()
        }
        try fixture.file("Trash/secret.txt")
        let wc = fixture.workspace.openWindow(at: fixture.root, key: true)
        let browser = wc.browser
        await listed(browser, at: fixture.root)

        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: trash.path)
        guard (try? fm.contentsOfDirectory(atPath: trash.path)) == nil else {
            // A process with Full Disk Access can still read a 000 directory.
            check("an unreadable trash is refused to this process", true, "skipped: the listing succeeded anyway")
            return
        }
        check("an unreadable trash is refused to this process", true)

        browser.goTrash()
        await waitUntil("the refused listing reports back") { browser.notices.location != nil }
        guard let notice = browser.notices.location else {
            fail("a refused Trash listing shows the banner")
        }
        check("a refused Trash listing shows the banner instead of a modal", true)
        check("the banner names the folder and offers both recoveries",
              notice.messageLabel.stringValue == LocationNotice.accessDeniedMessage(for: trash)
              && notice.settingsButton.title == "Open Privacy Settings"
              && notice.retryButton.title == "Try Again"
              && notice.detailLabel.stringValue.contains("Full Disk Access"),
              notice.messageLabel.stringValue)
        check("the banner is mounted in the pane, not in a window of its own",
              notice.superview != nil && notice.window === wc.window)
        check("Open Privacy Settings never opens a modal on a headless run",
              NSApp.modalWindow == nil && { browser.openPrivacySettings(nil); return NSApp.modalWindow == nil }())
        check("the pane still knows it is in the Trash with no rows",
              browser.isBrowsingTrash && browser.model.items.isEmpty)

        // Try Again after the permission is restored recovers the listing.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: trash.path)
        browser.retryListing(nil)
        await waitUntil("the retried listing recovers") { browser.model.items.count == 1 }
        check("Try Again lists the Trash once the permission is back",
              browser.model.items.map(\.name) == ["secret.txt"] && browser.notices.location == nil,
              "\(browser.model.items.map(\.name))")
    }
}
