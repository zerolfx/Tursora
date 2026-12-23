import Foundation
import Darwin

extension URL {
    /// What identifies an item when a URL built by the app meets a listed one.
    /// A listing ends a folder's URL in a slash and `appendingPathComponent`
    /// may not, and two URLs differing only in that are not equal.
    var itemPath: String { standardizedFileURL.path }

    func isSameItem(as other: URL?) -> Bool { itemPath == other?.itemPath }
}

extension String {
    /// Whether this path lies below `folder`, at any depth. A folder is not inside itself.
    func isPath(inside folder: String) -> Bool {
        self != folder && hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    /// The same, and `folder` itself counts.
    func isPath(atOrInside folder: String) -> Bool { self == folder || isPath(inside: folder) }

    /// `realpath(3)`: with every link in it followed, or nil when that
    /// leads nowhere. `URL.resolvingSymlinksInPath()` gives back `/tmp` and `/var`,
    /// which are links themselves, and skips what does not exist.
    var realPath: String? {
        guard let resolved = realpath(self, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
