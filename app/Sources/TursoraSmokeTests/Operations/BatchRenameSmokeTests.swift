import AppKit
@testable import TursoraKit

/// Finder-style batch rename: the pure planner and validator first, then the
/// two-pass filesystem helper (chains, swaps, case-only names, rollback), then
/// the real sheet in both file views, with a split pane, filtering, grouping,
/// undo/redo and search results.
@MainActor
enum BatchRenameSmokeTests: FileSuite {
    nonisolated static let name = "Batch rename"
    nonisolated static let checkPrefix = "batch rename: "

    static func run() async throws {
        pureNames()
        pureLabels()
        pureValidation()
        try operations()
        for mode in ViewMode.allCases {
            try await sheetFlow(mode: mode)
            try await overlappingNames(mode: mode)
        }
        try await searchResults()
    }

    // MARK: - Pure planning

    private static let stamp = Date(timeIntervalSince1970: 1_789_000_000)

    private static func entries(_ names: [String]) -> [BatchRename.Entry] {
        names.map { .init(url: URL(fileURLWithPath: "/parent/" + $0)) }
    }

    private static func plan(_ names: [String], mode: BatchRename.Mode) -> [String] {
        BatchRename.plan(entries(names), mode: mode)
    }

    /// "Name and Date", for items called a.jpg.
    private static func plan(_ dates: [Date], _ position: BatchRename.Position) -> [String] {
        BatchRename.plan(dates.map { .init(url: URL(fileURLWithPath: "/parent/a.jpg"), date: $0) },
                         mode: .format(kind: .date, custom: "Custom", start: 1, position: position))
    }

