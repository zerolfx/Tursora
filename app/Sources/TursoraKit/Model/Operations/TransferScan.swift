import Foundation
import Darwin

/// What a transfer found when it first looked at its items, and whether the
/// disk still agrees: an item that has changed since is not taken any further.
final class TransferScan {
    private let task: TransferTask
    private let options: TransferOptions
    private var identities: [String: TransferIdentity] = [:]
    private var sizes: [String: Int64] = [:]
    private var directoryPins: [String: TransferIdentity] = [:]

    init(task: TransferTask, options: TransferOptions) {
        self.task = task; self.options = options
    }

    func identity(of url: URL) -> TransferIdentity? { identities[url.path] }
    func size(of url: URL) -> Int64 { sizes[url.path] ?? 0 }

    /// Records an item and, unless it is only going to be renamed, everything
    /// below it. Returns how many bytes of file data that is.
    @discardableResult
    func add(_ url: URL, recursively: Bool = true) throws -> Int64 {
        task.setPhase(.preparing, item: url, detail: "Calculating transfer size…")
        try options.boundary(.preparing, url, of: task)
        let identity = try TransferIdentity.read(url)
        identities[url.path] = identity
        // A same-volume rename preserves every descendant without reading it.
        // FIFOs, sockets and unreadable directories are valid move operands.
        if !recursively {
            sizes[url.path] = 0
            return 0
        }
        var amount: Int64 = 0
        switch identity.type {
        case S_IFDIR:
            try pinDirectory(url, expected: identity)
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                amount += try add(child)
            }
        case S_IFREG: amount = identity.size
        case S_IFLNK: break
        default: throw TransferError.unsupported(url)
        }
        sizes[url.path] = amount
        return amount
    }

    func validate(_ url: URL, recursively: Bool = false, controllable: Bool = true) throws {
        if controllable { try task.checkpoint() }
        else if task.isCancellationRequested { throw TransferError.cancelled }
        guard let expected = identities[url.path], try TransferIdentity.read(url) == expected else { throw TransferError.sourceChanged(url) }
        if recursively && expected.type == S_IFDIR {
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try validate(child, recursively: true, controllable: controllable)
            }
        }
    }

    /// A folder must stay the same item for as long as the transfer uses its path.
    func pinDirectory(_ url: URL, expected: TransferIdentity? = nil) throws {
        let actual = try TransferIdentity.directory(url)
        if let previous = directoryPins[url.path] {
            guard actual.sameItem(as: previous) else { throw TransferError.destinationChanged(url) }
        }
        if let expected {
            guard actual.sameItem(as: expected) else { throw TransferError.destinationChanged(url) }
        }
        directoryPins[url.path] = actual
    }
}
