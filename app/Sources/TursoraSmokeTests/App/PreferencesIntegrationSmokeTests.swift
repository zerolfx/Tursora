import AppKit
@testable import TursoraKit

/// Preferences changed while a window is open: its menus, file names, rename
/// editor and terminal follow at once.
enum PreferencesIntegrationSmokeTests: SmokeSuite {
    static let name = "Preferences integration"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("settings")
        defer { workspace.remove() }
        let directory = try workspace.folder("Documents")
        let file = try workspace.file("Documents/sample.txt", "sample")
        let folder = try workspace.folder("Documents/folder.v1")
        let nestedFile = try workspace.file("Documents/folder.v1/sample.txt", "nested")
        let wc = workspace.openWindow(key: true)
        await listed(wc.browser, at: workspace.root)
        // A second tab, so that the active folder is not the one the window opened at.
        wc.tabs.newTab(at: directory)
        await listed(wc.browser, at: directory, names: ["folder.v1", "sample.txt"])
        // `editColumn` opens no editor without a key window.
        NSApp.activate(ignoringOtherApps: true)
        await waitUntil("the window takes keyboard focus") { wc.window?.isKeyWindow == true }

        guard let terminalItem = NSApp.mainMenu?.firstItem(action: #selector(MainWindowController.toggleTerminal(_:))) else {
            fail("the View menu has a terminal command")
        }
        check("explicit terminal opt-out leaves no panel", wc.terminal.panel == nil && !AppPreferences.shared.experimentalTerminalEnabled)
        check("explicit ZIP browsing opt-out remains effective", !AppPreferences.shared.experimentalZIPBrowsingEnabled)
        check("terminal command hidden while disabled", terminalItem.isHidden)
        try filterShortcut()
        nestedSelection(wc.browser, folder: folder, nestedFile: nestedFile)
        for mode in ViewMode.allCases { hiddenExtensions(wc, mode, file: file, folder: folder) }
        terminal(wc, item: terminalItem, directory: directory)
        check("display preference does not rename the actual file", FileManager.default.fileExists(atPath: file.path))
        await refreshKeepsNestedSelection(wc.browser, folder: folder, nestedFile: nestedFile)
        closedTab(wc)
    }

    @MainActor private static func filterShortcut() throws {
        let item = NSApp.mainMenu?.firstItem(action: #selector(MainWindowController.focusFilter(_:)))
        let shortcuts = ShortcutStore.shared
        try shortcuts.set(.init(keyEquivalent: "f", modifierFlags: [.command, .option, .shift]), for: ShortcutCatalog.filterID, menu: NSApp.mainMenu)
        check("filter shortcut updates the real menu immediately",
              item?.keyEquivalent == "f" && item?.keyEquivalentModifierMask == [.command, .option, .shift])
        try shortcuts.reset(ShortcutCatalog.filterID)
        check("filter shortcut reset restores Command F", item?.keyEquivalentModifierMask == .command)
    }

    /// Selects the file inside the expanded folder, whose name a file beside the folder shares.
    @MainActor private static func selectNested(_ b: BrowserViewController, folder: URL, nestedFile: URL) -> FileNode {
        b.setViewMode(.details)
        guard let node = b.model.node(for: folder) else { fail("the folder has a row") }
        b.fileList.expand(node)
        b.fileView.select(urls: [nestedFile])
        return node
    }

    @MainActor private static func isSelected(_ url: URL, in b: BrowserViewController) -> Bool {
        b.fileView.selectedItems.map { $0.url.standardizedFileURL } == [url.standardizedFileURL]
    }

    @MainActor private static func nestedSelection(_ b: BrowserViewController, folder: URL, nestedFile: URL) {
        let node = selectNested(b, folder: folder, nestedFile: nestedFile)
        check("exact selection distinguishes nested duplicate names", isSelected(nestedFile, in: b))
        b.fileList.cutURLs = [nestedFile]
        check("cut appearance preserves nested file identity", isSelected(nestedFile, in: b))
        b.fileList.cutURLs = []
        b.fileList.collapse(node)
    }

    @MainActor private static func hiddenExtensions(_ wc: MainWindowController, _ mode: ViewMode, file: URL, folder: URL) {
        let b = wc.browser, fm = FileManager.default
        b.setViewMode(mode)
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        b.fileView.select(urls: [file])
        AppPreferences.shared.showFileExtensions = false
        check("\(mode.rawValue): hiding extensions keeps exact selection", isSelected(file, in: b),
              "selected=\(b.fileView.selectedItems.map(\.url)) expected=\(file) "
                + "rows=\(b.fileList.tableView.numberOfRows) items=\(b.model.items.map(\.url))")
        guard let item = b.model.items.first(where: { $0.url.standardizedFileURL == file.standardizedFileURL }) else {
            fail("\(mode.rawValue): the file is listed")
        }
        check("\(mode.rawValue): filename display hides extension only",
              item.displayName == "sample" && FileItem(url: folder)?.displayName == "folder.v1")

        b.fileView.beginRename(item: item)
        guard let editor = wc.window?.firstResponder as? NSTextView else { fail("\(mode.rawValue): rename opens an editor") }
        check("\(mode.rawValue): rename retains the full extension", editor.string == "sample.txt", editor.string)
        // Finder preselects the base name so typing keeps the extension;
        // selecting the whole string would turn a typed word into a file with
        // no extension at all.
        check("\(mode.rawValue): rename preselects the base name, not the extension",
              editor.selectedRange() == NSRange(location: 0, length: 6), "\(editor.selectedRange())")
        let typed = file.deletingLastPathComponent().appendingPathComponent("changed-name.txt")
        editor.string = typed.lastPathComponent
        let escape = #selector(NSResponder.cancelOperation(_:))
        if let field = editor.delegate as? NSTextField {
            _ = field.delegate?.control?(field, textView: editor, doCommandBy: escape)
        } else {
            // NSTextView does not implement cancelOperation: itself; a real
            // Escape reaches it through doCommand(by:), which walks the
            // responder chain — the column view's browser handles it there.
            editor.doCommand(by: escape)
        }
        check("\(mode.rawValue): Escape cancels typed rename", fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: typed.path))
        wc.window?.makeFirstResponder(b.focusView)
        AppPreferences.shared.showFileExtensions = true
        check("\(mode.rawValue): showing extensions restores full display name", FileItem(url: file)?.displayName == "sample.txt")
    }

    /// A closed tab is kept as it was, out of the window's sight.
    @MainActor private static func closedTab(_ wc: MainWindowController) {
        let pane = wc.browser
        pane.setViewMode(.details)
        func names() -> [String] {
            wc.window?.contentView?.layoutSubtreeIfNeeded()
            let table = pane.fileList.tableView, column = table.column(withIdentifier: ListColumn.name.id)
            return (0..<table.numberOfRows).compactMap { (table.view(atColumn: column, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue }
        }
        let before = names()
        wc.closeTab(nil)
        AppPreferences.shared.showFileExtensions = false
        wc.reopenClosedTab(nil)
        check("a tab reopened after extensions were hidden shows its names without them",
              wc.browser === pane && before.contains("sample.txt") && names().contains("sample"), "\(before) then \(names())")
        AppPreferences.shared.showFileExtensions = true
    }

    @MainActor private static func terminal(_ wc: MainWindowController, item: NSMenuItem, directory: URL) {
        AppPreferences.shared.experimentalTerminalEnabled = true
        check("enabling experiment reveals terminal command", !item.isHidden)
        wc.toggleTerminal(nil)
        check("terminal panel opens without a user shell in smoke mode", wc.terminal.isVisible && wc.terminal.panel?.isRunning == false)
        check("terminal starts in active folder", wc.terminal.panel?.folders.destination.standardizedFileURL == directory.standardizedFileURL)
        AppPreferences.shared.experimentalTerminalEnabled = false
        check("disabling terminal hides its retained session immediately", !wc.terminal.isVisible && wc.terminal.panel != nil && item.isHidden)
    }

    @MainActor private static func refreshKeepsNestedSelection(_ b: BrowserViewController, folder: URL, nestedFile: URL) async {
        _ = selectNested(b, folder: folder, nestedFile: nestedFile)
        let generation = b.model.generation
        b.refreshPreservingSelection()
        await expectEventually("external refresh completes with duplicate filenames") { b.model.generation > generation }
        check("external refresh keeps the nested file selected", isSelected(nestedFile, in: b))
    }
}
