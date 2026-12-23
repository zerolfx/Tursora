import Foundation

/// Why an archive could not be compressed, extracted, opened or read.
enum ArchiveError: LocalizedError {
    // Compress
    case noSelection, duplicateNames, destinationInsideSelection
    // The archive itself
    case unsupportedArchive, invalidArchive, emptyArchive, encryptedArchive
    /// The tool failed, with what it said.
    case commandFailed(String?)
    /// The tool could not list it, with what it said.
    case damaged(String?)
    /// More entries than a listing is allowed to hold in memory at once.
    case tooManyEntries(limit: Int)
    // Browsing
    case closed, outsideArchive, notDirectory, unavailableItem
    case sourceUnreadable(String)
    /// The archive on disk is no longer the one that was mounted. Never sticky:
    /// the session is replaced, and the entry is read again.
    case sourceChanged
    case insufficientSpace(needed: Int64, available: Int64)
    /// An entry that cannot be brought out of the archive, with the reason.
    case notExtracted(String)
    /// Asked for by the user, so never shown: every caller stops quietly.
    case cancelled

    var errorDescription: String? {
        switch self {
        case .noSelection: return "Select at least one item to compress."
        case .duplicateNames: return "Items with the same name cannot be added to one archive."
        case .destinationInsideSelection: return "Choose a destination outside the folders being compressed."
        case .unsupportedArchive: return "Only ZIP archives can be extracted here."
        case .invalidArchive: return "This file does not appear to be a valid ZIP archive."
        case .emptyArchive: return "The archive contains no files."
        case .encryptedArchive: return "This ZIP is password-protected and cannot be opened here."
        case .commandFailed(let message): return message ?? "The archive could not be processed."
        case .damaged(let message): return message ?? "This ZIP archive could not be read."
        case .tooManyEntries(let limit): return "This ZIP contains more than \(limit) items, which is too many to browse."
        case .closed: return "This ZIP browsing session has ended."
        case .outsideArchive: return "This link points outside the ZIP and cannot be opened here."
        case .notDirectory: return "This item is not a folder."
        case .unavailableItem: return "This item is unavailable in the ZIP snapshot."
        case .sourceUnreadable(let detail): return "The ZIP could not be read. \(detail)"
        case .sourceChanged: return "This ZIP has changed since it was opened. Open it again to see its current contents."
        case .insufficientSpace(let needed, let available):
            let format: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return "Opening this ZIP needs about \(format(needed)) of temporary space and only \(format(available)) is free."
        case .notExtracted(let reason): return "This item could not be read from the ZIP. \(reason)"
        case .cancelled: return "The operation was cancelled."
        }
    }
}
