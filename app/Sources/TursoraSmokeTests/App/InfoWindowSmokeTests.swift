import AppKit
@testable import TursoraKit

/// Get Info, the Summary window and the Inspector: what they show, what they
/// change, and how they follow a rename, a selection or a deletion.
enum InfoWindowSmokeTests: SmokeSuite {
    static let name = "Info window"

    @MainActor static func run() async throws {
        sectionLayout()
        let workspace = try SmokeWorkspace("info")
        defer { InfoWindowController.closeAll(); workspace.remove() }
        let file = try workspace.file("info.txt", "hello world")
        let folder = try workspace.folder("infoDir")
        try workspace.file("infoDir/a.txt", "a")
        try workspace.file("infoDir/b.txt", "bb")
        locations(file)
        permissions()
        sizes()
        try facts(file, folder)
        await folderSize(folder)

        let wc = workspace.openWindow(key: true)
        let b = wc.browser
        await listed(b, at: workspace.root, names: ["info.txt", "infoDir"])
        // The Inspector follows the main window, and an inactive application has none.
        NSApp.activate(ignoringOtherApps: true)
        await waitUntil("the browser window is the main window") { wc.window?.isMainWindow == true }
        menus(b)
        let info = openInfo(b)
        await contents(info)
        attributes(info, of: file)
        await chooseDuringAChange(info, of: file)
        await rename(info, file)
        try await renameWhileTyping(info, file)
        await listed(b, at: workspace.root, names: ["info.txt", "infoDir", "sibling.txt"])
        b.fileList.select(name: "info.txt")
        b.getInfo(nil)
        check("⌘I on the same item reuses its window", InfoWindowController.openWindows.count == 1,
              "windows=\(InfoWindowController.openWindows.map(\.urls)) targets=\(b.infoTargets)")
        summary(b)
        try await inspectorAndRenames(b, deleting: file)
    }

    // MARK: - One section

