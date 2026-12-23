import AppKit
@testable import TursoraKit

/// Finder's drag-and-drop behaviours: the drag-source masks and the ⌘ (generic)
/// branch of the shared drop rule, breadcrumb segments as drop targets, and
/// spring-loaded folders in the list, the grid, the Places sidebar and the
/// folder tree.
///
/// AppKit owns the spring-loading hover timer and the modifier that narrows a
/// drag's source mask, so a headless run cannot produce either. The pure rules
/// are checked as functions, and the UI path is driven through what AppKit's
/// callbacks use (`springTarget(atRow:)`, `performDrop(urls:sourceMask:onSegment:)`)
/// with the mask AppKit would have handed over.
@MainActor
enum DragAndDropSmokeTests: FileSuite {
    nonisolated static let name = "Drag and drop"
    nonisolated static let checkPrefix = "drag and drop: "

    /// What a drag of Tursora's own offers while no modifier is held.
    private static let plain: NSDragOperation = [.copy, .move, .generic]
    /// Wide enough that every breadcrumb segment is visible.
    private static let windowSize = NSSize(width: 1280, height: 720)

    static func run() async throws {
        pureMasks()
        try pureDropRule()
        try pureTrashDrop()
        try await archiveRefusesDrops()
        try pureSpringLoading()
        for mode: ViewMode in [.details, .icons] {
            try await breadcrumbDrops(mode: mode)
            try await springLoadedFolders(mode: mode)
        }
        for mode in ViewMode.allCases { try await fileViewDrops(mode: mode) }
        try await sidebarAndFolderTree()
    }

    // MARK: - Pure: drag-source masks

    /// `NSDragging.h` on this machine declares the operations (copy 1, link 2,
    /// generic 4, move 16) but documents no modifier mapping; the ⌥/⌃/⌘
    /// narrowing is AppKit behaviour, so the only thing a source can do is
    /// offer `.generic` as well and read the narrowed mask back.
    private static func pureMasks() {
        check("a writable local drag offers copy, move and generic",
              DragAndDrop.sourceMask(readOnly: false, local: true) == [.copy, .move, .generic])
        check("a writable external drag also offers link",
              DragAndDrop.sourceMask(readOnly: false, local: false) == [.copy, .move, .link, .generic])
        check("a read-only source still offers copy alone, locally",
              DragAndDrop.sourceMask(readOnly: true, local: true) == .copy)
        check("a read-only source still offers copy alone, externally",
              DragAndDrop.sourceMask(readOnly: true, local: false) == .copy)
        check("⌘ over a read-only source narrows to nothing",
              DragAndDrop.sourceMask(readOnly: true, local: true).intersection(.generic).isEmpty)

        check("a ⌘-drag's move is reported back inside its narrowed mask",
              DragAndDrop.validationOperation(.move, sourceMask: .generic) == .generic)
        check("an ordinary move is reported unchanged",
              DragAndDrop.validationOperation(.move, sourceMask: plain) == .move)
        check("a ⌥-drag's copy is reported unchanged",
              DragAndDrop.validationOperation(.copy, sourceMask: .copy) == .copy)
        check("a refused drop stays refused",
              DragAndDrop.validationOperation([], sourceMask: .generic).isEmpty)
    }

    // MARK: - Pure: the shared drop rule with ⌘

