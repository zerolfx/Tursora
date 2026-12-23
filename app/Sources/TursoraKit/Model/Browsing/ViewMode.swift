import Foundation

/// How a pane shows its files. A folder's saved settings name the mode by raw
/// value. `CaseIterable` so a check can walk every mode instead of listing two
/// by hand and silently skipping a third.
enum ViewMode: String, CaseIterable, Codable {
    case details, icons, columns

    /// The order of the View menu and of the toolbar's segments.
    static let menuOrder = allCases(startingWith: .icons)

    var title: String {
        switch self {
        case .icons: return "Icons"
        case .details: return "List"
        case .columns: return "Columns"
        }
    }

    var symbol: String {
        switch self {
        case .icons: return "square.grid.2x2"
        case .details: return "list.bullet"
        case .columns: return "rectangle.split.3x1"
        }
    }
}
