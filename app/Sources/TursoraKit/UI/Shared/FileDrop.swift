import AppKit

/// Files dropped on a folder, wherever that folder is drawn. A destination only
/// says which folder the pointer is on.
enum FileDrop {
    /// What a destination registers for. Without the second type AppKit never
    /// offers it a ZIP entry that has not been extracted yet (D101).
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, ArchiveEntryPromiseProvider.internalType]

    /// What the drop would do, told to AppKit within the mask of the drag (D70).
    static func validate(_ info: NSDraggingInfo, into folder: URL?) -> NSDragOperation {
        guard let folder else { return [] }
        return DragAndDrop.validationOperation(for: info.fileURLs, into: folder, sourceMask: info.draggingSourceOperationMask)
    }

    /// Hands the files on with the operation itself: a ⌘-drag was validated as
    /// `.generic` and moves here. False when the folder does not take them.
    static func accept(_ info: NSDraggingInfo, into folder: URL?, perform: (([URL], URL, NSDragOperation) -> Void)?) -> Bool {
        guard let folder else { return false }
        let urls = info.fileURLs
        let operation = DragAndDrop.dropOperation(for: urls, into: folder, sourceMask: info.draggingSourceOperationMask)
        guard !operation.isEmpty else { return false }
        perform?(urls, folder, operation)
        return true
    }
}

extension NSPasteboard {
    /// The file URLs on the pasteboard, or none. A ZIP entry this process
    /// promised but has not extracted yet comes as its logical URL first, so
    /// a drop copies it the way Copy to Other Pane does (D101).
    var fileURLs: [URL] {
        // Item by item, so an entry this process put there is read by its
        // logical URL and its file URL — a hand-off copy made on demand — is
        // never asked for.
        guard let items = pasteboardItems else { return [] }
        let own = ArchiveEntryPromiseProvider.logicalURLs(in: items)
        var urls: [URL] = []
        for (index, item) in items.enumerated() {
            if let logical = own[index] { urls.append(logical); continue }
            guard let string = item.string(forType: .fileURL), let url = URL(string: string), url.isFileURL else { continue }
            // A hand-off copy of an entry whose ZIP is still mounted is read as
            // the entry, so a drop or paste in Tursora copies from the ZIP —
            // and a folder dropped on the tab strip opens inside it (D103).
            if let logical = ArchiveHandoffStore.shared.logicalURL(forHandOff: url),
               ArchiveWorkspace.shared.locate(logical).isMounted {
                urls.append(logical)
            } else {
                urls.append(url.standardizedFileURL)
            }
        }
        return urls
    }
}

extension NSDraggingInfo {
    /// The dragged file URLs, or none.
    var fileURLs: [URL] { draggingPasteboard.fileURLs }
}
