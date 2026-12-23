import AppKit

/// The grid with the keys and clicks a file view needs, ⌘-scroll / pinch zoom,
/// and a context menu that targets what was clicked.
final class FileCollectionView: NSCollectionView {
    weak var fileView: FileViewController?
    private(set) var clickedIndexPath: IndexPath?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        fileView?.backingScaleMayHaveChanged()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        fileView?.backingScaleMayHaveChanged()
    }

    override func scrollWheel(with event: NSEvent) {
        if fileView?.handleScroll(event) != true { super.scrollWheel(with: event) }
    }
    override func magnify(with event: NSEvent) { fileView?.handleMagnify(event) }
    override func keyDown(with event: NSEvent) {
        if fileView?.handleKey(event) != true { super.keyDown(with: event) }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            fileView?.onFocus?()
            refreshSelectionEmphasis()
        }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { refreshSelectionEmphasis() }
        return ok
    }

    private func refreshSelectionEmphasis() {
        for path in indexPathsForVisibleItems() { (item(at: path) as? FileCollectionItem)?.refreshAppearance() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        clickedIndexPath = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        if let clickedIndexPath, !selectionIndexPaths.contains(clickedIndexPath) {
            selectionIndexPaths = [clickedIndexPath]
            delegate?.collectionView?(self, didSelectItemsAt: [clickedIndexPath])
        }
        return menu
    }
}
