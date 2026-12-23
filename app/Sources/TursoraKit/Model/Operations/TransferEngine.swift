import Foundation
import Darwin

/// FileOperations owns this worker. Individual files/directories are copied to
/// a private same-volume directory and become successful only after exclusive publication.
final class TransferEngine {
    private let task: TransferTask
    private let options: TransferOptions
    private let conflictHandler: FileOperations.ConflictHandler
    private let storage: TransferStorage
    private let scan: TransferScan
    private var undoSteps: [TransferRename] = []
    private var replicas: [PinnedReplica] = []
    private var result = FileOperations.TransferResult()
    private var remaining = 0
    private var applyAll: FileOperations.ConflictResolution?

    init(task: TransferTask, options: TransferOptions, conflict: @escaping FileOperations.ConflictHandler) {
        self.task = task; self.options = options; conflictHandler = conflict
        storage = TransferStorage(replacementDirectory: options.replacementDirectory)
        scan = TransferScan(task: task, options: options)
    }

    func run() -> FileOperations.TransferResult {
        if let unavailable = prepare() { transferAll(except: unavailable) }
        task.finished(result)
        return result
    }

    /// Brings sources that are not on disk yet and fixes the destination. nil if
    /// there is nothing to go on with; otherwise the paths that already failed.
    private func prepare() -> Set<String>? {
        var unavailable = Set<String>()
        do {
            let failures = try options.prepareSources?(task) ?? []
            result.failures += failures
            // A source that could not be brought is reported once, here,
            // rather than again as missing when it is scanned.
            let sources = Set(task.sources.map(\.itemPath))
            unavailable.formUnion(failures.map(\.url.itemPath).filter(sources.contains))
        } catch TransferError.cancelled {
            result.cancelled = true
            return nil
        } catch {
            result.failures.append(.init(url: task.sources.first ?? task.destination, error: error))
            return nil
        }
        do {
            if !options.duplicateInPlace { try scan.pinDirectory(task.destination) }
        } catch {
            result.failures.append(.init(url: task.destination, error: error))
            return nil
        }
        // A source folder that is gone fails only its own items, like a missing
        // item: the scan reports each one and the others still transfer.
        for source in task.sources { try? scan.pinDirectory(source.deletingLastPathComponent()) }
        return unavailable
    }

    private func transferAll(except unavailable: Set<String>) {
        var failed = unavailable
        var total: Int64 = 0
        for source in task.sources where !failed.contains(source.path) {
            do {
                try options.boundary(.preparing, source, of: task)
                let amount = try scan.add(source, recursively: !canMoveAtomically(source, to: task.destination))
                total += streamContribution(source, size: amount)
            } catch TransferError.cancelled { result.cancelled = true; break }
            catch { result.failures.append(.init(url: source, error: error)); failed.insert(source.path) }
        }
        task.setTotal(result.cancelled ? nil : total)
        remaining = task.sources.filter { FileOperations.itemExists(task.destination.appendingPathComponent($0.lastPathComponent)) }.count
        for source in task.sources where !result.cancelled && !failed.contains(source.path) {
            transferOne(source, to: options.duplicateInPlace ? FileOperations.duplicateURL(for: source)
                                                             : task.destination.appendingPathComponent(source.lastPathComponent))
        }
        if !undoSteps.isEmpty { result.journal = TransferJournal(storage: storage, steps: undoSteps.reversed(), replicas: replicas) }
        if !storage.preserveForRecovery {
            let retainedPaths = Set(undoSteps.flatMap { [$0.from.path, $0.to.path] })
            result.failures.append(contentsOf: storage.cleanUnretained(keeping: retainedPaths))
        }
    }

    private func streamContribution(_ source: URL, size: Int64) -> Int64 {
        let destination = options.duplicateInPlace ? source.deletingLastPathComponent() : task.destination
        return canMoveAtomically(source, to: destination) ? 0 : size
    }

    private func canMoveAtomically(_ source: URL, to directory: URL) -> Bool {
        guard task.kind == .move, !options.forceCrossVolumeMove,
              let sourceIdentity = try? TransferIdentity.read(source),
              let destinationIdentity = try? TransferIdentity.directory(directory) else { return false }
        return sourceIdentity.device == destinationIdentity.device
    }

