import AppKit
import UniformTypeIdentifiers

/// The menu of a right click in a pane. Its rows keep the files they were built
/// for: search results can move while the menu is open, and AppKit closes a
/// menu before it sends the action.
final class FileContextMenu: NSMenu, NSMenuDelegate {
    private weak var pane: BrowserViewController?
    private var isOpen = false

    init(pane: BrowserViewController) {
        self.pane = pane
        super.init(title: "")
    }
    required init(coder: NSCoder) { fatalError() }

    /// Builds itself for whatever was clicked, each time it opens.
    func followClicks() { delegate = self }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if !isOpen, let pane { build(for: pane.fileView.clickedItems) }
    }
    func menuWillOpen(_ menu: NSMenu) { isOpen = true }
    func menuDidClose(_ menu: NSMenu) { isOpen = false }

    /// No items is a click beside them, about the folder itself.
    func build(for items: [FileItem]) {
        removeAllItems()
        guard let pane else { return }
        if pane.isBrowsingArchive { addArchiveRows(items, pane) }
        else if pane.isBrowsingTrash { addTrashRows(items, pane) }
        else if !items.isEmpty { addItemRows(items, pane) }
        else if pane.isSearching { addSearchRows(pane) }
        else { addFolderRows(pane) }
    }

    // MARK: - Contents

    private func addItemRows(_ items: [FileItem], _ pane: BrowserViewController) {
        let single = items.count == 1 ? items[0] : nil
        func add(_ command: FileCommand) { self.add(command, items, pane) }
        if pane.isSearching {
            add(.revealInEnclosingFolder)
            addItem(.separator())
        }
        add(.open)
        if let single, single.isPackage, single.isDirectory { add(.showPackageContents) }
        if let single, !single.isNavigable { addOpenWith(single, pane) }
        addOpenInRows(items, pane)
        if pane.host?.isSplit == true {
            addItem(.separator())
            add(.copyToOtherPane)
            add(.moveToOtherPane)
        }
        addItem(.separator())
        add(.quickLook)
        add(.getInfo)
        if pane.canModifyCurrentLocation { add(.newFolderWithSelection) }
        add(.rename)
        add(.duplicate)
        if pane.canModifyCurrentLocation { add(.compress) }
        if FileCommand.extract.isEnabled(for: items, in: pane) { add(.extract) }
        add(.trash)
        addItem(.separator())
        add(.cut)
        add(.copy)
        addItem(.separator())
        add(.copyPath)
        if let single, single.isNavigable { addFavouriteRow(single.url, pane) }
    }

    private func addFolderRows(_ pane: BrowserViewController) {
        add(.newFolder, [], pane)
        add(.getInfo, [], pane)
        add(.paste, [], pane)
        addItem(.separator())
        addViewRows(pane)
        if let url = pane.currentURL { addFavouriteRow(url, pane) }
    }

    private func addSearchRows(_ pane: BrowserViewController) {
        addRow("Search…") { [weak pane] in pane?.showSearch() }
        addRow("Reload") { [weak pane] in pane?.reload() }
        addRow("Close Search") { [weak pane] in pane?.closeSearch() }
        addSortMenu(pane)
    }

    private func addArchiveRows(_ items: [FileItem], _ pane: BrowserViewController) {
        if !items.isEmpty {
            add(.open, items, pane)
            if items.count == 1, !items[0].isNavigable, items[0].canAccess { addOpenWith(items[0], pane) }
            addOpenInRows(items, pane)
            add(.quickLook, items, pane)
            add(.copy, items, pane)
            if pane.host?.isSplit == true { add(.copyToOtherPane, items, pane) }
            add(.copyPath, items, pane)
            addItem(.separator())
        }
        addViewRows(pane)
    }

    /// Finder's Trash menu: no New Folder, Paste, Rename, Duplicate or
    /// Compress; Put Back and Empty Trash… instead.
    private func addTrashRows(_ items: [FileItem], _ pane: BrowserViewController) {
        guard !items.isEmpty else {
            add(.getInfo, [], pane)
            add(.emptyTrash, [], pane)
            addItem(.separator())
            addViewRows(pane)
            return
        }
        add(.open, items, pane)
        addItem(.separator())
        for command in [FileCommand.putBack, .quickLook, .getInfo, .copy, .copyPath] { add(command, items, pane) }
        addItem(.separator())
        add(.deleteImmediately, items, pane)
        add(.emptyTrash, items, pane)
    }

    // MARK: - Rows

    private func add(_ command: FileCommand, _ items: [FileItem], _ pane: BrowserViewController) {
        let row = addRow(command.title(for: items, in: pane), symbol: command.symbol,
                         enabled: command.isEnabled(for: items, in: pane)) { [weak pane] in
            guard let pane, command.isEnabled(for: items, in: pane) else { return }
            if command.startsFromSelection(of: items) { pane.fileView.select(urls: items.map(\.url)) }
            command.perform(on: items, in: pane)
        }
        row.toolTip = command.tooltip(for: items, in: pane)
    }

    private func addOpenInRows(_ items: [FileItem], _ pane: BrowserViewController) {
        let folders = items.filter(\.isNavigable)
        guard !folders.isEmpty else { return }
        add(.openInNewTab, folders, pane)
        guard folders.count == 1 else { return }
        add(.openInNewWindow, folders, pane)
        add(.openInOtherPane, folders, pane)
    }

    private func addViewRows(_ pane: BrowserViewController) {
        addRow("Reload", symbol: "arrow.clockwise") { [weak pane] in pane?.reload() }
        addRow("Show Hidden Files", checked: pane.showsHiddenFiles) { [weak pane] in pane?.showsHiddenFiles.toggle() }
        addSortMenu(pane)
    }

    private func addFavouriteRow(_ url: URL, _ pane: BrowserViewController) {
        guard let places = pane.host?.places else { return }
        addItem(.separator())
        if places.isFavourite(url) {
            addRow("Remove from Favourites", symbol: "star.slash") { places.removeFavourite(url) }
        } else {
            addRow("Add to Favourites", symbol: "star") { places.addFavourite(url) }
        }
    }

    private func addSortMenu(_ pane: BrowserViewController) {
        let menu = addSubmenu("Sort By"), model = pane.model
        for key in DirectoryModel.SortKey.allCases {
            menu.addRow(key.title, checked: model.sortKey == key) { [weak pane] in
                pane?.setSort(key: key, ascending: pane?.model.ascending ?? true)
            }
        }
        menu.addItem(.separator())
        menu.addRow("Ascending", checked: model.ascending) { [weak pane] in
            guard let pane else { return }
            pane.setSort(key: pane.model.sortKey, ascending: !pane.model.ascending)
        }
    }

    /// An archive entry not yet extracted has a location that exists nowhere,
    /// so the applications are the ones for its type. A package's type is the
    /// one its folder conforms to (`com.apple.rtfd`), which the row carries.
    private func addOpenWith(_ item: FileItem, _ pane: BrowserViewController) {
        let workspace = NSWorkspace.shared, type = item.contentType ?? .data
        let file = item.isArchiveEntry ? item.publishedContentURL : item.url
        let preferred = file.map(workspace.urlForApplication(toOpen:)) ?? workspace.urlForApplication(toOpen: type)
        var apps = file.map(workspace.urlsForApplications(toOpen:)) ?? workspace.urlsForApplications(toOpen: type)
        if let preferred {
            apps.removeAll { $0 == preferred }
            apps.insert(preferred, at: 0)
        }
        let menu = addSubmenu("Open With")
        for app in apps.prefix(20) {
            let name = FileManager.default.displayName(atPath: app.path)
            let row = menu.addRow(app == preferred ? "\(name) (default)" : name) { [weak pane] in pane?.open(item, with: app) }
            row.image = .fileIcon(app, size: 16)
            if app == preferred, apps.count > 1 { menu.addItem(.separator()) }
        }
        if apps.isEmpty { menu.addRow("No Applications", enabled: false) {} }
    }
}
