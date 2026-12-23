import Foundation

/// A private folder in the temporary directory that belongs to this process
/// until it is discarded, and that the next launch removes if it never was.
///
/// `$TMPDIR` is per-user, not per-process, so a second Tursora — a debug
/// build beside the packaged app, or a smoke run — has its live folders
/// sitting right next to the orphans. Age is not a safe discriminator
/// either: a session open for hours never touches its own directory. So
/// ownership is advisory-locked instead. A live folder's owner holds an
/// exclusive `flock` on a marker inside it — released by the kernel if the
/// process dies, which is the point — and the sweep removes only what it can
/// lock itself, which is exactly what no living process owns.
final class OwnedTemporaryDirectory: @unchecked Sendable {
    /// What the folder is for, as the start of its name. The sweep considers
    /// nothing else.
    enum Purpose: String, CaseIterable {
        case archiveSession = "tursora-zip-session-"
        case archiveHandoff = "tursora-zip-handoff-"
    }

    static let markerName = ".tursora-session-lock"

    let url: URL
    private let fileID: UInt64
    private let lock = NSLock()
    private var marker: Int32

    /// The marker is locked the moment the folder exists: filling it can take
    /// seconds, and an unmarked folder reads as an orphan to another process's
    /// launch sweep. Non-blocking, and a failure only costs this folder that
    /// protection.
    init(for purpose: Purpose, in root: URL = FileManager.default.temporaryDirectory) throws {
        url = root.appendingPathComponent(purpose.rawValue + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        fileID = Self.directoryFileID(url) ?? 0
        let descriptor = open(url.appendingPathComponent(Self.markerName).path, O_CREAT | O_RDWR, 0o600)
        if descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            close(descriptor)
            marker = -1
        } else {
            marker = descriptor
        }
    }

    var exists: Bool { Self.directoryFileID(url) == fileID }

    /// Gives the folder up and removes it, unless something else took its place.
    func discard() {
        let descriptor = lock.withLock { () -> Int32 in
            defer { marker = -1 }
            return marker
        }
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        if exists { FileOperations.discardStaging(url) }
    }

    private static func directoryFileID(_ url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
        return (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// Removes the folders left behind by a run that crashed or was killed.
    static func sweepOrphans(in root: URL = FileManager.default.temporaryDirectory) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        where Purpose.allCases.contains(where: { name.hasPrefix($0.rawValue) }) {
            let url = root.appendingPathComponent(name)
            guard directoryFileID(url) != nil else { continue }
            let marker = url.appendingPathComponent(markerName)
            // A folder with no marker was interrupted before it was written;
            // it cannot be owned, so it is an orphan.
            if FileManager.default.fileExists(atPath: marker.path) {
                let descriptor = open(marker.path, O_RDONLY)
                guard descriptor >= 0 else { continue }
                let acquired = flock(descriptor, LOCK_EX | LOCK_NB) == 0
                if acquired { flock(descriptor, LOCK_UN) }
                close(descriptor)
                guard acquired else { continue }        // a live process owns it
            }
            FileOperations.discardStaging(url)
        }
    }
}