    private func transferOne(_ source: URL, to requested: URL) {
        var destination = requested
        do {
            try task.checkpoint()
            try scan.pinDirectory(source.deletingLastPathComponent())
            try scan.pinDirectory(destination.deletingLastPathComponent())
            // Atomic moves are scanned only at their root. Merge enumerates
            // children on demand and each child gets its own fixed identity.
            if scan.identity(of: source) == nil {
                _ = try scan.add(source, recursively: !canMoveAtomically(source, to: destination.deletingLastPathComponent()))
            }
            task.setPhase(.running, item: source, detail: "Preparing item…")
            if source.isSameItem(as: destination) {
                if task.kind == .move { return }
                destination = FileOperations.duplicateURL(for: source)
            }
            let realSource = source.inResolvedFolder.path, realDestination = destination.inResolvedFolder.path
            if scan.identity(of: source)?.type == S_IFDIR && realDestination.isPath(atOrInside: realSource) {
                throw TransferError.nestedDestination
            }
            var replacing = try? TransferIdentity.read(destination)
            if let occupant = replacing {
                let conflict = FileOperations.Conflict(source: source, destination: destination, kind: task.kind, remaining: max(1, remaining))
                remaining = max(0, remaining - 1)
                switch try decide(conflict) {
                case .cancel: throw TransferError.cancelled
                case .skip: task.skip(bytes: streamContribution(source, size: scan.size(of: source))); return
                case .replace: break
                case .merge where conflict.bothFolders:
                    try merge(source, into: destination, expectedDestination: occupant)
                    return
                case .merge, .keepBoth: destination = FileOperations.uniqueURL(for: destination); replacing = nil
                }
            }
            try transferItem(source, to: destination, replacing: replacing)
        } catch TransferError.cancelled { result.cancelled = true }
        catch { result.failures.append(.init(url: source, error: error)) }
    }

    private final class DecisionBox {
        let condition = NSCondition()
        var value: FileOperations.ConflictDecision?
        func resolve(_ decision: FileOperations.ConflictDecision) {
            condition.lock(); defer { condition.unlock() }
            if value == nil { value = decision }; condition.broadcast()
        }
    }
    private func decide(_ conflict: FileOperations.Conflict) throws -> FileOperations.ConflictResolution {
        if let applyAll { return applyAll }
        task.setPhase(.waitingForConflict, item: conflict.source, detail: "Waiting for a conflict decision")
        let box = DecisionBox()
        DispatchQueue.main.async { [task, conflictHandler] in
            guard !task.isCancellationRequested else { box.resolve(.init(resolution: .cancel)); return }
            conflictHandler(conflict, box.resolve)
        }
        while true {
            try task.checkpoint()
            box.condition.lock()
            if let decision = box.value {
                box.condition.unlock()
                if decision.applyToAll { applyAll = decision.resolution }
                task.setPhase(.running, item: conflict.source, detail: "Preparing item…")
                return decision.resolution
            }
            _ = box.condition.wait(until: Date(timeIntervalSinceNow: 0.05))
            box.condition.unlock()
        }
    }

