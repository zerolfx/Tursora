import AppKit
import Darwin
@testable import TursoraKit

/// Compress as a File Operations task: progress, cancellation in every phase,
/// input it may not delete, and the pane that started it.
enum CompressionTaskSmokeTests: SmokeSuite {
    static let name = "Compression task"
    static let checkPrefix = "compression task: "

    @MainActor static func run() async throws {
        let workspace = try SmokeWorkspace("compression-task")
        defer { workspace.remove() }
        progressChecks(workspace.root)
        try await stagingChecks(workspace.root)
        try await volumeAndProtectionChecks(workspace.root)
        try await cancellationChecks(workspace.root)
        try await sharedCancellationChecks(workspace.root)
        try await browserChecks(workspace)
    }

    private static func progressChecks(_ root: URL) {
        let task = TransferTask(sources: [root], destination: root, kind: .compress)
        task.setTotal(100)
        task.setCompleted(80)
        task.setPhase(.running, detail: "Preparing files…")
        check("compression never offers Pause", !task.snapshot.supportsPause && !task.snapshot.canPause)
        task.resetProgress()
        check("the ZIP phase cannot reuse the staging byte percentage or speed",
              task.snapshot.totalBytes == nil && task.snapshot.completedBytes == 0 && task.snapshot.bytesPerSecond == nil)
    }

    private static func paths(_ urls: [URL]) -> [String] { urls.map { $0.standardizedFileURL.path } }

    @MainActor private static func browserState(_ pane: BrowserViewController, source: URL) -> String {
        let snapshot = pane.lastTask?.snapshot
        return "expected=\(source.standardizedFileURL.path) generation=\(pane.model.generation) mode=\(pane.viewMode) "
            + "location=\(pane.currentURL?.absoluteString ?? "nil") model=\(pane.model.url?.absoluteString ?? "nil") "
            + "listingError=\(pane.hasListingError) rows=\(paths(pane.model.items.map(\.url))) "
            + "selected=\(paths(pane.selectedURLs)) task=\(String(describing: snapshot?.state)) "
            + "failures=\(snapshot?.failures.map { $0.error.localizedDescription } ?? [])"
    }

    @MainActor private static func compress(_ source: URL, to destination: URL, task: TransferTask,
                                            options: ArchiveCompressionOptions) async -> Result<URL, Error> {
        await withCheckedContinuation { continuation in
            FileOperations.compress(urls: [source], to: destination, task: task, options: options) {
                continuation.resume(returning: $0)
            }
        }
    }

    private final class StagingSamples {
        private let lock = NSLock()
        private var stored: [(Int64, Int64?)] = []
        func record(_ task: TransferTask) {
            let snapshot = task.snapshot
            lock.lock(); stored.append((snapshot.completedBytes, snapshot.totalBytes)); lock.unlock()
        }
        var values: [(Int64, Int64?)] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    @MainActor private static func stagingChecks(_ root: URL) async throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("Locked.txt")
        let bytes = Data(repeating: 71, count: 24 * 1024)
        try bytes.write(to: source)
        try require("the locked input fixture is prepared", chflags(source.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(source.path, 0) }
        let destination = root.appendingPathComponent("measured")
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let task = TransferTask(sources: [source], destination: destination, kind: .compress)
        let samples = StagingSamples()
        var options = ArchiveCompressionOptions()
        options.staging.blockSize = 4096
        options.checkpoint = { phase, task in if phase == .staging { samples.record(task) } }
        let output = try await compress(source, to: destination, task: task, options: options).get()
        let measured = samples.values.filter { $0.1 != nil }
        try require("staging reports the complete uncompressed input total",
                    !measured.isEmpty && measured.allSatisfy { $0.1 == Int64(bytes.count) }
                    && measured.last?.0 == Int64(bytes.count))
        try require("staging reports intermediate copied blocks without exceeding the total",
                    measured.contains { $0.0 > 0 && $0.0 < Int64(bytes.count) }
                    && measured.allSatisfy { $0.0 <= ($0.1 ?? 0) })
        try require("locked input staging is removed after success", fm.contentsOfDirectory(atPath: destination.path) == [output.lastPathComponent])
        try require("the original's lock and bytes remain unchanged",
                    (fm.attributesOfItem(atPath: source.path)[.immutable] as? Bool) == true && Data(contentsOf: source) == bytes)
        let extracted = try await ArchiveFixtures.extract(output, to: destination).get()
        try require("the completed ZIP contains the exact input bytes", Data(contentsOf: extracted) == bytes)
    }

