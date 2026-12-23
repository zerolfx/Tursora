import AppKit
@testable import TursoraKit

/// Exercises the real toolbar control without displaying a window or reading user files.
enum SplitToolbarSmokeTests: SmokeSuite {
    static let name = "Split toolbar"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("split-toolbar")
        defer { workspace.remove() }
        let provider = SmokeFixtures.EmptyProvider()
        let controller = workspace.openWindow(at: provider.homeURL, provider: provider)
        await listed(controller.browser, at: provider.homeURL)
        guard let toolbar = controller.window?.toolbar else { fail("split toolbar exists") }
        let identifier = NSToolbarItem.Identifier("tursora.split")
        check("split toggle is included in the default toolbar", controller.toolbar.toolbarDefaultItemIdentifiers(toolbar).contains(identifier))
        let item = toolbar.items.first { $0.itemIdentifier == identifier }
            ?? controller.toolbar.toolbar(toolbar, itemForItemIdentifier: identifier, willBeInsertedIntoToolbar: false)
        guard let button = controller.toolbarButton("split") else { fail("split toolbar creates an actual button") }
        check("split toolbar targets the existing toggle action",
              button.target === controller && button.action == #selector(MainWindowController.toggleSplit(_:))
              && button.state == .off && item?.label == "Split View")

        let original = controller.browser
        button.performClick(nil)
        await listed(controller.browser, at: provider.homeURL)
        check("split toolbar click opens and activates a second pane",
              controller.tabs.isSplit && controller.tabs.currentPage.panes.count == 2
              && controller.browser !== original && button.state == .on)
        check("split toolbar describes closing the active right pane",
              item?.label == "Close Right Pane" && button.toolTip?.contains("Close Right Pane") == true)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        check("split list panes retain a readable filename column", controller.tabs.currentPage.panes.allSatisfy {
            ($0.fileList.tableView.outlineTableColumn?.width ?? 0) >= 180
        })

        controller.tabs.newTab(at: provider.homeURL)
        await listed(controller.browser, at: provider.homeURL)
        check("split toolbar resets for a newly selected unsplit tab", !controller.tabs.isSplit && button.state == .off && item?.label == "Split View")
        controller.tabs.selectTab(at: 0)
        check("split toolbar restores the selected tab's split state", controller.tabs.isSplit && button.state == .on && item?.label == "Close Right Pane")

        controller.tabs.focusOtherPane()
        let survivor = controller.tabs.currentPage.inactive
        check("split toolbar follows active pane changes", controller.browser === original && item?.label == "Close Left Pane")
        button.performClick(nil)
        check("split toolbar closes the active pane and preserves its peer",
              !controller.tabs.isSplit && controller.browser === survivor && button.state == .off && item?.label == "Split View")

        guard let overflow = item?.menuFormRepresentation else { fail("split overflow command exists") }
        let dispatched = NSApp.sendAction(overflow.action!, to: overflow.target, from: overflow)
        await listed(controller.browser, at: provider.homeURL)
        check("split overflow command uses the same action and state",
              dispatched && controller.tabs.isSplit && button.state == .on && overflow.state == .on)

        button.performClick(nil)
        let source = controller.browser
        let destination = FileManager.default.homeDirectoryForCurrentUser
        controller.places.addFavourite(destination)
        let outline = controller.sidebar.outlineView
        let row = controller.sidebar.row(for: destination)
        check("sidebar split fixture has a favorite row", row >= 0)
        let point = outline.convert(NSPoint(x: outline.bounds.midX, y: outline.rect(ofRow: row).midY), to: nil)
        guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                           timestamp: 0, windowNumber: controller.window!.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
              let menu = outline.menu(for: event) else { fail("sidebar favorite creates its real context menu") }
        let otherIndex = menu.indexOfItem(withTitle: "Open in Other Pane")
        check("sidebar favorite offers Open in Other Pane", otherIndex >= 0)
        menu.performActionForItem(at: otherIndex)
        await listed(controller.browser, at: destination)
        check("sidebar menu opens its favorite in a new opposite pane",
              controller.tabs.isSplit && controller.browser !== source && samePath(controller.browser.currentURL, destination)
              && samePath(source.currentURL, provider.homeURL) && button.state == .on)

        let newTabIndex = menu.indexOfItem(withTitle: "Open in New Tab")
        check("sidebar favorite retains its New Tab command", newTabIndex >= 0)
        let previousTabCount = controller.tabs.count
        menu.performActionForItem(at: newTabIndex)
        await listed(controller.browser, at: destination)
        check("sidebar New Tab opens the captured favorite and synchronizes the split toggle",
              controller.tabs.count == previousTabCount + 1 && samePath(controller.browser.currentURL, destination)
              && samePath(source.currentURL, provider.homeURL) && !controller.tabs.isSplit && button.state == .off)
    }
}
