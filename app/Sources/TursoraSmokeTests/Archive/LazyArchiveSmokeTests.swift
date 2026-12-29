import AppKit
@testable import TursoraKit

/// Browsing a ZIP that was never extracted, through the real pane: all three
/// views, with a split pane and a second tab open and with a filter and
/// grouping active, plus the two entry shapes the tree has to get right — an
/// application bundle, which must arrive whole, and an entry that can be
/// listed but never extracted (D92).
enum LazyArchiveSmokeTests: SmokeSuite {
    static let name = "Lazy archive"
    static let checkPrefix = "lazy zip: "

    /// The date every item in the fixture is recorded with: 2020-01-01T12:00:00Z.
    private static let recorded = Date(timeIntervalSince1970: 1_577_880_000)

    @MainActor static func run() async throws {
        AppDefaults.shared.removeObject(forKey: "experimentalZIPBrowsingEnabled")
        check("ZIP browsing is on by default", AppPreferences.shared.experimentalZIPBrowsingEnabled)
        let workspace = try SmokeWorkspace("lazy-zip")
        defer { workspace.removeWithArchives() }
        let source = try await payloadArchive(in: workspace)
        let wc = workspace.openWindow(provider: ArchiveFileProvider(base: LocalFileProvider(), workspace: ArchiveWorkspace.shared), key: true)
        await expectEventually("the fixture directory is listed") { wc.browser.model.generation > 0 }

        // A second tab and a split pane stay open throughout.
        wc.tabs.newTab(at: workspace.root)
        wc.tabs.selectTab(at: 0)
        wc.tabs.toggleSplit()
        wc.tabs.focusOtherPane()
        for mode in ViewMode.allCases {
            // One archive per mode: a session is keyed by the archive's path
            // and outlives a view change, so sharing one would let the first
            // mode's materialization satisfy the next mode's "not yet staged".
            let archive = workspace.root.appendingPathComponent("Payload-\(mode.rawValue).zip")
            try FileManager.default.copyItem(at: source, to: archive)
            await browsingChecks(archive, mode: mode, in: wc)
        }
        try await hostileEntryChecks(in: workspace, pane: wc.tabs.current)
    }

    /// A ZIP of a folder that holds a package, a nested folder and a file.
    @MainActor private static func payloadArchive(in workspace: SmokeWorkspace) async throws -> URL {
        let fm = FileManager.default
        let top = try workspace.file("Payload/top.txt", "top"), deep = try workspace.file("Payload/Inner/deep.txt", "deep")
        try workspace.file("Payload/Demo.app/Contents/Info.plist", "plist")
        try workspace.file("Payload/Demo.app/Contents/MacOS/Demo", "binary")
        let payload = top.deletingLastPathComponent()
        // Dated after the files are written: adding an entry to a directory
        // bumps its own date.
        for url in [deep, top, deep.deletingLastPathComponent(), payload] {
            try fm.setAttributes([.modificationDate: recorded], ofItemAtPath: url.path)
        }
        let archive = try await SmokeFixtures.compress([payload], to: payload.deletingLastPathComponent())
        try fm.removeItem(at: payload)
        return archive
    }

