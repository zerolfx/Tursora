import Foundation

/// How to take a transfer back, and the originals it displaced. Undo replays it,
/// which gives the journal Redo replays.
final class TransferJournal {
    private let storage: TransferStorage
    private let steps: [TransferRename]
    private let replicas: [PinnedReplica]
    var affectedDirectories: [URL] { steps.flatMap { [$0.from.deletingLastPathComponent(), $0.to.deletingLastPathComponent()] } }

    init(storage: TransferStorage, steps: [TransferRename], replicas: [PinnedReplica] = []) {
        self.storage = storage; self.steps = steps; self.replicas = replicas
    }

    /// Uses exclusive same-volume renames only, so NSUndoManager can register
    /// the inverse while isUndoing/isRedoing is still true.
    func replay() throws -> TransferJournal {
        TransferTransaction.lock.lock(); defer { TransferTransaction.lock.unlock() }
        do {
            // Cross-volume moves keep two replicas for atomic undo. If either was
            // edited, refuse rather than restoring stale bytes over those edits.
            for replica in replicas { try replica.checkUnedited() }
            let performed = try TransferTransaction.perform(steps, storage: storage)
            return TransferJournal(storage: storage, steps: performed.reversed().map(\.reversed),
                                   replicas: replicas.map { PinnedReplica($0.location(after: steps)) })
        } catch {
            // NSUndoManager consumes a failed action too. Preserve its backups
            // independently of the journal's lifetime and expose their locations
            // before the last reference can disappear from the undo stack.
            // A plain copy displaced nothing, so its storage may be empty.
            let holding = storage.roots.filter { (try? FileManager.default.contentsOfDirectory(atPath: $0.path))?.isEmpty != true }
            if !holding.isEmpty { storage.preserveForRecovery = true }
            throw TransferReplayError(underlyingError: error, recoveryDirectories: holding)
        }
    }

    /// The move and the newly created destination form one atomic undo group.
    /// The directory is moved into private storage only after its children have
    /// returned. Unexpected new contents fail the transaction and roll it back.
    static func includingCreatedDirectory(_ directory: URL, after journal: TransferJournal?) throws -> TransferJournal {
        let storage = journal?.storage ?? TransferStorage()
        let step = TransferRename(from: directory, to: try storage.location(beside: directory),
                                  identity: try TransferIdentity.read(directory), requiresEmptyDirectory: true)
        return TransferJournal(storage: storage, steps: (journal?.steps ?? []) + [step], replicas: journal?.replicas ?? [])
    }
}

struct TransferReplayError: LocalizedError {
    let underlyingError: Error
    let recoveryDirectories: [URL]
    var errorDescription: String? {
        "The transfer could not be undone or redone: \(underlyingError.localizedDescription)" +
        (recoveryDirectories.isEmpty ? "" : " Recovery data is retained at: " + recoveryDirectories.map(\.path).joined(separator: ", "))
    }
}

/// One of the two copies a move between volumes keeps: the published one and the
/// retired original. Undo swaps them, so it must know whether either was edited.
struct PinnedReplica {
    private var url: URL
    /// nil when the copy could not be read, or is no longer what was recorded.
    private var fingerprint: TransferFingerprint?

    init(_ url: URL) { self.url = url; fingerprint = try? TransferFingerprint(url) }

    func checkUnedited() throws {
        guard let fingerprint, try TransferFingerprint(url) == fingerprint else { throw TransferError.sourceChanged(url) }
    }

    func location(after steps: [TransferRename]) -> URL { steps.reduce(url) { $1.relocated($0) } }

    /// Around a transaction that may move this copy. A rename changes what
    /// identifies it, so an edit made until then has to be found before.
    mutating func willMove(by steps: [TransferRename]) {
        if location(after: steps).path != url.path, (try? checkUnedited()) == nil { fingerprint = nil }
    }
    mutating func didMove(by steps: [TransferRename]) {
        let moved = location(after: steps)
        guard moved.path != url.path else { return }
        url = moved
        if fingerprint != nil { fingerprint = try? TransferFingerprint(moved) }
    }
}

/// Every item of a tree as `lstat` gives it.
struct TransferFingerprint: Equatable {
    let entries: [String: TransferIdentity]
    init(_ root: URL) throws {
        var items: [String: TransferIdentity] = [:]
        func visit(_ url: URL) throws {
            let identity = try TransferIdentity.read(url)
            items[url.path] = identity
            if identity.type == S_IFDIR {
                for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) { try visit(child) }
            }
        }
        try visit(root)
        entries = items
    }
}