    @MainActor private static func sectionLayout() {
        let content = NSView()
        content.heightAnchor.constraint(equalToConstant: 200).isActive = true
        let section = InfoSection(key: "smoke-layout", title: "Preview:", content: content)
        section.isExpanded = true
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 300))
        host.addSubview(section)
        section.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            section.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            section.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            section.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutSubtreeIfNeeded()
        check("Info section content fills the inset width", abs(content.frame.width - 328) < 1,
              "content=\(content.frame), section=\(section.frame)")
        check("Info section content starts at the left inset", abs(content.convert(content.bounds, to: section).minX - 16) < 1)
        check("Info section header fills the inset width", abs((section.arrangedSubviews.first?.frame.width ?? 0) - 328) < 1)
        section.toggle()
        host.layoutSubtreeIfNeeded()
        check("Info section collapse reduces its height", section.frame.height < 80)
        section.toggle()
        host.setFrameSize(NSSize(width: 440, height: 300))
        host.layoutSubtreeIfNeeded()
        check("Info section expands and follows resize", abs(content.frame.width - 408) < 1 && section.frame.height > 200)
        guard let header = section.arrangedSubviews.first as? NSStackView, let chevron = header.arrangedSubviews.last?.frame else {
            fail("Info section has a header")
        }
        check("Info section chevron keeps its size at the right edge", chevron.width > 0 && chevron.width < 20
              && abs(chevron.maxX - header.bounds.maxX) < 2, "\(chevron) in \(header.bounds)")
    }

    // MARK: - Facts, in Finder's wording

    @MainActor private static func locations(_ file: URL) {
        let line = FileInfo.whereString(for: file)
        check("Where: ends with the parent's name", line.hasSuffix(file.deletingLastPathComponent().lastPathComponent), line)
        check("Where: starts at the volume", line.hasPrefix(FileManager.default.componentsToDisplay(forPath: "/")?.first ?? "Macintosh HD"), line)
    }

    @MainActor private static func permissions() {
        check("privilege 644 owner", FileInfo.privilege(mode: 0o644, who: .owner) == .readWrite)
        check("privilege 644 group/everyone",
              FileInfo.privilege(mode: 0o644, who: .group) == .readOnly && FileInfo.privilege(mode: 0o644, who: .everyone) == .readOnly)
        check("privilege 733 everyone is a drop box", FileInfo.privilege(mode: 0o733, who: .everyone) == .writeOnly)
        check("No Access for everyone → 640", FileInfo.mode(0o644, setting: .noAccess, for: .everyone, isFolder: false) == 0o640)
        check("a file keeps its execute bit", FileInfo.mode(0o755, setting: .readOnly, for: .group, isFolder: false) == 0o755)
        check("a folder's Read only keeps x", FileInfo.mode(0o755, setting: .readOnly, for: .everyone, isFolder: true) == 0o755)
        check("a folder's No Access drops x", FileInfo.mode(0o755, setting: .noAccess, for: .everyone, isFolder: true) == 0o750)
    }

    @MainActor private static func sizes() {
        func line(_ bytes: Int64, onDisk: Int64, items: Int = 0, isFolder: Bool = false) -> String {
            FileInfo.sizeString(FileInfo.Size(bytes: bytes, onDisk: onDisk, items: items, isFolder: isFolder, finished: true))
        }
        let file = line(6148, onDisk: 8192), folder = line(3, onDisk: 8192, items: 2, isFolder: true)
        check("file size string", file == "6,148 bytes (8 KB on disk)", file)
        check("zero size string", line(0, onDisk: 0) == "Zero bytes (Zero bytes on disk)")
        check("folder size string", folder == "8 KB on disk (3 bytes) for 2 items", folder)
        check("available space falls back when important-usage space is unknown",
              FileInfo.availableCapacity(important: 0, available: 500) == 500 && FileInfo.availableCapacity(important: nil, available: 500) == 500)
        check("available space prefers the important-usage figure, which counts purgeable files",
              FileInfo.availableCapacity(important: 700, available: 500) == 700)
        check("a full volume has no available space", FileInfo.availableCapacity(important: 0, available: 0) == 0)
    }

    @MainActor private static func facts(_ file: URL, _ folder: URL) throws {
        let kinds = FileInfo.summaryKind(for: [file, folder]), kind = FileInfo.kind(of: file)
        check("summary kind", kinds == "1 document, 1 folder", kinds)
        check("kind of a text file", kind.lowercased().contains("text"), kind)
        try FileInfo.setComment("hello comment", for: file)
        check("comment round-trips through the xattr", FileInfo.comment(for: file) == "hello comment", FileInfo.comment(for: file))
        try FileInfo.setComment("", for: file)
        check("empty comment removes the xattr", FileInfo.comment(for: file) == "")
        check("bundle info has a version",
              FileInfo.bundleInfo(for: URL(fileURLWithPath: "/System/Applications/Calculator.app")).contains { $0.0 == "Version" })
        check("volume info for /", FileInfo.volumeInfo(for: URL(fileURLWithPath: "/")).contains { $0.0 == "Capacity" })
    }

    @MainActor private static func folderSize(_ folder: URL) async {
        var size = FileInfo.Size(), cancelledReports = 0
        FileInfo.computeSize(of: [folder], countingChildren: true) { _ in cancelledReports += 1 }.cancel()
        FileInfo.computeSize(of: [folder], countingChildren: true) { size = $0 }
        await waitUntil("the folder's size is computed") { size.finished }
        check("a cancelled size calculation reports nothing", cancelledReports == 0)
        check("folder size counts 2 items and 3 bytes", size.items == 2 && size.bytes == 3, "\(size)")
    }

    // MARK: - The window

    @MainActor private static func menus(_ b: BrowserViewController) {
        let fileMenu = NSApp.mainMenu?.item(withTitle: "File")?.submenu
        check("File ▸ New Folder has Finder's icon", fileMenu?.item(withTitle: "New Folder")?.image != nil)
        check("File ▸ Get Info is ⌘I", fileMenu?.item(withTitle: "Get Info")?.keyEquivalent == "i")
        check("File ▸ Show Inspector is the ⌥ alternate", fileMenu?.item(withTitle: "Show Inspector")?.isAlternate == true)
        let background = b.buildContextMenu(for: [])
        check("background menu: New Folder has an icon", background.items.first?.title == "New Folder" && background.items.first?.image != nil)
        check("background menu offers Get Info", background.item(withTitle: "Get Info") != nil)
        let item = b.buildContextMenu(for: b.model.items.filter { $0.name == "info.txt" })
        check("item menu offers Get Info", item.item(withTitle: "Get Info") != nil)
    }

    @MainActor private static func openInfo(_ b: BrowserViewController) -> InfoWindowController {
        AppDefaults.shared.set(false, forKey: InfoSection.explicitPreferenceKey(for: "comments"))
        b.fileList.select(name: "info.txt")
        b.getInfo(nil)
        guard let info = InfoWindowController.openWindows.first else { fail("info window opened") }
        check("one info window", InfoWindowController.openWindows.count == 1)
        return info
    }

    @MainActor private static func contents(_ info: InfoWindowController) async {
        check("title is '<name> Info'", info.window?.title == "info.txt Info", info.window?.title ?? "nil")
        check("header shows the name", info.displayedName == "info.txt")
        let keys = info.sectionKeys.filter { $0 != "moreInfo" }
        check("sections in Finder's order", keys == ["general", "name", "comments", "openWith", "preview", "sharing"], "\(info.sectionKeys)")
        check("General has Kind/Where/Created/Modified",
              ["Kind", "Where", "Created", "Modified"].allSatisfy { info.value(for: $0)?.isEmpty == false })
        check("name field holds the full name", info.nameFieldValue == "info.txt")
        check("Open with lists at least one app", info.openWithTitles.count >= 1, "\(info.openWithTitles)")
        info.chooseOpenWith("Other…")
        check("the panel for another application opens on no headless run, and the choice goes back",
              info.window?.attachedSheet == nil && info.openWithChoice == info.openWithTitles.first, "\(info.openWithChoice ?? "")")
        check("permissions table has three rows", info.permissionRowCount == 3)
        check("window fits its content", (info.window?.frame.height ?? 0) > 300, "\(info.window?.frame.height ?? 0)")
        info.window?.contentView?.layoutSubtreeIfNeeded()
        let width = (info.window?.contentView as? NSScrollView)?.contentView.bounds.width ?? 0
        check("Info sections fill the scroll viewport",
              width > 0 && info.sectionKeys.allSatisfy { abs((info.section($0)?.frame.width ?? 0) - width) < 1 })
        check("Info preview has the full inset width", abs((info.section("preview")?.content.frame.width ?? 0) - (width - 32)) < 1)
        let comments = info.section("comments")
        check("a section remembered collapsed opens collapsed", comments?.isExpanded == false && comments?.content.isHidden == true)
        check("sections show a chevron", info.section("general")?.chevron.image != nil)
        comments?.toggle()
        check("toggling expands it", comments?.isExpanded == true && comments?.content.isHidden == false)
        check("the Info window never becomes main", NSApp.mainWindow !== info.window,
              "active=\(NSApp.isActive) main=\(NSApp.mainWindow?.title ?? "nil") key=\(NSApp.keyWindow?.title ?? "nil")")
        await expectEventually("size finished") { info.isSizeFinished }
        check("Size: is the file form", info.value(for: "Size") == "11 bytes (4 KB on disk)", info.value(for: "Size") ?? "nil")
        check("header size is short", info.displayedHeaderSize == "4 KB", info.displayedHeaderSize)
    }

    @MainActor private static func attributes(_ info: InfoWindowController, of file: URL) {
        info.setLocked(true)
        check("Locked sets the immutable flag", FileInfo.isLocked(file))
        info.setLocked(false)
        check("unlocked again", !FileInfo.isLocked(file))
        info.setHiddenExtension(true)
        check("Hide extension sets the flag", FileInfo.hasHiddenExtension(file))
        info.setHiddenExtension(false)
        info.setPrivilege(.noAccess, for: .everyone)
        check("everyone → No Access clears the bits", everyoneBits(file) == 0, "\(String(describing: everyoneBits(file)))")
        info.setPrivilege(.readOnly, for: .everyone)
        check("everyone → Read only", everyoneBits(file) == 0o4, "\(String(describing: everyoneBits(file)))")
    }

    private static func everyoneBits(_ file: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int).map { $0 & 0o7 }
    }

    /// A change in the folder while a menu of the window is open must not lose the choice.
    @MainActor private static func chooseDuringAChange(_ info: InfoWindowController, of file: URL) async {
        // `attributes` announced changes of its own.
        await timersFired(within: 0.5)
        func privileges() -> NSPopUpButton? {
            info.pane(InfoPermissionsPane.self)?.table.view(atColumn: 1, row: 2, makeIfNecessary: true) as? NSPopUpButton
        }
        guard let menu = privileges() else { fail("everyone has a privilege menu") }
        await withCheckedContinuation { continuation in
            // Off the main queue, which would not run anything else until this is over.
            RunLoop.main.perform {
                DirectoryChanges.post([file.deletingLastPathComponent()])
                let end = Date().addingTimeInterval(0.5)
                while Date() < end { RunLoop.main.run(mode: .eventTracking, before: end) }
                menu.selectItem(withTitle: FileInfo.Privilege.noAccess.rawValue)
                menu.sendAction(menu.action, to: menu.target)
                continuation.resume()
            }
        }
        check("a privilege chosen while the folder changes is applied", everyoneBits(file) == 0,
              "\(String(describing: everyoneBits(file)))")
        await expectEventually("the window shows it in the menu that took the other's place",
                               detail: { privileges()?.titleOfSelectedItem ?? "nil" }) {
            privileges() !== menu && privileges()?.titleOfSelectedItem == FileInfo.Privilege.noAccess.rawValue
        }
        info.setPrivilege(.readOnly, for: .everyone)
    }

    // MARK: - Renaming from the window

    @MainActor private static func rename(_ info: InfoWindowController, _ file: URL) async {
        let fm = FileManager.default, renamed = file.deletingLastPathComponent().appendingPathComponent("info2.txt")
        info.commitRename("info2.txt")
        check("rename from the Info window", fm.fileExists(atPath: renamed.path) && info.urls.map(\.lastPathComponent) == ["info2.txt"],
              "exists=\(fm.fileExists(atPath: renamed.path)) urls=\(info.urls.map(\.lastPathComponent))")
        await expectEventually("title follows the rename", detail: { info.window?.title ?? "nil" }) { info.window?.title == "info2.txt Info" }
        check("undo is registered on the Info window", info.window?.undoManager?.undoActionName == "Rename")
        info.window?.undoManager?.undo()
        await expectEventually("undo rename", detail: { info.window?.title ?? "nil" }) {
            fm.fileExists(atPath: file.path) && info.window?.title == "info.txt Info"
        }
    }

    /// A change in the folder while a name is being typed must neither commit nor drop the edit.
    @MainActor private static func renameWhileTyping(_ info: InfoWindowController, _ file: URL) async throws {
        let fm = FileManager.default, root = file.deletingLastPathComponent(), half = root.appendingPathComponent("half")
        info.section("name")?.isExpanded = true
        info.beginEditingName()
        info.typeName("half")
        check("name field is being edited", info.isEditing)
        try Data("x".utf8).write(to: root.appendingPathComponent("sibling.txt"))
        DirectoryChanges.post([root])
        // Longer than the delay before a rebuild and the file system's own notice of the file.
        await timersFired(within: 0.5)
        check("rebuild waits while typing", info.isEditing && info.nameFieldValue == "half"
              && fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: half.path))
        info.window?.makeFirstResponder(nil)
        await expectEventually("ending the edit commits and rebuilds", detail: { info.window?.title ?? "nil" }) {
            fm.fileExists(atPath: half.path) && info.window?.title == "half Info" && !info.isEditing
        }
        info.commitRename("info.txt")
        await expectEventually("renamed back", detail: { info.window?.title ?? "nil" }) {
            fm.fileExists(atPath: file.path) && info.window?.title == "info.txt Info"
        }
    }

    // MARK: - Summary and Inspector

    @MainActor private static func summary(_ b: BrowserViewController) {
        b.fileList.select(names: ["info.txt", "infoDir"])
        b.getSummaryInfo(nil)
        guard let summary = InfoWindowController.openWindows.first(where: { $0.mode == .summary }) else { fail("summary window") }
        check("summary title", summary.window?.title == "Multiple Item Info")
        check("summary header counts items", summary.displayedName == "2 items")
        check("summary Kind:", summary.value(for: "Kind") == "1 document, 1 folder", summary.value(for: "Kind") ?? "nil")
        check("summary has only General", summary.sectionKeys == ["general"], "\(summary.sectionKeys)")
        // A folder's URL loses its trailing slash when the browser renames it.
        InfoWindowController.showSummary(for: summary.urls.map { URL(fileURLWithPath: $0.path, isDirectory: false) }, relativeTo: nil)
        check("⌃⌘I on the same items reuses their window, however their URLs are written",
              InfoWindowController.openWindows.filter { $0.mode == .summary }.count == 1, "\(summary.urls)")
    }

    @MainActor private static func inspectorAndRenames(_ b: BrowserViewController, deleting file: URL) async throws {
        let fm = FileManager.default, root = file.deletingLastPathComponent()
        func title(_ info: InfoWindowController) -> String { info.window?.title ?? "nil" }
        b.showInspector(nil)
        guard let inspector = InfoWindowController.inspector else { fail("inspector") }
        await expectEventually("inspector shows the selection as a summary",
                               detail: { "\(inspector.displayedName) urls=\(inspector.urls.map(\.lastPathComponent))" }) {
            inspector.isSummary && inspector.displayedName == "2 items"
        }
        b.fileList.select(name: "infoDir")
        await expectEventually("inspector follows a new selection", detail: { title(inspector) }) { title(inspector) == "infoDir Info" }
        await expectEventually("inspector shows a folder's Size: form", detail: { inspector.value(for: "Size") ?? "nil" }) {
            inspector.value(for: "Size")?.hasSuffix("for 2 items") == true
        }

        // A rename in the browser: its Info window and the Inspector follow, the selection too.
        b.getInfo(nil)
        guard let folder = b.model.items.first(where: { $0.name == "infoDir" }),
              let folderInfo = InfoWindowController.openWindows.first(where: { $0.mode == .item && $0.urls == [folder.url] }) else {
            fail("Info window for infoDir")
        }
        b.rename(folder, to: "infoDir2")
        // The pane lists again at once, then when the change is announced and when the
        // file system reports it: the selection has to outlast them all.
        await timersFired(within: 0.6)
        await expectEventually("browser rename keeps the item selected", detail: { "\(b.fileList.selectedItems.map(\.name))" }) {
            b.fileList.selectedItems.map(\.name) == ["infoDir2"]
        }
        await expectEventually("Info window follows a browser rename", detail: { title(folderInfo) }) { title(folderInfo) == "infoDir2 Info" }
        await expectEventually("Inspector follows a browser rename", detail: { title(inspector) }) { title(inspector) == "infoDir2 Info" }

        // A rename made outside the app is found by the item's inode.
        let moved = root.appendingPathComponent("infoDir3")
        try fm.moveItem(at: root.appendingPathComponent("infoDir2"), to: moved)
        await expectEventually("Info window follows an outside rename", detail: { title(folderInfo) }) { title(folderInfo) == "infoDir3 Info" }

        let typed = "typed before a rebuild"
        folderInfo.typeComment(typed)
        await listed(b, at: root, names: ["info.txt", "infoDir3", "sibling.txt"])
        // The rename emptied the selection, so the Inspector may show the folder already.
        b.fileList.select(name: "sibling.txt")
        await waitUntil("inspector shows the item selected last", detail: { title(inspector) }) { title(inspector) == "sibling.txt Info" }
        b.fileList.select(name: nil)
        await expectEventually("inspector shows the folder when nothing is selected", detail: { title(inspector) }) {
            title(inspector) == "\(root.lastPathComponent) Info"
        }

        // By name: the path of an item that is gone resolves differently.
        func showsFile() -> Bool {
            InfoWindowController.openWindows.contains { $0.urls.map(\.lastPathComponent).contains(file.lastPathComponent) }
        }
        check("Info windows show the item about to be deleted", showsFile())
        try fm.removeItem(at: file)
        DirectoryChanges.post([root])
        await expectEventually("deleting the item closes its Info windows",
                               detail: { "\(InfoWindowController.openWindows.map(title))" }) { !showsFile() }
        await expectEventually("a rebuild saves the comment typed before it", detail: { folderInfo.shownComment ?? "nil" }) {
            folderInfo.shownComment == typed && FileInfo.comment(for: moved) == typed
        }

        folderInfo.typeComment("closing note")
        InfoWindowController.closeAll()
        check("closeAll empties the registry", InfoWindowController.openWindows.isEmpty && InfoWindowController.inspector == nil)
        check("closing saves a comment still being typed", FileInfo.comment(for: moved) == "closing note", FileInfo.comment(for: moved))
    }
}
