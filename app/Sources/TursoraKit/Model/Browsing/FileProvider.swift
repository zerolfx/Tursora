import Foundation

/// The one seam that must exist from day one: everything the UI knows about a
/// filesystem goes through here. v1 ships only `LocalFileProvider`; a remote
/// backend later slots in without touching the view layer.
protocol FileProvider: AnyObject {
    /// Blocking; callers are expected to run this off the main thread.
    func listDirectory(_ url: URL) throws -> [FileItem]
    var homeURL: URL { get }
    func displayName(for url: URL) -> String
}

/// Folders whose listing also shows another folder's items, as Finder's do
/// (D117): Apple's own apps live on the read-only system volume, in
/// /System/Applications, yet Finder shows them in Applications and in its
/// Utilities. A merged item keeps its real URL, so opening, Get Info, Reveal
/// and every file operation act on the actual item (and fail where the system
/// volume refuses a write); a name present in both folders shows the listed
/// folder's own item.
struct FolderMerge {
    /// Keyed by the standardized path of the folder being listed.
    let sources: [String: URL]

    static let finder = FolderMerge(sources: [
        "/Applications": URL(fileURLWithPath: "/System/Applications", isDirectory: true),
        "/Applications/Utilities": URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
    ])

    /// The folder merged into `folder`'s listing, if any.
    func source(for folder: URL) -> URL? { sources[folder.standardizedFileURL.path] }

    /// Whether `item` is listed directly in `folder`: its parent is the
    /// folder, or the folder merged into it.
    func lists(_ item: URL, in folder: URL) -> Bool {
        let parent = item.deletingLastPathComponent().standardizedFileURL
        if parent == folder.standardizedFileURL { return true }
        return source(for: folder).map { parent == $0.standardizedFileURL } ?? false
    }
}

final class LocalFileProvider: FileProvider {
    private let fm = FileManager.default
    private let merge: FolderMerge

    init(merge: FolderMerge = .finder) { self.merge = merge }

    func listDirectory(_ url: URL) throws -> [FileItem] {
        // Foundation refuses to enumerate a symlink used as the directory
        // root (ENOTDIR). Resolve for reading, but retain the requested URL
        // spelling for item/history identity and later symlink-retarget checks.
        let directory = url.resolvingSymlinksInPath()
        var items = try fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: FileItem.resourceKeys,
            options: []
        ).compactMap { child in
            let itemURL = directory.path == url.path ? child : url.appendingPathComponent(child.lastPathComponent)
            return FileItem(url: itemURL)
        }
        // A missing or unreadable merged folder leaves the listing as it is.
        if let source = merge.source(for: url),
           let merged = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: FileItem.resourceKeys, options: []) {
            let names = Set(items.map(\.name))
            items += merged.filter { !names.contains($0.lastPathComponent) }.compactMap { FileItem(url: $0) }
        }
        return items
    }

    var homeURL: URL { fm.homeDirectoryForCurrentUser }

    /// Uses Finder's localized names ("Desktop" stays "Desktop" in a localized
    /// system, volumes show their volume name, etc.).
    func displayName(for url: URL) -> String {
        if url.path == "/" {
            if let name = try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName { return name }
        }
        return fm.displayName(atPath: url.path)
    }
}
