import Foundation

/// What an operation changed on disk, as Undo takes it back.
enum FileChange {
    /// An item in the Trash and where it came from.
    typealias TrashedItem = (original: URL, trashed: URL)

    case created([URL])
    case trashed([TrashedItem])
    /// Taken out of the Trash again.
    case restored([TrashedItem])
    case renamed([(from: URL, to: URL)])
    case transferred(TransferJournal)

    /// The folders whose contents are no longer the same.
    var directories: [URL] {
        switch self {
        case .created(let urls): return urls.map { $0.deletingLastPathComponent() }
        case .trashed(let items), .restored(let items):
            return items.flatMap { [$0.original.deletingLastPathComponent(), $0.trashed.deletingLastPathComponent()] }
        case .renamed(let pairs): return pairs.map { $0.from.deletingLastPathComponent() }
        case .transferred(let journal): return journal.affectedDirectories
        }
    }

    var renames: [(from: URL, to: URL)] {
        if case .renamed(let pairs) = self { return pairs }
        return []
    }
}

/// How an operation ended. A batch can make useful progress before another item
/// fails: what succeeded is in `change`, and can be undone, whatever failed.
struct FileOutcome {
    /// nil when nothing changed, or nothing Undo could take back.
    var change: FileChange?
    var failures: [FileOperations.Failure] = []
    /// Folders that changed besides those of `change`.
    var otherDirectories: [URL] = []
    /// What to select once the pane has listed again; nil keeps the selection.
    var selection: [URL]?

    var directories: [URL] { (change?.directories ?? []) + otherDirectories }
}

extension FileOperations {
    /// Takes `change` back. The change this makes in turn is what Redo takes back.
    static func undo(_ change: FileChange) throws -> FileOutcome {
        var outcome: FileOutcome
        switch change {
        case .created(let urls): outcome = trash(urls)
        case .trashed(let items): outcome = restore(items)
        case .restored(let items): outcome = move(items, outOfTrash: false)
        case .renamed(let pairs):
            let back = try reverseRenameBatch(pairs)
            outcome = FileOutcome(change: .renamed(back), selection: back.map(\.to))
        case .transferred(let journal): outcome = FileOutcome(change: .transferred(try journal.replay()))
        }
        outcome.otherDirectories = change.directories
        return outcome
    }

    /// Moves items out of the Trash to where they came from.
    static func restore(_ items: [FileChange.TrashedItem]) -> FileOutcome { move(items, outOfTrash: true) }

    /// Between the two exact places of each item, and past one that cannot go.
    private static func move(_ items: [FileChange.TrashedItem], outOfTrash: Bool) -> FileOutcome {
        var moved: [FileChange.TrashedItem] = []
        var failures: [Failure] = []
        for item in items {
            let (from, to) = outOfTrash ? (item.trashed, item.original) : (item.original, item.trashed)
            do {
                try FileManager.default.moveItem(at: from, to: to)
                moved.append(item)
            } catch { failures.append(Failure(url: from, error: error)) }
        }
        if outOfTrash { TrashOrigins.shared.forget(moved.map(\.trashed)) } else { TrashOrigins.shared.record(moved) }
        return FileOutcome(change: moved.isEmpty ? nil : outOfTrash ? .restored(moved) : .trashed(moved),
                           failures: failures, selection: moved.map { outOfTrash ? $0.original : $0.trashed })
    }
}
