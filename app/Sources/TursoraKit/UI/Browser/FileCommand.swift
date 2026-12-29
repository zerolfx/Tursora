import AppKit

/// A command on files: its wording, when it applies and what it does. The menu
/// bar, the toolbar's More menu, the context menu, the shortcuts and the
/// command palette all ask here, so they agree about every command.
///
/// `items` is what the command is about: the clicked items for a context menu,
/// the selection everywhere else.
enum FileCommand: String, CaseIterable {
    case newFolder, newFolderWithSelection
    case open, openInNewTab, openInNewWindow, openInOtherPane, showPackageContents, revealInEnclosingFolder
    case quickLook, getInfo
    case rename, duplicate, compress, extract
    case trash, putBack, deleteImmediately, emptyTrash
    case cut, copy, copyPath, paste, moveItemsHere
    case copyToOtherPane, moveToOtherPane

    func title(for items: [FileItem], in pane: BrowserViewController) -> String {
        switch self {
        case .newFolder: return "New Folder"
        case .newFolderWithSelection: return "New Folder with Selection"
        case .open: return "Open"
        case .openInNewTab:
            let folders = items.filter(\.isNavigable).count
            return folders == 1 ? "Open in New Tab" : "Open in \(folders) New Tabs"
        case .openInNewWindow: return "Open in New Window"
        case .openInOtherPane: return pane.host?.isSplit == true ? "Open in Other Pane" : "Open in New Pane"
        case .showPackageContents: return "Show Package Contents"
        case .revealInEnclosingFolder: return "Reveal in Enclosing Folder"
        case .quickLook: return "Quick Look"
        case .getInfo: return "Get Info"
        // Finder's plural wording for several items.
        case .rename: return BatchRename.menuTitle(count: items.count)
        case .duplicate: return "Duplicate"
        case .compress:
            return items.count == 1 ? "Compress “\(items[0].url.lastPathComponent)”"
                : items.isEmpty ? "Compress" : "Compress \(items.count) Items"
        case .extract: return "Extract"
        case .trash: return "Move to Trash"
        case .putBack: return TrashLocation.putBackTitle
        case .deleteImmediately: return "Delete Immediately…"
        case .emptyTrash: return TrashLocation.emptyTrashMenuTitle
        case .cut: return "Cut"
        case .copy: return "Copy"
        case .copyPath: return items.count == 1 ? "Copy Path" : "Copy Paths"
        case .paste: return "Paste"
        case .moveItemsHere: return "Move Items Here"
        case .copyToOtherPane: return "Copy to Other Pane"
        case .moveToOtherPane: return "Move to Other Pane"
        }
    }

    var symbol: String? {
        switch self {
        case .newFolder, .newFolderWithSelection: return "folder.badge.plus"
        case .quickLook: return "eye"
        case .getInfo: return "info.circle"
        case .rename: return "pencil"
        case .duplicate: return "plus.square.on.square"
        case .compress, .extract: return "doc.zipper"
        case .trash, .deleteImmediately: return "trash"
        case .putBack: return "arrow.uturn.backward"
        case .emptyTrash: return "trash.slash"
        case .cut: return "scissors"
        case .copy, .copyPath: return "document.on.document|doc.on.doc"
        case .paste: return "document.on.clipboard|doc.on.clipboard"
        case .open, .openInNewTab, .openInNewWindow, .openInOtherPane, .showPackageContents, .revealInEnclosingFolder,
             .moveItemsHere, .copyToOtherPane, .moveToOtherPane: return nil
        }
    }

