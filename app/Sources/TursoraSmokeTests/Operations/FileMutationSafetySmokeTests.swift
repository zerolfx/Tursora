import AppKit
@testable import TursoraKit

/// Rename must never replace a sibling, and a failed item in a Trash batch
/// must not erase the undo/Put Back history of items that already succeeded.
@MainActor
enum FileMutationSafetySmokeTests: FileSuite {
    nonisolated static let name = "File mutation safety"
    nonisolated static let checkPrefix = "mutation safety: "

    /// Room for a split pane beside the preview.
    private static let windowSize = NSSize(width: 1300, height: 700)

    static func run() async throws {
        try renameModel()
        try renameWithoutExclusiveSupport()
        try trashModel()
        try undoModel()
        try deleteModel()
        try infoRename()
        try await restoredColonName()
        for closesTab in [false, true] {
            for batch in [false, true] { try await closedPaneUndo(closesTab: closesTab, batch: batch) }
        }
        for mode in ViewMode.allCases { try await paneFlow(mode: mode) }
        for mode in ViewMode.allCases { try await untouchedRename(mode: mode) }
        try await selectionAfterTrash()
        try await infoComments()
        try infoLinks()
        try infoDanglingLink()
        try infoReplacedItems()
        for mode in ViewMode.allCases { try await closingWhileRenaming(mode: mode) }
    }

    // MARK: - The model

    private static func renameModel() throws {
        let fm = FileManager.default
        let workspace = try SmokeWorkspace("rename-model")
        defer { workspace.remove() }
        let root = workspace.root
        let source = try workspace.file("source.txt", "source bytes"), occupied = try workspace.file("occupied.txt", "occupied bytes")
        check("occupied file is refused", (try? FileOperations.rename(source, to: occupied.lastPathComponent)) == nil)
        check("refused rename preserves both files", text(source) == "source bytes" && text(occupied) == "occupied bytes")

        let dangling = root.appendingPathComponent("dangling.txt")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "absent.txt")
        check("dangling destination is refused", (try? FileOperations.rename(source, to: dangling.lastPathComponent)) == nil)
        check("refused rename preserves a dangling link",
              (try? fm.destinationOfSymbolicLink(atPath: dangling.path)) == "absent.txt" && text(source) == "source bytes")

        try workspace.folder("nested")
        for invalid in ["", ".", "..", "nested/file", "nested/\u{301}file", "name:part", "name:\u{301}part", "name\0suffix"] {
            check("invalid name is refused",
                  (try? FileOperations.rename(source, to: invalid)) == nil && text(source) == "source bytes")
        }
        let renamed = try FileOperations.rename(source, to: "SOURCE.txt")
        check("case-only rename uses the requested spelling", names(in: root).contains("SOURCE.txt") && !names(in: root).contains("source.txt"))
        check("case-only rename keeps bytes", text(renamed) == "source bytes")
        _ = try FileOperations.rename(renamed, to: source.lastPathComponent)
        check("case-only rename reverses", names(in: root).contains("source.txt") && !names(in: root).contains("SOURCE.txt"))

