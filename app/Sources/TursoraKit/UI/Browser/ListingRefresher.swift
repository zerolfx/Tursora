import Foundation

/// Keeps a pane's rows current: hears of changes from the disk and from other
/// panes, and lists again once a burst of them is over.
final class ListingRefresher {
    private unowned let pane: BrowserViewController
    private var watcher: DirectoryWatcher?
    private var pending: DispatchWorkItem?
    private var announcements: NotificationToken?

    init(pane: BrowserViewController) {
        self.pane = pane
        announcements = DirectoryChanges.observe { [weak self] in self?.directoriesChanged($0) }
    }

    /// Follows changes in `folder` alone; nil for rows no folder answers for.
    func watch(_ folder: URL?) {
        pending?.cancel()
        watcher = folder.map { DirectoryWatcher(directory: $0) { [weak self] paths in self?.fileSystemChanged(paths) } }
    }

    /// Coalesces bursts (a copy of many files is many events) into one reload.
    func schedule(after delay: TimeInterval = 0.15) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.pane.refreshPreservingSelection() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func fileSystemChanged(_ paths: [String]) {
        if paths.contains(where: isDisplaying) { schedule() }
    }

    private func directoriesChanged(_ change: DirectoryChange) {
        guard change.directories.contains(where: { isDisplaying($0.itemPath) }) else { return }
        pane.restorer.noteRenames(change.renames)
        schedule()
    }

    /// Folders whose contents are on screen: the directory plus any expanded subfolders.
    var displayedFolders: [URL] {
        if pane.isSearching {
            return Array(Set(pane.model.allNodes.map { $0.url.deletingLastPathComponent() }))
                + [pane.searchSession.request?.effectiveRootURL].compactMap { $0 }
        }
        return [pane.currentURL].compactMap { $0 } + pane.fileList.expandedFolderURLs + pane.fileView.displayedDirectoryURLs
    }

    /// FSEvents reports real paths (/private/var/…) even when we watch through
    /// a symlink (/var/…), so compare with symlinks resolved on both sides. The
    /// changed item can be a link itself, which resolves to somewhere else, or
    /// be gone, which resolves to nothing; its folder is resolved apart from it.
    func isDisplaying(_ path: String) -> Bool {
        let item = URL(fileURLWithPath: path)
        let real = item.resolvingSymlinksInPath().path
        let parent = item.deletingLastPathComponent().resolvingSymlinksInPath().path
        if pane.isSearching, let root = pane.searchSession.request?.effectiveRootURL.resolvingSymlinksInPath().path {
            return [real, parent].contains { $0.isPath(atOrInside: root) }
        }
        let folders = Set(displayedFolders.map { $0.resolvingSymlinksInPath().path })
        return folders.contains(real) || folders.contains((real as NSString).deletingLastPathComponent) || folders.contains(parent)
    }
}
