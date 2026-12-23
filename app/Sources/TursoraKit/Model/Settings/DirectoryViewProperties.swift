import Foundation

/// Durable presentation only. Filters, selection, scroll offsets and navigation
/// history belong to the pane and must never be copied into this value.
struct DirectoryViewProperties: Codable, Equatable {
    var viewMode: ViewMode = .details
    var detailsZoomIndex = ZoomLevel.defaultIndex(for: .details)
    var iconsZoomIndex = ZoomLevel.defaultIndex(for: .icons)
    var columnsZoomIndex = ZoomLevel.defaultIndex(for: .columns)
    var sortKey: DirectoryModel.SortKey = .name
    var ascending = true
    var groupKey: GroupKey = .none
    var lastGroupKey: GroupKey = .kind
    var showHidden = false
    var showPreviews = true
    /// Optional list columns the user has turned on, by raw column identifier.
    /// Name is always shown and Location is search-only, so neither appears here.
    var listColumns: [String] = Self.defaultListColumns
    /// Finder's "Calculate all sizes" (ViewOptionsWindow.nib); off by default.
    var calculateAllSizes = false
    /// Explicit user sizes only. Automatic layout must not create a record.
    var listColumnWidths: [String: Double] = [:]
    /// Widths by depth from this pane's column root, matching NSBrowser's
    /// depth-based sizing; they are not settings for each descendant folder.
    var columnViewWidths: [Double] = []

    static func normalizedListColumnWidths(_ widths: [String: Double]) -> [String: Double] {
        widths.reduce(into: [:]) { result, pair in
            guard let column = ListColumn(rawValue: pair.key), pair.value.isFinite else { return }
            result[pair.key] = min(1600, max(column.minimumWidth, pair.value))
        }
    }

    static let columnViewWidth = AdjustableSize(range: 100...1200, standard: 245)

    static func normalizedColumnViewWidths(_ widths: [Double]) -> [Double] {
        widths.prefix(64).map { columnViewWidth.clamped($0) }
    }

    /// What a folder shows before anyone changes its columns: Finder's three
    /// default list columns beside Name.
    static let defaultListColumns = ["dateModified", "kind", "size"]

    var arrangement: Arrangement {
        get { Arrangement(showHidden: showHidden, sortKey: sortKey, ascending: ascending, groupKey: groupKey) }
        set { (showHidden, sortKey, ascending, groupKey) = (newValue.showHidden, newValue.sortKey, newValue.ascending, newValue.groupKey) }
    }

    /// The field that remembers a mode's zoom.
    private static func zoomField(of mode: ViewMode) -> WritableKeyPath<Self, Int> {
        switch mode {
        case .details: return \.detailsZoomIndex
        case .icons: return \.iconsZoomIndex
        case .columns: return \.columnsZoomIndex
        }
    }

    func zoomIndex(for mode: ViewMode) -> Int { ZoomLevel.clamp(self[keyPath: Self.zoomField(of: mode)], for: mode) }

    mutating func setZoomIndex(_ index: Int, for mode: ViewMode) {
        self[keyPath: Self.zoomField(of: mode)] = ZoomLevel.clamp(index, for: mode)
    }

    /// What the store keeps and compares.
    var normalized: Self {
        var result = self
        for mode in ViewMode.allCases { result.setZoomIndex(zoomIndex(for: mode), for: mode) }
        if result.lastGroupKey == .none { result.lastGroupKey = .kind }
        // Sorted and deduplicated so two equal column sets compare equal and
        // a reordering alone never counts as an effective user change.
        result.listColumns = Array(Set(listColumns)).sorted()
        result.listColumnWidths = Self.normalizedListColumnWidths(listColumnWidths)
        result.columnViewWidths = Self.normalizedColumnViewWidths(columnViewWidths)
        return result
    }
}

extension DirectoryViewProperties {
    /// A value this version does not know, or one an older version never wrote,
    /// leaves the default.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        values.read(.viewMode, into: &viewMode)
        values.read(.detailsZoomIndex, into: &detailsZoomIndex)
        values.read(.iconsZoomIndex, into: &iconsZoomIndex)
        values.read(.columnsZoomIndex, into: &columnsZoomIndex)
        values.read(.sortKey, into: &sortKey)
        values.read(.ascending, into: &ascending)
        values.read(.groupKey, into: &groupKey)
        values.read(.lastGroupKey, into: &lastGroupKey)
        values.read(.showHidden, into: &showHidden)
        values.read(.showPreviews, into: &showPreviews)
        values.read(.listColumns, into: &listColumns)
        values.read(.calculateAllSizes, into: &calculateAllSizes)
        values.read(.listColumnWidths, into: &listColumnWidths)
        values.read(.columnViewWidths, into: &columnViewWidths)
        self = normalized
    }
}
