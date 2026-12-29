import AppKit
@testable import TursoraKit

/// Renaming in place: the edit New Folder opens by itself, the one a click on
/// a selected name opens after a delay, and the drags that must open none.
enum RenameSmokeTests: SmokeSuite {
    nonisolated static let name = "Rename"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("rename")
        defer { workspace.remove() }
        try await newFolders(workspace)
        for mode in ViewMode.allCases { try await newFolderRename(mode, workspace) }
        for mode in [ViewMode.details, .icons] { try await newFolderInGroups(mode, workspace) }
        try await newFolderInSplit(workspace)
        try await newFolderWhileFiltering(workspace)
        try await listingDuringRename(workspace)
        try nameRules(workspace)
        for mode in ViewMode.allCases { try await typedNames(mode, workspace) }
        try await clickToRename(workspace)
        try await dragSessions(workspace)
    }

    /// `editColumn` opens no editor without a key window.
    @MainActor private static func openKeyWindow(at folder: URL, in workspace: SmokeWorkspace) async -> MainWindowController {
        NSApp.activate(ignoringOtherApps: true)
        let window = workspace.openWindow(at: folder, key: true)
        await listed(window.browser, at: folder)
        await waitUntil("the window is key") { window.window?.isKeyWindow == true }
        return window
    }

    @MainActor private static func openEditor(in window: MainWindowController) -> NSTextView? {
        window.window?.firstResponder as? NSTextView
    }

    @MainActor private static func type(_ text: String, into editor: NSTextView?) {
        editor?.string = text
        (editor?.delegate as? NSTextField)?.stringValue = text
    }

    // MARK: - New Folder

    @MainActor private static func newFolders(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("new folders")
        let window = await openKeyWindow(at: folder, in: workspace)
        defer { workspace.close(window) }
        let pane = window.browser
        guard let created = pane.newFolder() else { fail("newFolder returned a URL") }
        check("newFolder created on disk", FileManager.default.fileExists(atPath: created.path))
        check("newFolder used the default name", created.lastPathComponent == "untitled folder")
        check("second newFolder increments", pane.newFolder()?.lastPathComponent == "untitled folder 2")
        await listed(pane, at: folder, names: ["untitled folder", "untitled folder 2"])
        check("new folder is selected", pane.fileList.selectedItems.first?.name == "untitled folder 2")
    }

    /// Finder starts an inline edit on the folder it just created
    /// (`setPendingNodesToSelect:startEditing:runNewFolderAnimation:renameOp:`,
    /// docs/research/finder-new-folder-rename.md). The editor has to survive
    /// the three listings the creation itself provokes.
    @MainActor private static func newFolderRename(_ mode: ViewMode, _ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let folder = try workspace.folder("new folder in \(mode.rawValue)")
        let window = await openKeyWindow(at: folder, in: workspace)
        defer { workspace.close(window) }
        let pane = window.browser
        pane.setViewMode(mode)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        guard let created = pane.newFolder() else { fail("\(mode.rawValue): newFolder returned a URL") }
        check("\(mode.rawValue): New Folder arms a pending edit", pane.newItemRenamer.isPending)
        await expectEventually("\(mode.rawValue): New Folder opens the name for editing") { pane.fileView.isRenaming }
        let editor = openEditor(in: window)
        check("\(mode.rawValue): the editor holds the new folder's name", editor?.string == "untitled folder", editor?.string ?? "no editor")
        // "untitled folder" has no extension, so the whole name is
        // preselected — 15 characters, ready to type over.
        check("\(mode.rawValue): the whole default name is preselected", editor?.selectedRange() == NSRange(location: 0, length: 15),
              "\(editor?.selectedRange() ?? NSRange(location: -1, length: -1))")
        if mode == .details {
            check("the editing field belongs to the file view, not a stray text view",
                  window.window?.fieldEditor(false, for: nil)?.delegate is NSTextField)
        }
        pane.fileView.endRename(commit: false)
        check("\(mode.rawValue): abandoning the edit keeps the default name",
              fm.fileExists(atPath: created.path) && !pane.fileView.isRenaming)

        // Type over the default name and end the edit the way clicking away does.
        guard let item = pane.model.items.first(where: { samePath($0.url, created) }) else {
            fail("\(mode.rawValue): the new folder is listed")
        }
        pane.fileView.beginRename(item: item)
        guard pane.fileView.isRenaming, let second = openEditor(in: window) else {
            fail("\(mode.rawValue): the new folder can be renamed again")
        }
        let typed = "renamed-\(mode.rawValue)"
        type(typed, into: second)
        pane.fileView.endRename(commit: true)
        await expectEventually("\(mode.rawValue): the typed name is committed to disk") {
            fm.fileExists(atPath: folder.appendingPathComponent(typed).path)
        }
        check("\(mode.rawValue): the default name is gone", !fm.fileExists(atPath: created.path))
    }

    /// `reloadData()` re-expands group rows, so a row index taken before that
    /// pass points at the wrong item. The editor must still land on the new
    /// folder itself, whose group comes before the one already there.
    @MainActor private static func newFolderInGroups(_ mode: ViewMode, _ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.file("new folder in grouped \(mode.rawValue)/notes.txt").deletingLastPathComponent()
        let window = await openKeyWindow(at: folder, in: workspace)
        defer { workspace.close(window) }
        let pane = window.browser
        pane.setViewMode(mode)
        pane.setGroupKey(.kind)
        guard let created = pane.newFolder() else { fail("\(mode.rawValue): grouped newFolder returned a URL") }
        await expectEventually("\(mode.rawValue): grouping still opens the editor") { pane.fileView.isRenaming }
        let text = openEditor(in: window)?.string
        check("\(mode.rawValue): the grouped editor holds the new folder's name", text == "untitled folder", text ?? "no editor")
        check("\(mode.rawValue): the grouped pane selects the new folder",
              pane.fileView.selectedItems.map { $0.url.standardizedFileURL } == [created.standardizedFileURL],
              "\(pane.fileView.selectedItems.map(\.name))")
    }

    /// Two panes on the same folder: only the pane that asked for the folder
    /// edits it, and the other pane's selection is left alone.
    @MainActor private static func newFolderInSplit(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("new folder in split")
        let window = await openKeyWindow(at: folder, in: workspace)
        defer { workspace.close(window) }
        let other = window.browser
        other.setViewMode(.icons)
        window.tabs.toggleSplit()
        let asking = window.browser
        check("split: the second pane is a different pane", asking !== other)
        asking.setViewMode(.details)
        await listed(asking, at: folder)
        check("split: both panes list the fixture directory",
              samePath(asking.currentURL, folder) && samePath(other.currentURL, folder) && other.fileView.selectedItems.isEmpty)
        guard let created = asking.newFolder() else { fail("split: newFolder returned a URL") }
        await expectEventually("split: the pane that asked for the folder opens the editor") { asking.fileView.isRenaming }
        await listed(other, at: folder, names: [created.lastPathComponent])
        check("split: the other pane does not open an editor", !other.fileView.isRenaming)
        check("split: the other pane did not select the new folder",
              !other.fileView.selectedItems.contains { samePath($0.url, created) }, "\(other.fileView.selectedItems.map(\.name))")
    }

    /// The folder the user just asked for must be visible, so an active filter
    /// it does not match is cleared rather than hiding it.
    @MainActor private static func newFolderWhileFiltering(_ workspace: SmokeWorkspace) async throws {
        let window = await openKeyWindow(at: try workspace.folder("new folder while filtering"), in: workspace)
        defer { workspace.close(window) }
        let pane = window.browser
        pane.nameFilter = "zzz-no-match"
        check("the pane is filtering before New Folder", pane.isFiltering)
        guard pane.newFolder() != nil else { fail("filtered newFolder returned a URL") }
        check("New Folder clears a filter that would hide it", !pane.isFiltering)
        await expectEventually("a filtered pane still opens the editor") { pane.fileView.isRenaming }
    }

    /// A listing arriving under an open editor must never let a half-typed name
    /// commit — and must not throw the user's typing away either.
    @MainActor private static func listingDuringRename(_ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let folder = try workspace.folder("listing during rename")
        let window = await openKeyWindow(at: workspace.root, in: workspace)
        defer { workspace.close(window) }
        let pane = window.browser
        pane.navigate(to: folder)
        await expectEventually("the pane opens the New Folder fixture directory") { samePath(pane.model.listedURL, folder) }
        guard let created = pane.newFolder() else { fail("reload-case newFolder returned a URL") }
        await expectEventually("reload case: the editor opens") { pane.fileView.isRenaming }
        let half = "half-typed"
        type(half, into: openEditor(in: window))
        func isUntouched() -> Bool {
            fm.fileExists(atPath: created.path) && !fm.fileExists(atPath: folder.appendingPathComponent(half).path)
        }
        pane.fileView.reloadData()
        check("a listing refresh commits no half-typed name", isUntouched())
        // The edit is re-opened on the next run-loop pass, once the pane has
        // restored its own selection.
        await expectEventually("a listing refresh re-opens the rename it interrupted") { pane.fileView.isRenaming }
        let text = openEditor(in: window)?.string
        check("the re-opened editor still holds what was typed", text == half, text ?? "no editor")
        check("the folder on disk is still untouched", isUntouched())
        pane.fileView.endRename(commit: false)
        pane.navigate(to: workspace.root)
        await expectEventually("the pane returns to the fixture directory") { samePath(pane.model.listedURL, workspace.root) }
    }

    // MARK: - Typed names

    @MainActor private static func nameRules(_ workspace: SmokeWorkspace) throws {
        func item(_ url: URL) -> FileItem { FileItem(url: url)! }
        let photo = try item(workspace.file("name rules/photo.tar.gz")), plain = try item(workspace.file("name rules/README"))
        let padded = try item(workspace.file("name rules/ padded.txt")), folder = try item(workspace.folder("name rules/v1.2"))
        check("the base name opens selected, up to the last extension",
              photo.baseNameRange.length == 9 && plain.baseNameRange.length == 6)
        check("a folder's dot is part of its name", folder.baseNameRange.length == 4)
        check("a new name is trimmed", photo.newName(typed: " b.gz\n") == "b.gz")
        check("a name left alone is no rename, even one trimming would change",
              photo.newName(typed: photo.name) == nil && photo.newName(typed: photo.name + " ") == nil && padded.newName(typed: padded.name) == nil)
        check("an empty name or one with a slash is refused",
              photo.newName(typed: "  ") == nil && photo.newName(typed: "a/b") == nil)

        let field = NSTextField(labelWithString: photo.displayName), rename = FieldRename(in: IconGridViewController(model: DirectoryModel(provider: LocalFileProvider())))
        rename.begin(photo, in: field) {}
        check("a rename that gets no editor is not left open", !rename.isOpen && !field.isEditable && field.stringValue == photo.displayName)
    }

    /// The same names are taken and refused whichever view they are typed in.
    @MainActor private static func typedNames(_ mode: ViewMode, _ workspace: SmokeWorkspace) async throws {
        let old = try workspace.file("typed in \(mode.rawValue)/old.txt"), folder = old.deletingLastPathComponent()
        let window = await openKeyWindow(at: folder, in: workspace)
        defer { workspace.close(window) }
        let pane = window.browser
        pane.setViewMode(mode)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }
        func rename(to name: String) {
            pane.fileView.select(urls: [old])
            pane.fileView.beginRename(item: pane.fileView.selectedItems[0])
            check("\(mode): the name opens for \"\(name)\"", pane.fileView.isRenaming)
            type(name, into: openEditor(in: window))
            pane.fileView.endRename(commit: true)
        }
        for refused in ["a/b", " old.txt ", " "] {
            rename(to: refused)
            check("\(mode): \"\(refused)\" renames nothing", names() == ["old.txt"] && !pane.fileView.isRenaming, "\(names())")
        }
        rename(to: " new.txt ")
        check("\(mode): the spaces around a new name are dropped", names() == ["new.txt"], "\(names())")
    }

    // MARK: - Click to rename

    @MainActor private static func clickToRename(_ workspace: SmokeWorkspace) async throws {
        let folder = try workspace.folder("click to rename/sub").deletingLastPathComponent()
        try workspace.file("click to rename/note.txt")
        let window = await openKeyWindow(at: folder, in: workspace)
        defer { workspace.close(window) }
        let list = window.browser.fileList, table = list.tableView
        await listingSettles(window.browser.model)

        list.select(name: "note.txt")
        let row = table.selectedRow, delay = 0.2
        table.scheduleRename(row: row, after: delay)
        check("rename is pending, not immediate", table.hasPendingRename && openEditor(in: window) == nil)
        await timersFired(within: delay)
        check("rename fires after the delay", openEditor(in: window) != nil)
        let field = (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView)?.textField
        let selection = field?.currentEditor()?.selectedRange
        check("base name preselected (not the extension)", selection == NSRange(location: 0, length: 4), "\(String(describing: selection))")
        window.window?.makeFirstResponder(table)      // ends editing without change
        check("field editable only while editing", field?.isEditable == false)

        table.scheduleRename(row: row, after: delay)
        list.select(name: "sub")
        check("selection change cancels pending rename", !table.hasPendingRename)
        await timersFired(within: delay)
        check("cancelled rename never fired", openEditor(in: window) == nil)
    }

    /// A refresh cancels a pending click-to-rename. Waits until the pane has
    /// listed nothing for longer than the watcher takes to report a change
    /// (0.25 s) and the pane to act on it (0.15 s).
    @MainActor private static func listingSettles(_ model: DirectoryModel) async {
        var generation = model.generation, quietSince = Date()
        await expectEventually("filesystem refresh settles before delayed rename") {
            if model.generation != generation { generation = model.generation; quietSince = Date() }
            return Date().timeIntervalSince(quietSince) >= 0.75
        }
    }

    /// A drag session must never end in a rename.
    @MainActor private static func dragSessions(_ workspace: SmokeWorkspace) async throws {
        try workspace.file("drag sessions/note.txt")
        let window = await openKeyWindow(at: workspace.root.appendingPathComponent("drag sessions"), in: workspace)
        defer { workspace.close(window) }
        let list = window.browser.fileList.tableView
        list.noteDragSessionBegan()
        check("no rename after a drag session", !list.renameAllowedAfterMouseUp(candidate: true, pointerTravelled: 0))
        check("drag flag is consumed", list.renameAllowedAfterMouseUp(candidate: true, pointerTravelled: 0))
        check("no rename when the pointer travelled", !list.renameAllowedAfterMouseUp(candidate: true, pointerTravelled: 12))
        check("no rename without a candidate", !list.renameAllowedAfterMouseUp(candidate: false, pointerTravelled: 0))
        window.browser.fileView.select(name: "note.txt")
        list.scheduleRename(row: list.selectedRow, after: 0.3)
        list.noteDragSessionBegan()
        check("a drag session cancels an already scheduled rename", !list.hasPendingRename)
        list.scheduleRename(row: list.selectedRow, after: 0.2)
        list.noteDragSessionEnded()
        check("a drag session ending cancels it too", !list.hasPendingRename)
    }
}
