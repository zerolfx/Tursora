import AppKit
@testable import TursoraKit

enum ViewOptionsSmokeTests: SmokeSuite {
    static let name = "View options and column widths"

    @MainActor static func run() async throws {
        try await inOwnWorkspaces("view-options", storedWidths, paneChecks)
    }

    @MainActor private static func storedWidths(_ workspace: SmokeWorkspace) throws {
        let old = try JSONDecoder().decode(DirectoryViewProperties.self, from: Data(#"{"viewMode":"columns","showHidden":true}"#.utf8))
        check("old folder records keep default widths and their other settings", old.listColumnWidths.isEmpty && old.columnViewWidths.isEmpty && old.showHidden && old.viewMode == .columns)
        let bounded = DirectoryViewProperties.normalizedListColumnWidths(["name": 2, "size": 9000, "kind": .nan, "future": 300])
        check("list widths constrain known identifiers and reject nonfinite input", bounded == ["name": 180, "size": 1600])
        check("column widths clamp depth, range and nonfinite input",
              DirectoryViewProperties.normalizedColumnViewWidths([0, 9000, .infinity]) == [100, 1200, 245]
              && DirectoryViewProperties.normalizedColumnViewWidths(Array(repeating: 300, count: 100)).count == 64)
        var properties = DirectoryViewProperties()
        properties.listColumnWidths = ["name": 465, "dateModified": 205, "dateCreated": 240]
        properties.columnViewWidths = [310, 425]
        let store = workspace.viewProperties
        store.save(properties, forKey: "/folder-a")
        store.setDefault(properties)
        try store.flush()
        let restarted = DirectoryViewPropertiesStore(fileURL: store.fileURL)
        check("all visible and hidden widths survive a store restart", restarted.properties(forKey: "/folder-a") == properties && restarted.defaultProperties == properties)
    }

    @MainActor private static func paneChecks(_ workspace: SmokeWorkspace) async throws {
        let a = try workspace.folder("Folder A"), b = try workspace.folder("Folder B")
        for folder in ["Folder A", "Folder B"] {
            try workspace.file(folder + "/note.txt", "visible")
            try workspace.file(folder + "/.secret", "hidden")
        }
        let note = a.appendingPathComponent("note.txt").standardizedFileURL
        let store = workspace.viewProperties
        let owner = workspace.openWindow(at: a, size: NSSize(width: 1100, height: 740))
        owner.showWindow(nil)
        owner.window?.contentView?.layoutSubtreeIfNeeded()
        let pane = owner.browser
        await listed(pane, at: a, names: ["note.txt"])
        owner.showViewOptions(nil)
        let options = owner.viewOptions!
        defer { options.close() }
        let name = pane.fileList.tableView.tableColumn(withIdentifier: ListColumn.name.id)!
        // The list widens Name with the window. That is no width of the
        // user's, and going elsewhere does not take it back.
        owner.window?.setContentSize(NSSize(width: 1300, height: 740))
        owner.window?.contentView?.layoutSubtreeIfNeeded()
        let filled = name.width
        pane.navigate(to: b)
        await listed(pane, at: b, names: ["note.txt"])
        check("Name keeps filling the list in the next folder", filled > 400 && name.width == filled, "\(name.width) instead of \(filled)")
        owner.window?.setContentSize(NSSize(width: 1100, height: 740))
        pane.navigate(to: a)
        await listed(pane, at: a, names: ["note.txt"])
        name.width = 500
        owner.window?.contentView?.layoutSubtreeIfNeeded()
        check("automatic list layout never creates width overrides", pane.fileList.columnWidths.isEmpty && !store.hasOverride(forKey: pane.viewSettings.key!))
        (pane.fileList.tableView.headerView as? FileListHeaderView)?.onUserResizedColumns?(["name": 465, "dateCreated": 245])
        check("native list header callback saves explicit widths", store.properties(forKey: pane.viewSettings.key).listColumnWidths == ["name": 465, "dateCreated": 245])
        pane.navigate(to: b)
        await listed(pane, at: b, names: ["note.txt"])
        check("entering another folder restores default widths without a write", pane.fileList.columnWidths.isEmpty && !store.hasOverride(forKey: pane.viewSettings.key!))
        pane.navigate(to: a)
        await listed(pane, at: a, names: ["note.txt"])
        check("revisiting a folder restores actual list widths", name.width == 465 && pane.fileList.columnWidths["dateCreated"] == 245, "name width \(name.width)")
        pane.setViewMode(.columns)
        let columns = pane.columnView
        let wanted = columns.browser(columns.browser, shouldSizeColumn: 0, forUserResize: true, toWidth: 365)
        columns.browser.setWidth(wanted, ofColumn: 0)
        columns.browserColumnConfigurationDidChange(Notification(name: NSBrowser.columnConfigurationDidChangeNotification, object: columns.browser))
        check("native column resize callback persists root-depth width", pane.viewSettings.properties.columnViewWidths.first == 365 && store.properties(forKey: pane.viewSettings.key).columnViewWidths.first == 365)
        var restored = pane.viewSettings.properties
        restored.columnViewWidths = [295]
        columns.arrangeColumns(as: restored)
        columns.browserColumnConfigurationDidChange(Notification(name: NSBrowser.columnConfigurationDidChangeNotification, object: columns.browser))
        check("restoring column sizes never writes them back as a user edit", store.properties(forKey: pane.viewSettings.key).columnViewWidths.first == 365)
        pane.viewSettings.follow(pane.currentURL!)
        check("column view applies its saved physical width", columns.browser.width(ofColumn: 0) == 365)

        options.refresh()
        pane.nameFilter = "note"
        owner.window?.contentView?.layoutSubtreeIfNeeded()
        await waitUntil("the native column has drawn the filtered fixture row") {
            columns.rowCount(inColumn: 0) == 1
                && (columns.browser.loadedCell(atRow: 0, column: 0) as? NSCell)?.stringValue.contains("note.txt") == true
        }
        pane.fileView.select(urls: [note])
        func selected() -> [URL] { pane.fileView.selectedItems.map { $0.url.standardizedFileURL } }
        func checkSelection(_ stage: String) {
            check("View Options preserves selection after \(stage)", selected() == [note],
                  "selected=\(selected().map(\.absoluteString)) expected=\(note.absoluteString)")
        }
        checkSelection("initial column selection")
        choose(options.modeControl, 0)
        checkSelection("mode")
        check("View Options offers every sort key, in the panel's own order",
              options.sortControl.itemTitles == ["Name", "Kind", "Size", "Date Modified", "Date Created", "Date Last Opened", "Date Added"],
              "\(options.sortControl.itemTitles)")
        choose(options.sortControl, options.sortControl.indexOfItem(withTitle: "Size"))
        checkSelection("sort")
        choose(options.directionControl, 1)
        checkSelection("direction")
        choose(options.groupControl, GroupKey.allCases.firstIndex(of: .kind)!)
        checkSelection("group")
        choose(options.zoomControl, 2)
        checkSelection("zoom")
        options.hiddenControl.performClick(nil)
        checkSelection("hidden")
        options.previewsControl.performClick(nil)
        checkSelection("previews")
        options.sizesControl.performClick(nil)
        checkSelection("sizes")
        options.columnControls[.dateCreated]?.performClick(nil)
        checkSelection("optional column")
        check("View Options controls drive mode, sorting, grouping and zoom", pane.viewMode == .details && pane.model.sortKey == .size && !pane.model.ascending && pane.groupKey == .kind && pane.zoomIndex == 2)
        check("View Options checkbox actions drive real listing and columns", pane.showsHiddenFiles && !pane.showsPreviews && pane.model.folderSizes.calculatesAllSizes && pane.fileList.visibleColumns.contains(.dateCreated))
        check("view settings preserve the active filter and exact selection", pane.nameFilter == "note" && selected() == [note],
              "filter=\(pane.nameFilter) selected=\(selected().map(\.path)) expected=\(note.path)")
        choose(options.modeControl, 1)
        check("icon mode shares the panel but disables list column controls", pane.fileView === pane.iconGrid && options.columnControls.values.allSatisfy { !$0.isEnabled } && !options.resetWidthsButton.isEnabled)
        choose(options.zoomControl, 3)
        checkSelection("icon zoom")
        options.previewsControl.performClick(nil)
        checkSelection("icon previews")
        options.previewsControl.performClick(nil)
        choose(options.modeControl, 0)
        options.defaultButton.performClick(nil)
        check("View Options saves widths together with the current defaults", store.defaultProperties == pane.viewSettings.properties && store.defaultProperties.listColumnWidths["name"] == 465)
        options.resetWidthsButton.performClick(nil)
        check("reset widths changes only the active view's widths", pane.fileList.columnWidths.isEmpty && pane.columnView.columnWidths.first == 365)
        options.resetButton.performClick(nil)
        check("restore folder defaults removes the override and restores widths", !store.hasOverride(forKey: pane.viewSettings.key!) && pane.fileList.columnWidths["name"] == 465)

        let other = owner.tabs.currentPage.split(with: b)
        await listed(other, at: b, names: [".secret", "note.txt"])
        owner.tabs.currentPage.activate(pane)
        options.refresh()
        owner.window?.contentView?.layoutSubtreeIfNeeded()
        check("presentation fixture has a narrow list with horizontal overflow",
              pane.view.bounds.width < 600
              && pane.fileList.tableView.bounds.width > pane.fileList.scrollView.contentView.bounds.width)
        pane.fileView.select(urls: [note])
        for requestedX in [CGFloat(0), CGFloat(70)] {
            pane.fileList.horizontalScrollOffset = requestedX
            let expectedX = pane.fileList.horizontalScrollOffset
            check("narrow list accepts requested horizontal position \(requestedX)", abs(expectedX - requestedX) < 0.5)
            let actions: [(String, () -> Void)] = [
                ("zoom", { choose(options.zoomControl, pane.zoomIndex == 0 ? 1 : 0) }),
                ("previews", { options.previewsControl.performClick(nil) }),
                ("folder sizes", { options.sizesControl.performClick(nil) }),
            ]
            for (name, action) in actions {
                action()
                owner.window?.contentView?.layoutSubtreeIfNeeded()
                check("\(name) preserves selection and horizontal position \(requestedX) in a narrow grouped list",
                      selected() == [note] && abs(pane.fileList.horizontalScrollOffset - expectedX) < 0.5,
                      "x=\(pane.fileList.horizontalScrollOffset), expected=\(expectedX)")
                if requestedX == 0 {
                    let nameRect = pane.fileList.tableView.rect(ofColumn: pane.fileList.tableView.column(withIdentifier: ListColumn.name.id))
                    check("\(name) keeps the narrow list Name column visible",
                          nameRect.intersection(pane.fileList.scrollView.documentVisibleRect).width >= 160)
                }
            }
        }
        owner.tabs.currentPage.activate(other)
        options.refresh()
        let before = pane.showsPreviews
        options.previewsControl.performClick(nil)
        check("the open panel targets the active split pane", other.showsPreviews != before && pane.showsPreviews == before)
        choose(options.policyControl, 1)
        options.hiddenControl.performClick(nil)
        check("shared policy updates both panes without recursive writes", store.policy == .unified && pane.showsHiddenFiles == other.showsHiddenFiles && !options.resetButton.isEnabled)
        let tab = owner.tabs.newTab(at: a)
        await listed(tab, at: a, names: ["note.txt"])
        options.refresh()
        choose(options.policyControl, 0)
        let tabBefore = tab.showsPreviews
        let otherBefore = other.showsPreviews
        options.previewsControl.performClick(nil)
        check("the same panel follows a newly selected tab", tab.showsPreviews != tabBefore && other.showsPreviews == otherBefore)
        let saved = store.properties(forKey: tab.viewSettings.key)
        tab.isSearching = true
        options.refresh()
        options.previewsControl.performClick(nil)
        (tab.fileList.tableView.headerView as? FileListHeaderView)?.onUserResizedColumns?(["name": 640])
        check("virtual results keep view edits transient and disable default actions", !options.defaultButton.isEnabled && !options.resetButton.isEnabled && store.properties(forKey: tab.viewSettings.key) == saved)
        tab.isSearching = false
        tab.viewSettings.follow(tab.currentURL!)
        options.window?.contentView?.layoutSubtreeIfNeeded()
        if let content = options.window?.contentView {
            let footer = options.resetButton.convert(options.resetButton.bounds, to: content)
            check("View Options buttons fit inside the panel", footer.minY >= 0 && footer.maxY <= content.bounds.height)
        }
        owner.close()
        check("closing the browser window closes its options panel", options.window?.isVisible != true)
    }

    @MainActor private static func choose(_ popup: NSPopUpButton, _ index: Int) {
        popup.selectItem(at: index)
        if let action = popup.action { _ = NSApp.sendAction(action, to: popup.target, from: popup) }
    }
}
