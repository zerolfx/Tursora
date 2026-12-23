import AppKit
@testable import TursoraKit

/// Compress and Extract from the More menu, with keyboard focus in the sidebar:
/// they act on the active pane of a split tab, and undo and redo on disk.
enum ArchiveMenuSmokeTests: SmokeSuite {
    static let name = "Archive menu"
    private static let contents = "archive UI contents"

    /// A split tab showing the folder with the file, in front of another tab.
    private struct Fixture {
        let wc: MainWindowController
        let original: BrowserViewController
        let inactive: BrowserViewController
        let active: BrowserViewController
        let undo: UndoManager
        let source: URL
        var root: URL { source.deletingLastPathComponent() }
        var zip: URL { root.appendingPathComponent("sample.txt.zip") }
        var extracted: URL { root.appendingPathComponent("sample 2.txt") }

        /// From a menu of its own, so that no title set for an earlier selection is left on it.
        func item(_ action: FileCommand) -> NSMenuItem {
            MainMenu.actionsMenu(target: wc).items.first { ($0.representedObject as? String) == action.rawValue }!
        }
        func lists(_ url: URL) -> Bool {
            active.model.items.contains { $0.url.standardizedFileURL == url.standardizedFileURL }
        }
    }

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("archive-menu")
        TrashLocation.userTrashOverride = workspace.root.appendingPathComponent("Trash")
        defer { TrashLocation.userTrashOverride = nil; workspace.remove() }
        let source = try workspace.file("archive-ui/sample.txt", contents)
        let wc = workspace.openWindow(key: true)
        guard let undo = wc.window?.undoManager else { fail("the window has an undo manager") }
        let original = wc.browser
        let inactive = wc.tabs.newTab(at: source.deletingLastPathComponent())
        await listed(inactive, at: source.deletingLastPathComponent())
        wc.tabs.toggleSplit()
        await listed(wc.browser, at: source.deletingLastPathComponent())
        let fixture = Fixture(wc: wc, original: original, inactive: inactive, active: wc.browser, undo: undo, source: source)
        for mode in [ViewMode.details, .icons] {
            await compress(mode, fixture)
            await extract(mode, fixture)
            await refresh(mode, fixture)
            try FileManager.default.removeItem(at: fixture.zip)
            try FileManager.default.removeItem(at: fixture.extracted)
            undo.removeAllActions()
            fixture.active.reload()
        }
    }

    @MainActor private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    @MainActor private static func holdsContents(_ url: URL) -> Bool { (try? String(contentsOf: url, encoding: .utf8)) == contents }

    @MainActor private static func compress(_ mode: ViewMode, _ f: Fixture) async {
        f.active.setViewMode(mode)
        f.active.setGroupKey(.kind)
        f.active.nameFilter = "sample"
        await expectEventually("\(mode): archive fixture loaded") { f.active.model.items.map(\.name) == ["sample.txt"] }
        f.active.fileView.select(names: ["sample.txt"])
        f.wc.window?.makeFirstResponder(f.wc.sidebar.outlineView)
        let compress = f.item(.compress)
        check("\(mode): Compress names the active file", f.wc.validateMenuItem(compress) && compress.title.contains("sample.txt"))
        check("\(mode): context menu offers Compress",
              f.active.buildContextMenu(for: f.active.fileView.selectedItems).items.contains { $0.title == compress.title })

        f.wc.performFileAction(compress)
        await expectEventually("\(mode): More creates ZIP and registers undo") {
            exists(f.zip) && f.undo.undoActionName == "Compress" && f.lists(f.zip)
        }
        checkListHeaderGeometry(f.active, "\(mode) compression")
        check("\(mode): compression preserves source and inactive pane",
              holdsContents(f.source) && f.wc.browser === f.active && f.inactive.currentURL == f.root && f.original !== f.active)
        f.undo.undo()
        // Off the list too, or what redo waits for would already be there.
        await expectEventually("\(mode): undo compression removes only ZIP") { !exists(f.zip) && !f.lists(f.zip) && exists(f.source) }
        f.undo.redo()
        await expectEventually("\(mode): redo compression restores ZIP") { exists(f.zip) && f.lists(f.zip) }
        checkListHeaderGeometry(f.active, "\(mode) compression redo")
    }

    @MainActor private static func extract(_ mode: ViewMode, _ f: Fixture) async {
        f.active.fileView.select(names: [f.zip.lastPathComponent])
        let extract = f.item(.extract)
        check("\(mode): ZIP enables extraction in both menus", f.wc.validateMenuItem(extract)
              && f.active.buildContextMenu(for: f.active.fileView.selectedItems).items.contains { $0.title == "Extract" })
        f.wc.performFileAction(extract)
        await expectEventually("\(mode): extraction publishes a non-overwriting result") {
            exists(f.extracted) && f.undo.undoActionName == "Extract"
        }
        check("\(mode): extraction contents and archive preserved", holdsContents(f.extracted) && exists(f.zip))
        f.undo.undo()
        await expectEventually("\(mode): undo extraction preserves ZIP") { !exists(f.extracted) && exists(f.zip) }
        f.undo.redo()
        await expectEventually("\(mode): redo extraction restores output") { exists(f.extracted) }
    }

    @MainActor private static func refresh(_ mode: ViewMode, _ f: Fixture) async {
        var generation = f.active.model.generation
        f.active.refreshPreservingSelection()
        await expectEventually("\(mode): archive refresh completes") { f.active.model.generation > generation }
        checkListHeaderGeometry(f.active, "\(mode) extraction redo refresh")
        f.active.setGroupKey(.none)
        generation = f.active.model.generation
        f.active.refreshPreservingSelection()
        await expectEventually("\(mode): ungrouped archive refresh completes") { f.active.model.generation > generation }
        checkListHeaderGeometry(f.active, "\(mode) ungrouped refresh")
    }
}
