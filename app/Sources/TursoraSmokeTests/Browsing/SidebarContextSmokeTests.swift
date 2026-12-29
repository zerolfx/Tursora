import AppKit
@testable import TursoraKit

/// Right-clicking a place in the sidebar. No menu is presented: hit-testing and
/// dispatch use the production AppKit path.
enum SidebarContextSmokeTests: SmokeSuite {
    static let name = "Sidebar context menus"
    static let checkPrefix = "sidebar context: "

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("sidebar-context")
        defer { workspace.remove() }
        let firstURL = try workspace.folder("first"), secondURL = try workspace.folder("second")
        let wc = workspace.openWindow(key: true)
        await listed(wc.browser, at: workspace.root)
        let sidebar = wc.sidebar, outline = sidebar.outlineView
        sidebar.places.addFavourite(firstURL)
        sidebar.places.addFavourite(secondURL)
        wc.window?.contentView?.layoutSubtreeIfNeeded()

        func sameLocations(_ lhs: [URL], _ rhs: [URL]) -> Bool {
            lhs.map { $0.standardizedFileURL.path } == rhs.map { $0.standardizedFileURL.path }
        }
        var opened: [URL] = [], tabs: [URL] = [], panes: [URL] = []
        sidebar.actions.open = { opened.append($0) }
        sidebar.actions.openInNewTab = { tabs.append($0) }
        sidebar.actions.openInOtherPane = { panes.append($0) }
        let favourites = sidebar.places.sections[0].places.map(\.url)
        let firstRow = sidebar.row(for: firstURL), secondRow = sidebar.row(for: secondURL)
        check("both favourite fixtures are visible", firstRow >= 0 && secondRow >= 0 && firstRow != secondRow)
        sidebar.syncSelection(to: firstURL)

        func menu(at point: NSPoint) -> NSMenu? {
            let event = NSEvent.mouseEvent(with: .rightMouseDown,
                location: outline.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: outline.window?.windowNumber ?? 0, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!
            return outline.menu(for: event)
        }
        func menu(row: Int) -> NSMenu? {
            let rect = outline.rect(ofRow: row)
            return menu(at: NSPoint(x: rect.midX, y: rect.midY))
        }
        guard let secondMenu = menu(row: secondRow) else { fail("right-clicking a favourite produces a menu") }
        let expected = ["Open", "Open in New Tab", "Open in Other Pane"]
        check("favourites offer all three opening destinations", Array(secondMenu.items.prefix(3).map(\.title)) == expected)
        check("favourites keep navigation inside Tursora", !secondMenu.items.contains { $0.title == "Reveal in Finder" })
        check("the menu can also be asked for through accessibility", outline.accessibilityActionNames().contains(.showMenu))
        check("ordinary favourites have no Eject command", !secondMenu.items.contains { $0.title.hasPrefix("Eject") })
        check("building a menu does not navigate or select its target", opened.isEmpty && outline.selectedRow == firstRow)

        func dispatch(_ title: String, in menu: NSMenu) {
            let index = menu.indexOfItem(withTitle: title)
            check("\(title) is enabled and directly targeted", index >= 0 && menu.item(at: index)?.isEnabled == true && menu.item(at: index)?.target != nil)
            menu.performActionForItem(at: index)
        }
        dispatch("Open in New Tab", in: secondMenu)
        check("New Tab receives the right-clicked URL without navigating", sameLocations(tabs, [secondURL]) && opened.isEmpty && panes.isEmpty && outline.selectedRow == firstRow)
        dispatch("Open in Other Pane", in: secondMenu)
        check("Other Pane receives the right-clicked URL without navigating", sameLocations(panes, [secondURL]) && opened.isEmpty && outline.selectedRow == firstRow)

        // Keep menu items while another context is prepared and selection changes.
        // Handlers must not read clickedRow, selectedRow or the latest context.
        let captured = NSMenu()
        for title in expected {
            captured.addItem(secondMenu.item(withTitle: title)!.copy() as! NSMenuItem)
        }
        _ = menu(row: firstRow)
        sidebar.syncSelection(to: secondURL)
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        opened.removeAll()
        dispatch("Open in New Tab", in: captured)
        dispatch("Open in Other Pane", in: captured)
        check("captured targets survive menu replacement and outline reload", sameLocations(tabs, [secondURL, secondURL]) && sameLocations(panes, [secondURL, secondURL]) && opened.isEmpty)
        dispatch("Open", in: captured)
        check("Open uses the captured place", sameLocations(opened, [secondURL]))

        let sectionRow = (0..<outline.numberOfRows).first { row in
            guard let item = outline.item(atRow: row) else { return false }
            return sidebar.outlineView(outline, isGroupItem: item)
        }
        check("a section row is available", sectionRow != nil)
        check("section headers do not inherit the previous menu", sectionRow.map { menu(row: $0) == nil } == true)
        let bottom = outline.rect(ofRow: outline.numberOfRows - 1).maxY + 40
        check("blank space has no context menu", menu(at: NSPoint(x: 20, y: bottom)) == nil)

        check("opening actions never remove or reset favourites", sidebar.places.sections[0].places.map(\.url) == favourites)
        check("context commands never perform an implicit second navigation", sameLocations(opened, [secondURL]))

        dispatch("Remove from Favourites", in: secondMenu)
        let remaining = favourites.filter { $0 != secondURL }
        check("Remove takes the captured favourite away", remaining.count == favourites.count - 1 && sameLocations(sidebar.places.sections[0].places.map(\.url), remaining))
        dispatch("Reset Favourites", in: secondMenu)
        check("Reset needs its favourite to be there still", sameLocations(sidebar.places.sections[0].places.map(\.url), remaining))
    }
}
