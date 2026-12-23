import AppKit
import Darwin
@testable import TursoraKit

/// Deterministic transfer checks exercise the worker first, then the same
/// browser entry points used by both file views. All waits yield the main loop.
@MainActor
enum TransferSmokeTests: FileSuite {
    nonisolated static let name = "Transfers"
    nonisolated static let checkPrefix = "transfer: "

    static func run() async throws {
        let workspace = try SmokeWorkspace("transfer")
        defer {
            TransferTasksWindowController.shared.clearFinished(nil)
            workspace.remove()
        }
        let fixture = workspace.root
        await taskCenterLifecycle(in: fixture)
        taskWindow(in: fixture)
        try await pauseAndResume(in: fixture)
        try await cancellationAndFailure(in: fixture)
        try await readOnlyQuarantine(in: fixture)
        try await independentTasks(in: fixture)
        try await metadataAndLinks(in: fixture)
        try await lockedMetadata(in: fixture)
        try await readOnlyItems(in: fixture)
        try await protectedByACL(in: fixture)
        try await linkedDestination(in: fixture)
        try await volumeWithoutExclusiveRename(in: fixture)
        try await conflictsAndJournal(in: fixture)
        try await missingSourceFolder(in: fixture)
        try await boundaryCancellation(in: fixture)
        try await crossVolumeMoves(in: fixture)
        try await hardLinks(in: fixture)
        try await opaqueAtomicMoves(in: fixture)
        try await replayGuardBoundaries(in: fixture)
        try await editedCopies(in: fixture)
        try await editedOriginals(in: fixture)
        try await changedIdentityBoundaries(in: fixture)
        for mode: ViewMode in [.details, .icons] { try await browserPaths(mode: mode) }
        try await conflictControls()
        try await failedBrowserUndoRetainsRecovery()
        try await browserUndoKeepsAnEditedCopy()
        try await browserRedoKeepsAnEditedOriginal()
    }

    // MARK: - The worker

    private final class Running {
        let task: TransferTask
        var result: FileOperations.TransferResult?
        var callbackCount = 0
        init(_ task: TransferTask) { self.task = task }
    }

    private static func taskCenterLifecycle(in fixture: URL) async {
        let center = TransferTaskCenter()
        let first = TransferTask(sources: [fixture.appendingPathComponent("first")], destination: fixture, kind: .copy)
        let second = TransferTask(sources: [fixture.appendingPathComponent("second")], destination: fixture, kind: .copy)
        center.track(first)
        center.track(second)
        var callbacks = 0
        center.cancelAll { callbacks += 1 }
        check("cancel-all waits asynchronously for every selected task", callbacks == 0 && center.hasActiveTasks)
        var cancelled = FileOperations.TransferResult()
        cancelled.cancelled = true
        first.finished(cancelled)
        center.refresh()
        center.clearFinished()
        check("Clear Finished can remove one task while cancellation waits for another", center.tasks.map(\.id) == [second.id] && callbacks == 0)
        second.finished(cancelled)
        center.refresh()
        await waitUntil("cancel-all completes after a finished row was cleared") { callbacks == 1 }
        center.refresh()
        check("clearing an earlier finished row cannot strand lifecycle waiters", callbacks == 1 && !center.hasActiveTasks)
        var emptyCallbacks = 0
        center.cancelAll { emptyCallbacks += 1 }
        check("empty cancel-all defers application termination reply", emptyCallbacks == 0)
        await waitUntil("empty cancellation completes asynchronously") { emptyCallbacks == 1 }
    }

    private static func taskWindow(in fixture: URL) {
        let center = TransferTaskCenter()
        let controller = TransferTasksWindowController(center: center)
        defer { controller.close() }
        let waiting = TransferTask(sources: [fixture.appendingPathComponent("waiting")], destination: fixture, kind: .copy)
        controller.track(waiting)
        for index in 0..<8 {
            let historical = TransferTask(sources: [fixture.appendingPathComponent("history-\(index)")], destination: fixture, kind: .copy)
            historical.finished(FileOperations.TransferResult())
            controller.track(historical)
        }
        let failed = TransferTask(sources: [fixture.appendingPathComponent("quick-failure")], destination: fixture, kind: .copy)
        controller.track(failed)
        let presentationsBeforeFailure = controller.taskPresentationCount
        var failure = FileOperations.TransferResult()
        failure.failures = [.init(url: failed.sources[0], error: POSIXError(.EIO))]
        failed.finished(failure)
        center.refresh()
        check("a quick failure requests its task presentation before the delayed progress window", controller.taskPresentationCount == presentationsBeforeFailure + 1 && controller.lastPresentedTaskID == failed.id)
        check("newest task appears first in the actual rendered row order", controller.displayedTaskIDs.first == failed.id && controller.displayedTaskIDs.last == waiting.id)
        center.refresh()
        check("repeated refresh does not repeatedly present the same failure", controller.taskPresentationCount == presentationsBeforeFailure + 1)
        waiting.setPhase(.waitingForConflict, item: waiting.sources[0], detail: "Waiting for a conflict decision")
        controller.resolveConflict(for: waiting, conflict: .init(source: waiting.sources[0], destination: fixture.appendingPathComponent("existing"), kind: .copy, remaining: 1)) { _ in }
        check("an older task's conflict requests reveal despite newer completed rows", controller.taskPresentationCount == presentationsBeforeFailure + 2 && controller.lastPresentedTaskID == waiting.id && controller.row(for: waiting.id)?.hasPendingConflict == true)
        waiting.finished(FileOperations.TransferResult())
        center.refresh()
    }

    private static func start(_ sources: [URL], to destination: URL,
                                        kind: FileOperations.Kind = .copy,
                                        options: TransferOptions = TransferOptions(),
                                        task supplied: TransferTask? = nil,
                                        conflict: @escaping (FileOperations.Conflict) -> FileOperations.ConflictDecision = { _ in .init(resolution: .keepBoth) },
                                        asyncConflict: FileOperations.ConflictHandler? = nil) -> Running {
        let task = supplied ?? TransferTask(sources: sources, destination: destination, kind: kind)
        let running = Running(task)
        FileOperations.transfer(task, options: options, conflict: asyncConflict ?? { $1(conflict($0)) }) { result in
            check("transfer completion is delivered on the main thread", Thread.isMainThread)
            running.callbackCount += 1
            running.result = result
        }
        return running
    }

    private static func finished(_ running: Running) async -> FileOperations.TransferResult {
        await waitUntil("transfer completion", detail: { "state=\(running.task.snapshot.state), bytes=\(running.task.snapshot.completedBytes)" }) {
            running.result != nil
        }
        check("transfer finishes exactly once with a terminal snapshot", running.callbackCount == 1 && running.task.snapshot.isTerminal)
        for failure in running.result!.failures {
            print("   transfer diagnostic: \(failure.url.path): \(failure.error)")
        }
        return running.result!
    }

    /// Undoes a finished transfer. The result is what Redo replays.
    @discardableResult
    private static func undo(_ result: FileOperations.TransferResult, _ name: String) throws -> TransferJournal {
        guard let journal = result.journal else { fail(name) }
        return try journal.replay()
    }

    private static func pauseAndResume(in fixture: URL) async throws {
        let (source, destination) = try folders("pause", in: fixture)
        let bytes = payload()
        let file = source.appendingPathComponent("large.bin")
        try bytes.write(to: file)
        var options = slowOptions()
        options.blockSize = 32 * 1024
        let running = start([file], to: destination, options: options)
        await waitUntil("single-file transfer reaches an interior block") {
            running.task.snapshot.completedBytes >= 1024 * 1024 && !running.task.snapshot.isTerminal
        }
        let active = running.task.snapshot
        check("prepared transfer reports real byte total and current item", active.totalBytes == Int64(bytes.count) && active.completedBytes < Int64(bytes.count) && active.currentItem != nil)
        check("running transfer reports finite measured speed and remaining time", (active.bytesPerSecond ?? 0) > 0 && active.bytesPerSecond?.isFinite == true && (active.estimatedTimeRemaining ?? -1) >= 0 && active.estimatedTimeRemaining?.isFinite == true)
        running.task.pause()
        await waitUntil("worker acknowledges pause") { running.task.snapshot.state == .paused }
        // Allow an already-issued kernel write to reach its next checkpoint.
        try await Task.sleep(nanoseconds: 40_000_000)
        let pausedBytes = running.task.snapshot.completedBytes
        try await Task.sleep(nanoseconds: 160_000_000)
        check("pause stops bytes in the middle of one large file", running.task.snapshot.state == .paused && running.task.snapshot.completedBytes == pausedBytes && pausedBytes > 0 && pausedBytes < Int64(bytes.count))
        check("paused transfer does not publish its incomplete destination", !exists(destination.appendingPathComponent(file.lastPathComponent)))
        running.task.resume()
        let result = await finished(running)
        let output = destination.appendingPathComponent(file.lastPathComponent)
        check("resume preserves every byte and source content", try Data(contentsOf: output) == bytes && Data(contentsOf: file) == bytes)
        check("completed copy records only the published output", result.created == [output] && result.moved.isEmpty && result.failures.isEmpty && !result.cancelled)
        check("completed byte count equals the known total", running.task.snapshot.state == .completed && running.task.snapshot.completedBytes == Int64(bytes.count) && running.task.snapshot.totalBytes == Int64(bytes.count))
        running.task.pause(); running.task.resume(); running.task.cancel()
        check("late controls cannot change a completed task", running.task.snapshot.state == .completed)
    }

