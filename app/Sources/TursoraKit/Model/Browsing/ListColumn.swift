import Foundation

/// A column of the list view, in Finder's "Show Columns" order
/// (ViewOptionsWindow.nib). Location has no Finder counterpart; it stays last
/// and appears only in search results. A folder's saved settings name columns
/// by raw value.
enum ListColumn: String, CaseIterable {
    case name, dateModified, dateCreated, dateLastOpened, dateAdded, size, kind, location

    /// What its header sorts by. Location is no order of the listing.
    var sortKey: DirectoryModel.SortKey? {
        switch self {
        case .name: return .name
        case .dateModified: return .dateModified
        case .dateCreated: return .dateCreated
        case .dateLastOpened: return .dateLastOpened
        case .dateAdded: return .dateAdded
        case .size: return .size
        case .kind: return .kind
        case .location: return nil
        }
    }
    var title: String { sortKey?.title ?? "Location" }

    /// Name always shows; Location follows the listing, not the user.
    var isOptional: Bool { self != .name && self != .location }
    static let optional = allCases.filter(\.isOptional)

    var defaultWidth: Double {
        switch self {
        case .name, .location: return 320
        case .size: return 90
        default: return 170
        }
    }
    /// Keeps filenames useful in a split pane; metadata can scroll.
    var minimumWidth: Double { self == .name ? 180 : 60 }

    func text(for item: FileItem, sizes: FolderSizes) -> String {
        switch self {
        case .name: return item.displayName
        case .dateModified: return item.displayDate
        case .dateCreated: return FileItem.displayDate(item.creationDate)
        case .dateLastOpened: return FileItem.displayDate(item.accessDate)
        case .dateAdded: return FileItem.displayDate(item.addedDate)
        // Folders read as "N items" (or their calculated size); files keep
        // their own byte count.
        case .size: return sizes.displaySize(for: item)
        case .kind: return item.kindDescription
        case .location: return item.url.deletingLastPathComponent().path
        }
    }
}
