import AppKit
@testable import TursoraKit

/// The back button's history menu, and favourites added, ordered and removed.
enum FavouritesAndHistorySmokeTests: SmokeSuite {
    static let name = "Favourites and history"

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("favourites")
        defer { workspace.remove() }
        let a = try workspace.folder("favA"), c = try workspace.folder("favB")
        let wc = workspace.openWindow(key: true)
        await listed(wc.browser, at: workspace.root)
        await historyMenu(wc.browser, through: [a, c])

        let places = wc.places, builtInCount = places.sections[0].places.count, rowCount = wc.sidebar.outlineView.numberOfRows
        places.addFavourite(a); places.addFavourite(c)
        check("favourites appended in order", places.favouriteIndex(of: a) == builtInCount && places.favouriteIndex(of: c) == builtInCount + 1)
        check("sidebar shows added favourites", wc.sidebar.outlineView.numberOfRows == rowCount + 2,
              "\(wc.sidebar.outlineView.numberOfRows), \(rowCount) before")
        dropPositions(wc.sidebar, a, c, builtInCount: builtInCount)
        try missingFolder(places, a, c)
        reorderAndRemove(places, wc.sidebar, a, c, builtInCount: builtInCount)
    }

    @MainActor private static func historyMenu(_ b: BrowserViewController, through folders: [URL]) async {
        var earlier: [String] = []
        for folder in folders {
            earlier.insert(b.currentURL?.lastPathComponent ?? "nil", at: 0)
            b.navigate(to: folder)
            await listed(b, at: folder)
        }
        let back = b.historyMenu(back: true)
        check("back history menu lists earlier folders", back.items.map(\.title) == earlier, "\(back.items.map(\.title))")
        let newest = b.history.index
        back.performActionForItem(at: 1)
        check("history menu items carry slots", b.history.index == newest - 2, "\(b.history.index), \(newest) before")
        await listed(b, at: folders[0].deletingLastPathComponent())
        b.historyMenu(back: false).performActionForItem(at: 1)
        check("a forward row goes to its own slot too", b.history.index == newest, "\(b.history.index)")
        await listed(b, at: folders[1])
    }

    @MainActor private static func dropPositions(_ sidebar: SidebarViewController, _ a: URL, _ c: URL, builtInCount: Int) {
        let outline = sidebar.outlineView, rowA = sidebar.row(for: a), rowC = sidebar.row(for: c)
        check("favourite rows found", rowA >= 0 && rowC == rowA + 1, "\(rowA) \(rowC)")
        let itemA = outline.item(atRow: rowA), rectA = outline.rect(ofRow: rowA)
        func target(_ item: Any?, childIndex: Int = -1, y: CGFloat) -> Int {
            sidebar.reorderTargetIndex(item: item, childIndex: childIndex, pointerY: y)
        }
        check("hover on upper half of A → before A", target(itemA, y: rectA.minY + 2) == builtInCount)
        check("hover on lower half of A → after A", target(itemA, y: rectA.maxY - 2) == builtInCount + 1)
        check("hover on the first built-in → slot 0 (no clamp)", target(outline.item(atRow: 1), y: outline.rect(ofRow: 1).minY + 2) == 0)
        check("gap between rows → that index", target(outline.parent(forItem: itemA), childIndex: 2, y: 0) == 2)
    }

    /// As when the disk it is on is not connected.
    @MainActor private static func missingFolder(_ places: PlacesModel, _ a: URL, _ c: URL) throws {
        guard let position = places.favouriteIndex(of: a) else { fail("favA is a favourite") }
        try FileManager.default.removeItem(at: a)
        places.rebuild()
        check("a favourite that is not there is not shown", !places.isFavourite(a) && places.favouriteIndex(of: c) == position)
        places.moveFavourite(from: 0, to: position)
        places.moveFavourite(from: position, to: 0)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: false)
        places.rebuild()
        check("it comes back at its own position, although others moved meanwhile",
              places.favouriteIndex(of: a) == position && places.favouriteIndex(of: c) == position + 1,
              "\(places.sections[0].places.map(\.name))")
    }

    /// The built-in Home is the user's own folder; nothing here lists it.
    @MainActor private static func reorderAndRemove(_ places: PlacesModel, _ sidebar: SidebarViewController, _ a: URL, _ c: URL, builtInCount: Int) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        func names() -> String { "\(places.sections[0].places.map(\.name))" }
        guard let fromC = places.favouriteIndex(of: c) else { fail("favB is a favourite") }
        places.moveFavourite(from: fromC, to: 0)
        check("user favourite moved above built-ins", places.favouriteIndex(of: c) == 0 && sidebar.row(for: c) == 1, names())
        guard let fromHome = places.favouriteIndex(of: home), let indexA = places.favouriteIndex(of: a) else { fail("Home and favA are favourites") }
        places.moveFavourite(from: fromHome, to: indexA + 1)
        check("built-in moved after a user favourite", places.favouriteIndex(of: home) == places.favouriteIndex(of: a).map { $0 + 1 }, names())

        guard let desktop = places.sections[0].places.first(where: { $0.favouriteRef == "builtin:desktop" })?.url else { fail("Desktop is built in") }
        places.removeFavourite(desktop)
        check("built-in can be removed", !places.isFavourite(desktop))
        places.removeFavourite(a); places.removeFavourite(c)
        check("favourites removed", !places.isFavourite(a) && !places.isFavourite(c))
        places.resetFavourites()
        check("reset restores the built-ins", places.sections[0].places.count == builtInCount && places.favouriteIndex(of: home) == 0)
    }
}