    private static func pureDropRule() throws {
        let workspace = try SmokeWorkspace("drop-rule")
        defer { workspace.remove() }
        let home = try workspace.folder("Rules"), sibling = try workspace.folder("Sibling")
        let note = try workspace.file("Rules/note.txt")
        // A destination that does not exist has no volume identifier, so
        // `sameVolume` is false — the stand-in for "another volume" that a
        // headless run can rely on without mounting anything.
        let otherVolume = workspace.root.appendingPathComponent("NotMounted/Inbox")

        check("plain drag onto the same volume moves",
              DragAndDrop.dropOperation(for: [note], into: sibling, sourceMask: plain) == .move)
        check("plain drag onto another volume copies",
              DragAndDrop.dropOperation(for: [note], into: otherVolume, sourceMask: plain) == .copy)
        // Every Mac mounts Preboot as a volume of its own. Nothing is written there.
        let linkedVolume = workspace.root.appendingPathComponent("LinkedVolume")
        let linkedSibling = workspace.root.appendingPathComponent("LinkedSibling")
        try FileManager.default.createSymbolicLink(atPath: linkedVolume.path, withDestinationPath: "/System/Volumes/Preboot")
        try FileManager.default.createSymbolicLink(at: linkedSibling, withDestinationURL: sibling)
        check("plain drag onto a link to another volume copies",
              DragAndDrop.dropOperation(for: [note], into: linkedVolume, sourceMask: plain) == .copy)
        check("plain drag onto a link to the same volume moves",
              DragAndDrop.dropOperation(for: [note], into: linkedSibling, sourceMask: plain) == .move)
        check("a dragged link belongs to the volume it lies on, not the one it names",
              DragAndDrop.dropOperation(for: [linkedVolume], into: sibling, sourceMask: plain) == .move)
        check("⌥ forces a copy on the same volume",
              DragAndDrop.dropOperation(for: [note], into: sibling, sourceMask: .copy) == .copy)
        check("⌘ moves on the same volume",
              DragAndDrop.dropOperation(for: [note], into: sibling, sourceMask: .generic) == .move)
        check("⌘ moves across volumes too",
              DragAndDrop.dropOperation(for: [note], into: otherVolume, sourceMask: .generic) == .move)
        check("⌘ onto the item's own folder is still a no-op",
              DragAndDrop.dropOperation(for: [note], into: home, sourceMask: .generic).isEmpty)
        check("⌘ onto the item itself is still a no-op",
              DragAndDrop.dropOperation(for: [sibling], into: sibling, sourceMask: .generic).isEmpty)
        check("an empty drag is refused whatever the modifier",
              DragAndDrop.dropOperation(for: [], into: sibling, sourceMask: .generic).isEmpty)
        check("the ⌘ branch reports itself as generic to AppKit",
              DragAndDrop.validationOperation(for: [note], into: sibling, sourceMask: .generic) == .generic)
        check("an ordinary drag still reports move to AppKit",
              DragAndDrop.validationOperation(for: [note], into: sibling, sourceMask: plain) == .move)
    }

    /// Dropping on the Trash is Move to Trash, which has no copy across
    /// volumes; only a drag that offers nothing but a copy stays one.
    private static func pureTrashDrop() throws {
        let workspace = try SmokeWorkspace("drop-trash")
        defer { workspace.remove() }
        let note = try workspace.file("Rules/note.txt")
        let otherVolume = workspace.root.appendingPathComponent("NotMounted/Trash")
        TrashLocation.userTrashOverride = otherVolume
        defer { TrashLocation.userTrashOverride = nil }
        check("a drag from another volume moves to the Trash",
              DragAndDrop.dropOperation(for: [note], into: otherVolume, sourceMask: plain) == .move)
        check("a copy-only drag onto the Trash stays a copy",
              DragAndDrop.dropOperation(for: [note], into: otherVolume, sourceMask: .copy) == .copy)
        check("a folder inside the Trash follows the ordinary rule",
              DragAndDrop.dropOperation(for: [note], into: otherVolume.appendingPathComponent("inner"), sourceMask: plain) == .copy)
    }

    /// The rule itself refuses, so a view needs no check of its own.
    private static func archiveRefusesDrops() async throws {
        let workspace = try SmokeWorkspace("drop-archive")
        defer { workspace.remove() }
        let note = try workspace.file("note.txt")
        _ = try workspace.file("Packed/inner/leaf.txt")
        let archive = try await SmokeFixtures.compress([workspace.root.appendingPathComponent("Packed")], to: workspace.root)
        check("a ZIP nobody has opened is no folder inside an archive", !ArchiveWorkspace.shared.locate(archive).isMounted)
        let session = try await ArchiveWorkspace.shared.prepared(archive)
        let inside = archive.appendingPathComponent("Packed")
        for mask: NSDragOperation in [plain, .copy, .generic] {
            check("an open ZIP and a folder in it refuse every drop (mask \(mask.rawValue))",
                  DragAndDrop.dropOperation(for: [note], into: archive, sourceMask: mask).isEmpty
                  && DragAndDrop.dropOperation(for: [note], into: inside, sourceMask: mask).isEmpty)
        }
        check("a folder in a ZIP never springs open",
              !DragAndDrop.canSpringLoad(into: inside, isNavigable: true, isReadOnly: false, urls: [note], sourceMask: plain))
        withExtendedLifetime(session) {}
    }

    // MARK: - Pure: what may spring open

