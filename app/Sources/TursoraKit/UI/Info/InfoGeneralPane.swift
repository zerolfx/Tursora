import AppKit

/// "General:" — Kind, Size, Where, Created, Modified (+ Original, Version…) and
/// Locked for one item; what the items have in common for several.
final class InfoGeneralPane: InfoPane {
    private let urls: [URL]
    private(set) lazy var lockedBox = NSButton(checkboxWithTitle: "Locked", target: self, action: #selector(toggleLocked(_:)))

    init(urls: [URL], window: NSWindow?) {
        self.urls = urls
        super.init(key: "general", title: "General:", url: urls[0], window: window)
    }

    override func makeContent() -> NSView {
        guard urls.count == 1 else { return grid(summary) }
        let grid = grid(facts)
        lockedBox.font = Self.font
        lockedBox.state = FileInfo.isLocked(url) ? .on : .off
        grid.addRow(with: [NSGridCell.emptyContentView, lockedBox])
        return grid
    }

    private var summary: [(String, String)] {
        let kind = ("Kind", FileInfo.summaryKind(for: urls)), size = ("Size", FileInfo.sizeString(FileInfo.Size()))
        let parents = Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL })
        return [kind, size] + (parents.count == 1 ? [("Where", FileInfo.whereString(for: url))] : [])
    }

    private var facts: [(String, String)] {
        let item = FileItem(url: url), volume = FileInfo.volumeInfo(for: url)
        var rows = [("Kind", FileInfo.kind(of: url))]
        rows += volume.isEmpty ? [("Size", FileInfo.sizeString(FileInfo.Size()))] : volume
        rows += [("Where", FileInfo.whereString(for: url)),
                 ("Created", FileInfo.dateString(item?.creationDate)),
                 ("Modified", FileInfo.dateString(item?.modificationDate))]
        if let original = FileInfo.original(of: url) { rows.append(("Original", original)) }
        return rows + FileInfo.bundleInfo(for: url)
    }

    func show(_ size: FileInfo.Size) { values["Size"]?.stringValue = FileInfo.sizeString(size) }

    @objc private func toggleLocked(_ sender: NSButton) {
        let on = sender.state == .on
        if !change({ try FileInfo.setLocked(on, $0) }) { sender.state = on ? .off : .on }
    }
}