    private static func pureNames() {
        let boundaryEntries = entries(["a.txt", "b.txt"])
        let overflowing = BatchRename.Mode.format(kind: .number, custom: "#", start: Int.max, position: .afterName)
        check("overflow is rejected before constructing a preview",
              BatchRename.planningProblem(boundaryEntries, mode: overflowing)?.kind == .overflow
                && BatchRename.plan(boundaryEntries, mode: overflowing) == ["a.txt", "b.txt"])
        check("last representable number remains valid",
              BatchRename.plan(boundaryEntries, mode: .format(kind: .number, custom: "#", start: Int.max - 1, position: .afterName))
                == ["\(Int.max - 1).txt", "\(Int.max).txt"])
        let overlapping = [BatchRename.Entry(url: URL(fileURLWithPath: "/a/folder")),
                           BatchRename.Entry(url: URL(fileURLWithPath: "/a/folder/child.txt"))]
        check("overlapping paths are refused regardless of order",
              BatchRename.overlappingProblem(overlapping)?.kind == .overlapping
                && BatchRename.overlappingProblem(Array(overlapping.reversed()))?.kind == .overlapping)
        check("a name prefix is not a path ancestor",
              BatchRename.overlappingProblem([.init(url: URL(fileURLWithPath: "/a/folder")),
                                              .init(url: URL(fileURLWithPath: "/a/folder-other/child"))]) == nil)
        check("split keeps a multi-dot base", BatchRename.split("archive.tar.gz") == ("archive.tar", "gz"))
        check("split treats a dotfile as base only", BatchRename.split(".profile") == (".profile", ""))
        check("split without a dot has no extension", BatchRename.split("README") == ("README", ""))
        check("split ignores a trailing dot", BatchRename.split("draft.") == ("draft.", ""))

        let names = ["IMG_001.jpg", "IMG_002.jpg", "IMG_003.jpg"]
        check("Replace Text rewrites every occurrence in order",
              plan(names, mode: .replace(find: "IMG_", replacement: "Photo ")) == ["Photo 001.jpg", "Photo 002.jpg", "Photo 003.jpg"])
        check("Replace Text can change an extension like Finder",
              plan(["note.txt"], mode: .replace(find: ".txt", replacement: ".md")) == ["note.md"])
        check("Replace Text with an empty Find leaves names alone",
              plan(names, mode: .replace(find: "", replacement: "x")) == names)

        check("Add Text after name keeps the extension",
              plan(names, mode: .add(text: " copy", position: .afterName)) == ["IMG_001 copy.jpg", "IMG_002 copy.jpg", "IMG_003 copy.jpg"])
        check("Add Text before name keeps the extension",
              plan(["archive.tar.gz"], mode: .add(text: "old ", position: .beforeName)) == ["old archive.tar.gz"])
        check("Add Text with empty text leaves names alone",
              plan(names, mode: .add(text: "", position: .afterName)) == names)

        // KIO's placeholder (batchrenamejob.cpp): one run of "#" is replaced in
        // place and the run's length sets the zero padding. These pin the rules
        // that are easy to get subtly wrong.
        check("a run of # is replaced in place, padded to the run's length",
              plan(names, mode: .format(kind: .number, custom: "Photo ###", start: 1, position: .afterName))
                  == ["Photo 001.jpg", "Photo 002.jpg", "Photo 003.jpg"])
        check("the run may sit anywhere, not only at the end",
              plan(names, mode: .format(kind: .number, custom: "## - shot", start: 7, position: .afterName))
                  == ["07 - shot.jpg", "08 - shot.jpg", "09 - shot.jpg"])
        check("a single # is the index with no padding",
              plan(names, mode: .format(kind: .number, custom: "img #", start: 9, position: .afterName))
                  == ["img 9.jpg", "img 10.jpg", "img 11.jpg"])
        check("a number wider than the run is never truncated",
              plan(["a.jpg"], mode: .format(kind: .number, custom: "v##", start: 1234, position: .afterName))
                  == ["v1234.jpg"])
        check("two separate runs are not a placeholder, so the number is appended",
              plan(["a.jpg"], mode: .format(kind: .number, custom: "# of #", start: 4, position: .afterName))
                  == ["# of # 4.jpg"], "\(plan(["a.jpg"], mode: .format(kind: .number, custom: "# of #", start: 4, position: .afterName)))")
        check("placeholderRun finds one run and rejects none or several",
              BatchRename.placeholderRun(in: "a###b")?.length == 3
                  && BatchRename.placeholderRun(in: "none") == nil
                  && BatchRename.placeholderRun(in: "#a#") == nil)
        check("a pattern with no run still yields distinct names, so a batch can apply",
              Set(plan(names, mode: .format(kind: .number, custom: "Custom", start: 1, position: .afterName))).count == names.count)
        check("the extension is never part of the pattern",
              plan(["a.tar.gz"], mode: .format(kind: .number, custom: "x###", start: 5, position: .afterName))
                  == ["x005.gz"], "\(plan(["a.tar.gz"], mode: .format(kind: .number, custom: "x###", start: 5, position: .afterName)))")

        check("a bare pattern counts from the start number without padding",
              plan(names, mode: .format(kind: .number, custom: "Custom", start: 1, position: .afterName)) == ["Custom 1.jpg", "Custom 2.jpg", "Custom 3.jpg"])
        check("a bare pattern before the name, counting from 9",
              plan(names, mode: .format(kind: .number, custom: "Custom", start: 9, position: .beforeName)) == ["9 Custom.jpg", "10 Custom.jpg", "11 Custom.jpg"])
        check("an empty pattern is just the number",
              plan(names, mode: .format(kind: .number, custom: "", start: 1, position: .afterName)) == ["1.jpg", "2.jpg", "3.jpg"])
        check("a five-# run pads to five digits, as Name and Counter did",
              plan(names, mode: .format(kind: .number, custom: "Custom #####", start: 1, position: .afterName)) == ["Custom 00001.jpg", "Custom 00002.jpg", "Custom 00003.jpg"])
        check("padding never truncates a wide number",
              BatchRename.padded(123_456, width: 5) == "123456" && BatchRename.padded(7, width: 5) == "00007")
        check("a negative number keeps its sign before the padding",
              BatchRename.padded(-5, width: 3) == "-005" && BatchRename.padded(-1234, width: 3) == "-1234",
              "\(BatchRename.padded(-5, width: 3)), \(BatchRename.padded(-1234, width: 3))")
        let negative = plan(names, mode: .format(kind: .number, custom: "Photo ###", start: -1, position: .afterName))
        check("a run counts up through zero from a negative start",
              negative == ["Photo -001.jpg", "Photo 000.jpg", "Photo 001.jpg"], "\(negative)")

        let text = BatchRename.dateStamp(stamp, timeZone: TimeZone(identifier: "UTC")!)
        check("date stamp matches Finder's form", text == "2026-09-10 at 00.26.40", text)
        let dated = plan([stamp, stamp.addingTimeInterval(3600)], .afterName)
        check("Date uses the injected date and keeps the extension",
              dated == ["Custom \(BatchRename.dateStamp(stamp)).jpg", "Custom \(BatchRename.dateStamp(stamp.addingTimeInterval(3600))).jpg"], "\(dated)")
        let before = plan([stamp], .beforeName)
        check("Date before the name", before == ["\(BatchRename.dateStamp(stamp)) Custom.jpg"], "\(before)")
        let shared = plan([stamp, stamp], .afterName)
        check("Date disambiguates a shared stamp within the batch",
              shared[0] != shared[1] && shared[1] == "Custom \(BatchRename.dateStamp(stamp)) 2.jpg", "\(shared)")
        check("plan returns one name per input",
              plan(names, mode: .format(kind: .number, custom: "x", start: 1, position: .afterName)).count == names.count)
    }

    private static func pureLabels() {
        check("menu title is singular for one item", BatchRename.menuTitle(count: 1) == "Rename" && BatchRename.menuTitle(count: 0) == "Rename")
        check("menu title is Finder's plural for several", BatchRename.menuTitle(count: 3) == "Rename 3 Items…")
        check("sheet title is Finder's label", BatchRename.sheetTitle == "Rename Finder Items:")
        check("mode popup lists Finder's three entries", BatchRename.ModeKind.allCases.map(\.rawValue) == ["Replace Text", "Add Text", "Format"])
        check("Where popup lists after name first", BatchRename.Position.allCases.map(\.title) == ["after name", "before name"])
        // Finder offers Name and Index / Name and Counter / Name and Date. The
        // first two are one rule with and without padding, and a run of "#"
        // expresses both while also placing the number freely, so they collapse
        // into Number; Date stays because a placeholder cannot carry a
        // timestamp (D80).
        check("Name Format popup lists Number and Date",
              BatchRename.FormatKind.allCases.map(\.title) == ["Number", "Date"])
        check("both retired Finder kinds are still expressible as patterns",
              plan(["a.jpg", "b.jpg"], mode: .format(kind: .number, custom: "n #", start: 1, position: .afterName))
                  == ["n 1.jpg", "n 2.jpg"]
              && plan(["a.jpg", "b.jpg"], mode: .format(kind: .number, custom: "n #####", start: 1, position: .afterName))
                  == ["n 00001.jpg", "n 00002.jpg"])
    }

    // MARK: - Pure validation

    private static func pureValidation() {
        let three = entries(["a.txt", "b.txt", "c.txt"])
        let siblings = ["/parent": Set(["a.txt", "b.txt", "c.txt", "keep.txt", ".hidden"])]
        check("distinct new names pass",
              BatchRename.validate(["x.txt", "y.txt", "z.txt"], for: three, siblings: siblings) == nil)
        check("unchanged names pass",
              BatchRename.validate(["a.txt", "b.txt", "c.txt"], for: three, siblings: siblings) == nil)

        let empty = BatchRename.validate(["", "y.txt", "z.txt"], for: three, siblings: siblings)
        check("empty name is reported", empty?.kind == .empty && empty?.index == 0)
        check("whitespace-only name is reported", BatchRename.validate(["   ", "y.txt", "z.txt"], for: three)?.kind == .empty)
        check("empty message is inline wording", empty?.message == "The name can’t be empty.", empty?.message ?? "nil")

        check("slash is invalid", BatchRename.validate(["x/y.txt", "y.txt", "z.txt"], for: three)?.kind == .invalid)
        check("colon is invalid", BatchRename.validate(["x:y.txt", "y.txt", "z.txt"], for: three)?.kind == .invalid)
        check("dot names are invalid",
              BatchRename.validate([".", "y.txt", "z.txt"], for: three)?.kind == .invalid
              && BatchRename.validate(["..", "y.txt", "z.txt"], for: three)?.kind == .invalid)
        // A combining mark joins the separator into one Swift character; the
        // file system still sees the separator.
        check("a separator is invalid even with a combining mark on it",
              BatchRename.validate(["x/\u{301}y.txt", "y.txt", "z.txt"], for: three)?.kind == .invalid
                  && BatchRename.validate(["x:\u{301}y.txt", "y.txt", "z.txt"], for: three)?.kind == .invalid
                  && !BatchRename.isValidName("x/\u{301}y", restoring: true)
                  && BatchRename.isValidName("x:\u{301}y", restoring: true))
        let invalid = BatchRename.validate(["x/y.txt", "y.txt", "z.txt"], for: three)
        check("invalid message uses Finder's RN31 wording",
              invalid?.message == "The name “x/y.txt” can’t be used.", invalid?.message ?? "nil")

        let duplicate = BatchRename.validate(["same.txt", "same.txt", "z.txt"], for: three, siblings: siblings)
        check("duplicate within the batch is reported", duplicate?.kind == .taken && duplicate?.index == 1)
        check("duplicate compares case-insensitively",
              BatchRename.validate(["same.txt", "SAME.txt", "z.txt"], for: three, siblings: siblings)?.kind == .taken)
        check("a case-sensitive volume may keep both cases",
              BatchRename.validate(["same.txt", "SAME.txt", "z.txt"], for: three, siblings: siblings, caseSensitive: true) == nil)

        let taken = BatchRename.validate(["keep.txt", "y.txt", "z.txt"], for: three, siblings: siblings)
        check("collision with a sibling outside the batch is reported", taken?.kind == .taken && taken?.index == 0)
        check("collision with a hidden sibling is reported",
              BatchRename.validate([".hidden", "y.txt", "z.txt"], for: three, siblings: siblings)?.kind == .taken)
        check("collision compares case-insensitively",
              BatchRename.validate(["KEEP.TXT", "y.txt", "z.txt"], for: three, siblings: siblings)?.kind == .taken)
        check("taken message uses Finder's RN17 wording",
              taken?.message == "The name “keep.txt” is already taken. Please choose a different name.", taken?.message ?? "nil")

        check("a chain inside the batch is allowed (a→b while b→c)",
              BatchRename.validate(["b.txt", "c.txt", "d.txt"], for: three, siblings: siblings) == nil)
        check("a swap inside the batch is allowed",
              BatchRename.validate(["b.txt", "a.txt", "c.txt"], for: three, siblings: siblings) == nil)
        check("a case-only rename of an item is allowed",
              BatchRename.validate(["A.txt", "b.txt", "c.txt"], for: three, siblings: siblings) == nil)

        let split = [BatchRename.Entry(url: URL(fileURLWithPath: "/one/draft.txt")),
                     BatchRename.Entry(url: URL(fileURLWithPath: "/two/draft.txt"))]
        let splitSiblings = ["/one": Set(["draft.txt"]), "/two": Set(["draft.txt", "final.txt"])]
        check("the same new name in different directories is allowed",
              BatchRename.validate(["final.txt", "report.txt"], for: split, siblings: splitSiblings) == nil)
        let scoped = BatchRename.validate(["report.txt", "final.txt"], for: split, siblings: splitSiblings)
        check("collision is scoped to the item's own directory", scoped?.kind == .taken && scoped?.index == 1)

        let entry = BatchRename.Entry(url: URL(fileURLWithPath: "/parent/child/file.txt"))
        check("Entry derives directory and name from a URL",
              entry.name == "file.txt" && entry.directoryKey == "/parent/child")
    }

    // MARK: - The filesystem helper

    private static func operations() throws {
        let workspace = try SmokeWorkspace("batch-rename")
        defer { workspace.remove() }
        let root = workspace.root
        func reset(_ files: [String: String]) throws {
            for name in names(in: root) { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
            for (name, content) in files { try workspace.file(name, content) }
        }
        func request(_ name: String, _ newName: String) -> FileOperations.RenameRequest {
            .init(url: root.appendingPathComponent(name), newName: newName)
        }

        try reset(["a.txt": "A", "b.txt": "B", "c.txt": "C"])
        let chain = try FileOperations.renameBatch([request("a.txt", "b.txt"), request("b.txt", "c.txt"), request("c.txt", "d.txt")])
        check("chain a→b, b→c, c→d renames every item", names(in: root) == ["b.txt", "c.txt", "d.txt"], "\(names(in: root))")
        check("chain keeps each item's content",
              text(root.appendingPathComponent("b.txt")) == "A"
              && text(root.appendingPathComponent("d.txt")) == "C")
        check("chain returns (from, to) pairs in request order",
              chain.map { ($0.from.lastPathComponent, $0.to.lastPathComponent) }.map { "\($0)→\($1)" } == ["a.txt→b.txt", "b.txt→c.txt", "c.txt→d.txt"])
        let back = try FileOperations.reverseRenameBatch(chain)
        check("reverse-order replay restores the originals", names(in: root) == ["a.txt", "b.txt", "c.txt"] && back.count == 3, "\(names(in: root))")

        try reset(["a.txt": "A", "b.txt": "B"])
        _ = try FileOperations.renameBatch([request("a.txt", "b.txt"), request("b.txt", "a.txt")])
        check("swap exchanges two names",
              text(root.appendingPathComponent("a.txt")) == "B"
              && text(root.appendingPathComponent("b.txt")) == "A")

        try reset(["a.txt": "A", "b.txt": "B", "c.txt": "C"])
        let cased = try FileOperations.renameBatch([request("a.txt", "A.txt"), request("b.txt", "b.txt")])
        check("case-only rename works on APFS and unchanged items are skipped",
              names(in: root) == ["A.txt", "b.txt", "c.txt"] && cased.count == 1, "\(names(in: root))")
        check("no-op batch returns no pairs", try FileOperations.renameBatch([request("c.txt", "c.txt")]).isEmpty)

        try reset(["a.txt": "A", "b.txt": "B", "c.txt": "C"])
        check("occupied final name is refused instead of overwriting",
              (try? FileOperations.renameBatch([request("a.txt", "x.txt"), request("b.txt", "c.txt")])) == nil)
        check("failure rolls every item back",
              names(in: root) == ["a.txt", "b.txt", "c.txt"]
              && text(root.appendingPathComponent("c.txt")) == "C", "\(names(in: root))")
        check("invalid name is refused before any change",
              (try? FileOperations.renameBatch([request("a.txt", "x.txt"), request("b.txt", "y/z.txt")])) == nil
              && names(in: root) == ["a.txt", "b.txt", "c.txt"], "\(names(in: root))")

        try reset(["10:30.txt": "colon", "plain.txt": "plain"])
        let replaced = try FileOperations.renameBatch([request("10:30.txt", "A.txt"), request("plain.txt", "B.txt")])
        do { _ = try FileOperations.reverseRenameBatch(replaced) } catch { print("   reverse: \(error.localizedDescription)") }
        check("undoing a batch restores a name with a colon", names(in: root) == ["10:30.txt", "plain.txt"], "\(names(in: root))")
        check("a batch still cannot introduce a colon",
              (try? FileOperations.renameBatch([request("plain.txt", "a:b.txt")])) == nil && names(in: root).contains("plain.txt"))

        try reset(["a.txt": "A", "b.txt": "B", "c.txt": "C"])
        try workspace.file(".hidden")
        let siblings = FileOperations.siblingNames(of: [.init(url: root.appendingPathComponent("a.txt"))])
        check("sibling map is keyed by directory path", Array(siblings.keys) == [root.path], "\(siblings.keys)")
        check("sibling names include hidden files per directory",
              siblings[root.path] == [".hidden", "a.txt", "b.txt", "c.txt"], "\(siblings)")
        let parent = try workspace.folder("parent"), child = try workspace.file("parent/child.txt", "untouched")
        check("overlapping batch is refused before mutation",
              (try? FileOperations.renameBatch([.init(url: parent, newName: "renamed"), .init(url: child, newName: "other.txt")])) == nil
              && text(child) == "untouched" && !exists(root.appendingPathComponent("renamed")),
              "root \(names(in: root)); parent \(names(in: parent))")
        let overlapSheet = BatchRenameSheetController(entries: [.init(url: parent), .init(url: child)], siblings: [:])
        defer { overlapSheet.close() }
        overlapSheet.selectMode(.add)
        overlapSheet.type(" changed", into: overlapSheet.addTextField)
        check("overlapping sheet disables confirmation", !overlapSheet.renameButton.isEnabled && overlapSheet.problem?.kind == .overlapping,
              "enabled \(overlapSheet.renameButton.isEnabled); problem \(String(describing: overlapSheet.problem)); preview \(overlapSheet.previewRows)")
    }

    // MARK: - The sheet, in all three file views

    private static func sheetFlow(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("batch-sheet")
        defer { workspace.remove() }
        let root = workspace.root
        let originals = ["IMG_001.jpg", "IMG_002.jpg", "IMG_003.jpg"]
        for name in originals + ["dup.jpg"] { try workspace.file(name, name) }
        let wc = workspace.openWindow(key: true)
        let browser = wc.browser
        await listed(browser, at: root)
        browser.setViewMode(mode)
        // A second pane on the same folder must follow the renamed items too.
        let peer = wc.tabs.currentPage.split(with: root)
        await listed(peer, at: root)
        wc.tabs.currentPage.activate(browser)
        // A filter that matches the names before and after the rename, so the
        // renamed items stay visible in a filtered, grouped pane.
        browser.nameFilter = "*.jpg"
        browser.setGroupKey(.kind)
        await waitUntil("\(mode) filter narrows the listing") { browser.model.items.count == originals.count + 1 }
        browser.fileView.select(names: originals)
        check("\(mode): three items are selected", browser.fileView.selectedItems.map(\.name) == originals, "\(browser.fileView.selectedItems.map(\.name))")

        // Menu wording and enablement
        let menuItem = NSMenuItem(title: "Rename", action: #selector(BrowserViewController.renameSelection(_:)), keyEquivalent: "")
        check("\(mode): three items enable Finder's plural title",
              browser.validateMenuItem(menuItem) && menuItem.title == "Rename 3 Items…", menuItem.title)
        let actionsItem = MainMenu.actionsMenu(target: wc).items.first { ($0.representedObject as? String) == FileCommand.rename.rawValue }!
        check("\(mode): Actions menu Rename validates for several items",
              wc.validateMenuItem(actionsItem) && actionsItem.title == "Rename 3 Items…", actionsItem.title)
        let contextTitles = browser.buildContextMenu(for: browser.fileView.selectedItems).items.map(\.title)
        check("\(mode): context menu offers Rename 3 Items…", contextTitles.contains("Rename 3 Items…"), contextTitles.joined(separator: ","))

        // Return keeps the inline editor and never opens the sheet.
        check("\(mode): Return path never opens the sheet for several items", !KeyCommand.rename.run(in: wc) && browser.batchRenameSheet == nil)

        // File ▸ Rename
        check("\(mode): File ▸ Rename dispatches to the pane",
              NSApp.sendAction(#selector(BrowserViewController.renameSelection(_:)), to: browser, from: menuItem))
        guard let sheet = browser.batchRenameSheet, let sheetWindow = sheet.window else {
            fail("\(mode): File ▸ Rename presents the sheet")
        }
        check("\(mode): File ▸ Rename presents the sheet", true)
        check("\(mode): sheet is attached to the pane's window", sheetWindow.sheetParent === wc.window)
        check("\(mode): sheet title and default mode follow Finder",
              sheetWindow.title == "Rename Finder Items:" && sheet.modePopup.itemTitles == BatchRename.ModeKind.allCases.map(\.rawValue) && sheet.modeKind == .replace)
        check("\(mode): sheet lists the selection in view order", sheet.previewRows.map(\.old) == originals, "\(sheet.previewRows.map(\.old))")
        check("\(mode): preview starts unchanged and Rename is enabled",
              sheet.previewRows.allSatisfy { $0.old == $0.new } && sheet.renameButton.isEnabled && sheet.problem?.message == nil)
        check("\(mode): preview table shows one row per item", sheet.previewTable.numberOfRows == originals.count)

        sheet.type("IMG_", into: sheet.findField)
        check("\(mode): typing in Find updates the preview",
              sheet.previewRows.map(\.new) == ["001.jpg", "002.jpg", "003.jpg"], "\(sheet.previewRows.map(\.new))")
        sheet.type("Photo ", into: sheet.replaceField)
        check("\(mode): typing in Replace with updates the preview and the example",
              sheet.previewRows.map(\.new) == ["Photo 001.jpg", "Photo 002.jpg", "Photo 003.jpg"]
              && sheet.exampleLabel.stringValue == "Example: Photo 001.jpg", sheet.exampleLabel.stringValue)

        // Validation, live
        sheet.type("IMG_001", into: sheet.findField)
        sheet.type("dup", into: sheet.replaceField)
        check("\(mode): collision with a sibling disables Rename with the reason",
              !sheet.renameButton.isEnabled && sheet.problem?.message == "The name “dup.jpg” is already taken. Please choose a different name.",
              sheet.problem?.message ?? "nil")
        sheet.performRename(nil)
        check("\(mode): Rename does nothing while invalid",
              browser.batchRenameSheet === sheet && names(in: root).contains("IMG_001.jpg"), "\(names(in: root))")
        sheet.type("IMG_002", into: sheet.replaceField)
        check("\(mode): duplicate within the batch disables Rename",
              !sheet.renameButton.isEnabled && sheet.problem?.message == "The name “IMG_002.jpg” is already taken. Please choose a different name.",
              sheet.problem?.message ?? "nil")
        sheet.type("IMG_001.jpg", into: sheet.findField)
        sheet.type("", into: sheet.replaceField)
        check("\(mode): an empty name disables Rename",
              !sheet.renameButton.isEnabled && sheet.problem?.message == "The name can’t be empty.", sheet.problem?.message ?? "nil")

        // The other two modes
        sheet.selectMode(.add)
        sheet.type(" copy", into: sheet.addTextField)
        check("\(mode): Add Text shows its panel and keeps extensions",
              sheet.previewRows.map(\.new) == ["IMG_001 copy.jpg", "IMG_002 copy.jpg", "IMG_003 copy.jpg"], "\(sheet.previewRows.map(\.new))")
        sheet.selectMode(.format)
        sheet.selectFormatKind(.date)
        check("\(mode): Date hides Start numbers at and the placeholder hint",
              sheet.numberingRows.map(\.isHidden) == [true, true])
        sheet.selectFormatKind(.number)
        sheet.type("Photo #####", into: sheet.customFormatField)
        sheet.type("7", into: sheet.startNumberField)
        sheet.type(String(Int.max), into: sheet.startNumberField)
        check("\(mode): an overflowing start disables Rename without a preview crash",
              !sheet.renameButton.isEnabled && sheet.problem?.kind == .overflow && sheet.previewRows.map(\.new) == originals,
              "enabled \(sheet.renameButton.isEnabled); problem \(String(describing: sheet.problem)); preview \(sheet.previewRows.map(\.new))")
        sheet.type(String(Int.max) + "0", into: sheet.startNumberField)
        check("\(mode): an unrepresentable start cannot silently fall back to one", !sheet.renameButton.isEnabled,
              "input \(sheet.startNumberField.stringValue); problem \(String(describing: sheet.problem))")
        sheet.type("7", into: sheet.startNumberField)
        check("\(mode): a # run in the sheet previews padded numbers",
              sheet.numberingRows.map(\.isHidden) == [false, false]
                  && sheet.previewRows.map(\.new) == ["Photo 00007.jpg", "Photo 00008.jpg", "Photo 00009.jpg"],
              "\(sheet.previewRows.map(\.new))")
        sheet.type("v## final", into: sheet.customFormatField)
        check("\(mode): the sheet honours a run that is not at the end",
              sheet.previewRows.map(\.new) == ["v07 final.jpg", "v08 final.jpg", "v09 final.jpg"],
              "\(sheet.previewRows.map(\.new))")
        sheet.type("Photo", into: sheet.customFormatField)
        check("\(mode): a pattern with no # still numbers, so the batch can apply",
              sheet.previewRows.map(\.new) == ["Photo 7.jpg", "Photo 8.jpg", "Photo 9.jpg"],
              "\(sheet.previewRows.map(\.new))")

        // Apply
        sheet.selectMode(.replace)
        sheet.type("IMG_", into: sheet.findField)
        sheet.type("Photo ", into: sheet.replaceField)
        let renamed = ["Photo 001.jpg", "Photo 002.jpg", "Photo 003.jpg"]
        sheet.performRename(nil)
        await waitUntil("\(mode) batch rename lands on disk") { Set(names(in: root)).isSuperset(of: renamed) }
        check("\(mode): Rename applies every name on disk",
              names(in: root) == (renamed + ["dup.jpg"]).sorted(), "\(names(in: root))")
        check("\(mode): the sheet is dismissed", browser.batchRenameSheet == nil && sheet.isDismissed)
        await waitUntil("\(mode) renamed items are reselected",
                        detail: { "\(browser.fileView.selectedItems.map(\.name))" }) {
            browser.fileView.selectedItems.map(\.name).sorted() == renamed
        }
        check("\(mode): renamed items stay selected in the active pane",
              browser.fileView.selectedItems.map(\.name).sorted() == renamed, "\(browser.fileView.selectedItems.map(\.name))")
        check("\(mode): filter and groups survive the rename",
              browser.nameFilter == "*.jpg" && browser.groupKey == .kind && browser.viewMode == mode)
        await expectEventually("\(mode): the other pane follows the renamed selection") {
            Set(peer.model.items.map(\.name)).isSuperset(of: renamed)
        }

        // Undo / redo, one group for the whole batch
        guard let undo = wc.window?.undoManager else { fail("\(mode): the window has an undo manager") }
        check("\(mode): undo names the batch Rename as one group", undo.canUndo && undo.undoActionName == "Rename", undo.undoActionName)
        undo.undo()
        await waitUntil("\(mode) undo restores the original names") { Set(names(in: root)).isSuperset(of: originals) }
        check("\(mode): ⌘Z restores all original names", names(in: root) == (originals + ["dup.jpg"]).sorted(), "\(names(in: root))")
        await waitUntil("\(mode) undo reselects the originals",
                        detail: { "\(browser.fileView.selectedItems.map(\.name))" }) {
            browser.fileView.selectedItems.map(\.name).sorted() == originals
        }
        check("\(mode): undo reselects the originals",
              browser.fileView.selectedItems.map(\.name).sorted() == originals, "\(browser.fileView.selectedItems.map(\.name))")
        check("\(mode): redo is available", undo.canRedo)
        undo.redo()
        await waitUntil("\(mode) redo reapplies the batch") { Set(names(in: root)).isSuperset(of: renamed) }
        check("\(mode): redo reapplies the batch", names(in: root) == (renamed + ["dup.jpg"]).sorted(), "\(names(in: root))")
        undo.undo()
        await waitUntil("\(mode) a second undo restores the originals") { Set(names(in: root)).isSuperset(of: originals) }
        check("\(mode): a second undo restores the originals again", names(in: root) == (originals + ["dup.jpg"]).sorted(), "\(names(in: root))")

        // The context-menu entry presents the same sheet; Cancel changes nothing.
        await waitUntil("\(mode) the selection settles before the context menu") {
            browser.fileView.selectedItems.map(\.name).sorted() == originals
        }
        let contextItem = browser.buildContextMenu(for: browser.fileView.selectedItems).items.first { $0.title == "Rename 3 Items…" }
        guard let contextItem, let contextAction = contextItem.action else {
            fail("\(mode): context menu carries a batch rename action")
        }
        check("\(mode): context menu dispatch reaches the pane", NSApp.sendAction(contextAction, to: contextItem.target, from: contextItem))
        guard let second = browser.batchRenameSheet else {
            fail("\(mode): context menu presents the sheet for the clicked items")
        }
        check("\(mode): context menu presents the sheet for the clicked items", second.previewRows.map(\.old).sorted() == originals)
        second.cancelRename(nil)
        check("\(mode): Cancel closes the sheet without renaming",
              browser.batchRenameSheet == nil && second.isDismissed
              && names(in: root) == (originals + ["dup.jpg"]).sorted(), "\(names(in: root))")
    }

    // MARK: - New names other items of the batch gave up

    /// In a chain or a swap one item's new name is another's old one, so the
    /// whole mapping applies at once: to both panes, to an Info window, and in
    /// search results.
    private static func overlappingNames(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("batch-overlap")
        defer { workspace.remove() }
        let root = workspace.root
        for name in ["1.txt", "2.txt", "3.txt"] { try workspace.file(name, name) }
        try FileInfo.setComment("third", for: root.appendingPathComponent("3.txt"))
        let wc = workspace.openWindow(key: true)
        let browser = wc.browser
        await listed(browser, at: root)
        let peer = wc.tabs.currentPage.split(with: root)
        await listed(peer, at: root)
        wc.tabs.currentPage.activate(browser)
        guard let undo = wc.window?.undoManager else { fail("\(mode): the window has an undo manager") }
        // As in the app, the renames carry the rows' own URLs.
        guard let folder = browser.model.items.first?.url.deletingLastPathComponent() else {
            fail("\(mode): the overlap fixture is listed")
        }
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func select(_ names: [String]) {
            for pane in [browser, peer] {
                pane.setViewMode(mode)
                pane.fileView.select(urls: names.map(file))
            }
        }
        func selected(_ pane: BrowserViewController) -> [String] { pane.fileView.selectedItems.map(\.name).sorted() }
        func rename(_ pairs: [(from: String, to: String)]) {
            browser.applyRename(pairs.map { .init(url: file($0.from), newName: $0.to) })
        }
        // The selection is right at first; what must not disturb it is the
        // refresh that follows the broadcast 0.15 s later.
        func refreshed() async throws { try await Task.sleep(nanoseconds: 600_000_000) }
        let info = InfoWindowController(mode: .item, urls: [file("1.txt")])
        defer { info.close() }

        select(["1.txt", "2.txt", "3.txt"])
        rename([("1.txt", "2.txt"), ("2.txt", "3.txt"), ("3.txt", "4.txt")])
        try await refreshed()
        check("\(mode): a chain renames on disk", names(in: root) == ["2.txt", "3.txt", "4.txt"], "\(names(in: root))")
        check("\(mode): Get Info follows its own item through a chain", info.urls.map(\.lastPathComponent) == ["2.txt"],
              "\(info.urls.map(\.lastPathComponent))")
        check("\(mode): a chain leaves every comment on its file",
              ["2.txt", "3.txt", "4.txt"].map { FileInfo.comment(for: file($0)) } == ["", "", "third"],
              "\(["2.txt", "3.txt", "4.txt"].map { FileInfo.comment(for: file($0)) })")
        check("\(mode): a chain keeps all three files selected", selected(browser) == ["2.txt", "3.txt", "4.txt"], "\(selected(browser))")
        check("\(mode): a chain keeps the other pane's selection", selected(peer) == ["2.txt", "3.txt", "4.txt"], "\(selected(peer))")
        undo.undo()
        try await refreshed()
        check("\(mode): undoing a chain restores the names", names(in: root) == ["1.txt", "2.txt", "3.txt"], "\(names(in: root))")
        check("\(mode): Get Info follows the undo", info.urls.map(\.lastPathComponent) == ["1.txt"], "\(info.urls.map(\.lastPathComponent))")
        check("\(mode): undoing a chain keeps both selections",
              selected(browser) == ["1.txt", "2.txt", "3.txt"] && selected(peer) == ["1.txt", "2.txt", "3.txt"],
              "\(selected(browser)) \(selected(peer))")

        select(["1.txt"])
        rename([("1.txt", "3.txt"), ("3.txt", "1.txt")])
        try await refreshed()
        check("\(mode): Get Info and the other pane follow a swapped file",
              info.urls.map(\.lastPathComponent) == ["3.txt"] && selected(peer) == ["3.txt"]
                && text(file("3.txt")) == "1.txt",
              "\(info.urls.map(\.lastPathComponent)) \(selected(peer))")
        check("\(mode): a swap keeps both files selected where it was made", selected(browser) == ["1.txt", "3.txt"], "\(selected(browser))")
        undo.undo()
        try await refreshed()

        // A listed folder's URL ends in a slash and the URL a rename builds does
        // not; Get Info has to know its folder by either.
        for name in ["2", "3", "4"] { try workspace.file("\(name)/was \(name)") }
        browser.reload()
        await waitUntil("\(mode): the folders of the chain are listed") { browser.model.items.filter(\.isNavigable).count == 3 }
        func listedFolder(_ name: String) -> URL? { browser.model.items.first { $0.name == name }?.url }
        func listedFolders() -> [URL] { browser.model.items.filter(\.isNavigable).map(\.url) }
        check("\(mode): folders are listed with a trailing slash", listedFolders().allSatisfy(\.hasDirectoryPath), "\(listedFolders())")
        browser.fileView.select(urls: listedFolders())
        browser.applyRename(listedFolders().map { .init(url: $0, newName: String(Int($0.lastPathComponent)! - 1)) })
        await waitUntil("\(mode): the folder chain is listed") { listedFolders().map(\.lastPathComponent).sorted() == ["1", "2", "3"] }
        guard let second = listedFolder("2") else { fail("\(mode): folder 2 is listed") }
        let folderInfo = InfoWindowController(mode: .item, urls: [second])
        defer { folderInfo.close() }
        func shown() -> String { folderInfo.urls.map { "\($0.lastPathComponent) \(names(in: $0))" }.joined() }
        check("\(mode): Get Info opens on the folder that was 3", shown() == "2 [\"was 3\"]", shown())
        undo.undo()
        await waitUntil("\(mode): the undone folder chain is listed") { listedFolders().map(\.lastPathComponent).sorted() == ["2", "3", "4"] }
        check("\(mode): Get Info follows its own folder through the undo", shown() == "3 [\"was 3\"]", shown())
        undo.redo()
        await waitUntil("\(mode): the redone folder chain is listed") { listedFolders().map(\.lastPathComponent).sorted() == ["1", "2", "3"] }
        check("\(mode): and through the redo", shown() == "2 [\"was 3\"]", shown())
        folderInfo.close()
        for url in listedFolders() { try FileManager.default.removeItem(at: url) }
        browser.reload()
        await waitUntil("\(mode): the folders of the chain are gone") { listedFolders().isEmpty }

        // Two renames of one item before the other pane refreshes.
        select(["2.txt"])
        rename([("2.txt", "5.txt")])
        rename([("5.txt", "6.txt")])
        try await refreshed()
        check("\(mode): the other pane follows two renames in a row", selected(peer) == ["6.txt"], "\(selected(peer))")
        rename([("6.txt", "2.txt")])
        try await refreshed()

        browser.startSearch(SearchRequest(rootURL: root, name: "txt"))
        await waitUntil("\(mode) overlapping search results arrive") { !browser.searchSession.status.isSearching && browser.model.items.count == 3 }
        browser.fileView.select(urls: ["1.txt", "2.txt"].map(file))
        rename([("1.txt", "2.txt"), ("2.txt", "7.txt")])
        try await refreshed()
        await waitUntil("\(mode) the search settles after a chain") { !browser.searchSession.status.isSearching }
        check("\(mode): a chain keeps the selected search results", selected(browser) == ["2.txt", "7.txt"], "\(selected(browser))")
    }

    // MARK: - Search results (items in different directories)

    private static func searchResults() async throws {
        let workspace = try SmokeWorkspace("batch-search")
        defer { workspace.remove() }
        let root = workspace.root
        let one = try workspace.folder("one"), two = try workspace.folder("two")
        for path in ["one/draft.txt", "two/draft.txt", "two/final.txt"] { try workspace.file(path, path) }
        let wc = workspace.openWindow(key: true)
        let browser = wc.browser
        await listed(browser, at: root)
        browser.startSearch(SearchRequest(rootURL: root, name: "draft"))
        await searched(browser)
        let drafts = browser.model.items.map(\.url).sorted { $0.path < $1.path }
        check("search: both drafts are results", drafts.count == 2 && drafts.allSatisfy { $0.lastPathComponent == "draft.txt" },
              "\(drafts.map(\.path))")
        browser.fileView.select(urls: drafts)
        await waitUntil("both results are selected") {
            browser.fileView.selectedItems.count == 2 && browser.fileView.selectedItems.allSatisfy { $0.name == "draft.txt" }
        }

        // final.txt exists in "two" only: the collision is scoped to that folder.
        check("search: the sheet opens on results", browser.presentBatchRename(for: browser.fileView.selectedItems) != nil)
        guard let sheet = browser.batchRenameSheet else { fail("search: sheet present") }
        sheet.type("draft", into: sheet.findField)
        sheet.type("final", into: sheet.replaceField)
        check("search: collision is scoped to the result's own directory (two/final.txt exists)",
              !sheet.renameButton.isEnabled && sheet.problem?.message == "The name “final.txt” is already taken. Please choose a different name.",
              sheet.problem?.message ?? "nil")
        sheet.cancelRename(nil)

        try FileManager.default.removeItem(at: two.appendingPathComponent("final.txt"))
        browser.fileView.select(urls: drafts)
        await waitUntil("the results are selected again") {
            browser.fileView.selectedItems.count == 2 && browser.fileView.selectedItems.allSatisfy { $0.name == "draft.txt" }
        }
        _ = browser.presentBatchRename(for: browser.fileView.selectedItems)
        guard let second = browser.batchRenameSheet else { fail("search: second sheet present") }
        second.type("draft", into: second.findField)
        second.type("final", into: second.replaceField)
        check("search: the same name in two directories is allowed",
              second.renameButton.isEnabled && second.previewRows.map(\.new) == ["final.txt", "final.txt"],
              second.problem?.message ?? "\(second.previewRows.map(\.new))")
        second.performRename(nil)
        await waitUntil("search results rename on disk") { [one, two].allSatisfy { names(in: $0).contains("final.txt") } }
        check("search: results rename in their own directories",
              names(in: one) == ["final.txt"] && names(in: two) == ["final.txt"], "\(names(in: one)) \(names(in: two))")
        await waitUntil("the search reruns after the rename") { !browser.searchSession.status.isSearching }
        check("search: still searching after the rename", browser.isSearching && browser.model.isSearchResults)

        guard let undo = wc.window?.undoManager else { fail("search: the window has an undo manager") }
        undo.undo()
        await waitUntil("search undo restores both drafts") { [one, two].allSatisfy { names(in: $0).contains("draft.txt") } }
        check("search: undo restores both drafts",
              names(in: one) == ["draft.txt"] && names(in: two) == ["draft.txt"], "\(names(in: one)) \(names(in: two))")
    }
}
