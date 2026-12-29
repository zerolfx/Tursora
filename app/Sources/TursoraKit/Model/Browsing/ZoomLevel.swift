import Foundation

/// Dolphin-style zoom steps. Each view mode has its own ladder of icon sizes;
/// each directory property record keeps a separate step for each.
enum ZoomLevel {
    static let iconSizes: [CGFloat] = [32, 48, 64, 80, 96, 128, 160, 192, 256, 320, 384, 512]
    /// Columns are rows too, so they share the list ladder.
    static let detailsSizes: [CGFloat] = [16, 22, 32, 48, 64]

    static func sizes(for mode: ViewMode) -> [CGFloat] {
        switch mode {
        case .icons: return iconSizes
        case .details, .columns: return detailsSizes
        }
    }

    static func defaultIndex(for mode: ViewMode) -> Int {
        switch mode {
        case .icons: return 2       // 64 pt
        case .details: return 0     // 16 pt
        case .columns: return 1     // 22 pt, a 24 pt row like Finder's
        }
    }

    static func clamp(_ index: Int, for mode: ViewMode) -> Int {
        min(max(index, 0), sizes(for: mode).count - 1)
    }

    /// Previews (thumbnails) make sense from this size up — below it a
    /// thumbnail is an unreadable smudge and the type icon says more.
    static let previewThreshold: CGFloat = 32
}