    private static func pureSpringLoading() throws {
        let workspace = try SmokeWorkspace("spring-rule")
        defer { workspace.remove() }
        let target = try workspace.folder("Target")
        let outside = try workspace.file("outside.txt"), inside = try workspace.file("Target/inside.txt")

        check("a folder springs open for a drag from elsewhere",
              DragAndDrop.canSpringLoad(into: target, isNavigable: true, isReadOnly: false,
                                        urls: [outside], sourceMask: plain))
        check("a ⌘-drag springs the same folder open",
              DragAndDrop.canSpringLoad(into: target, isNavigable: true, isReadOnly: false,
                                        urls: [outside], sourceMask: .generic))
        check("a file never springs open",
              !DragAndDrop.canSpringLoad(into: outside, isNavigable: false, isReadOnly: false,
                                         urls: [inside], sourceMask: plain))
        check("the folder the items already live in never springs open",
              !DragAndDrop.canSpringLoad(into: target, isNavigable: true, isReadOnly: false,
                                         urls: [inside], sourceMask: plain))
        check("⌥ does not spring the items' own folder open either",
              !DragAndDrop.canSpringLoad(into: target, isNavigable: true, isReadOnly: false,
                                         urls: [inside], sourceMask: .copy))
        check("a dragged folder never springs itself open",
              !DragAndDrop.canSpringLoad(into: target, isNavigable: true, isReadOnly: false,
                                         urls: [target], sourceMask: plain))
        check("a read-only pane never springs open",
              !DragAndDrop.canSpringLoad(into: target, isNavigable: true, isReadOnly: true,
                                         urls: [outside], sourceMask: plain))
        check("an ended drag carries no URLs, so nothing springs open",
              !DragAndDrop.canSpringLoad(into: target, isNavigable: true, isReadOnly: false,
                                         urls: [], sourceMask: plain))
        check("no target means no spring loading",
              !DragAndDrop.canSpringLoad(into: nil, isNavigable: true, isReadOnly: false,
                                         urls: [outside], sourceMask: plain))
    }

    // MARK: - Breadcrumb segments as drop targets

    private static func breadcrumbDrops(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("breadcrumb")
        defer { workspace.remove() }
        let root = try workspace.folder("Crumbs"), deep = try workspace.folder("Crumbs/Deep")
        let other = try workspace.folder("Other")
        let note = try workspace.file("Crumbs/Deep/note.txt", "crumb")
        let moved = root.appendingPathComponent("note.txt")
        let wc = workspace.openWindow(at: deep, size: windowSize)
        wc.window?.center()
        await listed(wc.browser, at: deep)
        let left = wc.browser
        left.setViewMode(mode)
        left.setGroupKey(.kind)
        // The feature has to work with a split pane beside it.
        let right = wc.tabs.currentPage.split(with: other)
        await listed(right, at: other)
        right.setViewMode(mode)
        wc.tabs.currentPage.activate(left)
        wc.window?.contentView?.layoutSubtreeIfNeeded()

        let bar = left.addressBar
        let last = bar.segments.count - 1
        let parent = last - 1
        check("\(mode): the breadcrumb ends at the browsed folder",
              samePath(bar.segments[last].url, deep),
              bar.segmentTitles.description)
        check("\(mode): the segment before it is the parent folder",
              samePath(bar.segments[parent].url, root))

        check("\(mode): dropping into an ancestor moves within the volume",
              bar.dropOperation(for: [note], atSegment: parent, sourceMask: plain) == .move)
        check("\(mode): ⌥ over a segment copies",
              bar.dropOperation(for: [note], atSegment: parent, sourceMask: .copy) == .copy)
        check("\(mode): ⌘ over a segment moves",
              bar.dropOperation(for: [note], atSegment: parent, sourceMask: .generic) == .move)
        check("\(mode): the item's own folder refuses the drop",
              bar.dropOperation(for: [note], atSegment: last, sourceMask: plain).isEmpty)
        check("\(mode): empty bar space is not a target",
              bar.dropOperation(for: [note], atSegment: nil, sourceMask: plain).isEmpty)
        check("\(mode): an empty drag is refused",
              bar.dropOperation(for: [], atSegment: parent, sourceMask: plain).isEmpty)

        let frame = bar.segmentButtons[parent].frame
        check("\(mode): the parent segment is visible and hit-testable", !bar.segmentButtons[parent].isHidden && frame != .zero,
              "titles=\(bar.segmentTitles) barWidth=\(bar.bounds.width)")
        check("\(mode): the pointer over that button resolves to its segment",
              bar.segmentIndex(at: NSPoint(x: frame.midX, y: frame.midY)) == parent)
        check("\(mode): a point outside every segment resolves to nothing",
              bar.segmentIndex(at: NSPoint(x: bar.bounds.width - 1, y: frame.midY)) == nil
              || bar.segmentIndex(at: NSPoint(x: bar.bounds.width - 1, y: frame.midY)) == last)

        bar.beginEditing()
        check("\(mode): the path field replaces the drop targets while editing",
              bar.dropOperation(for: [note], atSegment: parent, sourceMask: plain).isEmpty
              && bar.segmentIndex(at: NSPoint(x: frame.midX, y: frame.midY)) == nil)
        bar.endEditing(returnFocus: false)
        wc.window?.contentView?.layoutSubtreeIfNeeded()

        check("\(mode): the drop is accepted on the parent segment",
              bar.performDrop(urls: [note], sourceMask: plain, onSegment: parent))
        await expectEventually("\(mode): the file now lives in the ancestor folder") { exists(moved) && !exists(note) }
        check("\(mode): dropping on the item's own folder is not accepted",
              !bar.performDrop(urls: [moved], sourceMask: plain, onSegment: parent))
    }