    /// Pure: read from the rows, never the disk and never the archive tool,
    /// because menus, the toolbar and the palette ask it constantly (D98).
    func isEnabled(for items: [FileItem], in pane: BrowserViewController) -> Bool {
        switch self {
        case .newFolder: return pane.canModifyCurrentLocation
        case .newFolderWithSelection:
            return pane.canModifyCurrentLocation && !items.isEmpty && items.allSatisfy { !$0.isArchiveEntry && $0.canAccess }
        case .open, .quickLook, .copy: return !pane.isPreparingArchive && items.contains(where: \.canAccess)
        case .copyToOtherPane:
            return !pane.isPreparingArchive && items.contains(where: \.canAccess) && pane.host?.canTransferToOtherPane == true
        case .openInNewTab, .openInNewWindow, .openInOtherPane: return items.contains(where: \.isNavigable)
        case .showPackageContents:
            return !pane.isPreparingArchive && !pane.isBrowsingTrash && !pane.isBrowsingArchive
                && items.count == 1 && items[0].isPackage && items[0].isDirectory
        case .revealInEnclosingFolder: return pane.isSearching && items.count == 1
        case .getInfo: return !infoTargets(for: items, in: pane).isEmpty
        case .rename, .duplicate, .trash, .cut:
            return pane.canModifySelectedItems && !pane.isBrowsingTrash && !items.isEmpty
        case .deleteImmediately: return pane.canModifySelectedItems && !items.isEmpty
        case .moveToOtherPane:
            return pane.canModifySelectedItems && !items.isEmpty && pane.host?.canTransferToOtherPane == true
        case .compress: return pane.canModifyCurrentLocation && !items.isEmpty
        case .extract:
            return pane.canModifyCurrentLocation && !items.isEmpty
                && items.allSatisfy { !$0.isDirectory && FileOperations.canExtractArchive($0.url) }
        case .putBack: return pane.putBackEnablement(for: items.map(\.url)).enabled
        case .emptyTrash: return pane.canEmptyTrash
        case .copyPath: return !items.isEmpty
        case .paste:
            return pane.canModifyCurrentLocation
                && NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        case .moveItemsHere:
            let urls = FileClipboard.contents.urls
            return pane.canModifyCurrentLocation && !urls.isEmpty && !urls.contains(where: ArchiveReader.isEntry)
        }
    }

    /// Why the command does not apply, where it says.
    func tooltip(for items: [FileItem], in pane: BrowserViewController) -> String? {
        self == .putBack ? pane.putBackEnablement(for: items.map(\.url)).tooltip : nil
    }

    /// Whether the command goes on from the selection, so that a menu has to
    /// select what was clicked first: Quick Look steps through it, and Move to
    /// Trash selects the item after it.
    func startsFromSelection(of items: [FileItem]) -> Bool {
        switch self {
        case .quickLook, .duplicate, .trash, .putBack: return true
        case .rename: return items.count > 1
        default: return false
        }
    }

    func perform(on items: [FileItem], in pane: BrowserViewController) {
        let urls = items.map(\.url)
        switch self {
        case .newFolder: pane.newFolder()
        case .newFolderWithSelection: pane.createFolder(containing: urls)
        case .open: items.forEach(pane.open)
        case .openInNewTab: items.filter(\.isNavigable).forEach { pane.host?.openInNewTab($0.url, activate: false) }
        case .openInNewWindow: items.first(where: \.isNavigable).map { pane.host?.openInNewWindow($0.url) }
        case .openInOtherPane: items.first(where: \.isNavigable).map { pane.host?.openInOtherPane($0.url) }
        case .showPackageContents: pane.navigate(to: urls[0])
        case .revealInEnclosingFolder: pane.revealSearchResult(urls[0])
        case .quickLook: pane.toggleQuickLook()
        case .getInfo: InfoWindowController.show(for: infoTargets(for: items, in: pane), relativeTo: pane.view.window)
        case .rename:
            // Finder: several items go to the batch sheet, one is edited in place.
            if items.count == 1 { pane.fileView.beginRename(item: items[0]) } else { pane.presentBatchRename(for: items) }
        case .duplicate: pane.duplicateInPlace(urls)
        case .compress: pane.compress(urls)
        case .extract: pane.extract(urls)
        case .trash: pane.trash(urls)
        case .putBack: pane.putBack(urls)
        case .deleteImmediately: pane.deleteImmediately(urls)
        case .emptyTrash: pane.emptyTrash(completion: nil)
        case .cut: pane.putOnPasteboard(urls, cut: true)
        case .copy: pane.copyItems(items)
        case .copyPath: pane.copyPaths(of: urls)
        case .paste: pane.pasteFiles(forceMove: false)
        case .moveItemsHere: pane.pasteFiles(forceMove: true)
        // Logical URLs: the transfer brings an archive entry's bytes itself.
        case .copyToOtherPane: pane.host?.transferToOtherPane(items.filter(\.canAccess).map(\.url), move: false)
        case .moveToOtherPane: pane.host?.transferToOtherPane(urls, move: true)
        }
    }