    private static func cancellationAndFailure(in fixture: URL) async throws {
        let bytes = payload()
        for replacing in [false, true] {
            let (source, destination) = try folders(replacing ? "cancel-replace" : "cancel", in: fixture)
            let file = source.appendingPathComponent("large.bin")
            let output = destination.appendingPathComponent("large.bin")
            try bytes.write(to: file)
            if replacing { try Data("original target".utf8).write(to: output) }
            let before = try visibleNames(destination)
            let running = start([file], to: destination, options: slowOptions(), conflict: { _ in .init(resolution: .replace) })
            await waitUntil("cancel transfer reaches interior bytes") { running.task.snapshot.completedBytes >= 64 * 1024 }
            running.task.cancel()
            let result = await finished(running)
            check("mid-file cancellation reports no successful mutation (replace=\(replacing))", result.cancelled && result.created.isEmpty && result.moved.isEmpty && running.task.snapshot.state == .cancelled)
            check("mid-file cancellation preserves source and previous destination (replace=\(replacing))", try Data(contentsOf: file) == bytes && (replacing ? String(contentsOf: output) == "original target" : !exists(output)))
            check("mid-file cancellation removes private partial files (replace=\(replacing))", try visibleNames(destination) == before)
        }

        let (source, destination) = try folders("failure", in: fixture)
        let file = source.appendingPathComponent("large.bin")
        let output = destination.appendingPathComponent("large.bin")
        try bytes.write(to: file)
        try Data("original target".utf8).write(to: output)
        let before = try visibleNames(destination)
        var options = slowOptions()
        options.checkpoint = { point, _, count in
            if point == .chunk && count >= 64 * 1024 { throw POSIXError(.EIO) }
        }
        let running = start([file], to: destination, options: options, conflict: { _ in .init(resolution: .replace) })
        let result = await finished(running)
        check("injected block failure has failed status and no success items", result.failures.count == 1 && !result.cancelled && result.created.isEmpty && result.moved.isEmpty && running.task.snapshot.state == .failed)
        check("injected block failure preserves both original files", try Data(contentsOf: file) == bytes && String(contentsOf: output) == "original target")
        check("injected block failure leaves no staged partial output", try visibleNames(destination) == before)
    }

    /// Restoring a download's quarantine record needs write permission on the
    /// copy, which a read-only item's copied mode has already taken away.
    private static func readOnlyQuarantine(in fixture: URL) async throws {
        let fm = FileManager.default
        let (source, destination) = try folders("read-only-quarantine", in: fixture)
        defer { _ = try? runChmod("-R", "u+w", source.path, destination.path) }
        let folder = source.appendingPathComponent("folder"), locked = folder.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("file.txt"), nested = locked.appendingPathComponent("nested.txt")
        for url in [file, nested] { try Data("read only".utf8).write(to: url) }
        for (url, mode) in [(file, 0o444), (nested, 0o444), (locked, 0o555)] {
            try setAttribute("com.apple.quarantine", data: quarantine, at: url)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let result = await finished(start([file, folder], to: destination))
        let copies = ["file.txt", "folder/locked/nested.txt", "folder/locked"].map { destination.appendingPathComponent($0) }
        check("a quarantined read-only file or folder is copied, with its mode and quarantine",
              result.failures.isEmpty && result.created.count == 2 && copies.map(mode) == [0o444, 0o444, 0o555]
              && copies.allSatisfy { attribute("com.apple.quarantine", at: $0) == quarantine },
              "\(copies.map(mode)) \(result.failures.map { $0.error.localizedDescription })")
    }

    private static func independentTasks(in fixture: URL) async throws {
        let (source, firstDestination) = try folders("parallel", in: fixture)
        let secondDestination = source.deletingLastPathComponent().appendingPathComponent("second-destination")
        try FileManager.default.createDirectory(at: secondDestination, withIntermediateDirectories: false)
        let file = source.appendingPathComponent("large.bin")
        let bytes = payload()
        try bytes.write(to: file)
        let first = start([file], to: firstDestination, options: slowOptions())
        let second = start([file], to: secondDestination, options: slowOptions())
        await waitUntil("both tasks transfer independently") { first.task.snapshot.completedBytes > 0 && second.task.snapshot.completedBytes > 0 }
        first.task.pause()
        await waitUntil("first parallel task pauses") { first.task.snapshot.state == .paused }
        try await Task.sleep(nanoseconds: 40_000_000)
        let pausedBytes = first.task.snapshot.completedBytes
        let secondResult = await finished(second)
        check("a paused task does not block another task", secondResult.created.count == 1 && first.task.snapshot.state == .paused && first.task.snapshot.completedBytes == pausedBytes)
        first.task.cancel()
        let firstResult = await finished(first)
        check("cancelling one task cannot cancel another", firstResult.cancelled && second.task.snapshot.state == .completed && (try? Data(contentsOf: secondDestination.appendingPathComponent("large.bin"))) == bytes)
        check("parallel task cancellation removes only its own partial file", try visibleNames(firstDestination).isEmpty && exists(secondDestination.appendingPathComponent("large.bin")))
    }

    private static func metadataAndLinks(in fixture: URL) async throws {
        let fm = FileManager.default
        let (source, destination) = try folders("metadata", in: fixture)
        let folder = source.appendingPathComponent("Project.app")
        let contents = folder.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let file = contents.appendingPathComponent("payload.txt")
        try Data("metadata and package payload".utf8).write(to: file)
        let modified = Date(timeIntervalSince1970: 1_650_000_000)
        try fm.setAttributes([.posixPermissions: 0o751, .modificationDate: modified], ofItemAtPath: file.path)
        try fm.setAttributes([.posixPermissions: 0o750, .modificationDate: modified], ofItemAtPath: contents.path)
        let listed = try runChmod("+a", "everyone allow read,readattr,readextattr,readsecurity", file.path)
        let sourceACL = accessControlList(at: file)
        check("metadata fixture has an explicit extended ACL", listed && sourceACL?.contains("allow") == true)
        try FileInfo.setComment("copied comment", for: file)
        let resource = Data("transfer-resource-fork".utf8)
        try setAttribute("com.apple.ResourceFork", data: resource, at: file)
        try setAttribute("com.apple.quarantine", data: quarantine, at: file)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        try fm.createSymbolicLink(atPath: contents.appendingPathComponent("relative").path, withDestinationPath: "payload.txt")
        try fm.createSymbolicLink(atPath: contents.appendingPathComponent("dangling").path, withDestinationPath: "missing-target")
        let outside = source.appendingPathComponent("outside.txt")
        try Data("outside must not be traversed".utf8).write(to: outside)
        try fm.createSymbolicLink(atPath: contents.appendingPathComponent("outside-link").path, withDestinationPath: outside.path)
        let result = await finished(start([folder], to: destination))
        let copied = destination.appendingPathComponent("Project.app/Contents/payload.txt")
        check("directory and package contents transfer as one published item", result.created.map(\.standardizedFileURL.path) == [destination.appendingPathComponent("Project.app").standardizedFileURL.path] && result.failures.isEmpty && text(copied) == "metadata and package payload", "created=\(result.created), failures=\(result.failures.map { $0.error.localizedDescription })")
        let copiedDate = try fm.attributesOfItem(atPath: copied.path)[.modificationDate] as? Date
        check("copy preserves executable permissions and modification time", mode(copied) == 0o751 && abs(copiedDate?.timeIntervalSince(modified) ?? .infinity) < 0.01)
        check("copy preserves the explicit extended ACL", accessControlList(at: copied) == sourceACL)
        let copiedComment = FileInfo.comment(for: copied)
        let copiedResource = attribute("com.apple.ResourceFork", at: copied)
        let copiedQuarantine = attribute("com.apple.quarantine", at: copied)
        check("copy preserves Finder comments", copiedComment == "copied comment", "actual=\(copiedComment.debugDescription)")
        check("copy preserves resource fork bytes", copiedResource == resource, "actual=\(String(describing: copiedResource?.base64EncodedString())), expected=\(resource.base64EncodedString())")
        check("copy preserves quarantine provenance and flags", copiedQuarantine == quarantine, "actual=\(String(describing: copiedQuarantine.flatMap { String(data: $0, encoding: .utf8) })), expected=\(String(data: quarantine, encoding: .utf8)!)")
        let copiedContents = copied.deletingLastPathComponent()
        check("copy preserves directory permissions", mode(copiedContents) == 0o750)
        check("copy preserves relative and dangling symlink text", try fm.destinationOfSymbolicLink(atPath: copiedContents.appendingPathComponent("relative").path) == "payload.txt" && fm.destinationOfSymbolicLink(atPath: copiedContents.appendingPathComponent("dangling").path) == "missing-target")
        check("copy does not dereference an external symlink", try fm.destinationOfSymbolicLink(atPath: copiedContents.appendingPathComponent("outside-link").path) == outside.path && String(contentsOf: outside) == "outside must not be traversed")

        let dangling = source.appendingPathComponent("dangling-root")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "missing-root")
        let danglingResult = await finished(start([dangling], to: destination))
        check("standalone dangling symlinks are copyable items", danglingResult.created.count == 1 && (try? fm.destinationOfSymbolicLink(atPath: destination.appendingPathComponent("dangling-root").path)) == "missing-root")
        let duplicate = await finished(start([dangling], to: destination))
        check("dangling destination symlink participates in Keep Both conflicts", duplicate.created.map(\.lastPathComponent) == ["dangling-root 2"] && (try? fm.destinationOfSymbolicLink(atPath: destination.appendingPathComponent("dangling-root").path)) == "missing-root")
    }

    private static func lockedMetadata(in fixture: URL) async throws {
        let (source, destination) = try folders("locked-metadata", in: fixture)
        let file = source.appendingPathComponent("locked.txt"), output = destination.appendingPathComponent("locked.txt")
        try Data("locked source contents".utf8).write(to: file)
        try FileInfo.setLocked(true, file)
        defer {
            try? FileInfo.setLocked(false, file)
            try? FileInfo.setLocked(false, output)
        }
        let result = await finished(start([file], to: destination))
        let sourceIntact = result.created.map(\.path) == [output.path] && result.failures.isEmpty && FileInfo.isLocked(file) && text(file) == "locked source contents"
        let copyIntact = FileInfo.isLocked(output) && text(output) == "locked source contents"
        var undoWorked = false
        var redoWorked = false
        if let journal = result.journal {
            let redo = try journal.replay()
            undoWorked = !exists(output) && FileInfo.isLocked(file)
            _ = try redo.replay()
            redoWorked = FileInfo.isLocked(output) && text(output) == "locked source contents"
        }
        // `check` exits the process on failure, so release fixture flags first.
        try? FileInfo.setLocked(false, file)
        try? FileInfo.setLocked(false, output)
        check("a locked source can be copied without unlocking or modifying it", sourceIntact)
        check("copy preserves the locked flag and complete destination contents", copyIntact)
        check("undo handles a completed locked copy without changing its source", undoWorked)
        check("redo restores the completed copy with its locked flag", redoWorked)
    }