    // MARK: - Drops on a file view

    /// Through what AppKit asks each native view, over a folder and over the
    /// empty space beside the items.
    private static func fileViewDrops(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("view-drops")
        defer { workspace.remove() }
        let root = try workspace.folder("Target"), folder = try workspace.folder("Target/Folder")
        try workspace.file("Target/note.txt")
        let dragged = try workspace.file("dragged.txt")
        let wc = workspace.openWindow(at: root, size: windowSize), pane = wc.browser
        await listed(pane, at: root)
        pane.setViewMode(mode)
        pane.setGroupKey(.kind)
        wc.window?.contentView?.layoutSubtreeIfNeeded()

        let board = NSPasteboard(name: .init("tursora-smoke-view-drops-" + UUID().uuidString))
        defer { board.releaseGlobally() }
        var dropped: [(destination: URL, operation: NSDragOperation)] = []
        pane.fileView.onDropFiles = { dropped.append(($1, $2)) }
        /// What the view answers to a drag over `url`, and whether it then takes the drop.
        func drop(on url: URL?, _ mask: NSDragOperation) -> (hovering: NSDragOperation, taken: Bool) {
            board.clearContents()
            board.writeObjects([dragged as NSURL])
            let drag = FakeDraggingInfo(pasteboard: board, mask: mask)
            dropped = []
            switch mode {
            case .details:
                let list = pane.fileList, node = url.flatMap(pane.model.node(for:)), onItem = NSOutlineViewDropOnItemIndex
                return (list.outlineView(list.tableView, validateDrop: drag, proposedItem: node, proposedChildIndex: onItem),
                        list.outlineView(list.tableView, acceptDrop: drag, item: node, childIndex: onItem))
            case .icons:
                let grid = pane.iconGrid
                var path = (url.flatMap { indexPath(of: $0, in: grid) } ?? IndexPath(item: 0, section: 0)) as NSIndexPath
                var place: NSCollectionView.DropOperation = url == nil ? .before : .on
                let hovering = grid.collectionView(grid.collectionView, validateDrop: drag, proposedIndexPath: &path, dropOperation: &place)
                return (hovering, grid.collectionView(grid.collectionView, acceptDrop: drag, indexPath: path as IndexPath, dropOperation: place))
            case .columns:
                let columns = pane.columnView, browser = columns.browser
                var row = url.flatMap { url in
                    (0..<columns.rowCount(inColumn: 0)).first { samePath((browser.item(atRow: $0, inColumn: 0) as? FileNode)?.url, url) }
                } ?? -1
                var column = 0, place = NSBrowser.DropOperation.on
                let hovering = columns.browser(browser, validateDrop: drag, proposedRow: &row, column: &column, dropOperation: &place)
                return (hovering, columns.browser(browser, acceptDrop: drag, atRow: row, column: column, dropOperation: place))
            }
        }
        func went(to destination: URL) -> Bool {
            dropped.count == 1 && samePath(dropped.first?.destination, destination) && dropped.first?.operation == .move
        }
        let onFolder = drop(on: folder, plain)
        check("\(mode): a drop on a folder moves into that folder", onFolder.hovering == .move && onFolder.taken && went(to: folder),
              "\(onFolder) \(dropped)")
        let beside = drop(on: nil, plain)
        check("\(mode): a drop beside the items moves into the listed folder",
              beside.hovering == .move && beside.taken && went(to: root), "\(beside) \(dropped)")
        let command = drop(on: folder, .generic)
        check("\(mode): a ⌘-drop is answered within its mask and still moves",
              command.hovering == .generic && command.taken && went(to: folder), "\(command) \(dropped)")
        pane.fileView.isReadOnly = true
        for url in [folder, nil] {
            let refused = drop(on: url, plain)
            check("\(mode): a read-only location refuses a drop \(url == nil ? "beside the items" : "on a folder"), hovering and landing",
                  refused.hovering.isEmpty && !refused.taken && dropped.isEmpty, "\(refused) \(dropped)")
        }
    }

    // MARK: - Spring-loaded folders in both file views

    /// AppKit owns the hover timer, so a suite does what the timer would.
    private static func springs(_ target: SpringTarget?, open urls: [URL]) -> Bool {
        target?.open(for: urls, sourceMask: plain) ?? false
    }

