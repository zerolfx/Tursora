import AppKit

/// Spring-loaded folders. Hovering a drag over a folder row or icon opens it
/// after the system's own spring-loading delay (`com.apple.springing.delay`,
/// which AppKit reads and times for every `NSSpringLoadingDestination`), so
/// the user can drill into a tree without dropping first.
///
/// A view only asks its controller what is under the pointer, and the
/// controller says how that opens. No view touches the filesystem, and spring
/// loading never moves or copies anything — the drop that may follow is a drop
/// like any other.
protocol SpringLoadingHost: AnyObject {
    /// Nil where there is nothing that could ever open.
    func springTarget(at point: NSPoint) -> SpringTarget?
}

/// A folder under the pointer, and what opening it means there: the pane goes to
/// it, or a tree shows what is in it.
struct SpringTarget {
    let url: URL
    var isNavigable = true
    var isReadOnly = false
    let open: () -> Void

    func canOpen(for urls: [URL], sourceMask: NSDragOperation) -> Bool {
        DragAndDrop.canSpringLoad(into: url, isNavigable: isNavigable, isReadOnly: isReadOnly, urls: urls, sourceMask: sourceMask)
    }

    /// False, with nothing done, when a drag of `urls` may not open it.
    @discardableResult
    func open(for urls: [URL], sourceMask: NSDragOperation) -> Bool {
        guard canOpen(for: urls, sourceMask: sourceMask) else { return false }
        open()
        return true
    }
}

// MARK: - The two kinds of view

extension NSView {
    fileprivate func springLoadingOptions(_ host: Any?, _ info: NSDraggingInfo) -> NSSpringLoadingOptions {
        let target = (host as? SpringLoadingHost)?.springTarget(at: convert(info.draggingLocation, from: nil))
        return target?.canOpen(for: info.fileURLs, sourceMask: info.draggingSourceOperationMask) == true ? .enabled : .disabled
    }

    fileprivate func springLoad(_ host: Any?, _ activated: Bool, _ info: NSDraggingInfo) {
        // `false` is the de-activation half of a continuous spring load and the
        // end of a drag; neither should navigate.
        guard activated, let target = (host as? SpringLoadingHost)?.springTarget(at: convert(info.draggingLocation, from: nil)) else { return }
        target.open(for: info.fileURLs, sourceMask: info.draggingSourceOperationMask)
    }
}

/// The details list, the Places sidebar and the folder tree. The data source is
/// whichever controller owns it.
class SpringLoadingOutlineView: NSOutlineView, NSSpringLoadingDestination {
    func springLoadingEntered(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springLoadingOptions(dataSource, draggingInfo) }
    func springLoadingUpdated(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springLoadingOptions(dataSource, draggingInfo) }
    func springLoadingActivated(_ activated: Bool, draggingInfo: any NSDraggingInfo) { springLoad(dataSource, activated, draggingInfo) }
    func springLoadingHighlightChanged(_ draggingInfo: any NSDraggingInfo) {}
}

extension FileCollectionView: NSSpringLoadingDestination {
    public func springLoadingEntered(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springLoadingOptions(delegate, draggingInfo) }
    public func springLoadingUpdated(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions { springLoadingOptions(delegate, draggingInfo) }
    public func springLoadingActivated(_ activated: Bool, draggingInfo: any NSDraggingInfo) { springLoad(delegate, activated, draggingInfo) }
    public func springLoadingHighlightChanged(_ draggingInfo: any NSDraggingInfo) {}
}

// MARK: - What each place opens

extension FileViewController {
    fileprivate func springTarget(for item: FileItem) -> SpringTarget {
        SpringTarget(url: item.url, isNavigable: item.isNavigable, isReadOnly: isReadOnly) { [weak self] in self?.onSpringLoad?(item.url) }
    }
}

extension FileListViewController: SpringLoadingHost {
    func springTarget(at point: NSPoint) -> SpringTarget? { springTarget(atRow: tableView.row(at: point)) }
    func springTarget(atRow row: Int) -> SpringTarget? { item(atRow: row).map(springTarget(for:)) }
}

extension IconGridViewController: SpringLoadingHost {
    func springTarget(at point: NSPoint) -> SpringTarget? { collectionView.indexPathForItem(at: point).flatMap(springTarget(at:)) }
    func springTarget(at indexPath: IndexPath) -> SpringTarget? { item(at: indexPath).map(springTarget(for:)) }
}

extension SidebarViewController: SpringLoadingHost {
    func springTarget(at point: NSPoint) -> SpringTarget? { springTarget(atRow: outlineView.row(at: point)) }

    /// A place springs open by becoming the pane's location.
    func springTarget(atRow row: Int) -> SpringTarget? {
        guard let place = place(atRow: row) else { return nil }
        let url = place.url
        // Volumes and folders are navigable; a file or app favourite is not,
        // even though an app is a directory on disk.
        let isFolder = !place.opensAsFile && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        return SpringTarget(url: url, isNavigable: isFolder) { [weak self] in self?.onSpringLoad?(url) }
    }
}

extension FoldersPanelController: SpringLoadingHost {
    func springTarget(at point: NSPoint) -> SpringTarget? { springTarget(atRow: outlineView.row(at: point)) }

    /// A folder-tree node springs open by expanding in place, so the drag can
    /// carry on into a child without the pane navigating anywhere.
    func springTarget(atRow row: Int) -> SpringTarget? {
        guard let node = outlineView.item(atRow: row) as? FolderTreeModel.Node else { return nil }
        return SpringTarget(url: node.url) { [weak self] in self?.outlineView.expandItem(node) }
    }
}
