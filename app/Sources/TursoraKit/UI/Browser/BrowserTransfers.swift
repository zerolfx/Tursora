import AppKit

/// The pane's commands that take a while: copying and moving, compressing and
/// extracting. Each runs as a task in the File Operations window. The pane and
/// its undo manager are captured up front, so that an operation still running
/// when its tab closes can be undone all the same.
extension BrowserViewController {
    /// `intoNewFolder`: the command made `destination` for these items, so Undo
    /// removes it with them. `ended` comes before the other panes are told.
    func transfer(_ urls: [URL], to destination: URL, kind: FileOperations.Kind,
                  actionName: String? = nil, duplicateInPlace: Bool = false, intoNewFolder: Bool = false,
                  ended: ((FileOperations.TransferResult) -> Void)? = nil) {
        guard !ArchiveWorkspace.shared.locate(destination).isMounted, !urls.isEmpty else { return }
        if kind == .move && urls.contains(where: ArchiveReader.isEntry) { return }
        // An archive entry is handed over as where its bytes will be, and the
        // transfer itself brings them first, on its own worker (D98).
        let archiveSources = urls.filter(ArchiveReader.isEntry)
        let urls = urls.compactMap { ArchiveReader.isEntry($0) ? try? ArchiveWorkspace.shared.physicalURL(for: $0) : $0 }
        guard !urls.isEmpty else { return }
        statusBar.beginBusy()
        let window = view.window
        let capturedUndo = window?.undoManager
        var options = transferOptions
        options.duplicateInPlace = duplicateInPlace
        // The transfer reads from the ZIP's private copy until it ends (D103).
        let lease = archiveSources.isEmpty ? nil : ArchiveWorkspace.shared.lease(archiveSources)
        if !archiveSources.isEmpty { options.readFirst(archiveSources) }
        let task = TransferTask(sources: urls, destination: destination, kind: kind)
        lastTask = task
        let tasks = TransferTasksWindowController.shared
        tasks.track(task, ownerWindow: window,
                    title: duplicateInPlace ? "Duplicate \(task.sources.count) item\(task.sources.count == 1 ? "" : "s")" : nil,
                    destinationDescription: duplicateInPlace ? "Beside each original" : nil)
        FileOperations.transfer(task, options: options,
                                conflict: { tasks.resolveConflict(for: task, conflict: $0, reply: $1) }) { [self] result in
            // Retain this pane and its original undo manager through completion,
            // even if the originating tab was closed or another pane is active.
            lease?.release()
            statusBar.endBusy()
            ended?(result)
            var journal = result.journal
            if intoNewFolder {
                do { journal = try TransferJournal.includingCreatedDirectory(destination, after: journal) }
                catch { Alerts.report(error, context: "record new folder undo") }
            }
            // The source folder is usually another pane, tab or window: tell it.
            var outcome = FileOutcome(change: journal.map(FileChange.transferred),
                                      otherDirectories: urls.map { $0.deletingLastPathComponent() } + [destination])
            if intoNewFolder, isAt(destination.deletingLastPathComponent()) {
                willShowNewFolder(destination)
                outcome.selection = [destination]
            } else if isSearching || isAt(destination) {
                outcome.selection = result.created + result.moved.map(\.to)
            }
            finish(outcome, actionName: actionName ?? kind.verb, undo: capturedUndo)
            // The task window shows failures; a headless run has only its log.
            result.failures.forEach { RunMode.log("File operation failed: \($0.url.lastPathComponent): \($0.error.localizedDescription)") }
        }
    }

    func compress(_ urls: [URL], completion: (() -> Void)? = nil) {
        guard canModifyCurrentLocation, !urls.isEmpty, let destination = currentURL else { completion?(); return }
        let window = view.window
        let capturedUndo = window?.undoManager
        let task = TransferTask(sources: urls, destination: destination, kind: .compress)
        lastTask = task
        TransferTasksWindowController.shared.track(task, ownerWindow: window)
        var options = compressionOptions
        options.staging = transferOptions
        statusBar.beginBusy()
        FileOperations.compress(urls: urls, to: destination, task: task, options: options) { [self] result in
            statusBar.endBusy()
            switch result {
            case .success(let url):
                finish(FileOutcome(change: .created([url]), selection: isAt(destination) ? [url] : nil),
                       actionName: task.kind.verb, undo: capturedUndo)
            case .failure(ArchiveError.cancelled): break
            case .failure(let error): Alerts.report(error, context: "compress")
            }
            completion?()
        }
    }

    /// Each archive gets its own File Operations row with real progress and a
    /// Cancel, and the batch keeps one "Extract" undo group and one directory
    /// broadcast (D90). Archives are still extracted one at a time: several
    /// bsdtar processes writing into the same folder would contend for it and
    /// make each one's progress meaningless.
    func extract(_ archives: [URL], completion: (() -> Void)? = nil) {
        guard canModifyCurrentLocation, !archives.isEmpty, let destination = currentURL else { completion?(); return }
        let window = view.window
        // Captured up front, as `transfer` does: a batch that is still running
        // when its tab closes must still register what it already created.
        let capturedUndo = window?.undoManager
        statusBar.beginBusy()
        var created: [URL] = []
        var failures: [FileOperations.Failure] = []
        let tasks = TransferTasksWindowController.shared

        func end() {
            statusBar.endBusy()
            finish(FileOutcome(change: created.isEmpty ? nil : .created(created), failures: failures,
                               selection: isAt(destination) ? created : nil),
                   actionName: FileOperations.Kind.extract.verb, undo: capturedUndo)
            completion?()
        }

        func next(_ index: Int) {
            guard index < archives.count else { end(); return }
            let archive = archives[index]
            let folder = archive.deletingLastPathComponent()
            let task = TransferTask(sources: [archive], destination: folder, kind: .extract)
            lastTask = task
            tasks.track(task, ownerWindow: window, destinationDescription: folder.lastPathComponent)
            FileOperations.extract(archive: archive, to: folder, task: task, options: extractionOptions) { result in
                switch result {
                case .success(let url): created.append(url)
                // Cancelling one archive cancels the batch: the alternative is
                // the next ZIP starting the instant the user pressed Cancel.
                case .failure(ArchiveError.cancelled): end(); return
                case .failure(let error): failures.append(.init(url: archive, error: error))
                }
                next(index + 1)
            }
        }
        next(0)
    }
}

private extension TransferOptions {
    /// Brings `sources` out of their ZIP before anything is transferred.
    mutating func readFirst(_ sources: [URL]) {
        let archiveName = ArchiveWorkspace.shared.locate(sources[0]).archiveURL?.lastPathComponent ?? "the ZIP"
        let prepareOthers = prepareSources
        prepareSources = { task in
            var failures = try prepareOthers?(task) ?? []
            // No checkpoint of the task's own runs while the archive tool
            // does, so Pause is off for exactly this wait.
            task.setPausable(false)
            task.setPhase(.preparing, detail: "Reading from “\(archiveName)”…")
            defer { task.setPausable(true) }
            let cancellation = ArchiveCancellation()
            task.onCancel { cancellation.cancel() }
            do {
                failures += try ArchiveWorkspace.shared.materializeBlocking(sources, cancellation: cancellation).failures
            } catch ArchiveError.cancelled {
                throw TransferError.cancelled
            }
            try task.checkpoint()
            return failures
        }
    }
}