        let link = root.appendingPathComponent("source-link.txt")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: source.lastPathComponent)
        let movedLink = try FileOperations.rename(link, to: "renamed-link.txt")
        check("renaming a link leaves its target untouched",
              (try? fm.destinationOfSymbolicLink(atPath: movedLink.path)) == source.lastPathComponent
                  && text(source) == "source bytes" && !FileOperations.itemExists(link))
    }

    /// FAT and exFAT refuse RENAME_EXCL. Renaming must still work there, and
    /// must still refuse an occupied name.
    private static func renameWithoutExclusiveSupport() throws {
        let workspace = try SmokeWorkspace("rename-without-exclusive")
        defer { workspace.remove() }
        let root = workspace.root
        let source = try workspace.file("source.txt", "source bytes"), occupied = try workspace.file("occupied.txt", "occupied bytes")
        let hardLink = root.appendingPathComponent("hard-link.txt"), dangling = root.appendingPathComponent("dangling.txt")
        try FileManager.default.linkItem(at: source, to: hardLink)
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "absent.txt")
        let native = ExclusiveRename.native
        defer { ExclusiveRename.native = native }
        ExclusiveRename.native = { _, _ in errno = ENOTSUP; return -1 }
        for target in [occupied, hardLink, dangling] {
            var code = 0
            do { _ = try FileOperations.rename(source, to: target.lastPathComponent) } catch { code = (error as NSError).code }
            check("an occupied name is refused without RENAME_EXCL", code == Int(EEXIST), "\(target.lastPathComponent): \(code)")
        }
        check("a refused rename without RENAME_EXCL keeps every item",
              names(in: root) == ["dangling.txt", "hard-link.txt", "occupied.txt", "source.txt"]
                  && text(source) == "source bytes" && text(occupied) == "occupied bytes")
        let recased = try? FileOperations.rename(source, to: "SOURCE.txt")
        check("a case-only rename works without RENAME_EXCL",
              recased != nil && names(in: root).contains("SOURCE.txt") && !names(in: root).contains("source.txt"))
        let renamed = try? FileOperations.rename(recased ?? source, to: "renamed.txt")
        check("a rename to a free name works without RENAME_EXCL",
              renamed.flatMap(text) == "source bytes" && !names(in: root).contains("SOURCE.txt"))
    }

    private static func trashModel() throws {
        let fixture = try TrashFixture("trash-model")
        defer { fixture.remove() }
        let first = try fixture.file("first.txt", "first"), last = try fixture.file("last.txt", "last")
        let missing = fixture.root.appendingPathComponent("missing.txt")
        let result = FileOperations.trash([first, missing, last])
        guard case .trashed(let moved) = result.change else { fail("what can go to the Trash is a change to undo") }
        check("partial trash returns every successful pair",
              moved.map(\.original) == [first, last]
                  && moved.map(\.trashed.lastPathComponent) == ["first.txt", "last.txt"])
        check("partial trash returns the failing source", result.failures.count == 1 && result.failures.first?.url == missing)
        check("trash continues after the failure",
              text(fixture.trash.appendingPathComponent("first.txt")) == "first"
                  && text(fixture.trash.appendingPathComponent("last.txt")) == "last"
                  && !FileOperations.itemExists(first) && !FileOperations.itemExists(last))
    }

    /// Undo and Redo without a pane: each gives the change that takes it back,
    /// for the items that could go, and the origins Put Back needs keep step.
    private static func undoModel() throws {
        let fixture = try TrashFixture("undo-model")
        defer { fixture.remove() }
        let made = try fixture.file("origin/made.txt", "made"), gone = fixture.origin.appendingPathComponent("gone.txt")
        let folders = Set([fixture.origin.path, fixture.trash.path])
        func paths(_ urls: [URL]?) -> [String]? { urls?.map(\.path) }

        let trashed = try FileOperations.undo(.created([made, gone]))
        guard case .trashed(let items) = trashed.change else { fail("undoing a new file moves it to the Trash") }
        check("undo goes on past an item that is gone", items.map(\.original.path) == [made.path] && trashed.failures.map(\.url) == [gone])
        check("undoing a new file records where Put Back returns it", fixture.recordedOrigin(of: "made.txt") == made.path)
        check("undo names every folder it touched", Set(trashed.directories.map(\.path)) == folders, "\(trashed.directories.map(\.path))")

        let restored = try FileOperations.undo(.trashed(items))
        guard case .restored(let back) = restored.change else { fail("undoing Move to Trash takes the item out again") }
        check("redo puts the file back and selects it", text(made) == "made" && paths(restored.selection) == [made.path])
        check("a file taken out of the Trash has no origin", fixture.recordedOrigin(of: "made.txt") == nil)

        let again = try FileOperations.undo(.restored(back))
        check("undoing Put Back returns the item to its place in the Trash, with its origin",
              paths(again.selection) == [items[0].trashed.path] && fixture.recordedOrigin(of: "made.txt") == made.path)

        try fixture.file("origin/made.txt", "newcomer")
        let blocked = try FileOperations.undo(.trashed(items))
        check("an occupied place is reported and leaves nothing to redo",
              blocked.change == nil && blocked.failures.map(\.url.path) == [items[0].trashed.path] && blocked.selection == [])
        check("neither file is harmed, and Put Back still knows the origin",
              text(made) == "newcomer" && text(items[0].trashed) == "made" && fixture.recordedOrigin(of: "made.txt") == made.path)

        let named = try FileOperations.renameBatch([.init(url: made, newName: "named.txt")])
        let unnamed = try FileOperations.undo(.renamed(named))
        check("a rename is announced with its old and new name, also when undone",
              unnamed.change?.renames.map { "\($0.from.lastPathComponent) \($0.to.lastPathComponent)" } == ["named.txt made.txt"]
              && Set(unnamed.directories.map(\.path)) == [fixture.origin.path] && text(made) == "newcomer")
    }

    /// The user confirmed every item, so one that cannot go stops only itself.
    private static func deleteModel() throws {
        let fm = FileManager.default
        let workspace = try SmokeWorkspace("delete-model")
        defer { workspace.remove() }
        let files = try ["1.txt", "2.txt", "3.txt"].map { try workspace.file($0) }
        try fm.setAttributes([.immutable: true], ofItemAtPath: files[1].path)
        let failures = FileOperations.delete(files)
        try fm.setAttributes([.immutable: false], ofItemAtPath: files[1].path)
        check("Delete Immediately continues past a locked item", names(in: workspace.root) == ["2.txt"], "\(names(in: workspace.root))")
        check("Delete Immediately returns the failing item", failures.map(\.url) == [files[1]])
    }

    // MARK: - Renames that Undo has to take back

    private static func infoRename() throws {
        let workspace = try SmokeWorkspace("info-rename")
        defer { workspace.remove() }
        let source = try workspace.file("source.txt", "info source"), occupied = try workspace.file("occupied.txt", "info occupied")
        let renamed = workspace.root.appendingPathComponent("renamed.txt")
        let info = InfoWindowController(mode: .item, urls: [source])
        defer { info.close() }
        info.commitRename(occupied.lastPathComponent)
        check("Get Info refuses a conflicting name",
              text(source) == "info source" && text(occupied) == "info occupied"
                  && info.nameFieldValue == source.lastPathComponent)
        info.commitRename(renamed.lastPathComponent)
        guard let undo = info.window?.undoManager else { fail("Get Info owns undo") }
        check("Get Info accepts an available name", text(renamed) == "info source" && undo.canUndo)
        try workspace.file("source.txt", "new source")
        undo.undo()
        check("Get Info undo preserves a newly occupied original name",
              text(source) == "new source" && text(renamed) == "info source")
    }

    /// ":" cannot be typed into a name, but a file made elsewhere can carry
    /// one, and Undo has to put that name back.
    private static func restoredColonName() async throws {
        let workspace = try SmokeWorkspace("colon")
        defer { workspace.remove() }
        let root = workspace.root, source = try workspace.file("10:30.txt")
        let wc = workspace.openWindow()
        await listed(wc.browser, at: root)
        guard let item = wc.browser.model.items.first, let undo = wc.window?.undoManager else {
            fail("the colon fixture is listed")
        }
        wc.browser.rename(item, to: "1030.txt")
        check("a name with a colon can be replaced", names(in: root) == ["1030.txt"])
        undo.undo()
        check("Undo restores a name with a colon", names(in: root) == ["10:30.txt"], "\(names(in: root))")
        undo.redo()
        check("Redo replaces the colon again", names(in: root) == ["1030.txt"], "\(names(in: root))")
        undo.undo()
        check("the restored colon name stays reversible", names(in: root) == ["10:30.txt"], "\(names(in: root))")

        // Get Info registers its own reverse rename.
        let info = InfoWindowController(mode: .item, urls: [source])
        defer { info.close() }
        info.commitRename("1030.txt")
        guard let infoUndo = info.window?.undoManager else { fail("Get Info owns undo for the colon name") }
        check("Get Info replaces a name with a colon", names(in: root) == ["1030.txt"])
        infoUndo.undo()
        check("Get Info Undo restores a name with a colon", names(in: root) == ["10:30.txt"], "\(names(in: root))")
        infoUndo.redo()
        infoUndo.undo()
        check("Get Info keeps restoring it after Redo", names(in: root) == ["10:30.txt"], "\(names(in: root))")
        info.commitRename("11:30.txt")
        check("a colon still cannot be typed into Get Info", names(in: root) == ["10:30.txt"], "\(names(in: root))")
    }

    private final class WeakPane { weak var value: BrowserViewController? }

    /// Undo belongs to the window: it must still work, and leave a Redo, when
    /// the pane or tab that made the change is gone. Nothing may keep that pane
    /// once the window itself has closed.
    private static func closedPaneUndo(closesTab: Bool, batch: Bool) async throws {
        let context = "\(batch ? "batch rename" : "rename") in a closed \(closesTab ? "tab" : "pane")"
        let workspace = try SmokeWorkspace("closed-pane")
        defer { workspace.remove() }
        let root = try workspace.folder("Renamed")
        let before = ["one.txt", "two.txt"], after = batch ? ["1.txt", "2.txt"] : ["1.txt", "two.txt"]
        for name in before { try workspace.file("Renamed/\(name)") }
        let wc = workspace.openWindow()
        guard let undo = wc.window?.undoManager else { fail("\(context): window owns undo") }
        let closed = WeakPane()
        func renameAndClose() async {
            let pane = closesTab ? wc.tabs.newTab(at: root) : wc.tabs.currentPage.split(with: root)
            closed.value = pane
            await listed(pane, at: root)
            if batch {
                pane.applyRename([.init(url: root.appendingPathComponent("one.txt"), newName: "1.txt"),
                                       .init(url: root.appendingPathComponent("two.txt"), newName: "2.txt")])
            } else if let item = pane.model.items.first(where: { $0.name == "one.txt" }) {
                pane.rename(item, to: "1.txt")
            }
            if closesTab { wc.tabs.closeCurrentTab() } else { wc.tabs.toggleSplit() }
        }
        await renameAndClose()
        check("\(context) was applied", names(in: root) == after && wc.tabs.count == 1 && !wc.tabs.isSplit, "\(names(in: root))")
        // A pane nothing owns goes within a few run-loop turns.
        for _ in 0..<50 where closed.value != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        check("\(context) keeps the pane its Undo needs", closed.value != nil && undo.canUndo)
        undo.undo()
        check("\(context): Undo restores the names", names(in: root) == before, "\(names(in: root))")
        check("\(context): Undo leaves a Redo in the same window", undo.canRedo && undo.redoActionName == "Rename")
        undo.redo()
        check("\(context): Redo applies the names again", names(in: root) == after, "\(names(in: root))")
        undo.undo()
        check("\(context) remains reversible", names(in: root) == before, "\(names(in: root))")
        // Not `workspace.close`, which empties the Undo itself.
        wc.close()
        check("\(context): a closed window keeps no Undo", !undo.canUndo && !undo.canRedo)
        // A closed tab stays in the window's Reopen list; a closed pane does not.
        if !closesTab { await waitUntil("\(context): closing the window releases the pane") { closed.value == nil } }
    }

    /// An Info window writes a comment only when it was edited there: one
    /// written elsewhere meanwhile is newer than the text on screen.
    private static func infoComments() async throws {
        let workspace = try SmokeWorkspace("info-comments")
        defer { workspace.remove() }
        let root = workspace.root, file = try workspace.file("commented.txt")
        try FileInfo.setComment("old", for: file)
        let info = InfoWindowController(mode: .item, urls: [file])
        check("Get Info shows the comment", info.shownComment == "old")
        try FileInfo.setComment("external", for: file)
        DirectoryChanges.post([root])
        await expectEventually("Get Info shows a comment written elsewhere", timeout: 3, detail: { info.shownComment ?? "nil" }) {
            info.shownComment == "external"
        }
        check("rebuilding Get Info keeps a comment written elsewhere", FileInfo.comment(for: file) == "external", FileInfo.comment(for: file))
        try FileInfo.setComment("newer", for: file)
        info.close()
        check("closing Get Info keeps a comment written elsewhere", FileInfo.comment(for: file) == "newer", FileInfo.comment(for: file))

        let edited = InfoWindowController(mode: .item, urls: [file])
        edited.typeComment("mine")
        try FileInfo.setComment("theirs", for: file)
        edited.close()
        check("closing Get Info writes the comment typed there", FileInfo.comment(for: file) == "mine", FileInfo.comment(for: file))
        let cleared = InfoWindowController(mode: .item, urls: [file])
        cleared.typeComment("")
        cleared.close()
        check("a comment cleared in Get Info is removed", FileInfo.comment(for: file).isEmpty, FileInfo.comment(for: file))
    }

    private static func linkStatus(_ url: URL) -> (mode: Int, flags: UInt32) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return (-1, 0) }
        return (Int(info.st_mode & 0o777), info.st_flags)
    }

    /// Permissions, Hide extension and Locked change the item Get Info shows,
    /// which for a symbolic link is the link.
    private static func infoLinks() throws {
        let fm = FileManager.default
        let workspace = try SmokeWorkspace("info-links")
        defer { workspace.remove() }
        let target = try workspace.file("target.txt")
        let link = workspace.root.appendingPathComponent("link.txt"), dangling = workspace.root.appendingPathComponent("dangling.txt")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target.lastPathComponent)
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "absent.txt")
        // A locked item cannot be removed with the fixture.
        defer { for url in [target, link, dangling] { _ = lchflags(url.path, 0) } }
        let info = InfoWindowController(mode: .item, urls: [link])
        defer { info.close() }
        info.setPrivilege(.noAccess, for: .everyone)
        check("Get Info permissions of a link leave its target alone", linkStatus(target).mode == 0o600,
              String(linkStatus(target).mode, radix: 8))
        check("Get Info permissions change the link", linkStatus(link).mode & 0o006 == 0, String(linkStatus(link).mode, radix: 8))
        info.setHiddenExtension(true)
        check("Hide extension on a link hides the link's own", FileInfo.hasHiddenExtension(link) && !FileInfo.hasHiddenExtension(target))
        info.setLocked(true)
        check("Locked on a link locks the link, not its target",
              FileInfo.isLocked(link) && !FileInfo.isLocked(target) && linkStatus(target).flags == 0, "\(linkStatus(target))")
        info.setLocked(false)
        check("a link can be unlocked again", !FileInfo.isLocked(link))
        try? FileInfo.setMode(0o700, of: dangling)
        try? FileInfo.setHiddenExtension(true, dangling)
        try? FileInfo.setLocked(true, dangling)
        check("a dangling link has its own permissions and flags",
              linkStatus(dangling).mode == 0o700 && FileInfo.hasHiddenExtension(dangling) && FileInfo.isLocked(dangling),
              "\(linkStatus(dangling))")
        try FileInfo.setLocked(true, target)
        check("an ordinary file still locks and unlocks", FileInfo.isLocked(target))
        try FileInfo.setLocked(false, target)
        check("an ordinary file unlocks", !FileInfo.isLocked(target))
    }

    /// A link whose target is gone is still an item: its Info window closes
    /// only when the link itself is removed.
    private static func infoDanglingLink() throws {
        let fm = FileManager.default
        let workspace = try SmokeWorkspace("info-dangling")
        defer { workspace.remove() }
        let root = workspace.root
        let link = root.appendingPathComponent("dangling.txt")
        let renamed = root.appendingPathComponent("renamed.txt")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "absent.txt")
        func isShown(_ url: URL) -> Bool { InfoWindowController.openWindows.contains { $0.urls == [url] } }
        InfoWindowController.show(for: [link], relativeTo: nil)
        defer { InfoWindowController.closeAll() }
        check("Get Info opens on a dangling link", isShown(link))
        try workspace.file("sibling.txt")
        DirectoryChanges.post([root])
        check("a change beside a dangling link leaves its Info window open", isShown(link))
        try fm.moveItem(at: link, to: renamed)
        DirectoryChanges.post([root])
        check("Get Info follows a dangling link renamed elsewhere", isShown(renamed))
        try fm.removeItem(at: renamed)
        DirectoryChanges.post([root])
        check("Get Info closes when the link itself is removed", InfoWindowController.openWindows.isEmpty)
    }

    /// Two shown items can become one: one file moved over the other, or two
    /// hard links of which one is removed. Following the inode must not list
    /// the survivor twice.
    private static func infoReplacedItems() throws {
        let fm = FileManager.default
        let workspace = try SmokeWorkspace("info-replaced")
        defer { workspace.remove() }
        let root = workspace.root
        let urls = ["a.txt", "b.txt", "c.txt", "d.txt"].map { root.appendingPathComponent($0) }
        for url in urls.prefix(3) { try workspace.file(url.lastPathComponent) }
        try fm.linkItem(at: urls[2], to: urls[3])
        defer { InfoWindowController.closeAll() }
        InfoWindowController.showSummary(for: Array(urls[0...1]), relativeTo: nil)
        check("a Summary shows two files", InfoWindowController.openWindows.count == 1)
        check("one file replaces the other", Darwin.rename(urls[1].path, urls[0].path) == 0)
        DirectoryChanges.post([root])
        check("a Summary closes when one of its files replaced another", InfoWindowController.openWindows.isEmpty,
              "\(InfoWindowController.openWindows.map(\.urls))")
        InfoWindowController.showSummary(for: Array(urls[2...3]), relativeTo: nil)
        check("a Summary shows two names of one file", InfoWindowController.openWindows.count == 1)
        try fm.removeItem(at: urls[3])
        DirectoryChanges.post([root])
        check("a Summary closes when one of two hard links is removed", InfoWindowController.openWindows.isEmpty,
              "\(InfoWindowController.openWindows.map(\.urls))")
    }

    /// Closing a tab or a split pane commits the name still being typed, while
    /// the pane is a complete part of its window.
    private static func closingWhileRenaming(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("closing-rename")
        defer { workspace.remove() }
        let folder = workspace.root
        let files = try ["one.txt", "two.txt", "three.txt"].map { try workspace.file($0, $0) }
        let wc = workspace.openWindow(size: windowSize, key: true)
        guard let undo = wc.window?.undoManager else { fail("\(mode) window owns undo") }
        func ready(_ pane: BrowserViewController) async {
            await listed(pane, at: folder, names: Set(files.map(\.lastPathComponent)))
            pane.setViewMode(mode)
            wc.window?.contentView?.layoutSubtreeIfNeeded()
        }
        func renamed(_ url: URL, to name: String) -> Bool { names(in: folder).contains(name) && !names(in: folder).contains(url.lastPathComponent) }
        await ready(wc.browser)
        if !wc.preview.isVisible { wc.togglePreviewPane(nil) }
        let last = wc.tabs.newTab(at: folder)
        await ready(last)
        inlineRename(files[0], to: "one-renamed.txt", in: last, context: "\(mode) closing tab", commit: false)
        check("\(mode) closes the last tab during a rename", wc.tabs.closeCurrentTab() && wc.tabs.count == 1)
        check("\(mode) closing a tab commits the typed name", renamed(files[0], to: "one-renamed.txt"), "\(names(in: folder))")
        check("\(mode) a rename committed by closing a tab can be undone", undo.canUndo && undo.undoActionName == "Rename")
        undo.undo()
        check("\(mode) Undo restores the name", !renamed(files[0], to: "one-renamed.txt"), "\(names(in: folder))")

        await ready(wc.browser)
        let right = wc.tabs.currentPage.split(with: folder)
        await ready(right)
        check("\(mode) the new pane is active", wc.browser === right)
        inlineRename(files[1], to: "two-renamed.txt", in: right, context: "\(mode) closing pane", commit: false)
        wc.tabs.toggleSplit()
        check("\(mode) closes the active pane during a rename", !wc.tabs.isSplit && wc.browser !== right)
        check("\(mode) closing a pane commits the typed name", renamed(files[1], to: "two-renamed.txt"), "\(names(in: folder))")
        undo.undo()

        wc.togglePreviewPane(nil)
        let search = wc.tabs.newTab(at: folder)
        await ready(search)
        search.startSearch(SearchRequest(rootURL: folder, name: "three"))
        await searched(search)
        inlineRename(files[2], to: "three-renamed.txt", in: search, context: "\(mode) closing search", commit: false)
        check("\(mode) closes a search tab during a rename", wc.tabs.closeCurrentTab() && wc.tabs.count == 1)
        check("\(mode) closing a search tab commits the typed name", renamed(files[2], to: "three-renamed.txt"), "\(names(in: folder))")
    }

    // MARK: - Panes

    private static func paneFlow(mode: ViewMode) async throws {
        let fm = FileManager.default
        let fixture = try TrashFixture("mutation-pane")
        defer { fixture.remove() }
        let origin = fixture.origin, trash = fixture.trash
        let source = try fixture.file("origin/source.txt", "source bytes")
        let occupied = try fixture.file("origin/occupied.txt", "occupied bytes")
        let renamed = origin.appendingPathComponent("renamed.txt")
        let trashSources = try ["a-trash.txt", "b-trash.txt", "c-trash.txt"].map { try fixture.file("origin/\($0)", $0) }
        let all = Set(names(in: origin))
        let wc = fixture.workspace.openWindow(at: origin, size: windowSize, key: true)
        let browser = wc.browser
        await listed(browser, at: origin, names: all)
        browser.setViewMode(mode)
        let peer = wc.tabs.currentPage.split(with: origin)
        await listed(peer, at: origin, names: all)
        let background = wc.tabs.newTab(at: origin, activate: false)
        await listed(background, at: origin, names: all)
        wc.tabs.currentPage.activate(browser)
        browser.nameFilter = "*.txt"
        browser.setGroupKey(.kind)
        guard let undo = wc.window?.undoManager else { fail("\(mode) window owns undo") }
        undo.removeAllActions()

        inlineRename(source, to: occupied.lastPathComponent, in: browser, context: "\(mode) conflict")
        check("\(mode) inline conflict preserves both files", text(source) == "source bytes" && text(occupied) == "occupied bytes")
        check("\(mode) failed rename creates no undo action", !undo.canUndo)
        await lists(source, in: browser)
        inlineRename(source, to: renamed.lastPathComponent, in: browser, context: "\(mode) rename")
        await lists(renamed, in: browser)
        check("\(mode) successful rename registers Undo", text(renamed) == "source bytes" && undo.undoActionName == "Rename")
        try fixture.file("origin/source.txt", "new original")
        undo.undo()
        check("\(mode) Undo refuses an occupied original", text(source) == "new original" && text(renamed) == "source bytes")
        try fm.removeItem(at: source)
        _ = try FileOperations.rename(renamed, to: source.lastPathComponent)
        browser.reload()
        await lists(source, in: browser)
        undo.removeAllActions()

        inlineRename(source, to: "SOURCE.txt", in: browser, context: "\(mode) case-only")
        check("\(mode) inline case-only spelling is applied", names(in: origin).contains("SOURCE.txt") && !names(in: origin).contains("source.txt"))
        undo.undo()
        check("\(mode) case-only Undo works", names(in: origin).contains("source.txt") && !names(in: origin).contains("SOURCE.txt"))
        undo.redo()
        check("\(mode) case-only Redo works", names(in: origin).contains("SOURCE.txt") && !names(in: origin).contains("source.txt"))
        undo.undo()
        await lists(source, in: browser)
        undo.removeAllActions()

        inlineRename(source, to: renamed.lastPathComponent, in: browser, context: "\(mode) redo setup")
        undo.undo()
        try fixture.file("origin/renamed.txt", "new redo target")
        undo.redo()
        check("\(mode) Redo refuses an occupied destination", text(source) == "source bytes" && text(renamed) == "new redo target")
        try fm.removeItem(at: renamed)
        undo.removeAllActions()
        browser.reload()
        await waitUntil("\(mode) listing settled for Trash") {
            Set(browser.model.items.map(\.name)) == Set(["source.txt", "occupied.txt"] + trashSources.map(\.lastPathComponent))
        }
        check("\(mode) rename preserves filter, groups and view", browser.nameFilter == "*.txt" && browser.groupKey == .kind && browser.viewMode == mode)

        // Remove one selected file without yielding to the watcher: it models
        // a stale selection when another process removes a file just before Trash.
        browser.fileView.select(urls: trashSources)
        check("\(mode) three selected Trash sources", browser.fileView.selectedItems.count == 3)
        try fm.removeItem(at: trashSources[1])
        browser.moveToTrash(nil)
        let successful = [trashSources[0], trashSources[2]]
        let destinations = successful.map { trash.appendingPathComponent($0.lastPathComponent) }
        check("\(mode) partial Trash moved both available sources",
              zip(successful, destinations).allSatisfy { !FileOperations.itemExists($0) && text($1) == $0.lastPathComponent })
        func recorded() -> [String?] { successful.map { fixture.recordedOrigin(of: $0.lastPathComponent) } }
        check("\(mode) partial Trash recorded Put Back for both successes", recorded() == successful.map(\.path), "\(recorded())")
        check("\(mode) partial Trash registered Undo", undo.canUndo && undo.undoActionName == "Move to Trash")
        await waitUntil("\(mode) peer sees partial Trash") { peer.model.items.allSatisfy { !$0.name.hasSuffix("-trash.txt") } }
        await waitUntil("\(mode) background tab sees partial Trash") { background.model.items.allSatisfy { !$0.name.hasSuffix("-trash.txt") } }
        check("\(mode) partial Trash refreshes peers", peer.model.items.count == 2 && background.model.items.count == 2)
        undo.undo()
        check("\(mode) partial Trash Undo restores both successes", successful.allSatisfy { text($0) == $0.lastPathComponent })
        check("\(mode) Trash Undo removes stale origins", recorded() == [nil, nil])
        undo.redo()
        check("\(mode) partial Trash Redo restores Put Back entries",
              zip(successful, destinations).allSatisfy { text($1) == $0.lastPathComponent } && recorded() == successful.map(\.path),
              "\(recorded())")
        let expectedTrashPaths = Set(destinations.map(TrashLocation.canonicalPath))
        await navigate(browser, to: trash, names: Set(successful.map(\.lastPathComponent)))
        browser.fileView.select(urls: browser.model.items.map(\.url))
        let putBackURLs = browser.fileView.selectedItems.map(\.url)
        let selectedTrashPaths = Set(putBackURLs.map(TrashLocation.canonicalPath))
        check("\(mode) selects both actual Trash rows", selectedTrashPaths == expectedTrashPaths,
              "selected \(putBackURLs.map(\.path)), expected \(destinations.map(\.path))")
        check("\(mode) partial successes enable Put Back", browser.putBackEnablement(for: putBackURLs).enabled)
        browser.putBackSelection(nil)
        check("\(mode) Put Back restores the partial batch", successful.map(text) == successful.map(\.lastPathComponent),
              "\(successful.map(text))")
        check("\(mode) unrelated rename destination survives Trash", text(occupied) == "occupied bytes")

        // Undo belongs to the surviving window even after the originating
        // pane's view has been detached; the inverse must use that manager.
        await navigate(browser, to: origin)
        undo.removeAllActions()
        inlineRename(source, to: renamed.lastPathComponent, in: browser, context: "\(mode) closing-tab rename")
        guard let sourceTab = wc.tabs.pages.firstIndex(where: { page in page.panes.contains { $0 === browser } }) else {
            fail("\(mode) originating tab exists")
        }
        check("\(mode) closes the originating tab with another tab surviving", wc.tabs.closeTab(at: sourceTab))
        check("\(mode) renamed pane is detached", browser.view.window == nil && wc.browser === background)
        undo.undo()
        check("\(mode) closed-tab rename Undo restores original bytes", text(source) == "source bytes" && !FileOperations.itemExists(renamed))
        check("\(mode) closed-tab rename retains Redo in the same window", undo.canRedo && undo.redoActionName == "Rename")
        undo.redo()
        check("\(mode) closed-tab rename Redo restores renamed bytes", text(renamed) == "source bytes" && !FileOperations.itemExists(source))
        undo.undo()
        check("\(mode) closed-tab rename remains reversible", text(source) == "source bytes" && !FileOperations.itemExists(renamed))
    }

    /// Opening a name and leaving it alone must not rename the file, whatever
    /// spaces the name ends in.
    private static func untouchedRename(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("untouched-rename")
        defer { workspace.remove() }
        let root = workspace.root
        try workspace.file("padded ")
        let wc = workspace.openWindow(key: true)
        let browser = wc.browser
        await listed(browser, at: root, names: ["padded "])
        browser.setViewMode(mode)
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        guard let undo = wc.window?.undoManager else { fail("\(mode) padded window owns undo") }
        for ending in ["Return", "Escape", "clicking away"] {
            undo.removeAllActions()
            guard let item = browser.model.items.first else { fail("\(mode) \(ending): the padded name is listed") }
            browser.fileView.select(urls: [item.url])
            wc.window?.makeFirstResponder(browser.focusView)
            browser.fileView.beginRename(item: item)
            guard browser.fileView.isRenaming, let editor = wc.window?.firstResponder as? NSTextView else {
                fail("\(mode) \(ending): the padded name opens for editing")
            }
            switch ending {
            case "Return": editor.insertNewline(nil)
            case "Escape": editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            default: wc.window?.makeFirstResponder(browser.focusView)
            }
            check("\(mode) \(ending) leaves an untouched padded name alone",
                  names(in: root) == ["padded "] && !undo.canUndo && !browser.fileView.isRenaming,
                  "\(names(in: root)), undo \(undo.undoActionName)")
        }
    }

    /// Dolphin's rule selects the item after the deleted one. In the list that
    /// item can be past a group heading or an expanded folder's own children.
    private static func selectionAfterTrash() async throws {
        let fixture = try TrashFixture("next-selection")
        defer { fixture.remove() }
        let root = fixture.origin, folder = try fixture.folder("origin/Folder")
        for name in ["Folder/x1", "Folder/x2", "a.txt", "b.png", "c.png", "z.pdf"] { try fixture.file("origin/\(name)") }
        let browser = fixture.workspace.openWindow(at: root, key: true).browser
        await listed(browser, at: root, names: ["Folder", "a.txt", "b.png", "c.png", "z.pdf"])
        browser.setViewMode(.details)
        func next(after names: [String]) -> String? {
            browser.fileView.select(urls: names.map { root.appendingPathComponent($0) })
            check("\(names) is selected", browser.fileView.selectedItems.count == names.count)
            return browser.fileView.itemAfterSelection()?.name
        }
        browser.setGroupKey(.kind)
        check("the next item is found across a group heading",
              next(after: ["c.png"]) == "z.pdf" && next(after: ["z.pdf"]) == "a.txt",
              "\(next(after: ["c.png"]) ?? "nil"), \(next(after: ["z.pdf"]) ?? "nil")")
        check("nothing follows the last item", next(after: ["a.txt"]) == nil)
        browser.setGroupKey(.none)
        guard let node = browser.model.node(for: folder) else { fail("the expandable folder is listed") }
        browser.fileList.expand(node)
        check("the item after an expanded folder is not one of its children",
              next(after: ["Folder"]) == "a.txt" && next(after: ["Folder", "Folder/x1"]) == "a.txt",
              "\(next(after: ["Folder"]) ?? "nil"), \(next(after: ["Folder", "Folder/x1"]) ?? "nil")")
        check("a selected child is followed by its sibling", next(after: ["Folder/x1"]) == "x2")
        browser.fileView.select(urls: [node.url])
        browser.moveToTrash(nil)
        await expectEventually("trashing an expanded folder selects the item after it", timeout: 5, detail: {
            "selected \(browser.fileView.selectedItems.map(\.name)) of \(browser.model.items.map(\.name))"
        }) { browser.model.items.count == 4 && browser.fileView.selectedItems.map(\.name) == ["a.txt"] }
    }

    /// Waits for a row of this name. The folder stays the same here and one name in it changes.
    private static func lists(_ url: URL, in browser: BrowserViewController) async {
        await waitUntil("listing contains \(url.lastPathComponent)") { browser.model.items.contains { $0.name == url.lastPathComponent } }
    }

    private static func inlineRename(_ url: URL, to name: String, in browser: BrowserViewController, context: String,
                                     commit: Bool = true) {
        guard let item = browser.model.items.first(where: { $0.name == url.lastPathComponent }) else {
            fail("\(context) source is listed")
        }
        browser.fileView.select(urls: [item.url])
        browser.view.window?.makeFirstResponder(browser.focusView)
        browser.fileView.beginRename(item: item)
        guard browser.fileView.isRenaming, let editor = browser.view.window?.firstResponder as? NSTextView else {
            fail("\(context) owns an inline editor")
        }
        check("\(context) owns an inline editor", true)
        editor.string = name
        if commit { browser.fileView.endRename(commit: true) }
    }
}
