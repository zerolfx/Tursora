import AppKit
@testable import TursoraKit

/// Applications and Utilities also list Apple's apps from the system volume,
/// as Finder's do (D117). The fixture stands in for both volumes with
/// temporary folders, injected through `FolderMerge`; one check reads the real
/// /Applications so the production mapping is exercised too.
enum MergedFoldersSmokeTests: SmokeSuite {
    static let name = "Merged folders"
    static let checkPrefix = "merged folders: "

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("merged")
        defer { workspace.remove() }
        let user = try workspace.folder("Applications"), system = try workspace.folder("System")
        let elsewhere = try workspace.folder("Elsewhere")
        for app in ["Applications/Mine.app", "Applications/Shared.app", "System/Apple.app", "System/Shared.app"] {
            try workspace.folder(app)
        }
        let merge = FolderMerge(sources: [user.standardizedFileURL.path: system])
        try listing(user: user, system: system, merge: merge)
        dropRules(user: user, system: system, elsewhere: elsewhere, merge: merge)
        realApplications()
        await panes(workspace, user: user, system: system, merge: merge)
    }

    private static func listing(user: URL, system: URL, merge: FolderMerge) throws {
        let provider = LocalFileProvider(merge: merge)
        let items = try provider.listDirectory(user)
        let byName = Dictionary(items.map { ($0.name, $0.url.standardizedFileURL) }, uniquingKeysWith: { first, _ in first })
        check("the listing holds the folder's own items and the merged folder's",
              Set(items.map(\.name)) == ["Mine.app", "Shared.app", "Apple.app"] && items.count == 3, "\(items.map(\.name))")
        check("a merged item keeps its real location, so opening it acts on the actual app",
              byName["Apple.app"] == system.appendingPathComponent("Apple.app").standardizedFileURL)
        check("an item in both places is the listed folder's own",
              byName["Shared.app"] == user.appendingPathComponent("Shared.app").standardizedFileURL)
        check("other folders are listed as they are", (try provider.listDirectory(system)).count == 2)
        check("a folder spelled with a trailing slash still merges",
              merge.source(for: URL(fileURLWithPath: user.path + "/", isDirectory: true))?.standardizedFileURL == system.standardizedFileURL)
        let missing = FolderMerge(sources: [user.standardizedFileURL.path: user.appendingPathComponent("gone")])
        check("a missing merged folder leaves the listing as it is",
              (try LocalFileProvider(merge: missing).listDirectory(user)).count == 2)
        check("Applications and its Utilities merge in the system volume's folders, as in Finder",
              FolderMerge.finder.source(for: URL(fileURLWithPath: "/Applications"))?.path == "/System/Applications"
              && FolderMerge.finder.source(for: URL(fileURLWithPath: "/Applications/Utilities"))?.path == "/System/Applications/Utilities"
              && FolderMerge.finder.source(for: URL(fileURLWithPath: "/System/Applications")) == nil)
    }

    /// A merged item sits in the listed folder as far as the user can see, so
    /// dropping it back there is a no-op rather than a cross-volume copy.
    private static func dropRules(user: URL, system: URL, elsewhere: URL, merge: FolderMerge) {
        let apple = system.appendingPathComponent("Apple.app"), mine = user.appendingPathComponent("Mine.app")
        let plain: NSDragOperation = [.copy, .move, .generic]
        check("a merged item is listed in the folder it is merged into, and in its own",
              merge.lists(apple, in: user) && merge.lists(apple, in: system) && !merge.lists(apple, in: elsewhere))
        check("dropping a merged item back on its listed folder does nothing",
              DragAndDrop.dropOperation(for: [apple], into: user, sourceMask: plain, merge: merge).isEmpty)
        check("dropping a mix of own and merged items back does nothing",
              DragAndDrop.dropOperation(for: [apple, mine], into: user, sourceMask: plain, merge: merge).isEmpty)
        check("⌘ cannot force a merged item into the folder it already shows in",
              DragAndDrop.dropOperation(for: [apple], into: user, sourceMask: .generic, merge: merge).isEmpty)
        check("⌥ still copies, as it does inside any folder",
              DragAndDrop.dropOperation(for: [apple], into: user, sourceMask: .copy, merge: merge) == .copy)
        check("a merged item dropped elsewhere follows the ordinary rule",
              DragAndDrop.dropOperation(for: [apple], into: elsewhere, sourceMask: plain, merge: merge) == .move)
        check("without the merge the same drop would have moved the item",
              DragAndDrop.dropOperation(for: [apple], into: user, sourceMask: plain, merge: FolderMerge(sources: [:])) == .move)
        let realApp = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        check("dragging an Apple app over Applications never springs it open",
              !DragAndDrop.canSpringLoad(into: URL(fileURLWithPath: "/Applications"), isNavigable: true, isReadOnly: false,
                                         urls: [realApp], sourceMask: plain))
        check("dropping an Apple app back on Applications does nothing",
              DragAndDrop.dropOperation(for: [realApp], into: URL(fileURLWithPath: "/Applications"), sourceMask: plain).isEmpty)
    }

    /// The production mapping on this Mac, read-only.
    private static func realApplications() {
        let system = URL(fileURLWithPath: "/System/Applications/Utilities")
        guard FileManager.default.fileExists(atPath: system.path) else { return }
        let items = (try? LocalFileProvider().listDirectory(URL(fileURLWithPath: "/Applications/Utilities"))) ?? []
        check("this Mac's Utilities lists the system volume's utilities",
              items.contains { $0.url.deletingLastPathComponent().standardizedFileURL == system.standardizedFileURL },
              "\(items.map(\.name))")
    }

    /// Every file view shows the merged listing, and a merged item can be
    /// selected through the pane's generic API.
    @MainActor private static func panes(_ workspace: SmokeWorkspace, user: URL, system: URL, merge: FolderMerge) async {
        let pane = workspace.openWindow(at: user, provider: LocalFileProvider(merge: merge)).browser
        let apple = system.appendingPathComponent("Apple.app").standardizedFileURL
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            await waitUntil("\(mode): the merged listing arrives", detail: { "\(pane.model.items.map(\.name))" }) {
                pane.model.url?.standardizedFileURL == user.standardizedFileURL
                    && Set(pane.model.items.map(\.name)) == ["Mine.app", "Shared.app", "Apple.app"]
            }
            pane.fileView.select(urls: [apple])
            check("\(mode): a merged item is selected at its real location",
                  pane.fileView.selectedItems.map { $0.url.standardizedFileURL } == [apple],
                  "\(pane.fileView.selectedItems.map(\.url.path))")
            pane.fileView.deselectAllItems()
        }
    }
}