    /// A click beside the items is about the selection, or the folder itself.
    private func infoTargets(for items: [FileItem], in pane: BrowserViewController) -> [URL] {
        items.isEmpty || pane.isBrowsingArchive ? pane.infoTargets : items.map(\.url)
    }

    /// The action that runs the command on the selection, or nil without one.
    /// The names are also the IDs saved shortcuts are stored under.
    private var menuAction: Selector? {
        switch self {
        case .newFolder: return #selector(MainWindowController.newFolder(_:))
        case .newFolderWithSelection: return #selector(BrowserViewController.newFolderWithSelection(_:))
        case .open: return #selector(MainWindowController.openSelection(_:))
        case .showPackageContents: return #selector(BrowserViewController.showPackageContents(_:))
        case .quickLook: return #selector(BrowserViewController.quickLook(_:))
        case .getInfo: return #selector(BrowserViewController.getInfo(_:))
        case .rename: return #selector(BrowserViewController.renameSelection(_:))
        case .duplicate: return #selector(BrowserViewController.duplicate(_:))
        case .compress: return #selector(MainWindowController.compressSelection(_:))
        case .extract: return #selector(MainWindowController.extractSelection(_:))
        case .trash: return #selector(BrowserViewController.moveToTrash(_:))
        case .putBack: return #selector(BrowserViewController.putBackSelection(_:))
        case .deleteImmediately: return #selector(BrowserViewController.deletePermanently(_:))
        case .emptyTrash: return #selector(BrowserViewController.emptyTrash(_:))
        case .cut: return #selector(BrowserViewController.cut(_:))
        case .copy: return #selector(BrowserViewController.copy(_:))
        case .paste: return #selector(BrowserViewController.paste(_:))
        case .moveItemsHere: return #selector(BrowserViewController.moveItemsHere(_:))
        case .copyToOtherPane: return #selector(BrowserViewController.copyToOtherPane(_:))
        case .moveToOtherPane: return #selector(BrowserViewController.moveToOtherPane(_:))
        case .openInNewTab, .openInNewWindow, .openInOtherPane, .revealInEnclosingFolder, .copyPath: return nil
        }
    }

    /// The command that titles and enables a row of the menu bar.
    init?(menuAction: Selector?) {
        guard let menuAction, let command = Self.allCases.first(where: { $0.menuAction == menuAction }) else { return nil }
        self = command
    }

    /// Menu-bar commands that must not replace the selection, or act on it,
    /// while a path or name is being typed or the sidebar is in use.
    fileprivate var needsFileViewFocus: Bool {
        [.newFolderWithSelection, .showPackageContents, .moveItemsHere].contains(self)
    }
}

extension FileCommand {
    /// Titles and enables a row that acts on the pane's selection.
    func validate(_ row: NSMenuItem, in pane: BrowserViewController) -> Bool {
        let items = pane.fileView.selectedItems
        row.title = title(for: items, in: pane)
        row.toolTip = tooltip(for: items, in: pane)
        return pane.canRun(self)
    }

    /// Runs on the pane's selection, unless the command does not apply now.
    func run(in pane: BrowserViewController) {
        if pane.canRun(self) { perform(on: pane.fileView.selectedItems, in: pane) }
    }
}

extension BrowserViewController {
    /// Whether `command` applies to what is selected now.
    func canRun(_ command: FileCommand) -> Bool {
        command.isEnabled(for: fileView.selectedItems, in: self) && (!command.needsFileViewFocus || hasFileViewFocus)
    }
}
