import AppKit
@testable import TursoraKit

/// Rename must never replace a sibling, and a failed item in a Trash batch
/// must not erase the undo/Put Back history of items that already succeeded.
enum FileMutationSafetySmokeTests: SmokeSuite {
    static let checkPrefix = "mutation safety: "

    static func run(completion: @escaping () -> Void) {
        Task { @MainActor in
            do {
                let fixture = try SmokeFixtures.temporaryDirectory("mutation-safety")
                defer { try? FileManager.default.removeItem(at: fixture) }
                print("== file mutation safety ==")
                try renameModel(in: fixture)
                try renameWithoutExclusiveSupport(in: fixture)
                try trashModel(in: fixture)
                try deleteModel(in: fixture)
                try infoRename(in: fixture)
                try await restoredColonName(in: fixture)
                for closesTab in [false, true] {
                    for batch in [false, true] { try await closedPaneUndo(closesTab: closesTab, batch: batch, in: fixture) }
                }
                for mode in ViewMode.allCases { try await paneFlow(mode: mode, in: fixture) }
                for mode in ViewMode.allCases { try await untouchedRename(mode: mode, in: fixture) }
                try await selectionAfterTrash(in: fixture)
                try await infoComments(in: fixture)
                try infoLinks(in: fixture)
                try infoDanglingLink(in: fixture)
                try infoReplacedItems(in: fixture)
                for mode in ViewMode.allCases { try await closingWhileRenaming(mode: mode, in: fixture) }
                completion()
            } catch {
                check("fixtures complete", false, error.localizedDescription)
            }
        }
    }

    private static func contents(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    private static func names(_ url: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
    }
    private static func write(_ value: String, to url: URL) throws { try Data(value.utf8).write(to: url) }

    private static func hasTrashOrigin(_ original: URL, trashed: URL) -> Bool {
        // The journal deliberately resolves /var to /private/var, including
        // after a source has moved away. Compare against that stored identity.
        TrashOrigins.shared.origin(ofTrashed: trashed)?.path == TrashLocation.canonicalPath(original)
    }

    private static func trashOriginDetails(_ originals: [URL], trashed: [URL]) -> String {
        zip(originals, trashed).map { original, destination in
            "\(destination.lastPathComponent): expected \(TrashLocation.canonicalPath(original)), recorded \(TrashOrigins.shared.origin(ofTrashed: destination)?.path ?? "nil")"
        }.joined(separator: "; ")
    }

    private static func renameModel(in fixture: URL) throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("rename-model")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.txt")
        let occupied = root.appendingPathComponent("occupied.txt")
        try write("source bytes", to: source)
        try write("occupied bytes", to: occupied)
        do { _ = try FileOperations.rename(source, to: occupied.lastPathComponent); check("occupied file is refused", false) }
        catch { check("occupied file is refused", true) }
        check("refused rename preserves both files", contents(source) == "source bytes" && contents(occupied) == "occupied bytes")

        let dangling = root.appendingPathComponent("dangling.txt")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "absent.txt")
        do { _ = try FileOperations.rename(source, to: dangling.lastPathComponent); check("dangling destination is refused", false) }
        catch { check("dangling destination is refused", true) }
        check("refused rename preserves a dangling link",
              (try? fm.destinationOfSymbolicLink(atPath: dangling.path)) == "absent.txt" && contents(source) == "source bytes")

