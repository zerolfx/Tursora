import AppKit

/// One row of the command palette: an application command, a sidebar
/// favourite, or a folder from the active pane's back/forward history.
struct PaletteEntry: Equatable {
    enum Kind { case command, favourite, recent }

    /// The shortcut-catalog ID for a command, or "favourite:"/"recent:" plus a path.
    let id: String
    let title: String
    let category: String
    /// The command's current shortcut ("⇧⌘N"), empty when it has none.
    let shortcut: String
    /// The destination for a folder row; `nil` for commands.
    let url: URL?
    let kind: Kind
    /// A file or app favourite: running the row opens it instead of browsing.
    var opensAsFile: Bool = false
}

struct PaletteMatch: Equatable {
    let entry: PaletteEntry
    let score: Int
    let matchedOffsets: [Int]
}

/// Builds and ranks the palette's rows. Pure: callers pass the catalog, the
/// user's current bindings, the favourites and the history folders.
enum CommandPalette {
    /// The catalog ID of the palette's own menu command (View → Command Palette…).
    static let commandID = ShortcutCatalog.id(for: #selector(MainWindowController.showCommandPalette(_:)))
    /// Matches `PlacesModel`'s first section title.
    static let favouriteCategory = "Favourites"
    /// Finder's own MenuBar.nib wording for its history list.
    static let recentCategory = "Recent Folders"

    static func favouriteID(for url: URL) -> String { "favourite:" + url.itemPath }
    static func recentID(for url: URL) -> String { "recent:" + url.itemPath }

    /// "Recent: ~/Pictures" — the home folder is abbreviated the way a path
    /// field shows it, so long home paths stay readable in the list.
    static func recentTitle(for url: URL) -> String {
        "Recent: " + (url.standardizedFileURL.path as NSString).abbreviatingWithTildeInPath
    }

    static func entries(actions: [ShortcutAction],
                        bindings: [String: Shortcut],
                        favourites: [PlacesModel.Place],
                        recentFolders: [URL]) -> [PaletteEntry] {
        var result = actions.filter { $0.id != commandID }.map {
            PaletteEntry(id: $0.id, title: $0.title, category: $0.category,
                         shortcut: bindings[$0.id]?.displayString ?? "", url: nil, kind: .command)
        }
        var seen = Set<String>()
        for place in favourites {
            let id = favouriteID(for: place.url)
            guard seen.insert(id).inserted else { continue }
            result.append(PaletteEntry(id: id, title: "\(place.opensAsFile ? "Open" : "Go to") \(place.name)",
                                       category: favouriteCategory, shortcut: "", url: place.url, kind: .favourite,
                                       opensAsFile: place.opensAsFile))
        }
        for url in recentFolders {
            let id = recentID(for: url)
            guard seen.insert(id).inserted else { continue }
            result.append(PaletteEntry(id: id, title: recentTitle(for: url), category: recentCategory,
                                       shortcut: "", url: url, kind: .recent))
        }
        return result
    }

    /// Ranked rows for `query`: score first, then category, then title, so the
    /// order never depends on how the entries happened to be built.
    static func filter(_ entries: [PaletteEntry], query: String) -> [PaletteMatch] {
        var matches: [PaletteMatch] = []
        matches.reserveCapacity(entries.count)
        for entry in entries {
            guard let match = FuzzyMatcher.match(query, in: entry.title) else { continue }
            matches.append(PaletteMatch(entry: entry, score: match.score, matchedOffsets: match.matchedOffsets))
        }
        return matches.sorted { left, right in
            if left.score != right.score { return left.score > right.score }
            if left.entry.category != right.entry.category { return left.entry.category < right.entry.category }
            if left.entry.title != right.entry.title { return left.entry.title < right.entry.title }
            return left.entry.id < right.entry.id
        }
    }
}
