import AppKit
@testable import TursoraKit

/// Letting a ZIP's private copy go once no pane shows it (D103): what holds
/// it, what brings it back, and what must survive it.
enum ArchiveEvictionSmokeTests: SmokeSuite {
    static let name = "Archive eviction"
    static let checkPrefix = "eviction: "

    @MainActor static func run() async throws {
        let files = try SmokeWorkspace("archive-eviction")
        defer {
            ArchiveToolRecorder.shared.beforeRun = nil
            files.removeWithArchives()
        }
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        try await displayAndLeaseChecks(in: files.root)
        try await handOffChecks(in: files.root)
        try readOnlyHandOffChecks(in: files.root)
        try await timerChecks(in: files.root)
        try await quitChecks(in: files.root)
        let wc = files.openWindow(key: true)
        await listed(wc.browser, at: files.root)
        try await remountChecks(in: wc, root: files.root)
        try await reopenedTabChecks(in: wc, root: files.root)
        try await cancelledRemountChecks(in: wc, root: files.root)
        try await otherPathChecks(in: wc, root: files.root)
        try await tabDropChecks(in: wc, root: files.root)
        try await handedOutChecks(in: wc, root: files.root)
        try await runningCopyChecks(in: wc, root: files.root)
    }

    // MARK: The registry's own rules, on private workspaces

    @MainActor private static func manualWorkspace() -> ArchiveWorkspace {
        let workspace = ArchiveWorkspace()
        workspace.evictionSchedule = .manual
        return workspace
    }