    private static func springLoadedFolders(mode: ViewMode) async throws {
        let workspace = try SmokeWorkspace("spring")
        defer { workspace.remove() }
        let root = try workspace.folder("Hover"), alpha = try workspace.folder("Hover/Alpha")
        let other = try workspace.folder("Other")
        let note = try workspace.file("Hover/note.txt"), inner = try workspace.file("Hover/Alpha/inner.txt")
        let dragged = try workspace.file("Other/dragged.txt")
        let wc = workspace.openWindow(at: root, size: windowSize)
        await listed(wc.browser, at: root)
        let left = wc.browser
        left.setViewMode(mode)
        left.setGroupKey(.kind)
        let right = wc.tabs.currentPage.split(with: other)
        await listed(right, at: other)
        right.setViewMode(mode)
        wc.tabs.currentPage.activate(left)
        wc.window?.contentView?.layoutSubtreeIfNeeded()

        var sprung: [URL] = []
        let originalSpringLoad = left.fileView.onSpringLoad
        left.fileView.onSpringLoad = { url in sprung.append(url); originalSpringLoad?(url) }

        if mode == .details {
            let list = left.fileList
            guard let folderRow = row(of: alpha, in: list),
                  let fileRow = row(of: note, in: list) else {
                fail("\(mode): the fixture rows are listed", "rows=\(list.tableView.numberOfRows)")
            }
            check("\(mode): a file row never springs open",
                  !springs(list.springTarget(atRow: fileRow), open: [dragged]))
            check("\(mode): a folder already holding the drag never springs open",
                  !springs(list.springTarget(atRow: folderRow), open: [inner]))
            check("\(mode): an ended drag never springs open",
                  !springs(list.springTarget(atRow: folderRow), open: []))
            check("\(mode): a row outside the list never springs open",
                  !springs(list.springTarget(atRow: -1), open: [dragged]))
            guard let header = groupHeaderRow(in: list) else {
                fail("\(mode): grouping is active for the header case", "no group row found")
            }
            check("\(mode): a group header never springs open",
                  !springs(list.springTarget(atRow: header), open: [dragged]))
            list.isReadOnly = true
            check("\(mode): a read-only pane never springs open",
                  !springs(list.springTarget(atRow: folderRow), open: [dragged]))
            list.isReadOnly = false
            // AppKit asks the native view, with the drag in window coordinates.
            let board = NSPasteboard(name: .init("tursora-smoke-spring-" + UUID().uuidString))
            defer { board.releaseGlobally() }
            func options(overRow row: Int) -> NSSpringLoadingOptions {
                board.clearContents()
                board.writeObjects([dragged as NSURL])
                let drag = FakeDraggingInfo(pasteboard: board, mask: plain), rect = list.tableView.rect(ofRow: row)
                drag.draggingLocation = list.tableView.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
                return list.tableView.springLoadingEntered(drag)
            }
            check("the options AppKit receives follow the same rule",
                  options(overRow: folderRow).contains(.enabled) && !options(overRow: fileRow).contains(.enabled))
            check("\(mode): hovering the folder springs it open",
                  springs(list.springTarget(atRow: folderRow), open: [dragged]))
        } else {
            guard let grid = left.fileView as? IconGridViewController else {
                fail("\(mode): the grid is mounted")
            }
            guard let folderPath = indexPath(of: alpha, in: grid),
                  let filePath = indexPath(of: note, in: grid) else {
                fail("\(mode): the fixture items are laid out",
                      "sections=\(grid.collectionView.numberOfSections)")
            }
            check("\(mode): a file icon never springs open",
                  !springs(grid.springTarget(at: filePath), open: [dragged]))
            check("\(mode): a folder already holding the drag never springs open",
                  !springs(grid.springTarget(at: folderPath), open: [inner]))
            check("\(mode): an ended drag never springs open",
                  !springs(grid.springTarget(at: folderPath), open: []))
            check("\(mode): an index path outside the grid never springs open",
                  !springs(grid.springTarget(at: IndexPath(item: 99, section: 99)), open: [dragged]))
            grid.isReadOnly = true
            check("\(mode): a read-only pane never springs open",
                  !springs(grid.springTarget(at: folderPath), open: [dragged]))
            grid.isReadOnly = false
            check("\(mode): hovering the folder springs it open",
                  springs(grid.springTarget(at: folderPath), open: [dragged]))
        }

        check("\(mode): exactly the hovered folder was reported once",
              sprung.count == 1 && samePath(sprung.first, alpha), sprung.map(\.path).description)
        await listed(left, at: alpha)
        check("\(mode): the pane navigated into the sprung folder",
              samePath(left.currentURL, alpha), left.currentURL?.path ?? "nil")
        check("\(mode): the other pane of the split did not move",
              samePath(right.currentURL, other))
        check("\(mode): spring loading moved no files",
              exists(dragged) && exists(note))
    }

