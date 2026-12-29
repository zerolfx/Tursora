import AppKit
import Quartz
@testable import TursoraKit

/// Quick Look, the preview column and thumbnails for entries not yet extracted
/// (D99, D100). The automatic limit is lowered to 1 KiB for the run, so a 2 KiB
/// member stands in for one over 64 MiB.
enum ArchivePreviewSmokeTests: SmokeSuite {
    static let name = "Archive previews"
    static let checkPrefix = "archive open: "

    private static let runner = ArchiveToolRecorder.shared

    @MainActor static func run() async throws {
        let files = try SmokeWorkspace("archive-previews")
        let limit = ArchivePreviewLimit.automaticBytes
        ArchivePreviewLimit.automaticBytes = 1024
        ArchiveWorkspace.shared.prefetchesFolders = false
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        defer {
            runner.beforeRun = nil
            files.removeWithArchives()
            ArchivePreviewLimit.automaticBytes = limit
            ArchiveWorkspace.shared.prefetchesFolders = true
        }
        let pane = files.openWindow(key: true).browser
        await listed(pane, at: files.root)
        // Thumbnails would add runs of the archive tool to the counts of the
        // other previews. An archive page opens with the default view.
        pane.setShowsPreviews(false)
        pane.viewSettings.useAsDefault()
        try await previewChecks(pane, root: files.root)

        let archive = try thumbnailArchive(in: files.root)
        pane.navigate(to: archive)
        await listed(pane, at: archive, names: ["I", "L", "C", "P", "G", "B"])
        guard let session = ArchiveWorkspace.shared.session(for: archive) else { fail("thumbnails: a session exists") }
        try await thumbnailRequestChecks(archive, session)
        await visibleThumbnailChecks(pane, archive)
        // A run removes its directory after it has handed the last image over.
        await expectEventually("thumbnails leave no transient directory and extract nothing for good", detail: {
            "\(transientFolders(of: session)) \(session.materializer.publishedPaths.sorted().prefix(5))"
        }) { transientFolders(of: session).isEmpty && session.materializer.publishedPaths.isEmpty }
    }

    // MARK: Quick Look and the preview column

    @MainActor private static func previewChecks(_ pane: BrowserViewController, root: URL) async throws {
        let archive = try SmokeFixtures.writeZip("Look.zip", in: root, [
            ZIPEntry("Box/a1.txt", "a1"), ZIPEntry("Box/a2-big.bin", String(repeating: "z", count: 2048)),
            ZIPEntry("Box/b1.txt", "b1"), ZIPEntry("Box/b2.txt", "b2"), ZIPEntry("Box/c1.txt", "c1"), ZIPEntry("Box/c2.txt", "c2"),
        ])
        let folder = archive.appendingPathComponent("Box")
        pane.navigate(to: folder)
        await listed(pane, at: folder, names: ["a1.txt", "a2-big.bin", "b1.txt", "b2.txt", "c1.txt", "c2.txt"])
        guard let session = ArchiveWorkspace.shared.session(for: archive) else { fail("preview: a session exists") }
        await quickLookChecks(pane, folder, session)
        try await previewColumnChecks(pane, folder, session)
        pane.setViewMode(.details)
        pane.navigate(to: root)
        await listed(pane, at: root)
    }

    /// Quick Look's data source, called directly: a placeholder first, the file
    /// once it is here, one refresh, and the next item in the same run.
    @MainActor private static func quickLookChecks(_ pane: BrowserViewController, _ folder: URL, _ session: ArchiveBrowsingSession) async {
        pane.fileView.select(urls: [folder.appendingPathComponent("b1.txt")])
        let refreshes = pane.quickLook.refreshes
        let runs = runner.invocations
        let first = pane.quickLook.previewPanel(nil, previewItemAt: 0)
        check("Quick Look is handed a placeholder for a file not yet extracted",
              pane.quickLook.numberOfPreviewItems(in: nil) == 1 && first is ArchivePendingPreviewItem
              && first?.previewItemURL == nil && first?.previewItemTitle == "b1.txt")
        await expectEventually("the placeholder's bytes arrive and Quick Look is refreshed") {
            pane.quickLook.refreshes == refreshes + 1
        }
        await drainMainQueue()
        check("Quick Look then shows the file itself, refreshed once",
              pane.quickLook.previewPanel(nil, previewItemAt: 0)?.previewItemURL?.fileText == "b1"
              && pane.quickLook.refreshes == refreshes + 1)
        check("the next item arrives in the same run when it is small enough",
              session.isPublished("Box/b2.txt") && runner.invocations == runs + 1, "runs=\(runner.invocations - runs)")
        pane.fileView.select(urls: [folder.appendingPathComponent("a1.txt")])
        _ = pane.quickLook.previewPanel(nil, previewItemAt: 0)
        await expectEventually("Quick Look brings the item on show") { session.isPublished("Box/a1.txt") }
        check("a neighbour over the automatic limit is never asked for", !session.isPublished("Box/a2-big.bin"))
    }

