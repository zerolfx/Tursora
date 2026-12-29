import Foundation

/// Internal seams use the real staging and publication path while making
/// cancellation at each boundary deterministic in the smoke suite.
struct ArchiveCompressionOptions {
    enum Phase { case staging, compressing, publishing }
    var staging = TransferOptions()
    var checkpoint: ((Phase, TransferTask) throws -> Void)?
    var tool: (_ input: URL, _ output: URL) -> (String, [String]) = { input, output in
        ("/usr/bin/ditto", ["-c", "-k", "--rsrc", "--sequesterRsrc", input.path, output.path])
    }
}

extension FileOperations {
    /// Keep the original extension: Finder compresses report.txt as report.txt.zip.
    static func archiveName(for urls: [URL]) -> String {
        urls.count == 1 ? urls[0].lastPathComponent + ".zip" : "Archive.zip"
    }

    /// Work is isolated from user files; only the completed ZIP is published.
    /// Staging reports bytes copied by the existing transfer engine. ditto
    /// has no verified completion stream, so writing the ZIP is a separate,
    /// indeterminate phase rather than a misleading overall percentage.
    static func compress(urls: [URL], to directory: URL, task: TransferTask,
                         options: ArchiveCompressionOptions = ArchiveCompressionOptions(),
                         completion: @escaping (Result<URL, Error>) -> Void) {
        task.setPausable(false)
        performArchiveWork(task, on: urls.first ?? directory, completion: completion) { cancellation in
            try cancellation.checkCancellation()
            try checkCompressible(urls, into: directory)
            return try withStagingDirectory(in: directory) { workspace in
                let input = workspace.appendingPathComponent("input", isDirectory: true)
                try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
                try stage(urls, in: input, task: task, options: options)
                try cancellation.checkCancellation()
                let output = workspace.appendingPathComponent("result.zip")
                task.resetProgress()
                task.setPhase(.running, detail: "Creating ZIP…")
                try options.checkpoint?(.compressing, task)
                try cancellation.checkCancellation()
                let (tool, arguments) = options.tool(input, output)
                try ArchiveTool.runOrFail(tool, arguments, scratch: workspace, cancellation: cancellation)
                task.setPhase(.finishing, detail: "Publishing ZIP…")
                try options.checkpoint?(.publishing, task)
                try cancellation.checkCancellation()
                return try publishStagedItem(output, named: archiveName(for: urls), in: directory)
            }
        }
    }

    private static func checkCompressible(_ urls: [URL], into directory: URL) throws {
        guard !urls.isEmpty else { throw ArchiveError.noSelection }
        let names = urls.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased() }
        guard Set(names).count == urls.count else { throw ArchiveError.duplicateNames }
        let destination = directory.resolvingSymlinksInPath().standardizedFileURL
        for source in urls {
            // A selected link is stored as itself, so only its folder is
            // resolved: where it leads is never compressed.
            let sourceComponents = source.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(source.lastPathComponent).standardizedFileURL.pathComponents
            guard !destination.pathComponents.starts(with: sourceComponents) else {
                throw ArchiveError.destinationInsideSelection
            }
        }
    }

    /// Copies the selection into `input` with the transfer engine, which
    /// reports into `task` and stops with it.
    private static func stage(_ urls: [URL], in input: URL, task: TransferTask, options: ArchiveCompressionOptions) throws {
        let stagingTask = TransferTask(sources: urls, destination: input, kind: .copy)
        stagingTask.setPausable(false)
        task.onCancel { [weak stagingTask] in stagingTask?.cancel() }
        var staging = options.staging
        staging.duplicateInPlace = false
        staging.prepareSources = nil
        let originalCheckpoint = staging.checkpoint
        staging.checkpoint = { point, source, bytes in
            let progress = stagingTask.snapshot
            task.setTotal(progress.totalBytes)
            task.setCompleted(progress.completedBytes)
            task.setPhase(progress.totalBytes == nil ? .preparing : .running, item: source,
                          detail: progress.totalBytes == nil ? "Calculating size…" : "Preparing files…")
            try originalCheckpoint?(point, source, bytes)
            try options.checkpoint?(.staging, task)
        }
        let staged = TransferEngine(task: stagingTask, options: staging,
                                    conflict: { _, reply in reply(.init(resolution: .cancel)) }).run()
        if staged.cancelled { throw ArchiveError.cancelled }
        if let failure = staged.failures.first { throw failure.error }
        guard staged.created.count == stagingTask.sources.count else {
            throw ArchiveError.commandFailed("The inputs could not be staged completely.")
        }
    }
}
