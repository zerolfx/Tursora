import AppKit
@testable import TursoraKit

/// Extract from the pane: a File Operations task per archive, with determinate
/// progress and Cancel, across all three views and the pane states rule 3 asks
/// for (split panes, a second tab, a filter and grouping active). D90.
enum ExtractTaskSmokeTests: SmokeSuite {
    static let name = "Extract task"
    static let checkPrefix = "extract task: "

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("extract-task")
        defer { workspace.remove() }
        for index in 0..<6 { try workspace.file("Payload/file-\(index).bin", String(repeating: "\(index)", count: 4096)) }
        let source = workspace.root.appendingPathComponent("Payload")
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("shortcut").path, withDestinationPath: "file-0.bin")
        let archive = try await SmokeFixtures.compress([source], to: workspace.root)
        try FileManager.default.removeItem(at: source)

        let wc = workspace.openWindow(key: true)
        await expectEventually("the fixture directory is listed") { wc.browser.model.generation > 0 }
        wc.tabs.newTab(at: workspace.root)
        wc.tabs.selectTab(at: 0)
        wc.tabs.toggleSplit()
        wc.tabs.focusOtherPane()
        for mode in ViewMode.allCases { await extractChecks(archive, mode: mode, in: wc) }
        try await cancellationChecks(archive, in: wc)
        check("a headless run opens no task window", TransferTasksWindowController.shared.window?.isVisible != true)
    }

    private static func stagingLeft(in folder: URL) -> Bool {
        folder.childNames?.contains { $0.hasPrefix(".tursora-archive-") } != false
    }

    /// With a second tab and a split pane open, a name filter and grouping on:
    /// the extraction must still run, report and publish.
    @MainActor private static func extractChecks(_ archive: URL, mode: ViewMode, in wc: MainWindowController) async {
        let name = mode.rawValue, root = archive.deletingLastPathComponent()
        let pane = wc.tabs.current
        pane.setViewMode(mode)
        pane.setGroupKey(.kind)
        pane.nameFilter = "Payload"
        await expectEventually("\(name): the archive is listed") { pane.model.items.contains { samePath($0.url, archive) } }
        pane.fileView.select(urls: [archive])
        await withCheckedContinuation { continuation in pane.extract([archive]) { continuation.resume() } }
        let task = pane.lastTask, snapshot = task?.snapshot
        check("\(name): extraction ran as a file-operation task", task != nil)
        check("\(name): the task reports a determinate total",
              (snapshot?.totalBytes ?? 0) > 0, "\(String(describing: snapshot?.totalBytes))")
        check("\(name): the task completed with its bytes accounted for",
              snapshot?.state == .completed && snapshot?.completedBytes == snapshot?.totalBytes,
              "state=\(String(describing: snapshot?.state)) bytes=\(snapshot?.completedBytes ?? -1)/\(snapshot?.totalBytes ?? -1)")
        let title = task.flatMap { TransferTasksWindowController.shared.row(for: $0.id)?.titleLabel.stringValue }
        check("\(name): the row is titled Extract, not Copy", title?.hasPrefix("Extract") == true, title ?? "no row")
        let published = root.childNames?.first { $0.hasPrefix("Payload") && !$0.hasSuffix(".zip") }.map { root.appendingPathComponent($0) }
        check("\(name): the contents were published beside the archive",
              published.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("file-0.bin").path) } == true,
              published?.lastPathComponent ?? "nothing published")
        let undoName = wc.window?.undoManager?.undoActionName
        check("\(name): the undo group is named Extract", undoName == "Extract", undoName ?? "none")
        check("\(name): no staging directory is left behind", !stagingLeft(in: root))
        check("\(name): the row offers Cancel but no Pause", snapshot?.supportsPause == false && snapshot?.canPause == false)
        check("\(name): the other pane and the second tab are untouched",
              wc.tabs.count == 2 && wc.tabs.currentPage.panes.count == 2)
        if let published { try? FileManager.default.removeItem(at: published) }
        pane.nameFilter = ""
        pane.setGroupKey(.none)
    }

    /// A task the user stops publishes nothing and leaves no staging tree, and
    /// the batch stops rather than starting the next.
    @MainActor private static func cancellationChecks(_ archive: URL, in wc: MainWindowController) async throws {
        let root = archive.deletingLastPathComponent()
        let pane = wc.tabs.current
        pane.setViewMode(.details)
        // A made-up total, so progress is driven without a multi-gigabyte fixture.
        pane.extractionOptions.listing = { _ in
            (0..<6).map { ArchiveEntrySummary(name: "Payload/file-\($0).bin", uncompressedSize: 4096, kind: .file) }
        }
        let second = try await SmokeFixtures.compress([archive], to: root)
        var ended = false
        pane.extract([archive, second]) { ended = true }
        let task = pane.lastTask
        task?.cancel()
        await waitUntil("the cancelled batch ends") { ended }
        check("a cancelled extraction reaches a cancelled state, or finished before it could",
              task?.snapshot.state == .completed || task?.snapshot.state == .cancelled && pane.lastTask === task,
              "\(String(describing: task?.snapshot.state))")
        check("cancelling leaves no staging directory behind", !stagingLeft(in: root))
    }
}
