import Foundation

/// What to show for items another application hands Tursora: a folder dropped
/// on the Dock icon, `open -a Tursora <path>`, or — once Tursora is the file
/// viewer — Show in Finder, Reveal in Finder and `open -R` (D115).
///
/// All of these arrive as the same plain open request; a reveal carries
/// nothing that tells it apart (measured: `open -R <dir>` and
/// `open -b <id> <dir>` send identical events). So the rule is the one that
/// fits both: a folder is browsed, and anything else — a file, an application
/// or other package, a ZIP — is shown selected in the folder that holds it.
enum IncomingOpen {

    struct Target: Equatable {
        /// The folder a window opens on.
        var directory: URL
        /// Items to select there once it is listed; empty to just browse it.
        var items: [URL]
    }

    /// One target per folder, in the order the folders first appear. Items
    /// that share a parent share a window, the way Show in Finder with several
    /// files selects them together; a folder named alongside its own items is
    /// one window, not two.
    static func targets(for urls: [URL], isFolder: (URL) -> Bool = isBrowsableFolder) -> [Target] {
        var targets: [Target] = []
        var index: [String: Int] = [:]
        for url in urls {
            let browse = isFolder(url)
            let directory = browse ? url : url.deletingLastPathComponent()
            let key = directory.standardizedFileURL.path
            let position = index[key] ?? {
                targets.append(Target(directory: directory, items: []))
                index[key] = targets.count - 1
                return targets.count - 1
            }()
            if !browse, !targets[position].items.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
                targets[position].items.append(url)
            }
        }
        return targets
    }

    /// A folder Tursora browses into. A package is a directory on disk but a
    /// single item to the user, so it is shown, not entered; a symbolic link
    /// is shown as the link, the way Finder reveals one.
    static func isBrowsableFolder(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey])
        else { return false }
        return values.isDirectory == true && values.isPackage != true && values.isSymbolicLink != true
    }
}
