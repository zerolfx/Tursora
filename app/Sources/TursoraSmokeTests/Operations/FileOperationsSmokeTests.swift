import AppKit
import Quartz
@testable import TursoraKit

/// Rename, copy, move, duplicate and Trash through a pane, each with its undo,
/// and what a batch copy does with each answer to a name conflict.
enum FileOperationsSmokeTests: SmokeSuite {
    nonisolated static let name = "File operations and conflicts"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("file-operations")
        defer { workspace.remove() }
        try await contextMenus(workspace)
        try await clickedSelectionComesIntoView(workspace)
        try renameOnDisk(workspace)
        try await renameInPane(workspace)
        try await copyAndPaste(workspace)
        try await duplicateAndTrash(workspace)
        try dropOperations(workspace)
        try await conflicts(workspace)
        try await folderConflict(workspace)
    }

    @MainActor private static func contextMenus(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("menus/folder").deletingLastPathComponent()
        try workspace.file("menus/file.txt")
        let window = workspace.openWindow(at: folder)
        defer { workspace.close(window) }
        let pane = window.browser
        await listed(pane, at: folder)
        let background = pane.buildContextMenu(for: []).items.map(\.title)
        check("background menu has New Folder / Sort By", background.contains("New Folder") && background.contains("Sort By"),
              "\(background)")
        let onFolder = pane.buildContextMenu(for: pane.model.items.filter(\.isNavigable)).items.map(\.title)
        check("folder menu stays in Tursora with Open in New Tab / Copy Path / Favourites",
              onFolder.contains("Open in New Tab") && !onFolder.contains("Reveal in Finder")
              && onFolder.contains("Copy Path") && onFolder.contains { $0.hasSuffix("Favourites") }, "\(onFolder)")
        let onFile = pane.buildContextMenu(for: pane.model.items.filter { !$0.isNavigable })
        check("file menu has Open With submenu", onFile.items.contains { $0.title == "Open With" && $0.submenu != nil })
    }

    /// A menu command that goes on from the selection selects what was clicked,
    /// which brings the first item into view even if it was selected before.
    @MainActor private static func clickedSelectionComesIntoView(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("long"), names = (0..<150).map { String(format: "f%03d.txt", $0) }
        for name in names { try workspace.file("long/\(name)") }
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser
        await listed(pane, at: folder, names: Set(names))
        for mode in [ViewMode.details, .icons] {
            pane.setViewMode(mode)
            pane.view.layoutSubtreeIfNeeded()
            pane.fileView.select(names: [names[0], names[149]])
            pane.fileView.scrollOffset = 400
            let scrolled = pane.fileView.scrollOffset
            let menu = pane.buildContextMenu(for: pane.fileView.selectedItems)
            let rename = menu.indexOfItem(withTitle: "Rename 2 Items…")
            if rename >= 0 { menu.performActionForItem(at: rename) }
            guard let sheet = pane.batchRenameSheet else { fail("\(mode): the menu presents the sheet for the selection") }
            check("\(mode): a menu command on the selection scrolls to its first item",
                  scrolled > 300 && pane.fileView.scrollOffset < 50 && pane.fileView.selectedItems.map(\.name) == [names[0], names[149]],
                  "from \(scrolled) to \(pane.fileView.scrollOffset), \(pane.fileView.selectedItems.map(\.name))")
            sheet.cancelRename(nil)
        }
    }

    // MARK: - Rename

    @MainActor private static func renameOnDisk(_ workspace: SmokeWorkspace) throws {
        let first = try workspace.folder("names/untitled folder")
        try workspace.folder("names/untitled folder 2")
        check("uniqueURL appends 2", FileOperations.uniqueURL(for: first).lastPathComponent == "untitled folder 3")
        let note = try workspace.file("names/note.txt")
        check("duplicateURL uses ' copy'", FileOperations.duplicateURL(for: note).lastPathComponent == "note copy.txt")

        let renamed = try FileOperations.rename(first, to: "Renamed")
        check("rename", renamed.lastPathComponent == "Renamed" && FileManager.default.fileExists(atPath: renamed.path))
        // APFS ignores case, so the new name already "exists".
        try FileOperations.rename(renamed, to: "renamed")
        let names = try FileManager.default.contentsOfDirectory(atPath: first.deletingLastPathComponent().path)
        check("case-only rename works on APFS", names.sorted() == ["note.txt", "renamed", "untitled folder 2"], "\(names)")
    }

    @MainActor private static func renameInPane(_ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let original = try workspace.folder("rename/original"), folder = original.deletingLastPathComponent()
        try workspace.folder("rename/middle")      // first until the rename moves the other above it
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser, undo = window.window?.undoManager
        await listed(pane, at: folder)
        guard let item = pane.model.node(for: original)?.item else { fail("the folder to rename is listed") }
        pane.fileList.select(name: "original")
        pane.rename(item, to: "Alpha")
        await listed(pane, at: folder, names: ["Alpha", "middle"])
        let renamed = folder.appendingPathComponent("Alpha")
        check("controller rename + reselect", pane.fileList.selectedItems.first?.name == "Alpha" && fm.fileExists(atPath: renamed.path))
        check("undo manager has Rename", undo?.canUndo == true && undo?.undoActionName == "Rename")
        undo?.undo()
        check("undo rename", fm.fileExists(atPath: original.path) && !fm.fileExists(atPath: renamed.path))
    }

    // MARK: - Copy, move, duplicate, Trash

    @MainActor private static func copyAndPaste(_ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let note = try workspace.file("paste/note.txt", "hello"), folder = note.deletingLastPathComponent()
        let sub = try workspace.folder("paste/sub")
        let copy = folder.appendingPathComponent("note copy.txt")
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser, undo = window.window?.undoManager
        await listed(pane, at: folder)
        pane.fileList.select(name: "note.txt")
        check("Quick Look data source counts selection", pane.quickLook.numberOfPreviewItems(in: QLPreviewPanel.shared()) == 1)
        check("Quick Look item is the file URL",
              (pane.quickLook.previewPanel(QLPreviewPanel.shared(), previewItemAt: 0) as? NSURL)?.lastPathComponent == "note.txt")
        NSPasteboard.general.clearContents()
        check("paste disabled with empty pasteboard",
              !pane.validateMenuItem(NSMenuItem(title: "", action: #selector(BrowserViewController.paste(_:)), keyEquivalent: "")))
        pane.copy(nil)
        check("copy put a file URL on the pasteboard",
              NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]))
        pane.paste(nil)
        await expectEventually("paste into same folder makes a copy") { fm.fileExists(atPath: copy.path) }
        await expectEventually("pasted copy is selected", detail: { "\(pane.fileList.selectedItems.map(\.name))" }) {
            pane.fileList.selectedItems.map(\.name) == ["note copy.txt"]
        }

        pane.cut(nil)
        check("cut marks the item", pane.fileList.cutURLs.count == 1)
        pane.navigate(to: sub)
        await listed(pane, at: sub)
        pane.paste(nil)
        let moved = sub.appendingPathComponent("note copy.txt")
        await expectEventually("cut+paste moved the file") { fm.fileExists(atPath: moved.path) && !fm.fileExists(atPath: copy.path) }
        await expectEventually("cut marker cleared after paste") { pane.fileList.cutURLs.isEmpty }
        check("Move is its own undo group", undo?.undoActionName == "Move" && undo?.groupingLevel == 0)
        undo?.undo()
        check("undo move puts it back", fm.fileExists(atPath: copy.path) && !fm.fileExists(atPath: moved.path))
    }

    @MainActor private static func duplicateAndTrash(_ workspace: SmokeWorkspace) async throws {
        let note = try workspace.file("duplicate/note.txt", "hello"), folder = note.deletingLastPathComponent()
        try workspace.file("duplicate/note copy.txt", "hello")
        let duplicate = folder.appendingPathComponent("note copy 2.txt")
        let window = workspace.openWindow(at: folder, key: true)
        defer { workspace.close(window) }
        let pane = window.browser, undo = window.window?.undoManager
        func exists() -> Bool { FileManager.default.fileExists(atPath: duplicate.path) }
        await listed(pane, at: folder)
        pane.fileList.select(name: "note.txt")
        pane.duplicate(nil)
        await expectEventually("duplicate creates 'note copy 2.txt' (copy exists already)") { exists() }
        await expectEventually("duplicate selects the new file", detail: { "\(pane.fileList.selectedItems.map(\.name))" }) {
            pane.fileList.selectedItems.map(\.name) == ["note copy 2.txt"]
        }
        pane.moveToTrash(nil)
        check("trash removed the file", !exists())
        check("undo action is Move to Trash", undo?.undoActionName == "Move to Trash")
        undo?.undo()
        check("undo trash restores the file", exists())
    }

    /// Finder's rules for what a drop does.
    @MainActor private static func dropOperations(_ workspace: SmokeWorkspace) throws {
        let note = try workspace.file("drop/note.txt"), sub = try workspace.folder("drop/sub")
        check("drop into own folder is a no-op",
              DragAndDrop.dropOperation(for: [note], into: note.deletingLastPathComponent(), sourceMask: [.copy, .move]).isEmpty)
        check("⌥-drop copies", DragAndDrop.dropOperation(for: [note], into: sub, sourceMask: .copy) == .copy)
        check("same-volume drop moves", DragAndDrop.dropOperation(for: [note], into: sub, sourceMask: [.copy, .move]) == .move)
        check("drop onto itself is a no-op", DragAndDrop.dropOperation(for: [sub], into: sub, sourceMask: [.copy, .move]).isEmpty)
    }

    // MARK: - Conflicts

    /// Copies `sources` into `folder`, answering every conflict with `answer`,
    /// and returns the conflicts in the order they were asked about.
    @MainActor private static func copy(_ sources: [URL], to folder: URL,
                             answer: @escaping (FileOperations.Conflict) -> FileOperations.ConflictDecision)
        async -> (result: FileOperations.TransferResult, asked: [FileOperations.Conflict]) {
        var asked: [FileOperations.Conflict] = []
        let result = await withCheckedContinuation { continuation in
            FileOperations.transfer(TransferTask(sources: sources, destination: folder, kind: .copy), conflict: { asked.append($0); $1(answer($0)) }) {
                continuation.resume(returning: $0)
            }
        }
        return (result, asked)
    }

    @MainActor private static func contents(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    @MainActor private static func conflicts(_ workspace: SmokeWorkspace) async throws {
        let names = ["a.txt", "b.txt", "c.txt"]
        let sources = try names.map { try workspace.file("source/\($0)", "src") }
        for name in names { try workspace.file("destination/\(name)", "dst") }
        let destination = workspace.root.appendingPathComponent("destination")

        let keptBoth = await copy(sources, to: destination) { _ in .init(resolution: .keepBoth, applyToAll: true) }
        check("apply-to-all asks once", keptBoth.asked.map(\.remaining) == [3], "\(keptBoth.asked.map(\.remaining))")
        let created = keptBoth.result.created.map(\.lastPathComponent)
        check("keep both made three renamed copies", created.sorted() == ["a 2.txt", "b 2.txt", "c 2.txt"], "\(created)")

        let skipped = await copy(sources, to: destination) { _ in .init(resolution: .skip, applyToAll: true) }
        check("skip-all asks once and copies nothing",
              skipped.asked.count == 1 && skipped.result.created.isEmpty && !skipped.result.cancelled)
        check("destination untouched", contents(destination.appendingPathComponent("a.txt")) == "dst")

        let stopped = await copy(sources, to: destination) { conflict in
            .init(resolution: conflict.source.lastPathComponent == "a.txt" ? .replace : .cancel)
        }
        check("remaining counts down per conflict", stopped.asked.map(\.remaining) == [3, 2], "\(stopped.asked.map(\.remaining))")
        check("stop cancels the rest", stopped.result.cancelled && stopped.asked.count == 2)
        check("replace overwrote a.txt", contents(destination.appendingPathComponent("a.txt")) == "src")
    }

    /// A folder copied over one of the same name can be merged into it.
    @MainActor private static func folderConflict(_ workspace: SmokeWorkspace) async throws {
        let source = try workspace.folder("merge/folder")
        for name in ["a.txt", "b.txt", "c.txt"] { try workspace.file("merge/folder/\(name)", "src") }
        try workspace.file("merged/folder/b.txt", "old")
        let merged = workspace.root.appendingPathComponent("merged/folder")
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: merged.appendingPathComponent(name).path) }
        let asked = await copy([source], to: merged.deletingLastPathComponent()) {
            .init(resolution: $0.bothFolders ? .merge : .keepBoth)
        }.asked
        check("folder conflict offers merge", asked.first?.bothFolders == true)
        check("merge copied the new children", exists("a.txt") && exists("c.txt"))
        check("merge asked about the inner conflict and kept both",
              asked.count == 2 && exists("b 2.txt") && contents(merged.appendingPathComponent("b.txt")) == "old")
    }
}