    /// The staged input keeps "everyone deny delete" from a folder such as
    /// Documents, and FAT or exFAT refuse the exclusive rename that publishes.
    @MainActor private static func volumeAndProtectionChecks(_ root: URL) async throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("Protected"), destination = root.appendingPathComponent("protected-output")
        let nested = source.appendingPathComponent("nested.txt")
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        try Data("protected bytes".utf8).write(to: nested)
        defer { [source, destination].forEach(SmokeFixtures.unprotect) }
        for item in [source, nested] { try SmokeFixtures.protect(item) }
        func compress() async -> (Result<URL, Error>, [String]) {
            let task = TransferTask(sources: [source], destination: destination, kind: .compress)
            let result = await self.compress(source, to: destination, task: task, options: ArchiveCompressionOptions())
            return (result, destination.childNames ?? [])
        }
        let (first, afterFirst) = await compress()
        try require("a folder that denies deletion is compressed", (try? first.get())?.lastPathComponent == "Protected.zip", "\(first)")
        try require("its protected staging copy is removed after success", afterFirst == ["Protected.zip"], "\(afterFirst)")

        let native = ExclusiveRename.native
        defer { ExclusiveRename.native = native }
        ExclusiveRename.native = { _, _ in errno = ENOTSUP; return -1 }
        let (second, afterSecond) = await compress()
        try require("Compress publishes without RENAME_EXCL and still keeps the existing ZIP",
                    (try? second.get())?.lastPathComponent == "Protected 2.zip" && afterSecond == ["Protected 2.zip", "Protected.zip"],
                    "\(second) \(afterSecond)")
    }