    @MainActor private static func displayAndLeaseChecks(in root: URL) async throws {
        let workspace = manualWorkspace()
        defer { workspace.shutdownAll() }
        let owner = NSObject(), other = NSObject()

        // The last displayer leaving lets it go; a second one keeps it.
        let first = try SmokeFixtures.writeZip("first.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        let session = try await workspace.prepared(first)
        workspace.setDisplayed(first.appendingPathComponent("d"), by: ObjectIdentifier(owner))
        workspace.setDisplayed(first, by: ObjectIdentifier(other))
        workspace.runEvictionsForTesting()
        check("a ZIP a pane shows is kept", workspace.session(for: first) === session && !session.isClosed)
        workspace.setDisplayed(nil, by: ObjectIdentifier(owner))
        workspace.runEvictionsForTesting()
        check("it is kept while a second pane still shows it", workspace.session(for: first) === session,
              "\(workspace.retentionForTesting(first))")
        workspace.setDisplayed(root, by: ObjectIdentifier(other))
        workspace.runEvictionsForTesting()
        // Closed off the main thread: removing a large copy takes time.
        check("once no pane shows it, it leaves the registry at once", workspace.session(for: first) == nil)
        await waitUntil("the let-go session closes") { session.isClosed }
        await waitUntil("the let-go copy is removed", detail: { session.storageURL.path }) {
            !FileManager.default.fileExists(atPath: session.storageURL.path)
        }

        // A lease holds it.
        let leased = try SmokeFixtures.writeZip("leased.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        let leasedSession = try await workspace.prepared(leased)
        let lease = workspace.lease([leased.appendingPathComponent("d/a.txt")])
        let second = workspace.lease([leased])
        workspace.runEvictionsForTesting()
        check("work holding a lease keeps it, though no pane shows it", workspace.session(for: leased) === leasedSession)
        lease.release()
        lease.release()
        await drainMainQueue()
        workspace.runEvictionsForTesting()
        check("releasing one lease twice does not release another", workspace.session(for: leased) === leasedSession
              && workspace.retentionForTesting(leased).leases == 1, "\(workspace.retentionForTesting(leased))")
        second.release()
        await drainMainQueue()
        workspace.runEvictionsForTesting()
        check("once every lease is released, it is let go", workspace.session(for: leased) == nil,
              "\(workspace.retentionForTesting(leased))")
        await waitUntil("the released session closes") { leasedSession.isClosed }
    }

    /// Hand-off copies outlive the private copy they were made from.
    @MainActor private static func handOffChecks(in root: URL) async throws {
        let fm = FileManager.default
        let workspace = manualWorkspace()
        defer { workspace.shutdownAll() }
        let handed = try SmokeFixtures.writeZip("handed.zip", in: root, [ZIPEntry("d/a.txt", "handed")])
        let handedSession = try await workspace.prepared(handed)
        try await SmokeFixtures.materialize(handedSession, ["d/a.txt"])
        let store = ArchiveHandoffStore(root: root)
        defer { store.removeAll() }
        let extracted = handedSession.rootURL.appendingPathComponent("d/a.txt")
        let copy = store.handOff(extracted, logical: handed.appendingPathComponent("d/a.txt"))
        check("a hand-off copy lives outside the ZIP's private copy, and says where it came from",
              copy.map { url in
                  [handedSession.storageURL, handedSession.storageURL.resolvingSymlinksInPath()].allSatisfy { !url.path.hasPrefix($0.path) }
              } == true
              && copy.flatMap(store.logicalURL(forHandOff:)) == handed.appendingPathComponent("d/a.txt")
              && store.handOff(extracted, logical: handed.appendingPathComponent("d/a.txt")) == copy)
        // A link is handed off as a copy of what it leads to, under its own
        // name; a copy an application changed is not handed out again.
        let links = root.appendingPathComponent("links", isDirectory: true)
        try fm.createDirectory(at: links, withIntermediateDirectories: true)
        try Data("target".utf8).write(to: links.appendingPathComponent("target.txt"))
        try fm.createSymbolicLink(atPath: links.appendingPathComponent("link.txt").path, withDestinationPath: "target.txt")
        let linkCopy = store.handOff(links.appendingPathComponent("link.txt"), logical: handed.appendingPathComponent("d/link.txt"))
        check("a link is handed off under its own name, as a copy of what it leads to",
              linkCopy?.lastPathComponent == "link.txt" && linkCopy?.fileText == "target"
              && linkCopy.map { (try? fm.destinationOfSymbolicLink(atPath: $0.path)) == nil } == true)
        if let copy { try Data("edited in another application".utf8).write(to: copy) }
        let again = store.handOff(extracted, logical: handed.appendingPathComponent("d/a.txt"))
        check("a copy an application changed is not handed out again; a fresh one is",
              again != copy && again?.fileText == "handed")
        workspace.runEvictionsForTesting()
        await waitUntil("the handed ZIP's copy is removed") { !fm.fileExists(atPath: handedSession.storageURL.path) }
        check("hand-off copies survive the ZIP's copy being let go",
              copy?.fileText == "edited in another application" && again?.fileText == "handed")
        // Owned like session storage: another launch's sweep spares it, and
        // quitting removes it.
        let handoffDirectory = copy?.deletingLastPathComponent().deletingLastPathComponent()
        OwnedTemporaryDirectory.sweepOrphans(in: root)
        check("the launch sweep spares hand-off copies a live process owns",
              handoffDirectory.map { fm.fileExists(atPath: $0.path) } == true)
        let orphan = root.appendingPathComponent(OwnedTemporaryDirectory.Purpose.archiveHandoff.rawValue + "orphan", isDirectory: true)
        try fm.createDirectory(at: orphan, withIntermediateDirectories: false)
        OwnedTemporaryDirectory.sweepOrphans(in: root)
        check("and removes hand-off copies a crashed run left", !fm.fileExists(atPath: orphan.path))
        store.removeAll()
        check("quitting removes the hand-off copies", handoffDirectory.map { !fm.fileExists(atPath: $0.path) } == true)
    }

    /// A package can hold a folder its archive stores read-only.
    @MainActor private static func readOnlyHandOffChecks(in root: URL) throws {
        let fm = FileManager.default
        let package = root.appendingPathComponent("Locked.app/c", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("y".utf8).write(to: package.appendingPathComponent("y"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: package.path)
        let store = ArchiveHandoffStore(root: root)
        let copy = store.handOff(package.deletingLastPathComponent(), logical: root.appendingPathComponent("locked.zip/Locked.app"))
        let directory = copy?.deletingLastPathComponent().deletingLastPathComponent()
        store.removeAll()
        let isLeft = directory.map { fm.fileExists(atPath: $0.path) }
        SmokeFixtures.unlock(root)
        check("quitting removes a handed-off package that holds a read-only folder", copy != nil && isLeft == false,
              "copy=\(copy?.path ?? "none") left=\(String(describing: isLeft))")
    }

    /// The real timer, including a session nobody ever showed.
    @MainActor private static func timerChecks(in root: URL) async throws {
        let owner = NSObject()
        let timed = ArchiveWorkspace()
        timed.evictionSchedule = .after(0.2)
        defer { timed.shutdownAll() }
        let shown = try SmokeFixtures.writeZip("timed.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        let never = try SmokeFixtures.writeZip("never.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        let shownSession = try await timed.prepared(shown)
        // Shown straight away, before its own delay can end.
        timed.setDisplayed(shown, by: ObjectIdentifier(owner))
        let neverSession = try await timed.prepared(never)
        try await Task.sleep(nanoseconds: 600_000_000)
        check("on the timer, a ZIP shown is kept and one nobody showed is let go",
              timed.session(for: shown) === shownSession && timed.session(for: never) == nil)
        await waitUntil("the session nobody showed closes") { neverSession.isClosed }
        timed.setDisplayed(nil, by: ObjectIdentifier(owner))
        await waitUntil("the timer lets the last one go") { timed.session(for: shown) == nil }
    }

    /// Quit waits for a copy still being let go.
    @MainActor private static func quitChecks(in root: URL) async throws {
        let fm = FileManager.default, runner = ArchiveToolRecorder.shared
        let busy = try SmokeFixtures.writeZip("busy.zip", in: root, [ZIPEntry("b/a.txt", "a"), ZIPEntry("b/b.txt", "b")])
        let quitting = manualWorkspace()
        let busySession = try await quitting.prepared(busy)
        let gate = WorkerGate()
        runner.beforeRun = { gate.arriveAndWait() }
        DispatchQueue.global().async { try? busySession.materializer.materialize(busySession.tree.prefetchPlan(for: "b")) }
        await waitUntil("the busy session's run is held") { gate.arrived }
        runner.beforeRun = nil
        quitting.runEvictionsForTesting()
        var quitDone = false
        quitting.shutdownAll { quitDone = true }
        try await Task.sleep(nanoseconds: 300_000_000)
        check("a copy being let go while its tool runs outlives the run, and quit waits for it",
              quitting.session(for: busy) == nil && fm.fileExists(atPath: busySession.storageURL.path) && !quitDone)
        gate.release()
        await waitUntil("quit completes once the let-go copy has drained") { quitDone }
        check("then the copy is gone", !fm.fileExists(atPath: busySession.storageURL.path))
    }

    // MARK: Real panes on the shared workspace, whose eviction the suite runs by hand

    private static func evict() { ArchiveWorkspace.shared.runEvictionsForTesting() }
    private static func session(_ archive: URL) -> ArchiveBrowsingSession? { ArchiveWorkspace.shared.session(for: archive) }
    private static func displayers(_ archive: URL) -> Int { ArchiveWorkspace.shared.retentionForTesting(archive).displayers }

    /// Back into a ZIP that was let go mounts it again, even with ZIP browsing
    /// turned off, since the location was browsable.
    @MainActor private static func remountChecks(in wc: MainWindowController, root: URL) async throws {
        let pane = wc.browser
        let backZIP = try SmokeFixtures.writeZip("back.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        let folder = backZIP.appendingPathComponent("d")
        pane.navigate(to: folder)
        await listed(pane, at: folder)
        guard let before = session(backZIP) else { fail("a session exists") }
        pane.navigate(to: root)
        await listed(pane, at: root)
        let entries = pane.history.entries.count
        evict()
        check("leaving a ZIP lets its copy go", session(backZIP) == nil)
        await waitUntil("the left ZIP's session closes") { before.isClosed }
        AppPreferences.shared.experimentalZIPBrowsingEnabled = false
        pane.goBack()
        await listed(pane, at: folder, names: ["a.txt"])
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        check("Back into a ZIP let go mounts it afresh, read-only, without changing history",
              session(backZIP).map { $0 !== before } == true && pane.isBrowsingArchive
              && !pane.canModifyCurrentLocation && pane.history.entries.count == entries && pane.canGoForward)

        // A failed open elsewhere keeps the ZIP on screen registered.
        let broken = root.appendingPathComponent("broken.zip")
        try Data("not a ZIP".utf8).write(to: broken)
        pane.navigate(to: broken)
        await waitUntil("the broken ZIP fails") { !pane.isPreparingArchive && pane.navigator.failedURL != nil }
        evict()
        check("a failed open elsewhere keeps the ZIP still on screen", session(backZIP) != nil && displayers(backZIP) == 1,
              "\(ArchiveWorkspace.shared.retentionForTesting(backZIP))")
    }

    @MainActor private static func reopenedTabChecks(in wc: MainWindowController, root: URL) async throws {
        // Reopen Closed Tab mounts a ZIP let go since the tab was closed.
        let tabZIP = try SmokeFixtures.writeZip("tab.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        let tab = wc.tabs.newTab(at: tabZIP.appendingPathComponent("d"))
        await waitUntil("the new tab lists the ZIP") { tab.model.items.map(\.name) == ["a.txt"] && !tab.isPreparingArchive }
        let tabSession = session(tabZIP)
        _ = wc.tabs.closeCurrentTab()
        evict()
        check("closing the only tab showing a ZIP lets it go", session(tabZIP) == nil)
        await waitUntil("the closed tab's session closes") { tabSession?.isClosed == true }
        check("the tab can be reopened", wc.tabs.reopenClosedTab())
        let reopened = wc.browser
        await waitUntil("the reopened tab mounts the ZIP again") {
            !reopened.isPreparingArchive && session(tabZIP) != nil && reopened.model.items.map(\.name) == ["a.txt"]
        }
        check("a reopened tab browses its ZIP again, read-only", reopened.isBrowsingArchive && !reopened.canModifyCurrentLocation
              && displayers(tabZIP) == 1)
        _ = wc.tabs.closeCurrentTab()

        // Reopening a tab whose ZIP is still mounted only shows it again.
        let keepZIP = try SmokeFixtures.writeZip("keep.zip", in: root, [ZIPEntry("d/a.txt", "a"), ZIPEntry("d/b.txt", "b")])
        let keepTab = wc.tabs.newTab(at: keepZIP.appendingPathComponent("d"))
        await waitUntil("the keep tab lists") { keepTab.model.items.count == 2 && !keepTab.isPreparingArchive }
        keepTab.fileView.select(urls: [keepZIP.appendingPathComponent("d/b.txt")])
        let keepSession = session(keepZIP)
        _ = wc.tabs.closeCurrentTab()
        _ = wc.tabs.reopenClosedTab()
        let keptPane = wc.browser
        await drainMainQueue()
        check("a reopened tab whose ZIP is still mounted keeps its session, rows and selection",
              session(keepZIP) === keepSession && !keptPane.isPreparingArchive
              && keptPane.fileView.selectedItems.map(\.name) == ["b.txt"] && displayers(keepZIP) == 1)
        _ = wc.tabs.closeCurrentTab()

        // A reopened tab whose ZIP was let go and then moved lists it as
        // missing rather than showing a closed session's rows.
        let movingZIP = try SmokeFixtures.writeZip("moving.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        let movingTab = wc.tabs.newTab(at: movingZIP.appendingPathComponent("d"))
        await waitUntil("the moving tab lists") { movingTab.model.items.map(\.name) == ["a.txt"] && !movingTab.isPreparingArchive }
        _ = wc.tabs.closeCurrentTab()
        evict()
        await waitUntil("the moving ZIP is let go") { session(movingZIP) == nil }
        try FileManager.default.moveItem(at: movingZIP, to: root.appendingPathComponent("moved-away.zip"))
        _ = wc.tabs.reopenClosedTab()
        let movedPane = wc.browser
        await waitUntil("the reopened tab settles", detail: { "\(movedPane.model.items.map(\.name)) preparing=\(movedPane.isPreparingArchive)" }) {
            !movedPane.isPreparingArchive && movedPane.model.items.isEmpty
        }
        check("a reopened tab whose ZIP has moved shows no rows from the closed session", movedPane.model.items.isEmpty)
        _ = wc.tabs.closeCurrentTab()
    }

    /// Forward during a remount from history cancels it, and the cursor stays
    /// on the entry still on screen.
    @MainActor private static func cancelledRemountChecks(in wc: MainWindowController, root: URL) async throws {
        let pane = wc.browser
        let heldZIP = try SmokeFixtures.writeZip("held.zip", in: root, [ZIPEntry("d/a.txt", "a")])
        for url in [heldZIP.appendingPathComponent("d"), root] {
            pane.navigate(to: url)
            await listed(pane, at: url)
        }
        evict()
        await waitUntil("the held ZIP is let go") { session(heldZIP) == nil }
        let onScreen = pane.history.index
        let cloneGate = WorkerGate()
        let savedClone = ArchiveBrowsingSession.cloneArchive
        ArchiveBrowsingSession.cloneArchive = { source, clone in cloneGate.arriveAndWait(); return savedClone(source, clone) }
        pane.goBack()
        await waitUntil("the remount reaches its clone") { cloneGate.arrived }
        let movedTo = pane.history.index
        pane.goForward()
        ArchiveBrowsingSession.cloneArchive = savedClone
        cloneGate.release()
        check("Forward during a remount from history cancels it and leaves the cursor on the entry on screen",
              movedTo == onScreen - 1 && !pane.isPreparingArchive && pane.history.index == onScreen
              && samePath(pane.currentURL, root),
              "moved \(movedTo) now \(pane.history.index) screen \(onScreen)")
        await waitUntil("the cancelled remount cleans up") { !ArchiveWorkspace.shared.hasPendingPreparation(for: heldZIP) }
    }

    /// A ZIP let go can be mounted again by another path to its folder. Back
    /// then shows the location by that path, the one everything else goes by.
    @MainActor private static func otherPathChecks(in wc: MainWindowController, root: URL) async throws {
        let pane = wc.browser
        let real = root.appendingPathComponent("real", isDirectory: true), link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let folder = try SmokeFixtures.writeZip("linked.zip", in: real, [ZIPEntry("d/a.txt", "a")]).appendingPathComponent("d")
        let linked = link.appendingPathComponent("linked.zip/d")
        func lists(_ pane: BrowserViewController) -> Bool {
            pane.isBrowsingArchive && !pane.isPreparingArchive && pane.isShowingCurrentListing && pane.model.items.map(\.name) == ["a.txt"]
        }
        pane.navigate(to: linked)
        await waitUntil("the ZIP lists through the link") { lists(pane) }
        check("a ZIP opened through a link to its folder keeps that path", pane.currentURL?.path == linked.path)
        pane.navigate(to: root)
        await listed(pane, at: root)
        evict()
        let other = wc.tabs.newTab(at: folder)
        await waitUntil("the other tab mounts the ZIP by its own path") { lists(other) }
        pane.goBack()
        await waitUntil("Back lists the mounted ZIP") { lists(pane) }
        check("Back into a ZIP since mounted by another path shows, and saves, the location by that path",
              pane.currentURL?.path == folder.path && pane.workspacePaneState.url.path == folder.path && displayers(folder) == 2,
              "shown \(pane.currentURL?.path ?? "nil") saved \(pane.workspacePaneState.url.path)")
        _ = wc.tabs.closeCurrentTab()
    }

    /// An extracted folder dropped on the tab strip opens a tab inside the ZIP,
    /// not in the hand-off copy.
    @MainActor private static func tabDropChecks(in wc: MainWindowController, root: URL) async throws {
        let pane = wc.browser
        let dropZIP = try SmokeFixtures.writeZip("drop.zip", in: root, [ZIPEntry("Folder/x.txt", "x")])
        pane.navigate(to: dropZIP)
        await listed(pane, at: dropZIP, names: ["Folder"])
        guard let dropSession = session(dropZIP) else { fail("a session exists") }
        try await SmokeFixtures.materialize(dropSession, ["Folder"])
        guard let writer = pane.model.items.first.flatMap(ArchiveDragExport.writer) else { fail("the extracted folder can be dragged") }
        let dragBoard = NSPasteboard(name: NSPasteboard.Name("tursora-tab-drop-\(UUID().uuidString)"))
        defer { dragBoard.releaseGlobally() }
        dragBoard.clearContents()
        dragBoard.writeObjects([writer])
        let tabsBefore = wc.tabs.count
        wc.tabs.filesDropped(dragBoard.fileURLs, onTabAt: nil, op: .copy)
        check("a folder dropped on the tab strip opens one tab", wc.tabs.count == tabsBefore + 1)
        wc.tabs.selectTab(at: wc.tabs.count - 1)
        let dropped = wc.browser
        await waitUntil("the dropped folder's tab lists") { dropped.model.items.map(\.name) == ["x.txt"] && !dropped.isPreparingArchive }
        check("an extracted ZIP folder dropped on the tab strip opens inside the ZIP, not in a hand-off copy",
              dropped.isBrowsingArchive && samePath(dropped.currentURL, dropZIP.appendingPathComponent("Folder")),
              "\(dropped.currentURL?.path ?? "nil")")
        _ = wc.tabs.closeCurrentTab()
    }

    /// Files handed out survive the ZIP's copy being let go.
    @MainActor private static func handedOutChecks(in wc: MainWindowController, root: URL) async throws {
        let pane = wc.browser
        let handZIP = try SmokeFixtures.writeZip("hand.zip", in: root, [ZIPEntry("d/open.txt", "opened"), ZIPEntry("d/copy.txt", "copied")])
        let handFolder = handZIP.appendingPathComponent("d")
        pane.navigate(to: handFolder)
        await listed(pane, at: handFolder, names: ["copy.txt", "open.txt"])
        var opened: [URL] = []
        pane.archiveReader.opener = { opened.append($0); return true }
        pane.fileView.select(urls: [handFolder.appendingPathComponent("open.txt")])
        pane.fileView.openSelection()
        await waitUntil("the file opens") { opened.count == 1 }
        pane.fileView.select(urls: [handFolder.appendingPathComponent("copy.txt")])
        pane.copy(nil)
        await waitUntil("the file is copied") { NSPasteboard.general.externalFileURLs.count == 1 }
        let copied = NSPasteboard.general.externalFileURLs.first
        guard let handSession = session(handZIP) else { fail("a session exists") }
        pane.navigate(to: root)
        await listed(pane, at: root)
        evict()
        await waitUntil("the hand-off ZIP's copy is removed") { !FileManager.default.fileExists(atPath: handSession.storageURL.path) }
        check("a file opened in another application, and one copied, survive the ZIP's copy being let go",
              opened.first?.fileText == "opened" && copied?.fileText == "copied")
    }

    /// A copy out that is still running holds its source.
    @MainActor private static func runningCopyChecks(in wc: MainWindowController, root: URL) async throws {
        let runner = ArchiveToolRecorder.shared
        let copyZIP = try SmokeFixtures.writeZip("copy.zip", in: root, [ZIPEntry("Box/one.txt", "one"), ZIPEntry("Box/sub/two.txt", "two")])
        let destination = root.appendingPathComponent("copied-out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        wc.tabs.toggleSplit()
        guard let other = wc.tabs.currentPage.inactive else { fail("a split pane is open") }
        let source = wc.browser
        other.navigate(to: destination)
        await listed(other, at: destination)
        source.navigate(to: copyZIP)
        await listed(source, at: copyZIP, names: ["Box"])
        let gate = WorkerGate()
        runner.beforeRun = { gate.arriveAndWait() }
        source.fileView.select(urls: [copyZIP.appendingPathComponent("Box")])
        source.copyToOtherPane(nil)
        await waitUntil("the copy reaches the archive tool") { gate.arrived }
        let task = source.lastTask
        source.navigate(to: root)
        await listed(source, at: root)
        evict()
        check("a copy still reading from a ZIP keeps its copy, though no pane shows it",
              session(copyZIP) != nil && ArchiveWorkspace.shared.retentionForTesting(copyZIP).leases > 0)
        runner.beforeRun = nil
        gate.release()
        await waitUntil("the copy finishes") { task?.snapshot.isTerminal == true }
        await drainMainQueue()
        evict()
        check("the copy arrives whole, and afterwards the ZIP's copy is let go",
              destination.appendingPathComponent("Box/sub/two.txt").fileText == "two" && session(copyZIP) == nil)
        wc.tabs.toggleSplit()
    }
}