    @MainActor private static func browsingChecks(_ archive: URL, mode: ViewMode, in wc: MainWindowController) async {
        let fm = FileManager.default, name = mode.rawValue, root = archive.deletingLastPathComponent()
        let payload = archive.appendingPathComponent("Payload"), inner = payload.appendingPathComponent("Inner")
        let pane = wc.tabs.current
        func isRecorded(_ date: Date?) -> Bool { date.map { abs($0.timeIntervalSince(recorded)) < 1 } == true }

        // An archive page opens with the default view settings, so the mode is
        // made the default from the ordinary folder.
        pane.setViewMode(mode)
        pane.viewSettings.useAsDefault()
        pane.navigate(to: archive)
        // currentURL changes before the listing does, so the wait has to be on
        // the rows or it passes on the old directory's.
        await expectEventually("\(name): the archive opens without being extracted", detail: { "\(pane.model.items.map(\.name))" }) {
            samePath(pane.currentURL, archive) && !pane.isPreparingArchive && pane.model.items.map(\.name) == ["Payload"]
        }
        guard let session = ArchiveWorkspace.shared.session(for: archive) else { fail("\(name): a session exists") }
        check("\(name): the archive opens in the \(name) view", pane.viewMode == mode, "\(pane.viewMode)")
        // A folder's own directory in the private copy is made when the ZIP is
        // opened, so its date there is not the one to show.
        let payloadDate = pane.model.items.first?.modificationDate
        check("\(name): a folder inside a ZIP shows the archive's date for it, not when it was opened",
              isRecorded(payloadDate), "\(String(describing: payloadDate))")

        pane.navigate(to: payload)
        await expectEventually("\(name): entering a directory inside the ZIP", detail: { "\(pane.model.items.map(\.name).sorted())" }) {
            samePath(pane.currentURL, payload) && Set(pane.model.items.map(\.name)).isSuperset(of: ["top.txt", "Inner", "Demo.app"])
        }
        // A bundle must be whole or the app it represents is broken. Listing
        // and prefetching never bring it (D102); Open does, in one piece.
        let bundle = session.rootURL.appendingPathComponent("Payload/Demo.app")
        check("\(name): a bundle reads as one item, not a folder to walk into",
              pane.model.items.first { $0.name == "Demo.app" }?.isNavigable == false)
        var opened: [URL] = []
        pane.archiveReader.opener = { opened.append($0); return true }
        pane.fileView.select(urls: [payload.appendingPathComponent("Demo.app")])
        pane.fileView.openSelection()
        await expectEventually("\(name): a bundle arrives whole when it is opened") {
            opened.count == 1 && ["Contents/Info.plist", "Contents/MacOS/Demo"].allSatisfy {
                fm.fileExists(atPath: bundle.appendingPathComponent($0).path)
            }
        }

        // An unentered folder is empty in the private copy: its count comes
        // from the archive.
        guard let innerItem = pane.model.items.first(where: { $0.name == "Inner" }) else { fail("\(name): the Inner folder is listed") }
        await expectEventually("\(name): an unentered folder in a ZIP counts its real contents",
                               detail: { pane.model.folderSizes.displaySize(for: innerItem) }) {
            pane.model.folderSizes.displaySize(for: innerItem) == "1 item"
        }
        check("\(name): an unentered folder keeps the archive's date too",
              isRecorded(innerItem.modificationDate), "\(String(describing: innerItem.modificationDate))")

        // A file's bytes arrive by the pane's background prefetch.
        let top = pane.model.items.first { $0.name == "top.txt" }
        await expectEventually("\(name): the folder on screen is prefetched") { top?.publishedContentURL?.fileText == "top" }
        // …and a deeper directory's are still absent.
        check("\(name): a directory not yet entered is still unstaged",
              !fm.fileExists(atPath: session.rootURL.appendingPathComponent("Payload/Inner/deep.txt").path))

        // Filtering and grouping are the pane's, over the same rows.
        pane.setGroupKey(.kind)
        pane.nameFilter = "top"
        await expectEventually("\(name): the filter narrows the ZIP listing") { pane.model.items.map(\.name) == ["top.txt"] }
        pane.nameFilter = ""
        pane.setGroupKey(.none)

        pane.navigate(to: inner)
        await expectEventually("\(name): entering the deeper directory") {
            samePath(pane.currentURL, inner) && pane.model.items.map(\.name) == ["deep.txt"]
        }
        await expectEventually("\(name): the deeper directory's file arrives once it is on screen") {
            pane.model.items.first?.publishedContentURL?.fileText == "deep"
        }
        check("\(name): the other pane and the second tab are untouched",
              wc.tabs.count == 2 && wc.tabs.currentPage.panes.count == 2)

        pane.navigate(to: root)
        await expectEventually("\(name): leaving the archive") { samePath(pane.currentURL, root) }
    }

    /// An entry that can be listed but never extracted stays visible and inert,
    /// rather than making the whole archive unopenable.
    @MainActor private static func hostileEntryChecks(in workspace: SmokeWorkspace, pane: BrowserViewController) async throws {
        let hostile = try SmokeFixtures.writeZip("hostile.zip", in: workspace.root,
                                                 [ZIPEntry("safe.txt", "safe"), ZIPEntry("up/../escape.txt", "escaped")])
        pane.setViewMode(.details)
        pane.navigate(to: hostile)
        await expectEventually("an archive containing a .. entry still opens", detail: { "\(pane.model.items.map(\.name))" }) {
            samePath(pane.currentURL, hostile) && !pane.isPreparingArchive && pane.model.items.contains { $0.name == "safe.txt" }
        }
        check("nothing was written outside the archive's own storage",
              !FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("escape.txt").path))
    }
}
