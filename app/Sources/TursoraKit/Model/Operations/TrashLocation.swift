import Foundation
import Darwin

/// Where the Trash is, and what counts as being inside it.
///
/// Browsing and emptying only ever use the *user's* trash, which comes from
/// `FileManager.url(for: .trashDirectory, …)` — per-volume trashes are out of
/// scope (see docs/research/trash.md).
///
/// `userTrashOverride` is the injection point: smoke suites point it at a
/// fixture directory so no check lists, moves into, or empties the real
/// `~/.Trash`. Everything else in the app asks this type, never FileManager.
enum TrashLocation {

    /// Test hook. Set to a fixture directory for the duration of a check and
    /// restore it afterwards; `nil` means the real user trash.
    static var userTrashOverride: URL?

    /// Finder's name for the place (Localizable N39 / PW30).
    static let placeName = "Trash"
    static let symbolName = "trash"
    /// Status-bar context, alongside the archive pane's "ZIP · Read-only".
    static let statusContext = "Trash"

    // MARK: - Resolution

    /// `~/.Trash`, or the injected fixture, for listing or emptying it. Browsing
    /// never creates anything.
    static func userTrash() -> URL? {
        if let userTrashOverride { return userTrashOverride.standardizedFileURL }
        return try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                            appropriateFor: nil, create: false)
            .standardizedFileURL
    }

    /// The same location as a plain path, without asking `FileManager` to look
    /// the directory up. `url(for: .trashDirectory, …)` reaches the protected
    /// item and makes macOS evaluate Full Disk Access, which deactivates the
    /// application while the system decides — the sidebar must not pay that
    /// price on every rebuild, nor a pane on every question about where it is.
    /// Listing the folder still reports a denial through the pane's banner.
    static func userTrashPath() -> URL {
        if let userTrashOverride { return userTrashOverride.standardizedFileURL }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash", isDirectory: true).standardizedFileURL
    }

    // MARK: - Membership (pure)

    /// One comparable spelling of a path: `.`/`..` removed and every symlink
    /// resolved, with no trailing slash — `/tmp/x` and `/private/tmp/x` become
    /// the same string.
    ///
    /// The real path of the deepest existing ancestor is followed by what is
    /// missing below it, so an item's journal key is the same before and after
    /// it is moved away.
    static func canonicalPath(_ url: URL) -> String {
        var suffix: [String] = []
        var probe = url.standardizedFileURL.path
        while true {
            if let real = probe.realPath {
                return trimmed(suffix.reduce(real) { $0 == "/" ? "/" + $1 : $0 + "/" + $1 })
            }
            let parent = (probe as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == probe || suffix.count >= 64 { break }
            suffix.insert((probe as NSString).lastPathComponent, at: 0)
            probe = parent
        }
        return trimmed(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    /// `canonicalPath` for an item rather than a location: only its folder is
    /// resolved. A symbolic link is itself what was trashed, so following it
    /// would name its target instead.
    static func canonicalItemPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path as NSString
        let parent = canonicalPath(URL(fileURLWithPath: path.deletingLastPathComponent, isDirectory: true))
        return (parent as NSString).appendingPathComponent(path.lastPathComponent)
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Is `url` the Trash itself, rather than a folder in it?
    static func isTrashDirectory(_ url: URL) -> Bool { canonicalPath(url) == canonicalPath(userTrashPath()) }

    /// The Trash itself counts.
    static func isInTrash(_ url: URL) -> Bool {
        canonicalPath(url).isPath(atOrInside: canonicalPath(userTrashPath()))
    }

    /// Top-level entries of a trash directory, including hidden ones but never
    /// `.` / `..`. Throws the listing error so callers can show the banner.
    static func topLevelItems(in trash: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil,
                                                    options: [])
    }

    // MARK: - Access

    /// A listing that failed because the process lacks Full Disk Access, rather
    /// than because the folder is missing. Cocoa wraps the POSIX code, so both
    /// domains are inspected.
    static func isPermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(EPERM) || nsError.code == Int(EACCES)
        }
        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == NSFileReadNoPermissionError { return true }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                return isPermissionDenied(underlying)
            }
        }
        return false
    }

    /// Privacy & Security ▸ Full Disk Access.
    static let privacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    // MARK: - Wording

    /// Finder's File menu row when the warning is enabled (Localizable A3).
    static let emptyTrashMenuTitle = "Empty Trash…"
    /// Finder's confirmation (Localizable A15 / A16).
    static let emptyTrashMessageText = "Are you sure you want to permanently erase the items in the Trash?"
    static let emptyTrashInformativeText = "You can’t undo this action."
    /// Finder's button (Localizable N157) and the contextual row (N153.1).
    static let emptyTrashButtonTitle = "Empty Trash"
    static let putBackTitle = "Put Back"
}
