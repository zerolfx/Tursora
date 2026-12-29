import AppKit

/// Where each open column is scrolled to, by the path of its folder.
extension ColumnViewController {
    /// Match public scroll views to the browser's public column geometry;
    /// this does not depend on AppKit's private view class names.
    private var columnScrollViews: [(String, NSScrollView)] {
        // Search results have no folder; their one column goes by "/".
        guard isViewLoaded, let root = model.url ?? (model.isSearchResults ? URL(fileURLWithPath: "/") : nil) else { return [] }
        func scrollViews(in view: NSView) -> [NSScrollView] {
            view.subviews.flatMap { child -> [NSScrollView] in
                if let scroll = child as? NSScrollView { return [scroll] + scrollViews(in: scroll) }
                return scrollViews(in: child)
            }
        }
        let candidates = scrollViews(in: browser)
        return (0...max(0, browser.lastColumn)).compactMap { column in
            guard let directory = column == 0 ? root : openFolder(inColumn: column) else { return nil }
            let frame = browser.frame(ofColumn: column)
            guard let scroll = candidates.first(where: {
                let rect = browser.convert($0.bounds, from: $0)
                return abs(rect.midX - frame.midX) < 4 && abs(rect.width - frame.width) < 8
            }) else { return nil }
            return (directory.path, scroll)
        }
    }

    var columnScrollOffsets: [String: Double] {
        get {
            Dictionary(columnScrollViews.map { ($0.0, Double(max(0, $0.1.contentView.bounds.minY))) },
                       uniquingKeysWith: { first, _ in first })
        }
        set {
            for (path, scroll) in columnScrollViews {
                guard let offset = newValue[path], offset.isFinite else { continue }
                scroll.scrollContent(to: NSPoint(x: scroll.contentView.bounds.minX, y: max(0, offset)))
            }
        }
    }
}