    // MARK: - Places sidebar and folder tree

    private static func sidebarAndFolderTree() async throws {
        let workspace = try SmokeWorkspace("spring-sidebar")
        defer { workspace.remove() }
        let root = try workspace.folder("Tree"), alpha = try workspace.folder("Tree/Alpha")
        try workspace.folder("Tree/Alpha/Nested")
        let dragged = try workspace.file("sidebar-dragged.txt")
        let places = PlacesModel()
        // The folder tree starts from Home; a home inside the fixture keeps it off the user's folders.
        let wc = workspace.openWindow(at: root, provider: SmokeFixtures.HeldProvider(root: root), places: places, size: windowSize)
        await listed(wc.browser, at: root)
        places.addFavourite(alpha)
        await waitUntil("the sidebar shows the new favourite") { wc.sidebar.row(for: alpha) >= 0 }

        var sprung: [URL] = []
        wc.sidebar.onSpringLoad = { sprung.append($0) }
        let placeRow = wc.sidebar.row(for: alpha)
        check("sidebar: the favourite has a row", placeRow >= 0, "\(placeRow)")
        check("sidebar: a section header never springs open",
              !springs(wc.sidebar.springTarget(atRow: 0), open: [dragged]))
        check("sidebar: an ended drag never springs open",
              !springs(wc.sidebar.springTarget(atRow: placeRow), open: []))
        check("sidebar: hovering a place springs it open",
              springs(wc.sidebar.springTarget(atRow: placeRow), open: [dragged]))
        check("sidebar: the sprung place is the one hovered",
              sprung.count == 1 && samePath(sprung.first, alpha), sprung.map(\.path).description)
        check("sidebar: spring loading moved no files", exists(dragged))

        // Files and apps can be kept in Favourites; such a place opens rather
        // than browses. An app is a directory on disk, so each rule that used
        // to ask the filesystem "is it a folder?" is checked against one.
        let app = try workspace.folder("Tool.app")
        try workspace.folder("Tool.app/Contents")
        let folderPlace = PlacesModel.userFavourite(at: alpha)
        let filePlace = PlacesModel.userFavourite(at: dragged)
        let appPlace = PlacesModel.userFavourite(at: app)
        check("favourites: a folder browses, with a folder symbol",
              folderPlace?.opensAsFile == false && folderPlace?.symbolName == "folder" && folderPlace?.name == "Alpha")
        check("favourites: a file opens as a file, with a document symbol and its full name",
              filePlace?.opensAsFile == true && filePlace?.symbolName == "doc" && filePlace?.name == "sidebar-dragged.txt")
        check("favourites: an app opens as a file, with an app symbol and no .app",
              appPlace?.opensAsFile == true && appPlace?.symbolName == "app" && appPlace?.name == "Tool")
        check("favourites: a missing path is not a favourite",
              PlacesModel.userFavourite(at: workspace.root.appendingPathComponent("missing.txt")) == nil)
        check("favourites: files, apps and folders on disk can be dropped into Favourites",
              SidebarViewController.canBecomeFavourites([dragged, app, alpha]))
        check("favourites: a path that is not on disk (an archive entry's logical URL) cannot",
              !SidebarViewController.canBecomeFavourites([dragged, workspace.root.appendingPathComponent("a.zip/inner")]))
        check("favourites: an empty drag adds nothing", !SidebarViewController.canBecomeFavourites([]))

        places.addFavourite(dragged)
        places.addFavourite(app)
        await waitUntil("the sidebar shows the file and app favourites") {
            wc.sidebar.row(for: dragged) >= 0 && wc.sidebar.row(for: app) >= 0
        }
        let fileRow = wc.sidebar.row(for: dragged), appRow = wc.sidebar.row(for: app)
        check("favourites: the file and app rows hold places that open as files",
              wc.sidebar.place(atRow: fileRow)?.opensAsFile == true && wc.sidebar.place(atRow: appRow)?.opensAsFile == true)
        let outline = wc.sidebar.outlineView
        check("favourites: a file or app row is never selected, so arrow keys pass over it",
              !wc.sidebar.outlineView(outline, shouldSelectItem: outline.item(atRow: fileRow)!)
              && !wc.sidebar.outlineView(outline, shouldSelectItem: outline.item(atRow: appRow)!)
              && wc.sidebar.outlineView(outline, shouldSelectItem: outline.item(atRow: wc.sidebar.row(for: alpha))!))
        var opened: [URL] = []
        wc.browser.fileOpener = { opened.append($0); return true }
        let before = wc.browser.currentURL
        check("favourites: clicking a file favourite opens it", wc.sidebar.openFilePlace(atRow: fileRow))
        check("favourites: clicking an app favourite opens it", wc.sidebar.openFilePlace(atRow: appRow))
        check("favourites: a click on a folder favourite opens nothing (selection browses it)",
              !wc.sidebar.openFilePlace(atRow: wc.sidebar.row(for: alpha)))
        check("favourites: the file and the app went to their applications, in order",
              opened.map(\.standardizedFileURL.path) == [dragged.path, app.path],
              "\(opened.map(\.lastPathComponent))")
        check("favourites: opening a file favourite leaves the pane where it was",
              samePath(wc.browser.currentURL, before))
        sprung.removeAll()
        check("favourites: an app favourite never springs open, though it is a directory",
              !springs(wc.sidebar.springTarget(atRow: appRow), open: [alpha]) && sprung.isEmpty)
        let fileMenu = outline.contextMenuForRow?(fileRow)?.items.map(\.title) ?? []
        check("favourites: a file favourite's menu opens it and offers no tab or pane",
              fileMenu.contains("Open") && !fileMenu.contains("Open in New Tab") && !fileMenu.contains("Open in Other Pane"),
              "\(fileMenu)")
        let folderMenu = outline.contextMenuForRow?(wc.sidebar.row(for: alpha))?.items.map(\.title) ?? []
        check("favourites: a folder favourite's menu still offers a tab and a pane",
              folderMenu.contains("Open in New Tab") && folderMenu.contains("Open in Other Pane"), "\(folderMenu)")
        let entries = CommandPalette.entries(actions: [], bindings: [:], favourites: [filePlace!, folderPlace!], recentFolders: [])
        check("favourites: the palette opens a file favourite and goes to a folder one",
              entries.map(\.title) == ["Open sidebar-dragged.txt", "Go to Alpha"] && entries.map(\.opensAsFile) == [true, false],
              "\(entries.map(\.title))")
        opened.removeAll()
        let fileEntry = entries[0]
        check("favourites: running a file favourite from the palette opens it without moving the pane",
              CommandPaletteRunner.run(fileEntry, in: wc)
              && opened.map(\.standardizedFileURL.path) == [dragged.path]
              && samePath(wc.browser.currentURL, before))

        try await sidebarDrops(in: wc, of: workspace, places: places, alpha: alpha, dragged: dragged)

        wc.toggleFoldersPanel(nil)
        guard let panel = wc.sidebar.foldersPanel else {
            fail("folder tree: the panel is created")
        }
        panel.follow(root)
        await expectEventually("folder tree: the fixture root is listed", detail: {
            "root=\(panel.model.root?.url.path ?? "nil") rows=\(panel.outlineView.numberOfRows)"
        }) {
            samePath(panel.model.root?.url, root)
                && panel.model.root?.children != nil && panel.outlineView.numberOfRows >= 2
        }
        guard let node = treeNode(for: alpha, in: panel) else {
            fail("folder tree: Alpha has a row", "rows=\(panel.outlineView.numberOfRows)")
        }
        let row = panel.outlineView.row(forItem: node)
        check("folder tree: Alpha starts collapsed", !panel.outlineView.isItemExpanded(node))
        check("folder tree: an ended drag never springs open",
              !springs(panel.springTarget(atRow: row), open: []))
        check("folder tree: a row outside the tree never springs open",
              !springs(panel.springTarget(atRow: -1), open: [dragged]))
        check("folder tree: hovering a node expands it in place",
              springs(panel.springTarget(atRow: row), open: [dragged]))
        check("folder tree: the node is now open", panel.outlineView.isItemExpanded(node))
        check("folder tree: expanding did not navigate the pane",
              samePath(wc.browser.currentURL, root),
              wc.browser.currentURL?.path ?? "nil")
        check("folder tree: spring loading moved no files", exists(dragged))
    }

