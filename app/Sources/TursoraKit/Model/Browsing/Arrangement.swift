import Foundation

/// How a listing arranges its items: which it shows, in what order and in which
/// groups. A folder is remembered with one; the name filter is not part of it.
struct Arrangement: Equatable {
    var showHidden = false
    var sortKey: DirectoryModel.SortKey = .name
    var ascending = true
    var groupKey: GroupKey = .none

    func includes(_ item: FileItem) -> Bool { showHidden || !item.isHidden }

    /// Whether `a` comes before `b`. `size` answers what sorting by Size
    /// compares: nil for a folder nothing is known about yet.
    func areInOrder(_ a: FileItem, _ b: FileItem, size: (FileItem) -> Int64?) -> Bool {
        guard a.url.standardizedFileURL != b.url.standardizedFileURL else { return false }
        let nameOrder = a.name.localizedStandardCompare(b.name)
        // Recursive results can have equal names. Their real paths provide a
        // stable, strict tie-breaker in either sorting direction.
        let nameAscending = nameOrder == .orderedSame
            ? a.url.path.compare(b.url.path) == .orderedAscending : nameOrder == .orderedAscending
        // Finder keeps folders on top only "In windows when sorting by name"
        // (PreferencesWindow.nib). Under every other key folders take part in the
        // sort like any other item, so a recently changed folder appears next to
        // the files changed at the same time. See D76, which supersedes D16.
        if sortKey == .name, a.isNavigable != b.isNavigable {
            return a.isNavigable          // ahead of files in either direction
        }
        func ordered<Value: Comparable>(_ a: Value, _ b: Value) -> Bool {
            (a == b ? nameAscending : a < b) == ascending
        }
        switch sortKey {
        case .name:
            return nameAscending == ascending
        case .size:
            // Folders sort by whatever has been measured for them; until a
            // value arrives they stay together ahead of the measured ones.
            return ordered(size(a) ?? -1, size(b) ?? -1)
        case .kind:
            let kindOrder = a.kindDescription.localizedStandardCompare(b.kindDescription)
            return ordered(kindOrder.rawValue, ComparisonResult.orderedSame.rawValue)
        case .dateModified:
            return ordered(a.modificationDate ?? .distantPast, b.modificationDate ?? .distantPast)
        case .dateCreated:
            return Self.compareDates(a.creationDate, b.creationDate, nameAscending: nameAscending, ascending: ascending)
        case .dateAdded:
            return Self.compareDates(a.addedDate, b.addedDate, nameAscending: nameAscending, ascending: ascending)
        case .dateLastOpened:
            return Self.compareDates(a.accessDate, b.accessDate, nameAscending: nameAscending, ascending: ascending)
        }
    }

    /// The three keys Finder added after Date Modified. An item with no date
    /// sinks to the bottom in *both* directions, the way folders always lead:
    /// reversing the order must not promote "no date" to the top.
    static func compareDates(_ a: Date?, _ b: Date?, nameAscending: Bool, ascending: Bool) -> Bool {
        switch (a, b) {
        case (nil, nil): return ascending ? nameAscending : !nameAscending
        case (nil, _): return false
        case (_, nil): return true
        case (let da?, let db?):
            let ordered = da == db ? nameAscending : da < db
            return ascending ? ordered : !ordered
        }
    }
}