    private func transferItem(_ source: URL, to destination: URL, replacing existing: TransferIdentity?) throws {
        try scan.validate(source)
        let parent = destination.deletingLastPathComponent()
        try scan.pinDirectory(source.deletingLastPathComponent())
        try scan.pinDirectory(parent)
        let parentIdentity = try TransferIdentity.directory(parent)
        let atomicMove = canMoveAtomically(source, to: parent)
        let staged = try storage.location(beside: destination)
        if !atomicMove {
            try options.boundary(.beforeCopy, source, of: task)
            do { try TransferCopier(task: task, options: options, scan: scan).copy(source, to: staged); try scan.validate(source, recursively: true) }
            catch { try? TransferStorage.removeOwnedItem(staged); throw error }
        }
        defer { if FileOperations.itemExists(staged) && !storage.preserveForRecovery { try? TransferStorage.removeOwnedItem(staged) } }
        try options.boundary(.beforePublish, source, of: task)
        if task.kind == .move { try options.boundary(.beforeSourceRemoval, source, of: task) }
        try scan.validate(source, recursively: !atomicMove)
        let stagedIdentity = atomicMove ? try TransferIdentity.read(source) : try TransferIdentity.read(staged)
        var steps: [TransferRename] = []
        if let existing {
            let backup = try storage.location(beside: destination)
            steps.append(TransferRename(from: destination, to: backup, identity: existing, displacedFrom: destination))
        }
        steps.append(TransferRename(from: atomicMove ? source : staged, to: destination, identity: stagedIdentity, adjustsOwnedFlags: !atomicMove,
                                    contents: task.kind == .copy ? TransferContents(staged) : nil))
        var copies: [URL] = []
        if task.kind == .move && !atomicMove {
            let retirement = try retiring(source)
            steps.append(retirement)
            copies = [destination, retirement.to]
        }
        try task.checkpoint()
        task.setPhase(.finishing, item: source, detail: atomicMove ? "Moving atomically on the same volume…" : "Publishing the completed item…")
        try commit(steps, replicas: copies) {
            guard try TransferIdentity.directory(parent).sameItem(as: parentIdentity) else { throw TransferError.destinationChanged(parent) }
            if let existing {
                guard try TransferIdentity.read(destination) == existing else { throw TransferError.destinationChanged(destination) }
            }
            // Recheck after acquiring the publication lock: another task or an
            // external editor may have changed source data while we waited.
            try scan.validate(source, recursively: !atomicMove, controllable: false)
            if task.isCancellationRequested { throw TransferError.cancelled }
        }
        if task.kind == .copy { result.created.append(destination) }
        else { result.moved.append((source, destination)) }
        try options.boundary(.afterPublish, source, of: task)
    }

    /// Takes a source that has arrived out of sight, on its own volume, where
    /// Undo finds it.
    private func retiring(_ source: URL, requiresEmptyDirectory: Bool = false) throws -> TransferRename {
        let root = task.sources.first { source.path.isPath(atOrInside: $0.path) } ?? source
        return TransferRename(from: source, to: try storage.location(beside: root), identity: try TransferIdentity.read(source),
                              requiresEmptyDirectory: requiresEmptyDirectory)
    }

    /// Performs `steps` as one transaction and records how to take them back.
    /// `verify` has the last word, once no other transfer can publish.
    private func commit(_ steps: [TransferRename], replicas copies: [URL] = [], verify: () throws -> Void = {}) throws {
        TransferTransaction.lock.lock(); defer { TransferTransaction.lock.unlock() }
        try verify()
        for index in replicas.indices { replicas[index].willMove(by: steps) }
        let performed = try TransferTransaction.perform(steps, storage: storage)
        // Append inverses in forward commit order; the completed batch reverses them.
        undoSteps.append(contentsOf: performed.map(\.reversed))
        for index in replicas.indices { replicas[index].didMove(by: steps) }
        // Capture at this commit, before afterPublish can pause or later batch
        // items run; subsequent external edits must stay detectable.
        replicas += copies.map(PinnedReplica.init)
    }

    private func merge(_ source: URL, into destination: URL, expectedDestination: TransferIdentity) throws {
        guard let expectedSource = scan.identity(of: source) else { throw TransferError.sourceChanged(source) }
        try scan.pinDirectory(source, expected: expectedSource)
        try scan.pinDirectory(destination, expected: expectedDestination)
        let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path })
        remaining += children.filter { FileOperations.itemExists(destination.appendingPathComponent($0.lastPathComponent)) }.count
        for child in children {
            try scan.pinDirectory(source, expected: expectedSource)
            try scan.pinDirectory(destination, expected: expectedDestination)
            transferOne(child, to: destination.appendingPathComponent(child.lastPathComponent))
            if result.cancelled { return }
        }
        try task.checkpoint()
        try scan.pinDirectory(source, expected: expectedSource)
        try scan.pinDirectory(destination, expected: expectedDestination)
        if task.kind == .move, try FileManager.default.contentsOfDirectory(atPath: source.path).isEmpty {
            // Undo restores the empty source directory before its children.
            try commit([retiring(source, requiresEmptyDirectory: true)])
        }
    }
}