    /// Drops on the sidebar and the tab strip follow the shared rule, and their
    /// badge stays inside the mask AppKit narrowed to.
    private static func sidebarDrops(in wc: MainWindowController, of workspace: SmokeWorkspace, places: PlacesModel,
                                     alpha: URL, dragged: URL) async throws {
        let inside = try workspace.file("Tree/Alpha/inside.txt")
        let board = NSPasteboard(name: .init("tursora-smoke-drop-" + UUID().uuidString))
        defer { board.releaseGlobally() }
        func drag(_ urls: [URL], _ mask: NSDragOperation) -> FakeDraggingInfo {
            board.clearContents()
            board.writeObjects(urls as [NSURL])
            return FakeDraggingInfo(pasteboard: board, mask: mask)
        }
        let sidebar = wc.sidebar, outline = wc.sidebar.outlineView
        let onItem = NSOutlineViewDropOnItemIndex
        var dropped: [(urls: [URL], destination: URL, operation: NSDragOperation)] = []
        sidebar.actions.dropFiles = { dropped.append(($0, $1, $2)) }
        func validate(_ urls: [URL], _ mask: NSDragOperation) -> NSDragOperation {
            sidebar.outlineView(outline, validateDrop: drag(urls, mask), proposedItem: outline.item(atRow: sidebar.row(for: alpha)),
                                proposedChildIndex: onItem)
        }
        func accept(_ urls: [URL], _ mask: NSDragOperation) -> Bool {
            sidebar.outlineView(outline, acceptDrop: drag(urls, mask), item: outline.item(atRow: sidebar.row(for: alpha)), childIndex: onItem)
        }
        check("sidebar: a plain drop on a place moves", validate([dragged], plain) == .move)
        check("sidebar: ⌥ copies", validate([dragged], .copy) == .copy)
        check("sidebar: ⌘ answers inside the narrowed mask", validate([dragged], .generic) == .generic, "\(validate([dragged], .generic).rawValue)")
        check("sidebar: a ⌘-drop is carried out as a move", accept([dragged], .generic) && dropped.last?.operation == .move
              && samePath(dropped.last?.destination, alpha))
        dropped.removeAll()
        check("sidebar: an item already in the place is refused", validate([inside], plain).isEmpty, "\(validate([inside], plain).rawValue)")
        check("sidebar: a refused drop starts nothing", !accept([inside], plain) && dropped.isEmpty)

        wc.tabs.newTab(at: alpha, activate: false)
        await waitUntil("the second tab is listed") { samePath(wc.tabs.pages.last?.active.currentURL, alpha) }
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        let bar = wc.tabs.tabBar, frame = bar.frame(of: bar.items[1])
        func hover(_ mask: NSDragOperation) -> NSDragOperation {
            let info = drag([dragged], mask)
            info.draggingLocation = bar.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            return bar.draggingUpdated(info)
        }
        check("tab strip: a plain drag over a tab moves", hover(plain) == .move)
        check("tab strip: ⌘ answers inside the narrowed mask", hover(.generic) == .generic, "\(hover(.generic).rawValue)")
        bar.draggingExited(nil)
        bar.onFilesDroppedOnTab = { _, urls, operation in dropped.append((urls, alpha, operation)) }
        check("tab strip: a ⌘-drop is carried out as a move",
              bar.performDrop(urls: [dragged], sourceMask: .generic, onTabAt: 1) && dropped.last?.operation == .move)
        wc.tabs.closeTab(at: 1)

        // Folders dropped between favourites land together, in order, even
        // when one of them is already a favourite.
        let folders = try ["Fav A", "Fav B", "Fav C", "Fav X", "Fav Y"].map(workspace.folder)
        for url in folders.prefix(3) { places.addFavourite(url) }
        await waitUntil("the sidebar shows the folder favourites") { folders.prefix(3).allSatisfy { sidebar.row(for: $0) >= 0 } }
        guard let index = places.favouriteIndex(of: folders[1]) else { fail("sidebar: Fav B is a favourite") }
        check("sidebar: a mixed drop between favourites is accepted",
              sidebar.outlineView(outline, acceptDrop: drag([folders[0], folders[3], folders[4]], plain), item: outline.item(atRow: 0), childIndex: index))
        let order = places.sections[0].places.map(\.name).filter { $0.hasPrefix("Fav ") }
        check("sidebar: the new favourites land where they were dropped", order == ["Fav A", "Fav X", "Fav Y", "Fav B", "Fav C"], "\(order)")
    }

    // MARK: - Helpers

    private static func row(of url: URL, in list: FileListViewController) -> Int? {
        (0..<list.tableView.numberOfRows).first { list.item(atRow: $0).map { samePath($0.url, url) } ?? false }
    }

    private static func groupHeaderRow(in list: FileListViewController) -> Int? {
        (0..<list.tableView.numberOfRows).first { list.tableView.item(atRow: $0) is GroupNode }
    }

    private static func indexPath(of url: URL, in grid: IconGridViewController) -> IndexPath? {
        for section in 0..<grid.collectionView.numberOfSections {
            for item in 0..<grid.collectionView.numberOfItems(inSection: section) {
                let path = IndexPath(item: item, section: section)
                if let found = grid.item(at: path), samePath(found.url, url) { return path }
            }
        }
        return nil
    }

    private static func treeNode(for url: URL, in panel: FoldersPanelController) -> FolderTreeModel.Node? {
        (0..<panel.outlineView.numberOfRows).lazy
            .compactMap { panel.outlineView.item(atRow: $0) as? FolderTreeModel.Node }
            .first { samePath($0.url, url) }
    }
}
