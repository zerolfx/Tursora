import Foundation

extension Notification.Name {
    /// Posted after an in-app file operation with userInfo["directories"]: [URL]
    /// so every pane showing one of them refreshes at once, without waiting
    /// for FSEvents. Renames add userInfo["renames"]: [URL: URL], old to new.
    static let tursoraDirectoriesChanged = Notification.Name("tursora.directoriesChanged")
}

/// What one file operation changed, as its listeners read it.
struct DirectoryChange {
    let directories: [URL]
    /// Old path to new URL, so that a listener can follow an item to its new
    /// name (a pane keeps it selected, an Info window keeps showing it). By
    /// path: a listed folder's URL ends in a slash and one a rename built does
    /// not, and those two are not equal.
    let renames: [String: URL]

    init?(_ note: Notification) {
        guard let directories = note.userInfo?["directories"] as? [URL] else { return nil }
        self.directories = directories
        renames = Dictionary((note.userInfo?["renames"] as? [URL: URL] ?? [:]).map { ($0.key.path, $0.value) },
                             uniquingKeysWith: { first, _ in first })
    }
}

enum DirectoryChanges {
    /// The renames of one operation travel together. In a chain or a swap one
    /// item's new name is another's old one, so applying them one by one would
    /// carry an item past its own new name.
    static func post(_ urls: [URL], renames: [(from: URL, to: URL)] = []) {
        let dirs = Set(urls.map { $0.standardizedFileURL })
        guard !dirs.isEmpty else { return }
        var info: [String: Any] = ["directories": Array(dirs)]
        if !renames.isEmpty {
            info["renames"] = Dictionary(renames.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
        }
        NotificationCenter.default.post(name: .tursoraDirectoriesChanged, object: nil, userInfo: info)
    }

    /// The handler runs before `post` returns, on its thread.
    static func observe(_ handler: @escaping (DirectoryChange) -> Void) -> NotificationToken {
        NotificationCenter.default.observe(.tursoraDirectoriesChanged) { note in DirectoryChange(note).map(handler) }
    }
}
