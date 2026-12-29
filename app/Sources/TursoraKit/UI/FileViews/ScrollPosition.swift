import Foundation

/// Where a view is scrolled to, in each direction it scrolls: the list also
/// sideways, and every column by itself.
struct ScrollPosition {
    var offset: CGFloat
    var listHorizontal: CGFloat?
    var columns: [String: Double] = [:]

    /// The same place in the same kind of view, within a point.
    func isClose(to other: ScrollPosition) -> Bool {
        func close(_ a: Double, _ b: Double?) -> Bool { b.map { abs(a - $0) < 1 } ?? false }
        return close(offset, other.offset)
            && (listHorizontal.map { close($0, other.listHorizontal.map { Double($0) }) } ?? (other.listHorizontal == nil))
            && columns.count == other.columns.count && columns.allSatisfy { close($0.value, other.columns[$0.key]) }
    }
}