        try fm.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: false)
        for invalid in ["", ".", "..", "nested/file", "nested/\u{301}file", "name:part", "name:\u{301}part", "name\0suffix"] {
            do { _ = try FileOperations.rename(source, to: invalid); check("invalid name is refused", false, invalid) }
            catch { check("invalid name is refused", contents(source) == "source bytes") }
        }
        let renamed = try FileOperations.rename(source, to: "SOURCE.txt")
        check("case-only rename uses the requested spelling", names(root).contains("SOURCE.txt") && !names(root).contains("source.txt"))
        check("case-only rename keeps bytes", contents(renamed) == "source bytes")
        _ = try FileOperations.rename(renamed, to: source.lastPathComponent)
        check("case-only rename reverses", names(root).contains("source.txt") && !names(root).contains("SOURCE.txt"))

        let link = root.appendingPathComponent("source-link.txt")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: source.lastPathComponent)
        let movedLink = try FileOperations.rename(link, to: "renamed-link.txt")
        check("renaming a link leaves its target untouched",
              (try? fm.destinationOfSymbolicLink(atPath: movedLink.path)) == source.lastPathComponent
                  && contents(source) == "source bytes" && !FileOperations.itemExists(link))
    }

    /// FAT and exFAT refuse RENAME_EXCL. Renaming must still work there, and
    /// must still refuse an occupied name.
    private static func renameWithoutExclusiveSupport(in fixture: URL) throws {
        let root = fixture.appendingPathComponent("rename-without-exclusive")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.txt"), occupied = root.appendingPathComponent("occupied.txt")
        let hardLink = root.appendingPathComponent("hard-link.txt"), dangling = root.appendingPathComponent("dangling.txt")
        try write("source bytes", to: source)
        try write("occupied bytes", to: occupied)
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
              names(root) == ["source.txt", "occupied.txt", "hard-link.txt", "dangling.txt"]
                  && contents(source) == "source bytes" && contents(occupied) == "occupied bytes")
        let recased = try? FileOperations.rename(source, to: "SOURCE.txt")
        check("a case-only rename works without RENAME_EXCL", recased != nil && names(root).contains("SOURCE.txt") && !names(root).contains("source.txt"))
        let renamed = try? FileOperations.rename(recased ?? source, to: "renamed.txt")
        check("a rename to a free name works without RENAME_EXCL",
              renamed.flatMap(contents) == "source bytes" && !names(root).contains("SOURCE.txt"))
    }

    private static func trashModel(in fixture: URL) throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("trash-model")
        let trash = root.appendingPathComponent("Trash")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let previousTrash = TrashLocation.userTrashOverride
        TrashLocation.userTrashOverride = trash
        defer { TrashLocation.userTrashOverride = previousTrash }
        let first = root.appendingPathComponent("first.txt")
        let missing = root.appendingPathComponent("missing.txt")
        let last = root.appendingPathComponent("last.txt")
        try write("first", to: first)
        try write("last", to: last)
        let result = FileOperations.trash([first, missing, last])
        check("partial trash returns every successful pair",
              result.moved.map(\.original) == [first, last]
                  && result.moved.map(\.trashed.lastPathComponent) == ["first.txt", "last.txt"])
        check("partial trash returns the failing source", result.failures.count == 1 && result.failures.first?.url == missing)
        check("trash continues after the failure",
              contents(trash.appendingPathComponent("first.txt")) == "first"
                  && contents(trash.appendingPathComponent("last.txt")) == "last"
                  && !FileOperations.itemExists(first) && !FileOperations.itemExists(last))
    }

    /// The user confirmed every item, so one that cannot go stops only itself.
    private static func deleteModel(in fixture: URL) throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("delete-model")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let files = ["1.txt", "2.txt", "3.txt"].map { root.appendingPathComponent($0) }
        for url in files { try write(url.lastPathComponent, to: url) }
        try fm.setAttributes([.immutable: true], ofItemAtPath: files[1].path)
        let failures = FileOperations.delete(files)
        try fm.setAttributes([.immutable: false], ofItemAtPath: files[1].path)
        check("Delete Immediately continues past a locked item", names(root) == ["2.txt"], "\(names(root).sorted())")
        check("Delete Immediately returns the failing item", failures.map(\.url) == [files[1]])
    }

    @MainActor private static func infoRename(in fixture: URL) throws {
        let root = fixture.appendingPathComponent("info")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.txt")
        let occupied = root.appendingPathComponent("occupied.txt")
        let renamed = root.appendingPathComponent("renamed.txt")
        try write("info source", to: source)
        try write("info occupied", to: occupied)
        let info = InfoWindowController(mode: .item, urls: [source])
        defer { info.close() }
        info.commitRename(occupied.lastPathComponent)
        check("Get Info refuses a conflicting name",
              contents(source) == "info source" && contents(occupied) == "info occupied"
                  && info.nameFieldValue == source.lastPathComponent)
        info.commitRename(renamed.lastPathComponent)
        guard let undo = info.window?.undoManager else { check("Get Info owns undo", false); return }
        check("Get Info accepts an available name", contents(renamed) == "info source" && undo.canUndo)
        try write("new source", to: source)
        undo.undo()
        check("Get Info undo preserves a newly occupied original name",
              contents(source) == "new source" && contents(renamed) == "info source")
    }

    /// ":" cannot be typed into a name, but a file made elsewhere can carry
    /// one, and Undo has to put that name back.
    @MainActor private static func restoredColonName(in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("colon")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("10:30.txt")
        try write("colon", to: source)
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("colon-views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                      viewPropertiesStore: store)
        defer { wc.close(); try? store.flush() }
        await listed(source, in: wc.browser)
        guard let item = wc.browser.model.items.first, let undo = wc.window?.undoManager else {
            check("the colon fixture is listed", false); return
        }
        wc.browser.rename(item, to: "1030.txt")
        check("a name with a colon can be replaced", names(root) == ["1030.txt"])
        undo.undo()
        check("Undo restores a name with a colon", names(root) == ["10:30.txt"], "\(names(root))")
        undo.redo()
        check("Redo replaces the colon again", names(root) == ["1030.txt"], "\(names(root))")
        undo.undo()
        check("the restored colon name stays reversible", names(root) == ["10:30.txt"], "\(names(root))")

        // Get Info registers its own reverse rename.
        if names(root) != ["10:30.txt"] { try FileManager.default.moveItem(at: root.appendingPathComponent("1030.txt"), to: source) }
        let info = InfoWindowController(mode: .item, urls: [source])
        defer { info.close() }
        info.commitRename("1030.txt")
        guard let infoUndo = info.window?.undoManager else { check("Get Info owns undo for the colon name", false); return }
        check("Get Info replaces a name with a colon", names(root) == ["1030.txt"])
        infoUndo.undo()
        check("Get Info Undo restores a name with a colon", names(root) == ["10:30.txt"], "\(names(root))")
        infoUndo.redo()
        infoUndo.undo()
        check("Get Info keeps restoring it after Redo", names(root) == ["10:30.txt"], "\(names(root))")
        info.commitRename("11:30.txt")
        check("a colon still cannot be typed into Get Info", names(root) == ["10:30.txt"], "\(names(root))")
    }

    private final class WeakPane { weak var value: BrowserViewController? }

    /// Undo belongs to the window: it must still work, and leave a Redo, when
    /// the pane or tab that made the change is gone. Nothing may keep that pane
    /// once the window itself has closed.
    @MainActor private static func closedPaneUndo(closesTab: Bool, batch: Bool, in fixture: URL) async throws {
        let context = "\(batch ? "batch rename" : "rename") in a closed \(closesTab ? "tab" : "pane")"
        let root = fixture.appendingPathComponent("closed-\(closesTab)-\(batch)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let before: Set = ["one.txt", "two.txt"], after: Set = batch ? ["1.txt", "2.txt"] : ["1.txt", "two.txt"]
        for name in before { try write(name, to: root.appendingPathComponent(name)) }
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("closed-views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: fixture,
                                      viewPropertiesStore: store)
        defer { try? store.flush() }
        guard let undo = wc.window?.undoManager else { check("\(context): window owns undo", false); return }
        let closed = WeakPane()
        func renameAndClose() async {
            let pane = closesTab ? wc.tabs.newTab(at: root) : wc.tabs.currentPage.split(with: root)
            closed.value = pane
            await listed(root.appendingPathComponent("one.txt"), in: pane)
            if batch {
                pane.applyBatchRename([.init(url: root.appendingPathComponent("one.txt"), newName: "1.txt"),
                                       .init(url: root.appendingPathComponent("two.txt"), newName: "2.txt")])
            } else if let item = pane.model.items.first(where: { $0.name == "one.txt" }) {
                pane.rename(item, to: "1.txt")
            }
            if closesTab { wc.tabs.closeCurrentTab() } else { wc.tabs.toggleSplit() }
        }
        await renameAndClose()
        check("\(context) was applied", names(root) == after && wc.tabs.count == 1 && !wc.tabs.isSplit, "\(names(root).sorted())")
        // A pane nothing owns goes within a few run-loop turns.
        for _ in 0..<50 where closed.value != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        check("\(context) keeps the pane its Undo needs", closed.value != nil && undo.canUndo)
        undo.undo()
        check("\(context): Undo restores the names", names(root) == before, "\(names(root).sorted())")
        check("\(context): Undo leaves a Redo in the same window", undo.canRedo && undo.redoActionName == "Rename")
        undo.redo()
        check("\(context): Redo applies the names again", names(root) == after, "\(names(root).sorted())")
        undo.undo()
        check("\(context) remains reversible", names(root) == before, "\(names(root).sorted())")
        wc.close()
        check("\(context): a closed window keeps no Undo", !undo.canUndo && !undo.canRedo)
        // A closed tab stays in the window's Reopen list; a closed pane does not.
        if !closesTab { await waitUntil("\(context): closing the window releases the pane") { closed.value == nil } }
    }

    /// An Info window writes a comment only when it was edited there: one
    /// written elsewhere meanwhile is newer than the text on screen.
    @MainActor private static func infoComments(in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("info-comments")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("commented.txt")
        try write("commented", to: file)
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
    @MainActor private static func infoLinks(in fixture: URL) throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("info-links")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("target.txt")
        let link = root.appendingPathComponent("link.txt")
        let dangling = root.appendingPathComponent("dangling.txt")
        try write("linked", to: target)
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
    @MainActor private static func infoDanglingLink(in fixture: URL) throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("info-dangling")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("dangling.txt")
        let renamed = root.appendingPathComponent("renamed.txt")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "absent.txt")
        func isShown(_ url: URL) -> Bool { InfoWindowController.openWindows.contains { $0.urls == [url] } }
        InfoWindowController.show(for: [link], relativeTo: nil)
        defer { InfoWindowController.closeAll() }
        check("Get Info opens on a dangling link", isShown(link))
        try write("sibling", to: root.appendingPathComponent("sibling.txt"))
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
    @MainActor private static func infoReplacedItems(in fixture: URL) throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("info-replaced")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let urls = ["a.txt", "b.txt", "c.txt", "d.txt"].map { root.appendingPathComponent($0) }
        for url in urls.prefix(3) { try write(url.lastPathComponent, to: url) }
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
    @MainActor private static func closingWhileRenaming(mode: ViewMode, in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("closing-\(mode)")
        let folder = root.appendingPathComponent("Files")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = ["one.txt", "two.txt", "three.txt"].map { folder.appendingPathComponent($0) }
        for url in files { try write(url.lastPathComponent, to: url) }
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: folder,
                                      viewPropertiesStore: store)
        defer { wc.close(); try? store.flush() }
        wc.window?.setContentSize(NSSize(width: 1300, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        guard let undo = wc.window?.undoManager else { check("\(mode) window owns undo", false); return }
        func ready(_ pane: BrowserViewController) async {
            await waitUntil("\(mode) closing fixture lists") { files.allSatisfy { file in pane.model.items.contains { $0.name == file.lastPathComponent } } }
            pane.setViewMode(mode)
            wc.window?.contentView?.layoutSubtreeIfNeeded()
        }
        func renamed(_ url: URL, to name: String) -> Bool { names(folder).contains(name) && !names(folder).contains(url.lastPathComponent) }
        await ready(wc.browser)
        if !wc.isPreviewVisible { wc.togglePreviewPane(nil) }
        let last = wc.tabs.newTab(at: folder)
        await ready(last)
        inlineRename(files[0], to: "one-renamed.txt", in: last, context: "\(mode) closing tab", commit: false)
        check("\(mode) closes the last tab during a rename", wc.tabs.closeCurrentTab() && wc.tabs.count == 1)
        check("\(mode) closing a tab commits the typed name", renamed(files[0], to: "one-renamed.txt"), "\(names(folder))")
        check("\(mode) a rename committed by closing a tab can be undone", undo.canUndo && undo.undoActionName == "Rename")
        undo.undo()
        check("\(mode) Undo restores the name", !renamed(files[0], to: "one-renamed.txt"), "\(names(folder))")

        await ready(wc.browser)
        let right = wc.tabs.currentPage.split(with: folder)
        await ready(right)
        check("\(mode) the new pane is active", wc.browser === right)
        inlineRename(files[1], to: "two-renamed.txt", in: right, context: "\(mode) closing pane", commit: false)
        wc.tabs.toggleSplit()
        check("\(mode) closes the active pane during a rename", !wc.tabs.isSplit && wc.browser !== right)
        check("\(mode) closing a pane commits the typed name", renamed(files[1], to: "two-renamed.txt"), "\(names(folder))")
        undo.undo()

        wc.togglePreviewPane(nil)
        let search = wc.tabs.newTab(at: folder)
        await ready(search)
        search.startSearch(SearchRequest(rootURL: folder, name: "three"))
        await waitUntil("\(mode) closing search finishes") { !search.searchSession.status.isSearching && search.model.items.count == 1 }
        inlineRename(files[2], to: "three-renamed.txt", in: search, context: "\(mode) closing search", commit: false)
        check("\(mode) closes a search tab during a rename", wc.tabs.closeCurrentTab() && wc.tabs.count == 1)
        check("\(mode) closing a search tab commits the typed name", renamed(files[2], to: "three-renamed.txt"), "\(names(folder))")
    }

    @MainActor private static func paneFlow(mode: ViewMode, in fixture: URL) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("pane-\(mode)")
        let origin = root.appendingPathComponent("origin")
        let trash = root.appendingPathComponent("Trash")
        for url in [origin, trash] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let source = origin.appendingPathComponent("source.txt")
        let occupied = origin.appendingPathComponent("occupied.txt")
        let renamed = origin.appendingPathComponent("renamed.txt")
        let trashSources = ["a-trash.txt", "b-trash.txt", "c-trash.txt"].map { origin.appendingPathComponent($0) }
        try write("source bytes", to: source)
        try write("occupied bytes", to: occupied)
        for url in trashSources { try write(url.lastPathComponent, to: url) }
        let previousTrash = TrashLocation.userTrashOverride
        TrashLocation.userTrashOverride = trash
        defer { TrashLocation.userTrashOverride = previousTrash }
        let store = DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: origin,
                                      viewPropertiesStore: store)
        defer { wc.close(); try? store.flush() }
        wc.window?.setContentSize(NSSize(width: 1300, height: 700))
        wc.window?.makeKeyAndOrderFront(nil)
        let browser = wc.browser
        await waitUntil("\(mode) initial listing") { browser.model.items.count == 5 }
        browser.setViewMode(mode)
        let peer = wc.tabs.currentPage.split(with: origin)
        await waitUntil("\(mode) peer listing") { peer.model.items.count == 5 }
        let background = wc.tabs.newTab(at: origin, activate: false)
        await waitUntil("\(mode) background listing") { background.model.items.count == 5 }
        wc.tabs.currentPage.activate(browser)
        browser.nameFilter = "*.txt"
        browser.setGroupKey(.kind)
        guard let undo = wc.window?.undoManager else { check("\(mode) window owns undo", false); return }
        undo.removeAllActions()

        inlineRename(source, to: occupied.lastPathComponent, in: browser, context: "\(mode) conflict")
        check("\(mode) inline conflict preserves both files", contents(source) == "source bytes" && contents(occupied) == "occupied bytes")
        check("\(mode) failed rename creates no undo action", !undo.canUndo)
        await listed(source, in: browser)
        inlineRename(source, to: renamed.lastPathComponent, in: browser, context: "\(mode) rename")
        await listed(renamed, in: browser)
        check("\(mode) successful rename registers Undo", contents(renamed) == "source bytes" && undo.undoActionName == "Rename")
        try write("new original", to: source)
        undo.undo()
        check("\(mode) Undo refuses an occupied original", contents(source) == "new original" && contents(renamed) == "source bytes")
        try fm.removeItem(at: source)
        _ = try FileOperations.rename(renamed, to: source.lastPathComponent)
        browser.reload()
        await listed(source, in: browser)
        undo.removeAllActions()

        inlineRename(source, to: "SOURCE.txt", in: browser, context: "\(mode) case-only")
        check("\(mode) inline case-only spelling is applied", names(origin).contains("SOURCE.txt") && !names(origin).contains("source.txt"))
        undo.undo()
        check("\(mode) case-only Undo works", names(origin).contains("source.txt") && !names(origin).contains("SOURCE.txt"))
        undo.redo()
        check("\(mode) case-only Redo works", names(origin).contains("SOURCE.txt") && !names(origin).contains("source.txt"))
        undo.undo()
        await listed(source, in: browser)
        undo.removeAllActions()

        inlineRename(source, to: renamed.lastPathComponent, in: browser, context: "\(mode) redo setup")
        undo.undo()
        try write("new redo target", to: renamed)
        undo.redo()
        check("\(mode) Redo refuses an occupied destination", contents(source) == "source bytes" && contents(renamed) == "new redo target")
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
              zip(successful, destinations).allSatisfy { !FileOperations.itemExists($0) && contents($1) == $0.lastPathComponent })
        let originsRecorded = zip(successful, destinations).allSatisfy { hasTrashOrigin($0, trashed: $1) }
        check("\(mode) partial Trash recorded Put Back for both successes", originsRecorded,
              originsRecorded ? "" : trashOriginDetails(successful, trashed: destinations))
        check("\(mode) partial Trash registered Undo", undo.canUndo && undo.undoActionName == "Move to Trash")
        await waitUntil("\(mode) peer sees partial Trash") { peer.model.items.allSatisfy { !$0.name.hasSuffix("-trash.txt") } }
        await waitUntil("\(mode) background tab sees partial Trash") { background.model.items.allSatisfy { !$0.name.hasSuffix("-trash.txt") } }
        check("\(mode) partial Trash refreshes peers", peer.model.items.count == 2 && background.model.items.count == 2)
        undo.undo()
        check("\(mode) partial Trash Undo restores both successes", successful.allSatisfy { contents($0) == $0.lastPathComponent })
        check("\(mode) Trash Undo removes stale origins", destinations.allSatisfy { TrashOrigins.shared.origin(ofTrashed: $0) == nil })
        undo.redo()
        let redoOriginsRecorded = zip(successful, destinations).allSatisfy {
            contents($1) == $0.lastPathComponent && hasTrashOrigin($0, trashed: $1)
        }
        check("\(mode) partial Trash Redo restores Put Back entries", redoOriginsRecorded,
              redoOriginsRecorded ? "" : trashOriginDetails(successful, trashed: destinations))
        let beforeTrashNavigation = browser.model.generation
        let expectedTrashPaths = Set(destinations.map(TrashLocation.canonicalPath))
        browser.navigate(to: trash)
        // The old origin listing also has two rows. currentURL changes before
        // loading finishes, so neither the location nor the count proves that
        // the Trash rows are ready to select.
        await waitUntil("\(mode) Trash listing", detail: {
            "generation \(browser.model.generation), rows \(browser.model.items.map(\.url.path))"
        }) {
            browser.model.generation > beforeTrashNavigation && browser.isBrowsingTrash
                && Set(browser.model.items.map { TrashLocation.canonicalPath($0.url) }) == expectedTrashPaths
        }
        browser.fileView.select(urls: browser.model.items.map(\.url))
        let putBackURLs = browser.fileView.selectedItems.map(\.url)
        let selectedTrashPaths = Set(putBackURLs.map(TrashLocation.canonicalPath))
        check("\(mode) selects both actual Trash rows", selectedTrashPaths == expectedTrashPaths,
              selectedTrashPaths == expectedTrashPaths ? "" : "selected \(putBackURLs.map(\.path)), expected \(destinations.map(\.path))")
        check("\(mode) partial successes enable Put Back", browser.putBackEnablement(for: putBackURLs).enabled)
        browser.putBackSelection(nil)
        let restored = successful.allSatisfy { contents($0) == $0.lastPathComponent }
        check("\(mode) Put Back restores the partial batch", restored,
              restored ? "" : successful.map { "\($0.path): \(contents($0) ?? "missing")" }.joined(separator: "; "))
        check("\(mode) unrelated rename destination survives Trash", contents(occupied) == "occupied bytes")

        // Undo belongs to the surviving window even after the originating
        // pane's view has been detached; the inverse must use that manager.
        browser.navigate(to: origin)
        await listed(source, in: browser)
        undo.removeAllActions()
        inlineRename(source, to: renamed.lastPathComponent, in: browser, context: "\(mode) closing-tab rename")
        guard let sourceTab = wc.tabs.pages.firstIndex(where: { page in page.panes.contains { $0 === browser } }) else {
            check("\(mode) originating tab exists", false); return
        }
        check("\(mode) closes the originating tab with another tab surviving", wc.tabs.closeTab(at: sourceTab))
        check("\(mode) renamed pane is detached", browser.view.window == nil && wc.browser === background)
        undo.undo()
        check("\(mode) closed-tab rename Undo restores original bytes", contents(source) == "source bytes" && !FileOperations.itemExists(renamed))
        check("\(mode) closed-tab rename retains Redo in the same window", undo.canRedo && undo.redoActionName == "Rename")
        undo.redo()
        check("\(mode) closed-tab rename Redo restores renamed bytes", contents(renamed) == "source bytes" && !FileOperations.itemExists(source))
        undo.undo()
        check("\(mode) closed-tab rename remains reversible", contents(source) == "source bytes" && !FileOperations.itemExists(renamed))
    }

    /// Opening a name and leaving it alone must not rename the file, whatever
    /// spaces the name ends in.
    @MainActor private static func untouchedRename(mode: ViewMode, in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("untouched-\(mode)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let padded = root.appendingPathComponent("padded ")
        try write("padded", to: padded)
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("untouched-\(mode).json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                      viewPropertiesStore: store)
        defer { wc.close(); try? store.flush() }
        wc.window?.makeKeyAndOrderFront(nil)
        let browser = wc.browser
        await waitUntil("\(mode) padded listing") { browser.model.items.count == 1 }
        browser.setViewMode(mode)
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        guard let undo = wc.window?.undoManager else { check("\(mode) padded window owns undo", false); return }
        for ending in ["Return", "Escape", "clicking away"] {
            undo.removeAllActions()
            guard let item = browser.model.items.first else { check("\(mode) \(ending): the padded name is listed", false); return }
            browser.fileView.select(urls: [item.url])
            wc.window?.makeFirstResponder(browser.focusView)
            browser.fileView.beginRename(item: item)
            guard browser.fileView.isRenaming, let editor = wc.window?.firstResponder as? NSTextView else {
                check("\(mode) \(ending): the padded name opens for editing", false); return
            }
            switch ending {
            case "Return": editor.insertNewline(nil)
            case "Escape": editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            default: wc.window?.makeFirstResponder(browser.focusView)
            }
            check("\(mode) \(ending) leaves an untouched padded name alone",
                  names(root) == ["padded "] && !undo.canUndo && !browser.fileView.isRenaming,
                  "\(names(root).sorted()), undo \(undo.undoActionName)")
            if names(root) != ["padded "] {
                try FileManager.default.moveItem(at: root.appendingPathComponent("padded"), to: padded)
                browser.reload()
                await waitUntil("\(mode) padded name restored") { browser.model.items.first?.name == "padded " }
            }
        }
    }

    /// Dolphin's rule selects the item after the deleted one. In the list that
    /// item can be past a group heading or an expanded folder's own children.
    @MainActor private static func selectionAfterTrash(in fixture: URL) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("next-selection"), trash = fixture.appendingPathComponent("next-trash")
        let folder = root.appendingPathComponent("Folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["Folder/x1", "Folder/x2", "a.txt", "b.png", "c.png", "z.pdf"] { try write(name, to: root.appendingPathComponent(name)) }
        let previousTrash = TrashLocation.userTrashOverride
        TrashLocation.userTrashOverride = trash
        defer { TrashLocation.userTrashOverride = previousTrash }
        let store = DirectoryViewPropertiesStore(fileURL: fixture.appendingPathComponent("next-selection.json"))
        let wc = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(), initialURL: root,
                                      viewPropertiesStore: store)
        defer { wc.close(); try? store.flush() }
        wc.window?.makeKeyAndOrderFront(nil)
        let browser = wc.browser
        await waitUntil("next-selection listing") { browser.model.items.count == 5 }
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
        guard let node = browser.model.node(for: folder) else { check("the expandable folder is listed", false); return }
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

    @MainActor private static func listed(_ url: URL, in browser: BrowserViewController) async {
        await waitUntil("listing contains \(url.lastPathComponent)") { browser.model.items.contains { $0.name == url.lastPathComponent } }
    }

    @MainActor private static func inlineRename(_ url: URL, to name: String, in browser: BrowserViewController, context: String,
                                                commit: Bool = true) {
        guard let item = browser.model.items.first(where: { $0.name == url.lastPathComponent }) else {
            check("\(context) source is listed", false); return
        }
        browser.fileView.select(urls: [item.url])
        browser.view.window?.makeFirstResponder(browser.focusView)
        browser.fileView.beginRename(item: item)
        guard browser.fileView.isRenaming, let editor = browser.view.window?.firstResponder as? NSTextView else {
            check("\(context) owns an inline editor", false); return
        }
        check("\(context) owns an inline editor", true)
        editor.string = name
        if commit { browser.fileView.endRename(commit: true) }
    }
}
