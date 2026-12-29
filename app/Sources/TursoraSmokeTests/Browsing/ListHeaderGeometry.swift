import AppKit
@testable import TursoraKit

@MainActor
extension SmokeChecks {
    /// Compare rendered rows with the actual native header, not a duplicate of
    /// the scroll-offset formula. AX row counts alone missed this regression.
    static func checkListHeaderGeometry(_ browser: BrowserViewController, _ stage: String) {
        guard browser.viewMode == .details else { return }
        let list = browser.fileList, table = list.tableView
        list.view.layoutSubtreeIfNeeded()
        let clip = list.scrollView.contentView
        let rows = (0..<table.numberOfRows).map { table.rect(ofRow: $0) }
        let header = table.headerView.map { $0.convert($0.bounds, to: table) } ?? .zero
        let validRows = rows.enumerated().allSatisfy { index, rect in
            rect.height > 0 && table.row(at: NSPoint(x: rect.midX, y: rect.midY)) == index
                && (index == 0 || rect.minY >= rows[index - 1].maxY)
        }
        let first = rows.first ?? .zero
        let firstVisible = first.height > 0 && !first.intersects(header)
            && table.visibleRect.intersects(first)
        check("\(stage): first list row stays below header and rows remain hittable", validRows && firstVisible,
              "clip=\(clip.bounds) inset=\(clip.contentInsets) header=\(header) rows=\(rows)")
    }
}
