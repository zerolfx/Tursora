import AppKit
@testable import TursoraKit

/// Listing never extracts; the folder on screen is prefetched within the
/// limits, and navigating away stops it (D102).
enum ArchivePrefetchSmokeTests: SmokeSuite {
    static let name = "Archive prefetch"
    static let checkPrefix = "archive open: prefetch: "

    @MainActor static func run() async throws {
        limitChecks()
        let files = try SmokeWorkspace("archive-prefetch")
        let runner = ArchiveToolRecorder.shared
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        defer {
            runner.beforeRun = nil
            files.removeWithArchives()
        }
        let many = (0...1_000).map { ZIPEntry("Big/f\(String(format: "%04d", $0)).txt", "\($0)") }
        let archive = try SmokeFixtures.writeZip("Many.zip", in: files.root, many + [
            ZIPEntry("Small/a.txt", "a"), ZIPEntry("Small/b.txt", "b"), ZIPEntry("Held/h.txt", "held"),
        ])
        let big = archive.appendingPathComponent("Big"), small = archive.appendingPathComponent("Small")
        let held = archive.appendingPathComponent("Held")
        let wc = files.openWindow(key: true), pane = wc.browser
        pane.navigate(to: archive)
        await listed(pane, at: archive, names: ["Big", "Small", "Held"])
        guard let session = ArchiveWorkspace.shared.session(for: archive), let bigItem = pane.model.items.first(where: { $0.name == "Big" })
        else { fail("the archive is mounted and lists its folders") }
        await expectEventually("a folder of 1,001 files counts its items from the tree",
                               detail: { pane.model.folderSizes.displaySize(for: bigItem) }) {
            pane.model.folderSizes.displaySize(for: bigItem) == "1001 items"
        }
        pane.navigate(to: big)
        await listed(pane, at: big)
        try await Task.sleep(nanoseconds: 300_000_000)
        check("a folder of 1,001 files is not fetched ahead, and shows the rows it counted",
              pane.archiveReader.isPrefetching == false && session.materializer.publishedPaths.isEmpty && pane.model.items.count == 1_001)

        pane.navigate(to: small)
        await expectEventually("a small folder on screen is fetched in the background") {
            session.isPublished("Small/a.txt") && session.isPublished("Small/b.txt")
        }

        let gate = WorkerGate()
        runner.beforeRun = { gate.arriveAndWait() }
        pane.navigate(to: held)
        await waitUntil("the held folder's fetch reaches the tool") { gate.arrived }
        pane.navigate(to: files.root)
        await listed(pane, at: files.root)
        runner.beforeRun = nil
        gate.release()
        try await Task.sleep(nanoseconds: 300_000_000)
        check("navigating away cancels a fetch still at the tool", !session.isPublished("Held/h.txt"))

        // No path that shows or completes a folder runs the tool on the main
        // thread: expanding in the list, selecting in the columns, address
        // completion and the breadcrumb submenu.
        let mainBefore = runner.mainThreadInvocations
        pane.navigate(to: archive)
        await listed(pane, at: archive, names: ["Big", "Small", "Held"])
        guard let heldNode = pane.model.node(for: held) else { fail("the held folder is in the list") }
        pane.fileList.expand(heldNode)
        let completions = PathCompleter.completions(for: "Sm", cwd: archive, home: files.root)
        let submenu = wc.tabs.addressBar.subfolderMenu(of: archive, current: nil)
        pane.setViewMode(.columns)
        pane.columnView.select(urls: [held])
        await drainMainQueue()
        check("expanding, column selection, completion and the breadcrumb menu never run the tool on the main thread",
              runner.mainThreadInvocations == mainBefore && completions == ["Small/"] && submenu.items.count >= 3,
              "main runs \(runner.mainThreadInvocations - mainBefore), completions \(completions), menu \(submenu.items.count)")
    }

    private static func limitChecks() {
        let mib: Int64 = 1 << 20, gib: Int64 = 1 << 30
        func allows(_ count: Int, _ bytes: Int64, prefetched: Int64 = 0, local: Bool = true) -> Bool {
            ArchivePrefetch.allows(fileCount: count, bytes: bytes, alreadyPrefetched: prefetched, freeSpace: 100 * gib, sourceIsLocal: local)
        }
        check("a folder of up to 1,000 files and 64 MiB on this Mac is fetched ahead", allows(1_000, 64 * mib))
        check("not 1,001 files, not a byte over 64 MiB, not over the network, not an empty folder",
              !allows(1_001, mib) && !allows(10, 64 * mib + 1) && !allows(10, mib, local: false) && !allows(0, 0))
        check("an archive's budget is the smaller of 1 GiB and a tenth of free space",
              ArchivePrefetch.sessionBudget(freeSpace: 100 * gib) == gib && ArchivePrefetch.sessionBudget(freeSpace: 5 * gib) == 512 * mib
              && !allows(10, 2 * mib, prefetched: gib - mib))
    }
}