    @MainActor private static func cancellationChecks(_ root: URL) async throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("source.bin")
        let bytes = Data(repeating: 37, count: 64 * 1024)
        try bytes.write(to: source)
        for phase in [ArchiveCompressionOptions.Phase.staging, .compressing, .publishing] {
            let destination = root.appendingPathComponent("cancel-\(phase)")
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            let task = TransferTask(sources: [source], destination: destination, kind: .compress)
            var options = ArchiveCompressionOptions()
            options.staging.blockSize = 4096
            options.checkpoint = { point, task in
                if point == phase && (point != .staging || task.snapshot.completedBytes > 0) { task.cancel() }
            }
            let result = await compress(source, to: destination, task: task, options: options)
            try require("\(phase): cancellation is acknowledged", task.snapshot.state == .cancelled, "\(result)")
            try require("\(phase): cancellation leaves no ZIP or private staging tree", fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
        try require("cancellation in every phase preserves source bytes", Data(contentsOf: source) == bytes)

        // A real owned child ignores TERM. Cancellation must escalate, reap
        // it, then remove its staging directory before completing the task.
        let destination = root.appendingPathComponent("cancel-child")
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let pidFile = root.appendingPathComponent("compression.pid")
        let task = TransferTask(sources: [source], destination: destination, kind: .compress)
        var options = ArchiveCompressionOptions()
        options.tool = { _, _ in
            ("/bin/sh", ["-c", "trap '' TERM; echo $$ > \"$1\"; while :; do :; done", "compression-fixture", pidFile.path])
        }
        var result: Result<URL, Error>?
        FileOperations.compress(urls: [source], to: destination, task: task, options: options) { result = $0 }
        try await requireEventually("the owned compression child is running") { fm.fileExists(atPath: pidFile.path) }
        let pid = Int32(try String(contentsOf: pidFile).trimmingCharacters(in: .whitespacesAndNewlines))!
        task.cancel()
        try await requireEventually("a TERM-resistant child is cancelled and reaped") { result != nil }
        try require("the task reports cancellation after its child exits", task.snapshot.state == .cancelled)
        try require("the cancelled process is no longer alive", Darwin.kill(pid, 0) == -1 && errno == ESRCH)
        try require("child cancellation removes its private files", fm.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @MainActor private static func sharedCancellationChecks(_ root: URL) async throws {
        let archive = try SmokeFixtures.writeZip("shared.zip", in: root, [ZIPEntry("one.txt", "shared bytes")])
        let runner = GatedRunner(holdFirst: true)
        let workspace = ArchiveWorkspace(prefetchesFolders: false, runner: runner.run)
        defer { runner.release(); workspace.shutdownAll() }
        let session = try await workspace.prepared(archive)
        let member = archive.appendingPathComponent("one.txt")
        var ownerResult: Result<ArchiveMaterializationResult, Error>?
        var waiterResult: Result<ArchiveMaterializationResult, Error>?
        _ = workspace.materialize([member]) { ownerResult = $0 }
        try await requireEventually("the first subscriber owns the shared extraction") { runner.count == 1 }
        let waiter = workspace.materialize([member]) { waiterResult = $0 }
        try await requireEventually("the second subscriber waits on the same member") { session.materializer.activeRequestCountForTesting == 2 }
        waiter.cancel()
        try await requireEventually("a cancelled subscriber completes before the owner is released") { waiterResult != nil }
        var wasCancelled = false
        if case .failure(ArchiveError.cancelled)? = waiterResult { wasCancelled = true }
        try require("the cancelled subscriber receives no bytes", wasCancelled && ownerResult == nil)
        runner.release()
        try await requireEventually("the unaffected owner finishes") { ownerResult != nil }
        let owner = try ownerResult!.get()
        try require("one extraction serves the surviving subscriber", runner.count == 1 && owner.failures.isEmpty
                    && owner.urls.first?.fileText == "shared bytes")
        await withCheckedContinuation { continuation in workspace.shutdownAll { continuation.resume() } }
    }

    @MainActor private static func browserChecks(_ workspace: SmokeWorkspace) async throws {
        let fm = FileManager.default
        let folder = try workspace.folder("browser")
        let source = folder.appendingPathComponent("Payload.txt")
        try Data(repeating: 42, count: 32 * 1024).write(to: source)
        let wc = workspace.openWindow(at: folder, key: true)
        try await requireEventually("browser fixture is listed", detail: { browserState(wc.browser, source: source) }) {
            paths(wc.browser.model.items.map(\.url)).contains(source.standardizedFileURL.path)
        }
        wc.tabs.newTab(at: folder)
        wc.tabs.selectTab(at: 0)
        wc.tabs.toggleSplit()
        wc.tabs.focusOtherPane()
        let pane = wc.tabs.current
        for mode in ViewMode.allCases {
            pane.setViewMode(mode)
            pane.setGroupKey(.kind)
            pane.nameFilter = "Payload"
            try await requireEventually("\(mode): the selected source is visible", detail: { browserState(pane, source: source) }) {
                paths(pane.model.items.map(\.url)).contains(source.standardizedFileURL.path)
            }
            pane.fileView.select(urls: [source])
            try require("\(mode): the exact source is selected", paths(pane.selectedURLs) == paths([source]), browserState(pane, source: source))
            await withCheckedContinuation { continuation in pane.compress(pane.selectedURLs) { continuation.resume() } }
            let task = pane.lastTask
            try require("\(mode): compression completes as a task", task?.kind == .compress && task?.snapshot.state == .completed,
                        browserState(pane, source: source))
            try require("\(mode): the actual task row is titled Compress",
                        task.flatMap { TransferTasksWindowController.shared.row(for: $0.id)?.titleLabel.stringValue }?.hasPrefix("Compress") == true)
            try require("\(mode): the ZIP phase has no invented percent", task?.snapshot.totalBytes == nil && task?.snapshot.completedBytes == 0)
            let output = folder.appendingPathComponent("Payload.txt.zip")
            try require("\(mode): only the completed ZIP is published", fm.fileExists(atPath: output.path)
                        && !fm.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".tursora-archive-") })
            try require("\(mode): undo belongs to the originating window", wc.window?.undoManager?.undoActionName == "Compress")
            wc.window?.undoManager?.undo()
            try await requireEventually("\(mode): Undo removes the created ZIP") { !fm.fileExists(atPath: output.path) }
            wc.window?.undoManager?.redo()
            try await requireEventually("\(mode): Redo restores the created ZIP") { fm.fileExists(atPath: output.path) }
            try fm.removeItem(at: output)
            try require("\(mode): split panes and the second tab remain open", wc.tabs.count == 2 && wc.tabs.currentPage.panes.count == 2)
            pane.nameFilter = ""
            pane.setGroupKey(.none)
        }
        pane.compressionOptions.checkpoint = { phase, task in if phase == .compressing { task.cancel() } }
        await withCheckedContinuation { continuation in pane.compress([source]) { continuation.resume() } }
        try require("the browser's cancelled task publishes no archive", pane.lastTask?.snapshot.state == .cancelled
                    && !fm.fileExists(atPath: folder.appendingPathComponent("Payload.txt.zip").path))
        try require("headless compression never opens the task window", TransferTasksWindowController.shared.window?.isVisible != true)
    }
}
