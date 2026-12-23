import AppKit

/// Finder's drag behaviours: what a drop does, which hovered target may spring
/// open, how a ⌘-drag's narrowed mask is reported back to AppKit, and which
/// drag-source masks the file views offer.
///
/// Everything here is a pure function of its arguments (plus the archive
/// registry, which answers whether a location is a read-only ZIP snapshot), so
/// a headless run can check the rules without driving AppKit's own timers.
enum DragAndDrop {

    // MARK: - Drag-source masks

    /// What a file view offers while it is the drag source.
    ///
    /// AppKit narrows this mask by the modifier the user holds, and the
    /// destination sees only the narrowed value in
    /// `NSDraggingInfo.draggingSourceOperationMask`: ⌥ leaves `.copy`, ⌃
    /// leaves `.link` and ⌘ leaves `.generic`. `.generic` is therefore part of
    /// the offer so a ⌘-drag narrows to something rather than to nothing;
    /// without it a ⌘-drag ends with an empty mask and every destination
    /// refuses the drop.
    ///
    /// Read-only sources (archive entries) still offer `.copy` alone: their
    /// contents may be copied out but never moved, so ⌘ and ⌃ correctly
    /// narrow to nothing there.
    static func sourceMask(readOnly: Bool, local: Bool) -> NSDragOperation {
        if readOnly { return .copy }
        return local ? [.copy, .move, .generic] : [.copy, .move, .link, .generic]
    }

    // MARK: - The drop rule

    /// Finder's drop rule, shared by the list, grid, sidebar, folder tree, tab
    /// strip and breadcrumb: ⌥ forces a copy, ⌘ forces a move even across
    /// volumes, otherwise the same volume moves and another volume copies; a
    /// drop onto an item's own folder or onto itself does nothing. A plain drop
    /// on the Trash moves there from any volume. A ZIP is browsed, never
    /// written to, so nothing is accepted inside one.
    ///
    /// AppKit narrows the drag source's mask by the held modifier, so the
    /// modifiers arrive here as the mask itself: `.copy` for ⌥ and `.generic`
    /// for ⌘ (see `sourceMask(readOnly:local:)`).
    static func dropOperation(for urls: [URL], into destination: URL, sourceMask: NSDragOperation,
                              merge: FolderMerge = .finder) -> NSDragOperation {
        guard !urls.isEmpty, !ArchiveWorkspace.shared.locate(destination).isMounted else { return [] }
        if urls.contains(where: { $0.isSameItem(as: destination) }) { return [] }
        // An app merged into Applications from the system volume is already
        // "there": dropping it back on the same pane must not copy it (D117).
        let alreadyThere = urls.allSatisfy { merge.lists($0, in: destination) }
        if sourceMask == .copy { return .copy }
        if alreadyThere { return [] }
        if sourceMask == .generic { return .move }      // ⌘ moves, whatever the volumes
        // Move to Trash, which copies nothing across volumes either.
        if TrashLocation.isTrashDirectory(destination) { return .move }
        return sameVolume(urls[0], destination) ? .move : .copy
    }

    /// `destination` may be a link to a folder on another volume, and that folder
    /// receives the files. A dragged link is itself the item, so it is not followed.
    private static func sameVolume(_ item: URL, _ destination: URL) -> Bool {
        let ka: Set<URLResourceKey> = [.volumeIdentifierKey]
        guard let va = try? item.resourceValues(forKeys: ka).volumeIdentifier,
              let vb = try? destination.resolvingSymlinksInPath().resourceValues(forKeys: ka).volumeIdentifier else { return false }
        return va.isEqual(vb)
    }

    /// AppKit hands a ⌘-drag's destination the narrowed mask `.generic`. A
    /// validation method must answer inside that mask or the destination stops
    /// accepting the drag, so report `.generic` where the shared rule decided
    /// on a move. `BrowserViewController.dropFiles` treats every operation
    /// that is not `.copy` as a move, so the work performed is unchanged.
    static func validationOperation(_ operation: NSDragOperation, sourceMask: NSDragOperation) -> NSDragOperation {
        (sourceMask == .generic && operation == .move) ? .generic : operation
    }

    /// Convenience for a drop destination: the shared rule, reported inside
    /// the mask AppKit narrowed to.
    static func validationOperation(for urls: [URL], into destination: URL,
                                    sourceMask: NSDragOperation) -> NSDragOperation {
        validationOperation(dropOperation(for: urls, into: destination, sourceMask: sourceMask),
                            sourceMask: sourceMask)
    }

    // MARK: - Spring-loaded folders

    /// Whether hovering `destination` with `urls` may spring that target open.
    ///
    /// Finder's `com.apple.springing.*` preferences switch it on and set the
    /// delay; AppKit reads them and times the hover itself.
    ///
    /// Spring loading follows the drop rule: a target springs open exactly
    /// where a drop would be accepted. On top of that it never fires on a
    /// file, on a read-only pane, or on the folder the dragged items already
    /// live in — those are either impossible destinations or navigation the
    /// user did not ask for. The last is asked separately, because the drop rule
    /// answers a ⌥-drag with `.copy` even inside the items' own folder.
    static func canSpringLoad(into destination: URL?, isNavigable: Bool, isReadOnly: Bool,
                              urls: [URL], sourceMask: NSDragOperation) -> Bool {
        guard let destination, isNavigable, !isReadOnly, !urls.isEmpty else { return false }
        if urls.allSatisfy({ FolderMerge.finder.lists($0, in: destination.standardizedFileURL) }) { return false }
        return !dropOperation(for: urls, into: destination, sourceMask: sourceMask).isEmpty
    }
}