    /// A folder without the owner write bit cannot change its parent, and an
    /// item without it accepts no quarantine record.
    private static func readOnlyItems(in fixture: URL) async throws {
        let (source, destination) = try folders("read-only", in: fixture)
        let folder = source.appendingPathComponent("Folder"), file = source.appendingPathComponent("file.txt")
        let copiedFolder = destination.appendingPathComponent("Folder"), copiedFile = destination.appendingPathComponent("file.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("inside".utf8).write(to: folder.appendingPathComponent("inside.txt"))
        try Data("read-only bytes".utf8).write(to: file)
        for item in [folder, file] { try setAttribute("com.apple.quarantine", data: quarantine, at: item) }
        func unlock() { for item in [folder, copiedFolder, file, copiedFile] { _ = chmod(item.path, 0o755) } }
        defer { unlock() }
        guard chmod(folder.path, 0o555) == 0, chmod(file.path, 0o444) == 0 else { throw POSIXError(.EIO) }
        func arrived() -> Bool {
            mode(copiedFolder) == 0o555 && mode(copiedFile) == 0o444
                && text(copiedFolder.appendingPathComponent("inside.txt")) == "inside"
                && text(copiedFile) == "read-only bytes"
        }
        let result = await finished(start([folder, file], to: destination))
        let published = result.created.count == 2 && result.failures.isEmpty && arrived()
        let quarantined = [copiedFolder, copiedFile].allSatisfy { attribute("com.apple.quarantine", at: $0) == quarantine }
        var undone = false, redone = false
        if let journal = result.journal {
            let redo = try journal.replay()
            undone = published && !exists(copiedFolder) && !exists(copiedFile)
            _ = try redo.replay()
            redone = arrived()
        }
        let sourceKept = mode(folder) == 0o555 && mode(file) == 0o444
        unlock()   // `check` exits on failure and would leave an undeletable fixture.
        check("read-only items are copied with their exact permissions", published)
        check("read-only copies keep the exact quarantine record", quarantined)
        check("Undo removes read-only copies", undone)
        check("Redo restores read-only copies with their exact permissions", redone)
        check("copying read-only items leaves the originals read-only", sourceKept)
    }

    /// macOS puts "everyone deny delete" on Documents, Downloads and the other
    /// home folders, so their copies carry it too.
    private static func protectedByACL(in fixture: URL) async throws {
        let (source, destination) = try folders("deny-delete", in: fixture)
        let folder = source.appendingPathComponent("Folder"), nested = folder.appendingPathComponent("nested.txt")
        let file = source.appendingPathComponent("file.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("nested".utf8).write(to: nested)
        try Data("protected".utf8).write(to: file)
        func unlock() { _ = try? runChmod("-R", "-N", source.path, destination.path) }
        defer { unlock() }
        try runChmod("+a", "group:everyone deny delete", folder.path, nested.path, file.path)
        let list = accessControlList(at: folder)
        let copies = ["Folder", "Folder/nested.txt", "file.txt"].map { destination.appendingPathComponent($0) }
        func arrived() -> Bool { copies.allSatisfy { accessControlList(at: $0) == list } }
        let result = await finished(start([folder, file], to: destination))
        let published = result.created.count == 2 && result.failures.isEmpty && arrived()
        var undone = false, redone = false
        if let journal = result.journal {
            let redo = try journal.replay()
            undone = published && !exists(copies[0]) && !exists(copies[2])
            _ = try redo.replay()
            redone = arrived()
        }

        // A copy that is given up after staging must not strand protected
        // private files, whose only trace would be a second failure.
        let abandoned = source.deletingLastPathComponent().appendingPathComponent("abandoned")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        var storage: URL?
        var options = TransferOptions()
        let lookup = options.replacementDirectory
        options.replacementDirectory = { let found = try lookup($0); storage = found; return found }
        options.checkpoint = { point, _, _ in if point == .beforePublish { throw POSIXError(.EIO) } }
        let failed = await finished(start([folder], to: abandoned, options: options))
        let leftover = storage.map(exists) ?? true
        if leftover, let storage {
            _ = try? runChmod("-R", "-N", storage.path)
            try? FileManager.default.removeItem(at: storage)
        }
        // A link has a list of its own. It dangles because copyfile leaves the
        // list of one that leads somewhere behind.
        let link = source.appendingPathComponent("link"), copiedLink = destination.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        try runChmod("-h", "+a", "group:everyone deny delete", link.path)
        let linked = await finished(start([link], to: destination))
        let linkArrived = linked.failures.isEmpty && list != nil && accessControlList(at: link) == list && accessControlList(at: copiedLink) == list
            && (try? FileManager.default.destinationOfSymbolicLink(atPath: copiedLink.path)) == "nowhere"
        let linkDetail = "\(linked.failures.map { $0.error.localizedDescription }) \(accessControlList(at: link) ?? "none") \(accessControlList(at: copiedLink) ?? "none")"
        let linkUndone = linked.journal.flatMap { try? $0.replay() } != nil && !exists(copiedLink)
        for item in [link, copiedLink] { try? FileOperations.clearAccessControlList(item) }
        let sourceKept = [folder, nested, file].allSatisfy { accessControlList(at: $0) == list }
        unlock()
        check("deny-delete fixture has an explicit ACL", list?.contains("deny") == true)
        check("items that deny deletion are copied with their ACL", published)
        check("Undo removes copies that deny deletion", undone)
        check("Redo restores copies that deny deletion with their ACL", redone)
        check("an abandoned copy of protected items leaves no private files", failed.failures.count == 1 && failed.created.isEmpty && !leftover)
        check("a link that denies deletion is copied with its list, and Undo removes it", linkArrived && linkUndone, linkDetail)
        check("copying protected items leaves the originals protected", sourceKept)
    }

    private static func linkedDestination(in fixture: URL) async throws {
        // A second writable volume is not guaranteed, so assert the question the
        // engine asks: storage on the volume of the linked folder, not the link.
        let (source, destination) = try folders("linked-destination", in: fixture)
        let file = source.appendingPathComponent("file.txt")
        try Data("through a link".utf8).write(to: file)
        let link = destination.deletingLastPathComponent().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
        var requested: [URL] = []
        var options = TransferOptions()
        let lookup = options.replacementDirectory
        options.replacementDirectory = { requested.append($0); return try lookup($0) }
        let result = await finished(start([file], to: link, options: options))
        check("a copy into a linked folder stages on the linked folder's volume",
              !requested.isEmpty && requested.allSatisfy { $0.path == destination.resolvingSymlinksInPath().path }, "\(requested.map(\.path))")
        check("a copy into a linked folder keeps the path the user sees",
              result.created == [link.appendingPathComponent("file.txt")] && text(destination.appendingPathComponent("file.txt")) == "through a link")
    }

    /// FAT and exFAT reject RENAME_EXCL, and renumber an empty file whenever its
    /// folder entry moves. Both are injected here; no volume is mounted.
    private static func volumeWithoutExclusiveRename(in fixture: URL) async throws {
        let native = ExclusiveRename.native
        defer { ExclusiveRename.native = native }
        var refusals = 0
        ExclusiveRename.native = { _, _ in refusals += 1; errno = ENOTSUP; return -1 }
        for kind: FileOperations.Kind in [.copy, .move] {
            let (source, destination) = try folders("no-exclusive-rename-\(kind)", in: fixture)
            let folder = source.appendingPathComponent("Folder"), file = source.appendingPathComponent("file.txt")
            let output = destination.appendingPathComponent("file.txt"), outputFolder = destination.appendingPathComponent("Folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("inside".utf8).write(to: folder.appendingPathComponent("inside.txt"))
            try Data("incoming".utf8).write(to: file)
            try Data("replaced".utf8).write(to: output)
            let result = await finished(start([folder, file], to: destination, kind: kind, conflict: { _ in .init(resolution: .replace) }))
            func arrived() -> Bool {
                text(output) == "incoming" && text(outputFolder.appendingPathComponent("inside.txt")) == "inside"
                    && exists(file) == (kind == .copy) && exists(folder) == (kind == .copy)
            }
            check("\(kind) works without RENAME_EXCL, Replace included", result.failures.isEmpty && arrived())
            guard let journal = result.journal else { fail("\(kind) without RENAME_EXCL supplies an undo journal") }
            let redo = try journal.replay()
            check("\(kind) Undo works without RENAME_EXCL", text(output) == "replaced" && !exists(outputFolder) && exists(file) && exists(folder))
            _ = try redo.replay()
            check("\(kind) Redo works without RENAME_EXCL", arrived())
        }
        check("the injected volume refused every exclusive rename", refusals > 0)

        ExclusiveRename.native = { from, to in
            var info = stat()
            guard lstat(from, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 else { return native(from, to) }
            guard copyfile(from, to, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL)) == 0 else { return -1 }
            return unlink(from)
        }
        for kind: FileOperations.Kind in [.copy, .move] {
            let (source, destination) = try folders("renumbered-empty-file-\(kind)", in: fixture)
            let file = source.appendingPathComponent("empty"), output = destination.appendingPathComponent("empty")
            try Data().write(to: file)
            let result = await finished(start([file], to: destination, kind: kind))
            guard let journal = result.journal else { fail("\(kind) of an empty file supplies an undo journal") }
            var undone = false, redone = false
            if let redo = try? journal.replay() {
                undone = !exists(output) && exists(file)
                redone = (try? redo.replay()) != nil && exists(output)
            }
            check("\(kind) Undo recognises an empty file the volume renumbered", undone)
            check("\(kind) Redo recognises an empty file the volume renumbered", redone)
        }
    }

    private static func missingSourceFolder(in fixture: URL) async throws {
        let (source, destination) = try folders("missing-source-folder", in: fixture)
        let first = source.appendingPathComponent("a/1.txt"), second = source.appendingPathComponent("b/2.txt")
        for file in [first, second] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
            try Data(file.lastPathComponent.utf8).write(to: file)
        }
        try FileManager.default.removeItem(at: second.deletingLastPathComponent())
        let running = start([first, second], to: destination)
        let result = await finished(running)
        let output = destination.appendingPathComponent("1.txt")
        check("a vanished source folder fails only its own items", result.created == [output] && running.task.snapshot.state == .partial,
              "created=\(result.created.map(\.path)), state=\(running.task.snapshot.state)")
        check("the failure names the missing item, not the destination", result.failures.map(\.url) == [second],
              "\(result.failures.map(\.url.path))")
        try undo(result, "a batch with a vanished source folder supplies an undo journal")
        check("the item that was copied can still be undone", !exists(output) && exists(first))
    }

    private static func conflictsAndJournal(in fixture: URL) async throws {
        let fm = FileManager.default
        let (source, destination) = try folders("conflicts", in: fixture)
        let sources = ["one.txt", "two.txt"].map { source.appendingPathComponent($0) }
        for file in sources {
            try Data(("new " + file.lastPathComponent).utf8).write(to: file)
            try Data(("old " + file.lastPathComponent).utf8).write(to: destination.appendingPathComponent(file.lastPathComponent))
        }
        var decisions = 0
        let result = await finished(start(sources, to: destination, conflict: { conflict in
            decisions += 1
            check("conflict callbacks run on main with accurate remaining count", Thread.isMainThread && conflict.remaining == 2)
            return .init(resolution: .replace, applyToAll: true)
        }))
        check("Replace Apply to all prompts once and publishes both sources", decisions == 1 && result.created.count == 2 && result.failures.isEmpty && sources.allSatisfy { text(destination.appendingPathComponent($0.lastPathComponent)) == "new " + $0.lastPathComponent })
        let redo = try undo(result, "completed replacements supply an undo journal")
        check("replacement journal undo restores the exact original targets", sources.allSatisfy { text(destination.appendingPathComponent($0.lastPathComponent)) == "old " + $0.lastPathComponent })
        _ = try redo.replay()
        check("replacement journal redo restores both completed copies", sources.allSatisfy { text(destination.appendingPathComponent($0.lastPathComponent)) == "new " + $0.lastPathComponent })

        decisions = 0
        let skipped = await finished(start(sources, to: destination, conflict: { _ in decisions += 1; return .init(resolution: .skip, applyToAll: true) }))
        check("Skip Apply to all records no mutation or failure", decisions == 1 && skipped.created.isEmpty && skipped.moved.isEmpty && skipped.failures.isEmpty && !skipped.cancelled)

        let mergeSource = source.appendingPathComponent("Folder")
        let mergeDestination = destination.appendingPathComponent("Folder")
        try fm.createDirectory(at: mergeSource, withIntermediateDirectories: true)
        try fm.createDirectory(at: mergeDestination, withIntermediateDirectories: true)
        try Data("new child".utf8).write(to: mergeSource.appendingPathComponent("new.txt"))
        try Data("incoming conflict".utf8).write(to: mergeSource.appendingPathComponent("conflict.txt"))
        try Data("old child".utf8).write(to: mergeDestination.appendingPathComponent("old.txt"))
        try Data("existing conflict".utf8).write(to: mergeDestination.appendingPathComponent("conflict.txt"))
        let merged = await finished(start([mergeSource], to: destination, kind: .move, conflict: { conflict in
            .init(resolution: conflict.bothFolders ? .merge : .replace)
        }))
        check("move merge preserves preexisting sibling contents", text(mergeDestination.appendingPathComponent("old.txt")) == "old child" && text(mergeDestination.appendingPathComponent("new.txt")) == "new child" && text(mergeDestination.appendingPathComponent("conflict.txt")) == "incoming conflict")
        check("move merge success does not claim the preexisting destination folder", !merged.moved.contains { $0.to == mergeDestination } && merged.failures.isEmpty)
        let redoMerge = try undo(merged, "completed merge supplies an undo journal")
        check("move merge undo restores source children and destination conflicts", text(mergeSource.appendingPathComponent("new.txt")) == "new child" && text(mergeSource.appendingPathComponent("conflict.txt")) == "incoming conflict" && text(mergeDestination.appendingPathComponent("conflict.txt")) == "existing conflict")
        check("move merge undo leaves unrelated destination children in place", text(mergeDestination.appendingPathComponent("old.txt")) == "old child" && !exists(mergeSource.appendingPathComponent("old.txt")) && !exists(mergeDestination.appendingPathComponent("new.txt")))
        _ = try redoMerge.replay()
        check("move merge redo reapplies completed child mutations", text(mergeDestination.appendingPathComponent("new.txt")) == "new child" && text(mergeDestination.appendingPathComponent("old.txt")) == "old child")

        let (partialSource, partialDestination) = try folders("partial", in: fixture)
        let first = partialSource.appendingPathComponent("first.txt"), last = partialSource.appendingPathComponent("last.bin")
        try Data("successful item".utf8).write(to: first)
        try payload().write(to: last)
        var options = slowOptions()
        options.checkpoint = { point, url, count in
            if point == .chunk && url.lastPathComponent == last.lastPathComponent && count >= 64 * 1024 { throw POSIXError(.EIO) }
        }
        let partialRun = start([first, last], to: partialDestination, options: options)
        let partial = await finished(partialRun)
        check("partial failure distinguishes committed items from a failed partial", partialRun.task.snapshot.state == .partial && partial.created == [partialDestination.appendingPathComponent("first.txt")] && partial.failures.count == 1 && !exists(partialDestination.appendingPathComponent("last.bin")))
        try undo(partial, "partially successful task supplies an undo journal")
        check("partial failure undo includes only the completed item", !exists(partialDestination.appendingPathComponent("first.txt")) && exists(first) && exists(last))
    }

    private static func boundaryCancellation(in fixture: URL) async throws {
        for point: TransferCheckpoint in [.preparing, .beforeCopy, .beforePublish] {
            let (source, destination) = try folders("boundary-\(point)", in: fixture)
            let file = source.appendingPathComponent("source.bin")
            try payload().write(to: file)
            let gate = WorkerGate()
            var options = TransferOptions()
            options.checkpoint = { actual, _, _ in if actual == point { gate.arriveAndWait() } }
            let running = start([file], to: destination, options: options)
            await waitUntil("worker enters \(point) checkpoint") { gate.arrived }
            if point == .preparing { check("metadata scan honestly reports unknown total", running.task.snapshot.totalBytes == nil && running.task.snapshot.state == .preparing) }
            running.task.pause()
            gate.release()
            await waitUntil("pause is honored at \(point)") { running.task.snapshot.state == .paused }
            running.task.cancel()
            let result = await finished(running)
            check("cancellation from paused \(point) leaves no successful item", result.cancelled && result.created.isEmpty && exists(file) && !exists(destination.appendingPathComponent("source.bin")))
        }

        let (source, destination) = try folders("conflict-wait", in: fixture)
        let file = source.appendingPathComponent("same.txt"), output = destination.appendingPathComponent("same.txt")
        try Data("source".utf8).write(to: file)
        try Data("target".utf8).write(to: output)
        var answer: ((FileOperations.ConflictDecision) -> Void)?
        let running = start([file], to: destination, asyncConflict: { _, resolve in answer = resolve })
        await waitUntil("asynchronous conflict request is waiting") { answer != nil && running.task.snapshot.state == .waitingForConflict }
        running.task.cancel()
        let result = await finished(running)
        check("conflict-wait cancellation completes without waiting for an answer", result.cancelled && result.created.isEmpty && text(file) == "source" && text(output) == "target")
        answer?(.init(resolution: .replace))
        try await Task.sleep(nanoseconds: 40_000_000)
        check("late conflict answer cannot restart a cancelled operation", running.callbackCount == 1 && running.task.snapshot.state == .cancelled && text(output) == "target")

        let stopped = await finished(start([file], to: destination, conflict: { _ in .init(resolution: .cancel) }))
        check("conflict Stop remains a cancelled batch with no mutation", stopped.cancelled && stopped.created.isEmpty && text(output) == "target")

        let (publishedSource, publishedDestination) = try folders("cancel-after-publication", in: fixture)
        let first = publishedSource.appendingPathComponent("first.txt"), last = publishedSource.appendingPathComponent("last.txt")
        try Data("published successfully".utf8).write(to: first)
        try Data("not started".utf8).write(to: last)
        let gate = WorkerGate()
        var options = TransferOptions()
        options.checkpoint = { point, _, _ in if point == .afterPublish { gate.arriveAndWait() } }
        let committed = start([first, last], to: publishedDestination, options: options)
        await waitUntil("first item reaches post-publication boundary") { gate.arrived }
        committed.task.cancel()
        gate.release()
        let committedResult = await finished(committed)
        let published = publishedDestination.appendingPathComponent("first.txt")
        check("cancellation after publication retains the completed item as partial success", committed.task.snapshot.state == .partial && committedResult.cancelled && committedResult.created == [published] && text(published) == "published successfully" && !exists(publishedDestination.appendingPathComponent("last.txt")))
        try undo(committedResult, "cancelled partial task supplies an undo journal")
        check("cancelled partial task retains an undo journal for only its published item", !exists(published) && exists(first) && exists(last))
    }

    private static func crossVolumeMoves(in fixture: URL) async throws {
        // The fixture lives on one writable volume. Force the transfer branch
        // while preserving real copy, publication and source-retirement I/O.
        for point: TransferCheckpoint in [.chunk, .beforeSourceRemoval] {
            let (source, destination) = try folders("cross-volume-failure-\(point)", in: fixture)
            let file = source.appendingPathComponent("move.bin"), output = destination.appendingPathComponent("move.bin")
            let bytes = payload()
            try bytes.write(to: file)
            try Data("original destination".utf8).write(to: output)
            var options = slowOptions()
            options.forceCrossVolumeMove = true
            options.checkpoint = { actual, _, count in
                if actual == point && (point != .chunk || count >= 64 * 1024) { throw POSIXError(.EIO) }
            }
            let running = start([file], to: destination, kind: .move, options: options, conflict: { _ in .init(resolution: .replace) })
            let result = await finished(running)
            check("forced cross-volume failure at \(point) cannot retire the source", result.moved.isEmpty && result.failures.count == 1 && (try? Data(contentsOf: file)) == bytes)
            check("forced cross-volume failure at \(point) restores the previous target", text(output) == "original destination")
        }

        let (source, destination) = try folders("cross-volume-success", in: fixture)
        let file = source.appendingPathComponent("move.bin"), output = destination.appendingPathComponent("move.bin")
        let bytes = payload()
        try bytes.write(to: file)
        var options = TransferOptions()
        options.forceCrossVolumeMove = true
        let result = await finished(start([file], to: destination, kind: .move, options: options))
        check("forced cross-volume success retires source only after complete copy", result.moved.count == 1 && result.created.isEmpty && !exists(file) && (try? Data(contentsOf: output)) == bytes)
        let redo = try undo(result, "completed cross-volume move supplies an undo journal")
        check("cross-volume undo restores source and removes completed target", (try? Data(contentsOf: file)) == bytes && !exists(output))
        _ = try redo.replay()
        check("cross-volume redo preserves complete bytes", !exists(file) && (try? Data(contentsOf: output)) == bytes)

        let (atomicSource, atomicDestination) = try folders("atomic-move", in: fixture)
        let atomicFile = atomicSource.appendingPathComponent("atomic.bin")
        try bytes.write(to: atomicFile)
        let gate = WorkerGate()
        var atomicOptions = TransferOptions()
        atomicOptions.checkpoint = { point, _, _ in if point == .beforePublish { gate.arriveAndWait() } }
        let atomic = start([atomicFile], to: atomicDestination, kind: .move, options: atomicOptions)
        await waitUntil("same-volume atomic move reaches commit boundary") { gate.arrived }
        check("atomic move does not invent transferred bytes, speed or ETA", atomic.task.snapshot.totalBytes == 0 && atomic.task.snapshot.completedBytes == 0 && atomic.task.snapshot.bytesPerSecond == nil && atomic.task.snapshot.estimatedTimeRemaining == nil)
        gate.release()
        let atomicResult = await finished(atomic)
        check("atomic move publishes source without pretending to stream it", atomicResult.moved.count == 1 && atomic.task.snapshot.completedBytes == 0 && !exists(atomicFile) && (try? Data(contentsOf: atomicDestination.appendingPathComponent("atomic.bin"))) == bytes)
    }

    /// Moving one hard link changes the change time of the file they share.
    private static func hardLinks(in fixture: URL) async throws {
        for streamed in [false, true] {
            let (source, destination) = try folders("hard-links-\(streamed)", in: fixture)
            let names = ["one.txt", "two.txt"]
            let files = names.map { source.appendingPathComponent($0) }, outputs = names.map { destination.appendingPathComponent($0) }
            try Data("shared bytes".utf8).write(to: files[0])
            guard link(files[0].path, files[1].path) == 0 else { throw POSIXError(.EIO) }
            var options = TransferOptions()
            options.forceCrossVolumeMove = streamed
            let result = await finished(start(files, to: destination, kind: .move, options: options))
            let numbers = Set(outputs.compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber]) as? Int })
            check("both hard links to one file move together (streamed=\(streamed))", result.moved.count == 2 && result.failures.isEmpty
                  && outputs.allSatisfy { text($0) == "shared bytes" } && !files.contains(where: exists))
            check("a same-volume move keeps hard links linked (streamed=\(streamed))", streamed || numbers.count == 1)
            guard let journal = result.journal else { fail("a hard link move supplies an undo journal") }
            _ = try journal.replay()
            check("Undo returns both hard links (streamed=\(streamed))", files.allSatisfy { text($0) == "shared bytes" } && !outputs.contains(where: exists))
        }
    }

    private static func opaqueAtomicMoves(in fixture: URL) async throws {
        let fm = FileManager.default
        let (source, destination) = try folders("atomic-opaque-tree", in: fixture)
        let folder = source.appendingPathComponent("Opaque")
        let output = destination.appendingPathComponent("Opaque")
        let hidden = folder.appendingPathComponent("Unreadable")
        let movedHidden = output.appendingPathComponent("Unreadable")
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data("unreadable child contents".utf8).write(to: hidden.appendingPathComponent("payload.txt"))
        let fifo = folder.appendingPathComponent("channel")
        guard mkfifo(fifo.path, 0o600) == 0, chmod(hidden.path, 0) == 0 else { throw POSIXError(.EIO) }
        defer {
            _ = chmod(hidden.path, 0o700)
            _ = chmod(movedHidden.path, 0o700)
        }
        func isFIFO(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
        }
        var scanned: [String] = []
        var options = TransferOptions()
        options.checkpoint = { point, url, _ in if point == .preparing { scanned.append(url.path) } }
        let running = start([folder], to: destination, kind: .move, options: options)
        let result = await finished(running)
        check("atomic move does not enumerate unreadable descendants or reject a FIFO", result.failures.isEmpty && result.moved.count == 1 && !exists(folder) && isFIFO(output.appendingPathComponent("channel")))
        check("atomic directory move scans only its root and reports zero transferred bytes", scanned.allSatisfy { $0 == folder.path } && running.task.snapshot.totalBytes == 0 && running.task.snapshot.completedBytes == 0)
        let redo = try undo(result, "opaque atomic move supplies an undo journal")
        check("opaque atomic move Undo restores its FIFO and unreadable directory", exists(folder) && !exists(output) && isFIFO(fifo) && mode(hidden) == 0)
        _ = try redo.replay()
        check("opaque atomic move Redo preserves its original descendants", !exists(folder) && isFIFO(output.appendingPathComponent("channel")) && mode(movedHidden) == 0)
        guard chmod(movedHidden.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        check("opaque directory contents survive Move Undo and Redo", text(movedHidden.appendingPathComponent("payload.txt")) == "unreadable child contents")

        // Merge needs only the folder being merged to be enumerable. Its child
        // directories still move atomically without inspecting their contents.
        let mergeSource = source.appendingPathComponent("Merge")
        let mergeDestination = destination.appendingPathComponent("Merge")
        let nested = mergeSource.appendingPathComponent("Nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: mergeDestination, withIntermediateDirectories: false)
        guard mkfifo(nested.appendingPathComponent("channel").path, 0o600) == 0 else { throw POSIXError(.EIO) }
        let merged = await finished(start([mergeSource], to: destination, kind: .move, conflict: { _ in .init(resolution: .merge) }))
        check("atomic Merge moves a child directory containing a FIFO", merged.failures.isEmpty && !exists(mergeSource) && isFIFO(mergeDestination.appendingPathComponent("Nested/channel")))
        let redoMerge = try undo(merged, "opaque Merge supplies an undo journal")
        check("opaque Merge Undo restores the original nested directory", isFIFO(nested.appendingPathComponent("channel")) && !exists(mergeDestination.appendingPathComponent("Nested")))
        _ = try redoMerge.replay()
        check("opaque Merge Redo moves its nested directory again", !exists(mergeSource) && isFIFO(mergeDestination.appendingPathComponent("Nested/channel")))
    }

    private static func changedIdentityBoundaries(in fixture: URL) async throws {
        let fm = FileManager.default
        for replaceSource in [true, false] {
            let (source, destination) = try folders(replaceSource ? "changed-merge-source" : "changed-merge-destination", in: fixture)
            let folder = source.appendingPathComponent("Folder"), target = destination.appendingPathComponent("Folder")
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            try Data("original source".utf8).write(to: folder.appendingPathComponent("source.txt"))
            try Data("original target".utf8).write(to: target.appendingPathComponent("target.txt"))
            var answer: ((FileOperations.ConflictDecision) -> Void)?
            let running = start([folder], to: destination, kind: .move, asyncConflict: { _, reply in answer = reply })
            await waitUntil("merge conflict waits before identity replacement") { answer != nil }
            let replaced = replaceSource ? folder : target
            let displaced = replaced.deletingLastPathComponent().appendingPathComponent("OriginalFolder")
            try fm.moveItem(at: replaced, to: displaced)
            try fm.createDirectory(at: replaced, withIntermediateDirectories: false)
            answer?(.init(resolution: .merge))
            let result = await finished(running)
            check("merge rejects a replaced \(replaceSource ? "source" : "destination") directory", result.failures.count == 1 && result.created.isEmpty && result.moved.isEmpty && running.task.snapshot.state == .failed)
            check("merge preserves the unrelated replacement directory and displaced originals", exists(replaced) && (try? visibleNames(replaced).isEmpty) == true && text(displaced.appendingPathComponent(replaceSource ? "source.txt" : "target.txt")) == (replaceSource ? "original source" : "original target"))
        }

        let (source, destination) = try folders("changed-replacement-content", in: fixture)
        let file = source.appendingPathComponent("same.txt"), target = destination.appendingPathComponent("same.txt")
        try Data("incoming".utf8).write(to: file)
        try Data("old original".utf8).write(to: target)
        let gate = WorkerGate()
        var options = TransferOptions()
        options.checkpoint = { point, _, _ in if point == .beforePublish { gate.arriveAndWait() } }
        let running = start([file], to: destination, options: options, conflict: { _ in .init(resolution: .replace) })
        await waitUntil("replacement copy is ready to publish") { gate.arrived }
        try edit(target, "newest external edit")
        gate.release()
        let result = await finished(running)
        check("Replace rejects a target changed in place after the decision", result.created.isEmpty && result.failures.count == 1 && text(target) == "newest external edit" && text(file) == "incoming")

        for replaceSource in [true, false] {
            let (source, destination) = try folders(replaceSource ? "changed-source-ancestor" : "changed-target-ancestor", in: fixture)
            let file = source.appendingPathComponent("source.txt")
            try Data("fixed source".utf8).write(to: file)
            let alternative = source.deletingLastPathComponent().appendingPathComponent("alternative")
            try fm.createDirectory(at: alternative, withIntermediateDirectories: false)
            try Data("unrelated source".utf8).write(to: alternative.appendingPathComponent("source.txt"))
            let gate = WorkerGate()
            var options = TransferOptions()
            options.checkpoint = { point, _, _ in if point == .beforePublish { gate.arriveAndWait() } }
            let running = start([file], to: destination, options: options)
            await waitUntil("transfer waits before ancestor symlink replacement") { gate.arrived }
            let replaced = replaceSource ? source : destination
            let displaced = replaced.deletingLastPathComponent().appendingPathComponent("original-parent")
            try fm.moveItem(at: replaced, to: displaced)
            try fm.createSymbolicLink(atPath: replaced.path, withDestinationPath: alternative.path)
            gate.release()
            let result = await finished(running)
            check("ancestor replacement cannot redirect the \(replaceSource ? "source" : "destination") of a fixed task", result.created.isEmpty && result.failures.count == 1 && text(alternative.appendingPathComponent("source.txt")) == "unrelated source")
            check("ancestor replacement leaves the original source data intact", text((replaceSource ? displaced : source).appendingPathComponent("source.txt")) == "fixed source")
        }
    }

    private static func replayGuardBoundaries(in fixture: URL) async throws {
        let fm = FileManager.default
        var recoveryDirectories: [URL] = []
        defer { recoveryDirectories.forEach { try? fm.removeItem(at: $0) } }
        let (source, destination) = try folders("cross-volume-edited-undo", in: fixture)
        let file = source.appendingPathComponent("edited.txt"), output = destination.appendingPathComponent("edited.txt")
        try Data("original before move".utf8).write(to: file)
        var options = TransferOptions()
        options.forceCrossVolumeMove = true
        let moved = await finished(start([file], to: destination, kind: .move, options: options))
        guard let journal = moved.journal else {
            fail("cross-volume replay guard fixture has an undo journal")
        }
        // Keep the destination inode: an inode-only check must not discard an
        // edit made after copy-and-retire completed on another volume.
        try edit(output, "edited after the completed move")
        let refusedUndo = refusal(journal)
        recoveryDirectories += refusedUndo?.recoveryDirectories ?? []
        check("cross-volume Undo refuses a destination edited in place after completion", refusedUndo != nil)
        check("refused cross-volume Undo preserves the edit and cannot restore stale source bytes", !exists(file) && text(output) == "edited after the completed move")

        let (batchSource, batchDestination) = try folders("cross-volume-edited-during-batch", in: fixture)
        let first = batchSource.appendingPathComponent("first.txt"), second = batchSource.appendingPathComponent("second.txt")
        let firstOutput = batchDestination.appendingPathComponent("first.txt"), secondOutput = batchDestination.appendingPathComponent("second.txt")
        try Data("original first item".utf8).write(to: first)
        try Data("original second item".utf8).write(to: second)
        var batchOptions = TransferOptions()
        batchOptions.forceCrossVolumeMove = true
        batchOptions.checkpoint = { point, source, _ in
            guard point == .afterPublish, source.path == first.path else { return }
            // An external editor can change an already-published item while
            // the same batch is still copying its remaining sources.
            try edit(firstOutput, "edited while second item was pending")
        }
        let batch = await finished(start([first, second], to: batchDestination, kind: .move, options: batchOptions))
        check("cross-volume batch completes its second item after the first destination was edited", batch.moved.count == 2 && batch.failures.isEmpty && text(secondOutput) == "original second item")
        guard let batchJournal = batch.journal else {
            fail("cross-volume in-batch edit fixture has an undo journal")
        }
        let refusedBatchUndo = refusal(batchJournal)
        recoveryDirectories += refusedBatchUndo?.recoveryDirectories ?? []
        check("cross-volume Undo captures each item's identity at publication rather than batch completion", refusedBatchUndo != nil)
        check("in-batch destination edit survives refused Undo without restoring either stale source", !exists(first) && !exists(second) && text(firstOutput) == "edited while second item was pending" && text(secondOutput) == "original second item")

        let (mergeSource, mergeDestination) = try folders("merge-redo-new-child", in: fixture)
        let folder = mergeSource.appendingPathComponent("Folder"), target = mergeDestination.appendingPathComponent("Folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        let incoming = folder.appendingPathComponent("same.txt"), existing = target.appendingPathComponent("same.txt")
        try Data("incoming child".utf8).write(to: incoming)
        try Data("original target child".utf8).write(to: existing)
        try Data("unrelated target child".utf8).write(to: target.appendingPathComponent("keep.txt"))
        let merged = await finished(start([folder], to: mergeDestination, kind: .move, conflict: { conflict in
            .init(resolution: conflict.bothFolders ? .merge : .replace)
        }))
        guard let mergeJournal = merged.journal else {
            fail("move-merge replay guard fixture has an undo journal")
        }
        let redo = try mergeJournal.replay()
        let added = folder.appendingPathComponent("added-after-undo.txt")
        try Data("new unrelated source child".utf8).write(to: added)
        let refusedRedo = refusal(redo)
        recoveryDirectories += refusedRedo?.recoveryDirectories ?? []
        check("move-merge Redo refuses to retire a source folder containing a new child", refusedRedo != nil)
        check("refused move-merge Redo preserves new source content and rolls back prior child moves", text(incoming) == "incoming child" && text(added) == "new unrelated source child")
        check("refused move-merge Redo restores the target conflict and unrelated destination sibling", text(existing) == "original target child" && text(target.appendingPathComponent("keep.txt")) == "unrelated target child" && !exists(target.appendingPathComponent("added-after-undo.txt")))
    }

    /// Rewrites a file in place, as an editor that keeps the file does.
    private static func edit(_ url: URL, _ text: String) throws {
        let writer = try FileHandle(forWritingTo: url)
        try writer.truncate(atOffset: 0)
        try writer.write(contentsOf: Data(text.utf8))
        try writer.close()
    }

    /// How a replay was refused, or nil if it went through.
    private static func refusal(_ journal: TransferJournal?) -> TransferReplayError? {
        guard let journal else { return nil }
        do { _ = try journal.replay(); return nil } catch { return error as? TransferReplayError }
    }

    /// Undoing a copy moves it to private storage that is erased later, so it
    /// must not take edits with it. Metadata alone is no reason to refuse.
    private static func editedCopies(in fixture: URL) async throws {
        let (source, destination) = try folders("edited-copy", in: fixture)
        let folder = source.appendingPathComponent("Folder"), file = source.appendingPathComponent("file.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("inside".utf8).write(to: folder.appendingPathComponent("inside.txt"))
        try Data("copied bytes".utf8).write(to: file)

        for change in ["added", "rewritten"] {
            let target = destination.appendingPathComponent(change)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let copiedFolder = target.appendingPathComponent("Folder"), copiedFile = target.appendingPathComponent("file.txt")
            let added = copiedFolder.appendingPathComponent("added.txt")
            // The edited item is copied first, so Undo reaches it last.
            let result = await finished(start(change == "added" ? [folder, file] : [file, folder], to: target))
            if change == "added" { try Data("new work".utf8).write(to: added) } else { try edit(copiedFile, "edited bytes") }
            let refused = refusal(result.journal)
            check("Undo refuses a copy with \(change) contents", refused != nil)
            check("a refused Undo keeps \(change) contents in place and the rest of the batch with them",
                  text(copiedFile) == (change == "added" ? "copied bytes" : "edited bytes")
                      && text(copiedFolder.appendingPathComponent("inside.txt")) == "inside"
                      && (change == "rewritten" || text(added) == "new work"))
            check("a refused Undo of a plain copy names no recovery folder",
                  refused?.recoveryDirectories.isEmpty == true && refused?.localizedDescription.contains("retained") == false,
                  refused?.localizedDescription ?? "")
        }

        let target = destination.appendingPathComponent("metadata")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let copiedFolder = target.appendingPathComponent("Folder"), copiedFile = target.appendingPathComponent("file.txt")
        let result = await finished(start([folder, file], to: target))
        let renamed = try FileOperations.rename(copiedFile, to: "renamed.txt")
        _ = try FileOperations.rename(renamed, to: "file.txt")
        try setAttribute("com.tursora.smoke.opened", data: Data("now".utf8), at: copiedFile)
        try Data("view".utf8).write(to: copiedFolder.appendingPathComponent(".DS_Store"))
        guard let journal = result.journal else { fail("edited copy fixture has an undo journal") }
        let redo = try? journal.replay()
        check("Undo removes a copy that was only renamed, tagged or viewed", redo != nil && !exists(copiedFile) && !exists(copiedFolder))
        let undo = redo.flatMap { try? $0.replay() }
        check("Redo restores that copy", undo != nil && text(copiedFile) == "copied bytes" && exists(copiedFolder.appendingPathComponent("inside.txt")))
        try edit(copiedFile, "edited after Redo")
        check("Undo refuses a copy edited after Redo", refusal(undo) != nil && text(copiedFile) == "edited after Redo")
    }

    /// Undo of a Replace puts the original back and Redo takes it away again,
    /// into private storage that is erased later: not with edits made since.
    private static func editedOriginals(in fixture: URL) async throws {
        let fm = FileManager.default
        for (label, kind, crosses) in [("copy", .copy, false), ("move", .move, false), ("cross-volume move", .move, true)] as [(String, FileOperations.Kind, Bool)] {
            for change in ["file rewritten", "folder rewritten", "folder added to", "folder removed from", "unreadable folder added to"] {
                let (source, destination) = try folders("edited-original-\(label)-\(change)", in: fixture)
                let isFile = change.hasPrefix("file"), isClosed = change.hasPrefix("unreadable")
                let incoming = source.appendingPathComponent("Item"), item = destination.appendingPathComponent("Item")
                let incomingFile = isFile ? incoming : incoming.appendingPathComponent("incoming.txt")
                let arrivedFile = isFile ? item : item.appendingPathComponent("incoming.txt")
                let originalFile = isFile ? item : item.appendingPathComponent("original.txt")
                let closed = item.appendingPathComponent("closed"), added = (isClosed ? closed : item).appendingPathComponent("added.txt")
                if !isFile {
                    try fm.createDirectory(at: incoming, withIntermediateDirectories: false)
                    try fm.createDirectory(at: isClosed ? closed : item, withIntermediateDirectories: true)
                }
                try Data("incoming".utf8).write(to: incomingFile)
                try Data("original".utf8).write(to: originalFile)
                if isClosed { chmod(closed.path, 0) }
                var options = TransferOptions()
                options.forceCrossVolumeMove = crosses
                let result = await finished(start([incoming], to: destination, kind: kind, options: options, conflict: { _ in .init(resolution: .replace) }))

                var journal = result.journal, rounds = 0
                for round in 1...3 {
                    guard text(arrivedFile) == "incoming", let redo = journal.flatMap({ try? $0.replay() }), text(originalFile) == "original" else { break }
                    if round == 2 {
                        // What looking at the original, renaming it and back, or tagging it leaves behind.
                        let renamed = try FileOperations.rename(item, to: "Renamed")
                        _ = try FileOperations.rename(renamed, to: "Item")
                        try setAttribute("com.tursora.smoke.opened", data: Data("now".utf8), at: originalFile)
                        if !isFile { try Data("view".utf8).write(to: item.appendingPathComponent(".DS_Store")) }
                    }
                    journal = try? redo.replay()
                    if journal == nil { break }
                    rounds = round
                }
                check("\(label): Undo and Redo of a Replace repeat while nobody edits the original (\(change))", rounds == 3 && text(arrivedFile) == "incoming", "rounds=\(rounds)")

                let redo = journal.flatMap { try? $0.replay() }
                switch change {
                case "folder added to": try Data("new work".utf8).write(to: added)
                case "folder removed from": try fm.removeItem(at: originalFile)
                case "unreadable folder added to":
                    chmod(closed.path, 0o700)
                    try Data("new work".utf8).write(to: added)
                    chmod(closed.path, 0)
                default: try edit(originalFile, "new work")
                }
                let refused = refusal(redo)
                if isClosed { chmod(closed.path, 0o700) }
                let kept: Bool
                switch change {
                case "folder added to", "unreadable folder added to": kept = text(added) == "new work" && text(originalFile) == "original"
                case "folder removed from": kept = exists(item) && !exists(originalFile)
                default: kept = text(originalFile) == "new work"
                }
                check("\(label): Redo refuses to take away an original edited since Undo (\(change))", redo != nil && refused != nil && kept,
                      "undone=\(redo != nil) refused=\(refused != nil) kept=\(kept)")
                check("\(label): that refusal leaves the incoming item where Undo put it (\(change))",
                      text(incomingFile) == "incoming" && (isFile || !exists(arrivedFile)))
                refused?.recoveryDirectories.forEach { try? fm.removeItem(at: $0) }
            }
        }
    }

    // MARK: - The task controls, through a pane

    private static func browserPaths(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("transfer-browser")
        defer { workspace.remove() }
        let bytes = payload()
        let source = try workspace.folder("source"), destination = try workspace.folder("destination")
        let elsewhere = try workspace.folder("elsewhere")
        let file = source.appendingPathComponent("large.bin")
        try bytes.write(to: file)
        try Data("must stay filtered".utf8).write(to: source.appendingPathComponent("hidden.txt"))
        let wc = workspace.openWindow(at: source)
        let browser = wc.browser
        await listed(browser, at: source)
        wc.tabs.openInOtherPane(destination)
        let other = wc.browser
        await listed(other, at: destination)
        for pane in [browser, other] {
            pane.setViewMode(mode)
            pane.setGroupKey(.kind)
            pane.nameFilter = "*.bin"
            pane.transferOptions = slowOptions()
        }
        wc.tabs.currentPage.activate(browser)
        select(file, in: browser)
        check("\(mode): filtered grouped source selection reaches the visible file view", browser.fileView.selectedItems.map { canonicalPath($0.url) } == [canonicalPath(file)] && browser.model.items.count == 1 && browser.groupKey == .kind,
              "selected=\(browser.fileView.selectedItems.map(\.url)), fixture=\(file), model=\(browser.model.items.map(\.url)), group=\(browser.groupKey), samePane=\(browser === other), rows=\(browser.fileList.tableView.numberOfRows), rowItems=\((0..<browser.fileList.tableView.numberOfRows).compactMap { browser.fileList.item(atRow: $0)?.url })")
        browser.copyToOtherPane(nil)
        guard let task = browser.lastTask,
              let row = TransferTasksWindowController.shared.row(for: task.id),
              let undo = wc.window?.undoManager else {
            fail("\(mode): other-pane Copy creates a controlled task and window undo context")
        }
        await waitUntil("\(mode) UI copy reaches interior bytes") { task.snapshot.completedBytes >= 64 * 1024 }
        TransferTaskCenter.shared.refresh()
        check("\(mode): real task row renders bytes and enabled controls", row.bytesLabel.stringValue.contains(" of ") && !row.progressIndicator.isIndeterminate && row.pauseButton.isEnabled && row.cancelButton.isEnabled)
        row.pauseButton.performClick(nil)
        await waitUntil("\(mode) row Pause reaches worker") { task.snapshot.state == .paused }
        TransferTaskCenter.shared.refresh()
        let paused = task.snapshot.completedBytes
        try await Task.sleep(nanoseconds: 60_000_000)
        check("\(mode): Pause button freezes bytes and changes to Resume", task.snapshot.completedBytes == paused && row.pauseButton.title == "Resume" && row.stateLabel.stringValue == "Paused" && row.rateLabel.stringValue.isEmpty)
        await navigate(browser, to: elsewhere)
        let newTab = wc.tabs.newTab(at: elsewhere)
        await listed(newTab, at: elsewhere)
        check("\(mode): navigation and tab changes do not retarget the task", task.sources.map(canonicalPath) == [canonicalPath(file)] && samePath(task.destination, destination) && wc.browser === newTab && samePath(browser.currentURL, elsewhere), "taskSources=\(task.sources), taskDestination=\(task.destination), current=\(String(describing: browser.currentURL))")
        row.pauseButton.performClick(nil)
        let output = destination.appendingPathComponent("large.bin")
        await waitUntil("\(mode) resumed UI copy and undo registration") { task.snapshot.isTerminal && undo.canUndo && exists(output) }
        await waitUntil("\(mode) inactive destination pane refresh") { other.model.items.contains { samePath($0.url, output) } }
        TransferTaskCenter.shared.refresh()
        check("\(mode): completed UI copy preserves content, context and filtering", (try? Data(contentsOf: output)) == bytes && samePath(browser.currentURL, elsewhere) && wc.browser === newTab && other.isFiltering && other.groupKey == .kind)
        check("\(mode): completed row removes its live controls", row.pauseButton.isHidden && row.cancelButton.isHidden && row.stateLabel.stringValue == "Completed")
        undo.undo()
        await waitUntil("\(mode) undo refreshes inactive target pane") { !exists(output) && !other.model.items.contains { samePath($0.url, output) } }
        check("\(mode): Undo affects the captured destination and preserves source", exists(file) && !exists(elsewhere.appendingPathComponent("large.bin")) && undo.canRedo)
        undo.redo()
        await waitUntil("\(mode) redo refreshes inactive target pane") { exists(output) && other.model.items.contains { samePath($0.url, output) } }
        check("\(mode): Redo restores the exact completed copy", (try? Data(contentsOf: output)) == bytes)

        // Paste invokes the browser's clipboard route, while Cancel is sent
        // through the actual task-row button during a single file's copy.
        let clipboardFile = source.appendingPathComponent("clipboard.bin")
        try bytes.write(to: clipboardFile)
        await navigate(newTab, to: source)
        newTab.setViewMode(mode)
        select(clipboardFile, in: newTab)
        newTab.copy(nil)
        await navigate(newTab, to: elsewhere)
        newTab.setViewMode(mode)
        check("\(mode): Paste and Drop use the requested concrete file view after navigation", newTab.viewMode == mode && (mode == .icons ? newTab.fileView === newTab.iconGrid : newTab.fileView === newTab.fileList))
        newTab.transferOptions = slowOptions()
        newTab.paste(nil)
        guard let pasteTask = newTab.lastTask,
              let pasteRow = TransferTasksWindowController.shared.row(for: pasteTask.id) else {
            fail("\(mode): Paste registers an independent task")
        }
        await waitUntil("\(mode) pasted file begins copying") { pasteTask.snapshot.completedBytes > 0 }
        pasteRow.cancelButton.performClick(nil)
        await waitUntil("\(mode) pasted task cancels") { pasteTask.snapshot.isTerminal }
        check("\(mode): Paste Cancel leaves its source and no partial destination", pasteTask.snapshot.state == .cancelled && exists(clipboardFile) && !exists(elsewhere.appendingPathComponent("clipboard.bin")))
        check("\(mode): task controls remain bound to their own task", task.snapshot.state == .completed && task.id != pasteTask.id)

        // Both concrete file views route accepted drops through the same
        // callback. Keep the originating pane alive after its tab closes.
        undo.removeAllActions()
        newTab.fileView.onDropFiles?([clipboardFile], elsewhere, .copy)
        guard let dropTask = newTab.lastTask else { fail("\(mode): dropped files create a task") }
        await waitUntil("\(mode) dropped file begins copying") { dropTask.snapshot.completedBytes > 0 }
        check("\(mode): closing an originating tab succeeds during transfer", wc.tabs.closeCurrentTab())
        await waitUntil("\(mode) closed-tab transfer finishes with undo") { dropTask.snapshot.isTerminal && exists(elsewhere.appendingPathComponent("clipboard.bin")) && undo.canUndo && undo.undoActionName == "Copy" }
        check("\(mode): closing a tab retains task and original window undo", dropTask.snapshot.state == .completed && (try? Data(contentsOf: elsewhere.appendingPathComponent("clipboard.bin"))) == bytes)
        undo.undo()
        check("\(mode): closed-tab task remains undoable", !exists(elsewhere.appendingPathComponent("clipboard.bin")) && exists(clipboardFile))

        // Duplicate runs as the same cancellable task and keeps each copy beside its source.
        let active = wc.browser
        await navigate(active, to: source)
        active.nameFilter = ""
        active.setViewMode(mode)
        select(file, in: active)
        active.transferOptions = slowOptions()
        active.duplicate(nil)
        guard let duplicateTask = active.lastTask else { fail("\(mode): Duplicate creates a task") }
        await waitUntil("\(mode) Duplicate transfers an interior block") { duplicateTask.snapshot.completedBytes > 0 }
        check("\(mode): Duplicate keeps AppKit responsive during its transfer", !duplicateTask.snapshot.isTerminal && duplicateTask.kind == .copy)
        let canCloseImmediately = wc.windowShouldClose(wc.window!)
        check("\(mode): closing a window waits for its active worker", !canCloseImmediately)
        await waitUntil("\(mode) window-close cancellation stops writing") { duplicateTask.snapshot.isTerminal }
        TransferTaskCenter.shared.refresh()
        check("\(mode): window-close cancellation cleans Duplicate and releases ownership", duplicateTask.snapshot.state == .cancelled && !exists(source.appendingPathComponent("large copy.bin")) && exists(file) && !TransferTaskCenter.shared.hasActiveTasks(ownedBy: wc.window!))
    }

    private static func failedBrowserUndoRetainsRecovery() async throws {
        let workspace = try SmokeWorkspace("transfer-failed-undo")
        defer { workspace.remove() }
        let fm = FileManager.default
        let source = try workspace.folder("source"), destination = try workspace.folder("destination")
        let file = source.appendingPathComponent("replace.txt")
        let output = destination.appendingPathComponent("replace.txt")
        let displaced = destination.appendingPathComponent("displaced.txt")
        try Data("incoming replacement".utf8).write(to: file)
        try Data("unique original target".utf8).write(to: output)
        let wc = workspace.openWindow(at: destination)
        var recoveryDirectories: [URL] = []
        defer { recoveryDirectories.forEach { try? fm.removeItem(at: $0) } }
        await listed(wc.browser, at: destination)
        var reportedError: TransferReplayError?
        wc.browser.undoErrorReporter = { reportedError = $0 as? TransferReplayError }
        wc.browser.dropFiles([file], to: destination, op: .copy)
        guard let task = wc.browser.lastTask,
              let row = TransferTasksWindowController.shared.row(for: task.id),
              let undo = wc.window?.undoManager else {
            fail("failed Undo fixture starts a real controller transfer")
        }
        await waitUntil("replacement conflict is available") { row.hasPendingConflict }
        row.conflictButtons[.replace]?.performClick(nil)
        await waitUntil("replacement registers its window undo") { task.snapshot.isTerminal && undo.canUndo }
        check("failed Undo fixture replaces and retains the old target", task.snapshot.state == .completed && text(output) == "incoming replacement")

        // Simulate an external rename and a different file appearing at the same
        // path. The real UndoManager consumes its action when replay refuses it.
        try fm.moveItem(at: output, to: displaced)
        try Data("unrelated external file".utf8).write(to: output)
        undo.undo()
        undo.removeAllActions()
        TransferTasksWindowController.shared.clearFinished(nil)
        await Task.yield()
        recoveryDirectories = reportedError?.recoveryDirectories ?? []
        check("failed controller Undo reports recoverable storage after consuming its action", !undo.canUndo && !undo.canRedo && !recoveryDirectories.isEmpty && recoveryDirectories.allSatisfy { reportedError?.localizedDescription.contains($0.path) == true })
        let backups = try recoveryDirectories.flatMap { try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
        check("failed controller Undo preserves the original backup after journal release", backups.contains { text($0) == "unique original target" })
        check("failed controller Undo preserves both external and displaced replacement files", text(output) == "unrelated external file" && text(displaced) == "incoming replacement" && text(file) == "incoming replacement")
    }

    private static func browserUndoKeepsAnEditedCopy() async throws {
        let workspace = try SmokeWorkspace("transfer-edited-copy")
        defer { workspace.remove() }
        let source = try workspace.folder("source"), destination = try workspace.folder("destination")
        let file = source.appendingPathComponent("draft.txt"), output = destination.appendingPathComponent("draft.txt")
        try Data("first draft".utf8).write(to: file)
        let wc = workspace.openWindow(at: destination)
        await listed(wc.browser, at: destination)
        var reported: Error?
        wc.browser.undoErrorReporter = { reported = $0 }
        wc.browser.dropFiles([file], to: destination, op: .copy)
        guard let undo = wc.window?.undoManager else { fail("edited copy fixture has a window undo manager") }
        await waitUntil("the dropped copy registers its undo") { undo.canUndo && exists(output) }
        try Data("second draft, written into the copy".utf8).write(to: output)
        undo.undo()
        check("window Undo keeps a copy that was edited and reports why",
              text(output) == "second draft, written into the copy" && reported is TransferReplayError)
    }

    private static func browserRedoKeepsAnEditedOriginal() async throws {
        let workspace = try SmokeWorkspace("transfer-edited-original")
        defer { workspace.remove() }
        let source = try workspace.folder("source"), destination = try workspace.folder("destination")
        let file = source.appendingPathComponent("draft.txt"), output = destination.appendingPathComponent("draft.txt")
        try Data("incoming draft".utf8).write(to: file)
        try Data("original draft".utf8).write(to: output)
        let wc = workspace.openWindow(at: destination)
        await listed(wc.browser, at: destination)
        var reported: TransferReplayError?
        wc.browser.undoErrorReporter = { reported = $0 as? TransferReplayError }
        wc.browser.dropFiles([file], to: destination, op: .copy)
        guard let task = wc.browser.lastTask, let row = TransferTasksWindowController.shared.row(for: task.id),
              let undo = wc.window?.undoManager else { fail("edited original fixture starts a real controller transfer") }
        await waitUntil("the Replace conflict is available") { row.hasPendingConflict }
        row.conflictButtons[.replace]?.performClick(nil)
        await waitUntil("the replacement registers its undo") { task.snapshot.isTerminal && undo.canUndo }
        undo.undo()
        undo.redo()
        check("window Redo replaces an untouched original again", text(output) == "incoming draft" && reported == nil)
        undo.undo()
        try edit(output, "original draft, continued")
        undo.redo()
        check("window Redo keeps an original edited since Undo and reports why",
              text(output) == "original draft, continued" && reported != nil)
        reported?.recoveryDirectories.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private static func conflictControls() async throws {
        let workspace = try SmokeWorkspace("transfer-conflict")
        defer { workspace.remove() }
        let source = try workspace.folder("source"), destination = try workspace.folder("destination")
        let one = source.appendingPathComponent("one.txt"), two = source.appendingPathComponent("two.txt")
        for file in [one, two] {
            try Data("incoming".utf8).write(to: file)
            try Data("existing".utf8).write(to: destination.appendingPathComponent(file.lastPathComponent))
        }
        let wc = workspace.openWindow(at: destination)
        await listed(wc.browser, at: destination)
        wc.browser.dropFiles([one, two], to: destination, op: .copy)
        guard let task = wc.browser.lastTask,
              let row = TransferTasksWindowController.shared.row(for: task.id) else {
            fail("real conflict task has a control row")
        }
        await waitUntil("nonmodal conflict row appears") { row.hasPendingConflict && task.snapshot.state == .waitingForConflict }
        check("real conflict controls preserve all file choices", row.conflictButtons[.keepBoth]?.isHidden == false && row.conflictButtons[.replace]?.isHidden == false && row.conflictButtons[.skip]?.isHidden == false && row.conflictButtons[.cancel]?.isHidden == false && row.conflictButtons[.merge]?.isHidden == true && !row.applyToAllButton.isHidden)
        row.applyToAllButton.state = .on
        row.conflictButtons[.keepBoth]?.performClick(nil)
        await waitUntil("Keep Both Apply to all finishes without another prompt") { task.snapshot.isTerminal }
        TransferTaskCenter.shared.refresh()
        check("real Keep Both controls preserve originals and apply to every conflict", task.snapshot.state == .completed && !row.hasPendingConflict && text(destination.appendingPathComponent("one.txt")) == "existing" && text(destination.appendingPathComponent("two.txt")) == "existing" && text(destination.appendingPathComponent("one 2.txt")) == "incoming" && text(destination.appendingPathComponent("two 2.txt")) == "incoming")
        // Reported as a bug: a finished task kept a full progress bar and the
        // name of the last file, which reads as work still in flight. A terminal
        // task keeps its state, its byte total and its counts, and loses both.
        check("a completed row hides the progress bar",
              row.progressIndicator.isHidden,
              "state=\(task.snapshot.state) totalBytes=\(String(describing: task.snapshot.totalBytes))")
        check("a completed row clears the current item", row.currentItemLabel.stringValue.isEmpty,
              row.currentItemLabel.stringValue)
        check("a completed row still reports its bytes and outcome",
              row.bytesLabel.stringValue.contains(" of ") && row.stateLabel.stringValue == "Completed",
              "\(row.bytesLabel.stringValue) | \(row.stateLabel.stringValue)")
        check("a completed row offers no Pause or Cancel",
              row.pauseButton.isHidden && row.cancelButton.isHidden)
    }

    private static func select(_ url: URL, in pane: BrowserViewController) {
        pane.fileView.select(urls: pane.model.items.map(\.url).filter { samePath($0, url) })
    }

    /// Listed URLs and fixture URLs spell macOS's /private/var alias differently.
    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: - Fixtures

    private static func folders(_ name: String, in fixture: URL) throws -> (URL, URL) {
        let root = fixture.appendingPathComponent(name)
        let source = root.appendingPathComponent("source"), destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        return (source, destination)
    }

    private static func payload() -> Data {
        let block = (0..<4096).map { UInt8(($0 &* 37 &+ $0 / 11) % 251) }
        var data = Data(capacity: 2 * 1024 * 1024)
        for _ in 0..<512 { data.append(contentsOf: block) }
        return data
    }

    private static func slowOptions() -> TransferOptions {
        var options = TransferOptions()
        options.blockSize = 16 * 1024
        options.chunkDelay = 0.004
        return options
    }

    /// Includes hidden staging names: cleanup checks must not hide leftovers.
    private static func visibleNames(_ directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    private static func mode(_ url: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue
    }

    /// `/bin/chmod`, for access control lists and whole trees. Says whether it succeeded.
    @discardableResult
    private static func runChmod(_ arguments: String...) throws -> Bool {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/bin/chmod")
        tool.arguments = arguments
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        return tool.terminationStatus == 0
    }

    private static let quarantine = Data("0083;65000000;TursoraTransferSmokeTest;".utf8)

    private static func setAttribute(_ name: String, data: Data, at url: URL) throws {
        let result = data.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, data.count, 0, 0) }
        if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func attribute(_ name: String, at url: URL) -> Data? {
        let size = getxattr(url.path, name, nil, 0, 0, 0)
        guard size >= 0 else { return nil }
        var value = Data(count: size)
        let read = value.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, size, 0, 0) }
        return read == size ? value : nil
    }

    private static func accessControlList(at url: URL) -> String? {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return nil }
        defer { acl_free(text) }
        return String(cString: text)
    }
}