    @MainActor private static func previewColumnChecks(_ pane: BrowserViewController, _ folder: URL,
                                                       _ session: ArchiveBrowsingSession) async throws {
        let columns = pane.columnView
        /// Selects the file and builds its preview column, as NSBrowser does.
        func show(_ name: String) {
            let url = folder.appendingPathComponent(name)
            columns.select(urls: [url])
            guard let node = pane.model.node(for: url) else { fail("preview: \(name) is listed") }
            _ = columns.browser(columns.browser, previewViewControllerForLeafItem: node)
        }
        func shownText() -> String? {
            if case .showing(let url) = columns.preview.state { return url.fileText } else { return nil }
        }
        pane.setViewMode(.columns)
        await waitUntil("preview: the column view lists") { pane.viewMode == .columns && !pane.model.items.isEmpty }
        show("c1.txt")
        check("the preview column prepares a file not yet extracted", columns.preview.state == .preparing,
              "\(columns.preview.state)")
        await expectEventually("then shows it", detail: { "\(columns.preview.state)" }) { shownText() == "c1" }

        // A result that arrives after the selection has moved is dropped.
        let gate = WorkerGate()
        runner.beforeRun = { gate.arriveAndWait() }
        show("c2.txt")
        await waitUntil("preview: the next file's extraction is held") { gate.arrived }
        show("b1.txt")
        runner.beforeRun = nil
        gate.release()
        await drainMainQueue()
        try await Task.sleep(nanoseconds: 300_000_000)
        await drainMainQueue()
        check("a late result for a file no longer selected is dropped", shownText() == "b1", "\(columns.preview.state)")

        // Too large to extract unasked; Show Preview asks.
        let runs = runner.invocations
        show("a2-big.bin")
        check("a member over the automatic limit is not extracted, and offers Show Preview",
              columns.preview.state == .tooLarge && !columns.preview.showAnywayButton.isHidden
              && runner.invocations == runs && !session.isPublished("Box/a2-big.bin"),
              "\(columns.preview.state) runs=\(runner.invocations - runs)")
        columns.preview.showAnywayButton.performClick(nil)
        await expectEventually("Show Preview extracts it and shows it", detail: { "\(columns.preview.state)" }) {
            if case .showing = columns.preview.state { return session.isPublished("Box/a2-big.bin") }
            return false
        }
    }

    // MARK: Thumbnails
    // Gathered per run-loop pass into one transient extraction, withdrawn by
    // token, and never leaving the archive's bytes behind.

    private static func thumbnailArchive(in root: URL) throws -> URL {
        let many = ["I", "L", "C"].flatMap { folder in
            (0..<40).map { ZIPEntry("\(folder)/\(folder.lowercased())\(String(format: "%02d", $0)).txt", "\(folder) \($0)") }
        }
        return try SmokeFixtures.writeZip("Thumbs.zip", in: root, many + [
            ZIPEntry("P/p.txt", "shared"), ZIPEntry("G/g.txt", "gated"), ZIPEntry("B/big.txt", String(repeating: "b", count: 2048)),
        ])
    }

    private static func transientFolders(of session: ArchiveBrowsingSession) -> [String] {
        (session.storageURL.childNames ?? ["?"]).filter { $0.hasPrefix(".tursora-thumbs-") || $0 == "?" }
    }

    @MainActor private static func thumbnailRequestChecks(_ archive: URL, _ session: ArchiveBrowsingSession) async throws {
        let thumbnails = ThumbnailProvider.shared
        let provider = ArchiveFileProvider(base: LocalFileProvider(), workspace: .shared)
        func items(_ folder: String) throws -> [FileItem] { try provider.listDirectory(archive.appendingPathComponent(folder)) }

        // Withdrawn in the pass they were asked in: never extracted.
        let runs = runner.invocations
        let tokens = try items("C").map { item -> ThumbnailToken in
            let token = ThumbnailToken()
            thumbnails.thumbnail(for: item, size: 64, scale: 2, token: token) { _ in }
            return token
        }
        tokens.forEach(thumbnails.cancel)
        await drainMainQueue()

        // Over the automatic limit: not asked for at all.
        let big = try items("B")[0]
        check("a member over the automatic limit gets no thumbnail request",
              !ThumbnailProvider.canPreview(big) && thumbnails.thumbnail(for: big, size: 64, scale: 2) { _ in } == nil)

        // Two panes on one key: withdrawing one still delivers to the other.
        let shared = try items("P")[0]
        let first = ThumbnailToken(), second = ThumbnailToken()
        var firstDelivered = false
        var secondImage: NSImage?
        thumbnails.thumbnail(for: shared, size: 64, scale: 2, token: first) { _ in firstDelivered = true }
        thumbnails.thumbnail(for: shared, size: 64, scale: 2, token: second) { secondImage = $0 }
        thumbnails.cancel(first)
        await expectEventually("withdrawing one of two requests for a thumbnail still delivers to the other") { secondImage != nil }
        check("and the withdrawn one hears nothing", !firstDelivered)
        // Runs go one after another, so one for the first forty would have
        // come before this.
        check("thumbnail requests withdrawn in the same pass are never extracted",
              tokens.count == 40 && runner.members(after: runs) == [["P/p.txt"]], "\(runner.members(after: runs))")

        // Withdrawn after its run started: made anyway, cached, not poisoned.
        let gated = try items("G")[0]
        let gate = WorkerGate()
        runner.beforeRun = { gate.arriveAndWait() }
        let early = ThumbnailToken()
        thumbnails.thumbnail(for: gated, size: 64, scale: 2, token: early) { _ in }
        await waitUntil("thumbnails: the gated run starts") { gate.arrived }
        thumbnails.cancel(early)
        runner.beforeRun = nil
        gate.release()
        await waitUntil("thumbnails: the gated thumbnail is made anyway") { thumbnails.isCachedForTesting(gated, size: 64, scale: 2) }
        check("a request withdrawn after its run started is made anyway, and asked again is there at once",
              thumbnails.thumbnail(for: gated, size: 64, scale: 2) { _ in } != nil
              && !thumbnails.isUnsupportedForTesting(gated, size: 64, scale: 2))
    }

