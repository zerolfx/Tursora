import AppKit
import Darwin
@testable import TursoraKit

/// Text decoding and real thumbnail consumers, including deliberately reversed
/// completion order so asynchronous regressions do not depend on timing.
enum TextThumbnailSmokeTests: SmokeSuite {
    static let name = "Text thumbnails"
    static let checkPrefix = "text thumbnails: "

    private static let text = "Project Mercury\nActual readable content\n中文和 emoji 🚀\n"

    @MainActor static func run() async throws {
        decoding()
        rendering()
        let workspace = try SmokeWorkspace("text-thumbnails")
        defer { workspace.remove() }
        let item = FileItem(url: try workspace.file("notes.txt", text))!
        let other = FileItem(url: try workspace.file("other.txt", "Other content"))!
        try reading(item, in: workspace)
        cacheKeys(item, other)
        consumerRaces(item: item, other: other)
        backingScaleRaces(item: item)
        await provider(item: item)
    }

    @MainActor private static func reading(_ item: FileItem, in workspace: SmokeWorkspace) throws {
        check("plain text is supported", ThumbnailProvider.canPreview(item) && TextThumbnailRenderer.draws(item))
        check("directory does not become a text thumbnail", !ThumbnailProvider.canPreview(FileItem(url: workspace.root)!))
        func read(_ url: URL) -> TextSnippet? { TextSnippet.read(from: url, limit: TextThumbnailRenderer.maxLayoutCharacters) }
        let snippet = read(item.url)
        check("file reader preserves real Unicode content", snippet?.text == text.trimmingCharacters(in: .whitespacesAndNewlines))
        check("file reader reports actual bytes", snippet?.bytesRead == text.utf8.count)

        let long = String(repeating: "a", count: TextSnippet.smallestRead + 100)
        let large = read(try workspace.file("large.txt", long))
        check("large file read stays within byte budget", large?.bytesRead == TextSnippet.smallestRead)
        check("layout excerpt stays bounded", large?.text.count == 8_192)
        let blank = try workspace.file("empty.txt", " \n\t"), binary = try workspace.file("binary.txt", "a\0b")
        check("whitespace-only files retain the ordinary icon fallback", read(blank) == nil)
        check("text extension cannot disguise binary content", read(binary) == nil)
        check("directory reader rejects nonregular content", read(workspace.root) == nil)
        let fifo = workspace.root.appendingPathComponent("pipe.txt")
        check("FIFO fixture created", mkfifo(fifo.path, mode_t(0o600)) == 0)
        let before = ProcessInfo.processInfo.systemUptime
        check("FIFO is rejected without waiting for a writer", read(fifo) == nil
              && ProcessInfo.processInfo.systemUptime - before < 1)
        let alias = workspace.root.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: item.url)
        check("regular-file symlink uses target content", read(alias)?.text == snippet?.text)
    }

    private static func cacheKeys(_ item: FileItem, _ other: FileItem) {
        let small = ThumbnailProvider.cacheKey(for: item, size: 64, scale: 1)
        check("cache differentiates display density", small != ThumbnailProvider.cacheKey(for: item, size: 64, scale: 2))
        check("cache differentiates icon dimensions", small != ThumbnailProvider.cacheKey(for: item, size: 256, scale: 1))
        check("cache differentiates file identity", small != ThumbnailProvider.cacheKey(for: other, size: 64, scale: 1))
    }
    private static func decoding() {
        let unicode = "中文 🚀\n  indented\tvalue"
        check("UTF-8 retains text and indentation", TextSnippet.decode(Data(unicode.utf8)) == unicode)
        check("UTF-8 BOM and line endings normalize", TextSnippet.decode(Data([0xef, 0xbb, 0xbf]) + Data("A\r\nB\rC".utf8)) == "A\nB\nC")
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let bom: [UInt8] = encoding == .utf16LittleEndian ? [0xff, 0xfe] : [0xfe, 0xff]
            let data = Data(bom) + unicode.data(using: encoding)!
            check("UTF-16 \(encoding.rawValue) decodes CJK and surrogate pairs", TextSnippet.decode(data) == unicode)
        }
        for scalar in ["é", "中", "🚀"] {
            let bytes = Array(scalar.utf8)
            for count in 1..<bytes.count {
                let prefix = Data("Valid ".utf8) + Data(bytes.prefix(count))
                check("bounded UTF-8 \(bytes.count)-byte scalar suffix \(count) preserves prefix", TextSnippet.decode(prefix, isTruncated: true) == "Valid ")
                check("unbounded incomplete UTF-8 is invalid", TextSnippet.decode(prefix) == nil)
            }
        }
        check("invalid UTF-8 body is not repaired as truncation", TextSnippet.decode(Data([0x61, 0xff, 0x62, 0xe4]), isTruncated: true) == nil)
        check("overlong UTF-8 prefix is rejected", TextSnippet.decode(Data([0x61, 0xe0, 0x80]), isTruncated: true) == nil)
        check("UTF-16 bounded high surrogate is removed", TextSnippet.decode(Data([0xff, 0xfe, 0x41, 0x00, 0x3d, 0xd8]), isTruncated: true) == "A")
        check("UTF-16 bounded half code unit is removed", TextSnippet.decode(Data([0xfe, 0xff, 0x00, 0x41, 0x4e]), isTruncated: true) == "A")
        check("UTF-16 incomplete scalar at EOF is invalid", TextSnippet.decode(Data([0xff, 0xfe, 0x41, 0x00, 0x3d, 0xd8])) == nil)
        check("UTF-16 orphan low surrogate is invalid", TextSnippet.decode(Data([0xff, 0xfe, 0x00, 0xdc]), isTruncated: true) == nil)
        check("BOM-only text decodes as empty", TextSnippet.decode(Data([0xef, 0xbb, 0xbf])) == "")
        check("binary controls are rejected after decoding", TextSnippet.decode(Data([0xff, 0xfe, 0x41, 0x00, 0x00, 0x00])) == nil)
    }

    private static func rendering() {
        for size: CGFloat in [64, 128, 256, 512] {
            let one = TextThumbnailRenderer.layout(size: size, scale: 1)
            let two = TextThumbnailRenderer.layout(size: size, scale: 2)
            check("\(Int(size))pt thumbnail has a portrait page", abs(one.pageSize.width / one.pageSize.height - 0.75) < 0.01)
            check("\(Int(size))pt density changes pixels without changing layout", one.pageSize == two.pageSize
                  && one.fontSize == two.fontSize && two.pixelWidth == one.pixelWidth * 2 && two.pixelHeight == one.pixelHeight * 2)
            guard let image = TextThumbnailRenderer.render(text: "Actual text\n中文 🚀", size: size, scale: 2),
                  let bitmap = bitmap(image) else { fail("\(Int(size))pt image renders") }
            check("\(Int(size))pt image retains logical size and exact raster density", image.size == two.pageSize
                  && bitmap.pixelsWide == two.pixelWidth && bitmap.pixelsHigh == two.pixelHeight)
        }
        let first = TextThumbnailRenderer.render(text: "IIIIIIII", size: 128, scale: 2)!
        let second = TextThumbnailRenderer.render(text: "WWWWWWWW", size: 128, scale: 2)!
        check("equal-length text produces different actual glyph pixels", first.tiffRepresentation != second.tiffRepresentation)
        let blank = TextThumbnailRenderer.render(text: "", size: 128, scale: 2)!
        let content = TextThumbnailRenderer.render(text: "中文 🚀", size: 128, scale: 2)!
        check("Unicode content changes the page image", blank.tiffRepresentation != content.tiffRepresentation)
        let capped = TextThumbnailRenderer.render(text: String(repeating: "W", count: 8_192), size: 128, scale: 2)!
        let longer = TextThumbnailRenderer.render(text: String(repeating: "W", count: 20_000), size: 128, scale: 2)!
        check("long unbroken content stays within bounded layout", capped.tiffRepresentation == longer.tiffRepresentation)
    }

    /// A listing of just this item, without a folder behind it.
    private static func model(listing item: FileItem) -> DirectoryModel {
        let model = DirectoryModel(provider: LocalFileProvider())
        model.beginSearchResults()
        model.replaceSearchResults([item])
        return model
    }

    /// A fresh cell for the only item, as the native view asks for one.
    @MainActor private static func cell(in grid: IconGridViewController) -> FileCollectionItem {
        grid.collectionView(grid.collectionView, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0)) as! FileCollectionItem
    }

    @MainActor private static func cell(in list: FileListViewController, of model: DirectoryModel) -> NSTableCellView {
        let column = list.tableView.tableColumn(withIdentifier: ListColumn.name.id)!
        return list.outlineView(list.tableView, viewFor: column, item: model.nodes[0]) as! NSTableCellView
    }

    @MainActor private static func consumerRaces(item: FileItem, other: FileItem) {
        let model = model(listing: item)
        let small = NSImage(size: NSSize(width: 48, height: 64))
        let large = NSImage(size: NSSize(width: 192, height: 256))
        var gridPending: [(NSImage?) -> Void] = []
        let grid = IconGridViewController(model: model)
        grid.thumbnailLoader = { _, _, _, _, callback in gridPending.append(callback); return nil }
        _ = grid.view
        grid.reloadData()
        let oldGrid = cell(in: grid)
        let oldGridReply = gridPending.last!
        grid.setIconSize(256, showPreviews: true)
        let newGrid = cell(in: grid)
        gridPending.last!(large)
        let oldGridImage = oldGrid.iconView.image
        oldGridReply(small)
        check("grid late small request cannot overwrite after zoom", newGrid.iconView.image === large && oldGrid.iconView.image === oldGridImage)
        let offGrid = cell(in: grid)
        let offGridReply = gridPending.last!
        grid.setIconSize(256, showPreviews: false)
        let beforeOffGrid = offGrid.iconView.image
        offGridReply(small)
        check("grid disabled previews reject pending results", offGrid.iconView.image === beforeOffGrid)
        grid.setIconSize(256, showPreviews: true)
        let reusedGrid = cell(in: grid)
        let reuseGridReply = gridPending.last!
        reusedGrid.configure(item: other, iconSize: 256, faded: false)
        let replacement = reusedGrid.iconView.image
        reuseGridReply(small)
        check("grid reconfigured cell rejects an earlier request token", reusedGrid.iconView.image === replacement)

        var listPending: [(NSImage?) -> Void] = []
        let list = FileListViewController(model: model)
        list.thumbnailLoader = { _, _, _, _, callback in listPending.append(callback); return nil }
        _ = list.view
        list.setIconSize(32, showPreviews: true)
        let oldList = cell(in: list, of: model)
        let oldListReply = listPending.last!
        list.setIconSize(64, showPreviews: true)
        let newList = cell(in: list, of: model)
        listPending.last!(large)
        let oldListImage = oldList.imageView?.image
        oldListReply(small)
        check("list late small request cannot overwrite after zoom", newList.imageView?.image === large && oldList.imageView?.image === oldListImage)
        let offList = cell(in: list, of: model)
        let offListReply = listPending.last!
        list.setIconSize(64, showPreviews: false)
        let beforeOffList = offList.imageView?.image
        offListReply(small)
        check("list disabled previews reject pending results", offList.imageView?.image === beforeOffList)
        list.setIconSize(64, showPreviews: true)
        let reusedList = cell(in: list, of: model)
        let reuseListReply = listPending.last!
        reusedList.objectValue = UUID()
        let beforeReuseList = reusedList.imageView?.image
        reuseListReply(small)
        check("list invalidated cell token rejects an earlier callback", reusedList.imageView?.image === beforeReuseList)
    }

    /// Exercise AppKit's backing-property notification on attached consumers,
    /// without requiring physical monitors with two different pixel densities.
    @MainActor private static func backingScaleRaces(item: FileItem) {
        let model = model(listing: item)
        let window = ScaleWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let oldImage = NSImage(size: NSSize(width: 48, height: 64))
        let newImage = NSImage(size: NSSize(width: 96, height: 128))
        var gridRequests: [(scale: CGFloat, reply: (NSImage?) -> Void)] = []
        let grid = IconGridViewController(model: model)
        grid.thumbnailLoader = { _, _, scale, _, reply in gridRequests.append((scale, reply)); return nil }
        window.contentView = grid.view
        grid.reloadData()
        let firstGrid = cell(in: grid)
        let firstGridRequest = gridRequests.last!
        check("attached grid requests the first display density", firstGridRequest.scale == 1)
        // A reload is what makes the native view ask for its cells again.
        func gridReloads() -> Bool {
            let before = gridRequests.count
            grid.collectionView.viewDidChangeBackingProperties()
            grid.view.layoutSubtreeIfNeeded()
            return gridRequests.count > before
        }
        window.simulatedScale = 2
        check("grid backing change reaches the controller reload hook", gridReloads())
        check("unchanged grid density does not trigger duplicate reloads", !gridReloads())
        grid.view.layoutSubtreeIfNeeded()
        let secondGrid = cell(in: grid)
        let secondGridRequest = gridRequests.last!
        check("grid after display change requests the new density", secondGridRequest.scale == 2)
        secondGridRequest.reply(newImage)
        let firstGridBaseline = firstGrid.iconView.image
        firstGridRequest.reply(oldImage)
        check("grid display change rejects the old-density callback", firstGrid.iconView.image === firstGridBaseline
              && secondGrid.iconView.image === newImage)
        grid.setIconSize(64, showPreviews: false)
        let gridCount = gridRequests.count
        window.simulatedScale = 1
        grid.collectionView.viewDidChangeBackingProperties()
        grid.view.layoutSubtreeIfNeeded()
        _ = cell(in: grid)
        check("grid density change keeps disabled previews disabled", gridRequests.count == gridCount)

        var listRequests: [(scale: CGFloat, reply: (NSImage?) -> Void)] = []
        let list = FileListViewController(model: model)
        list.thumbnailLoader = { _, _, scale, _, reply in listRequests.append((scale, reply)); return nil }
        window.contentView = list.view
        list.setIconSize(64, showPreviews: true)
        let firstList = cell(in: list, of: model)
        let firstListRequest = listRequests.last!
        check("attached list requests the first display density", firstListRequest.scale == 1)
        // A reload is what makes the native view ask for its cells again.
        func listReloads() -> Bool {
            let before = listRequests.count
            list.tableView.viewDidChangeBackingProperties()
            list.view.layoutSubtreeIfNeeded()
            return listRequests.count > before
        }
        window.simulatedScale = 2
        check("list backing change reaches the controller reload hook", listReloads())
        check("unchanged list density does not trigger duplicate reloads", !listReloads())
        list.view.layoutSubtreeIfNeeded()
        let secondList = cell(in: list, of: model)
        let secondListRequest = listRequests.last!
        check("list after display change requests the new density", secondListRequest.scale == 2)
        secondListRequest.reply(newImage)
        let firstListBaseline = firstList.imageView?.image
        firstListRequest.reply(oldImage)
        check("list display change rejects the old-density callback", firstList.imageView?.image === firstListBaseline
              && secondList.imageView?.image === newImage)
        list.setIconSize(64, showPreviews: false)
        let listCount = listRequests.count
        window.simulatedScale = 1
        list.tableView.viewDidChangeBackingProperties()
        list.view.layoutSubtreeIfNeeded()
        _ = cell(in: list, of: model)
        check("list density change keeps disabled previews disabled", listRequests.count == listCount)
    }

    private final class ScaleWindow: NSWindow {
        var simulatedScale: CGFloat = 1
        override var backingScaleFactor: CGFloat { simulatedScale }
    }

    @MainActor private static func provider(item: FileItem) async {
        var images: [NSImage?] = []
        var allOnMain = true
        let callback: (NSImage?) -> Void = { image in images.append(image); allOnMain = allOnMain && Thread.isMainThread }
        let first = ThumbnailProvider.shared.thumbnail(for: item, size: 128, scale: 2, completion: callback)
        let second = ThumbnailProvider.shared.thumbnail(for: item, size: 128, scale: 2, completion: callback)
        check("uncached duplicate requests are asynchronous", first == nil && second == nil)
        await expectEventually("coalesced text requests both complete on main", timeout: 5) {
            images.count == 2 && images.allSatisfy { $0 != nil } && allOnMain
        }
        var calledSynchronously = false
        let hit = ThumbnailProvider.shared.thumbnail(for: item, size: 128, scale: 2) { _ in calledSynchronously = true }
        check("completed text thumbnail is returned from cache", hit != nil && !calledSynchronously)
        guard let hit, let pixels = bitmap(hit) else { fail("cached text raster is available") }
        check("provider returns the requested Retina text raster", hit.size == NSSize(width: 96, height: 128)
              && pixels.pixelsWide == 192 && pixels.pixelsHigh == 256)
    }

    private static func bitmap(_ image: NSImage) -> NSBitmapImageRep? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cg)
    }
}