    /// Through the real views: every visible cell in one run, and a reload
    /// while that run is held keeps what it asked for.
    @MainActor private static func visibleThumbnailChecks(_ pane: BrowserViewController, _ archive: URL) async {
        let thumbnails = ThumbnailProvider.shared, root = archive.deletingLastPathComponent()
        // Large, so a page of cells is on screen, as in use.
        pane.view.window?.setContentSize(NSSize(width: 1500, height: 1000))
        for (mode, folder) in [(ViewMode.icons, "I"), (ViewMode.details, "L")] {
            // The ordinary folder's own rows, not the previous archive folder's
            // still on screen: switching the view over those would ask for
            // their thumbnails too.
            pane.navigate(to: root)
            await listed(pane, at: root)
            pane.setViewMode(mode)
            if mode == .details, let index = ZoomLevel.sizes(for: .details).firstIndex(of: 32) { pane.setZoomIndex(index) }
            pane.setShowsPreviews(true)
            pane.viewSettings.useAsDefault()
            await drainMainQueue()
            let gate = WorkerGate()
            runner.beforeRun = { gate.arriveAndWait() }
            let runs = runner.invocations
            pane.navigate(to: archive.appendingPathComponent(folder))
            // Not `listed`, whose layout would build the cells ahead of the
            // window's own pass.
            await waitUntil("thumbnails: \(mode.rawValue) lists its folder") { pane.model.items.count == 40 }
            let size = ZoomLevel.sizes(for: mode)[pane.zoomIndex], scale = pane.view.window?.backingScaleFactor ?? 2
            check("thumbnails: the archive folder opens in the \(mode.rawValue) view with previews",
                  pane.viewMode == mode && pane.showsPreviews && size >= ZoomLevel.previewThreshold,
                  "\(pane.viewMode) previews=\(pane.showsPreviews) zoom=\(pane.zoomIndex)")
            await waitUntil("thumbnails: \(mode.rawValue) asks for its visible cells") { gate.arrived }
            pane.fileView.reloadData()
            runner.beforeRun = nil
            gate.release()
            func isCached(_ item: FileItem) -> Bool { thumbnails.isCachedForTesting(item, size: size, scale: scale) }
            // Read afresh on each poll: straight after a reload the grid has
            // not laid its cells out yet.
            await expectEventually("\(mode.rawValue) at \(Int(size)) pt: every visible cell gets its thumbnail",
                                   detail: { "\(visibleItems(of: pane).filter(isCached).count) of \(visibleItems(of: pane).count)" }) {
                let visible = visibleItems(of: pane)
                return !visible.isEmpty && visible.allSatisfy(isCached)
            }
            check("\(mode.rawValue): \(visibleItems(of: pane).count) visible cells cost one run of the archive tool, a reload during it included",
                  runner.invocations == runs + 1, "runs=\(runner.invocations - runs) asked for \(runner.members(after: runs))")
        }
    }

    @MainActor private static func visibleItems(of pane: BrowserViewController) -> [FileItem] {
        if pane.viewMode == .icons {
            let groups = pane.model.groups
            return pane.iconGrid.collectionView.indexPathsForVisibleItems().compactMap {
                groups.indices.contains($0.section) && groups[$0.section].nodes.indices.contains($0.item)
                    ? groups[$0.section].nodes[$0.item].item : nil
            }
        }
        let table = pane.fileList.tableView
        return (Range(table.rows(in: table.visibleRect)) ?? 0..<0).compactMap { (table.item(atRow: $0) as? FileNode)?.item }
    }
}
