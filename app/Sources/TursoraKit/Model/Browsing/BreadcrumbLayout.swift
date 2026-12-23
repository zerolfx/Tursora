import Foundation

/// Which segments of a path the address bar has room for, and where they and
/// their controls go. Frames are in the bar's coordinates; one that is not
/// shown has none.
struct BreadcrumbLayout {
    static let inset: CGFloat = 6
    static let chevronWidth: CGFloat = 20
    static let overflowWidth: CGFloat = 30
    static let controlHeight: CGFloat = 22
    static let maximumCaptionWidth: CGFloat = 220
    static let minimumCaptionWidth: CGFloat = 60

    /// Segments folded into the "…" menu. The first segment is never one.
    let folded: Range<Int>
    let segmentFrames: [CGRect?]
    /// The subfolder control after each segment. While segments are folded,
    /// the first one gives its place to the "…".
    let chevronFrames: [CGRect?]
    let overflowFrame: CGRect?

    /// `captionWidths` are the widths the segments would like, leading first.
    init(size: CGSize, captionWidths: [CGFloat]) {
        let count = captionWidths.count
        let available = size.width - Self.inset * 2
        var widths = captionWidths.map { min($0, Self.maximumCaptionWidth) }
        func total(from start: Int) -> CGFloat {
            var total = widths[start...].reduce(0, +) + CGFloat(count - start) * Self.chevronWidth
            if start > 0 { total += widths[0] + Self.overflowWidth }        // root stays, plus the "…"
            return total
        }
        // 1. Fold leading segments (never the first) into "…" until it fits.
        var firstVisible = 0
        while count > 2, firstVisible < count - 1, total(from: firstVisible) > available {
            firstVisible = max(firstVisible, 1) + 1
        }
        folded = firstVisible > 0 ? 1..<firstVisible : 0..<0
        // 2. Still too wide (few but long segments): shrink the widest visible
        //    ones — the buttons truncate their titles in the middle.
        let visible = (0..<count).filter { $0 == 0 || $0 >= firstVisible }
        // A split pane can be only 160 pt wide. Share its remaining width
        // between captions so even the trailing subfolder control stays inside.
        let controlsWidth = CGFloat(visible.count - (folded.isEmpty ? 0 : 1)) * Self.chevronWidth
            + (folded.isEmpty ? 0 : Self.overflowWidth)
        let minimumWidth = min(Self.minimumCaptionWidth, max(0, (available - controlsWidth) / CGFloat(max(1, visible.count))))
        var excess = total(from: firstVisible) - available
        while excess > 0, let widest = visible.max(by: { widths[$0] < widths[$1] }), widths[widest] > minimumWidth {
            let cut = min(excess, widths[widest] - minimumWidth)
            widths[widest] -= cut
            excess -= cut
        }

        var x = Self.inset
        func place(_ width: CGFloat) -> CGRect {
            defer { x += width }
            return CGRect(x: x, y: (size.height - Self.controlHeight) / 2, width: width, height: Self.controlHeight)
        }
        var segments = [CGRect?](repeating: nil, count: count), chevrons = segments
        var overflow: CGRect?
        for index in visible {
            segments[index] = place(widths[index])
            if index == 0, !folded.isEmpty { overflow = place(Self.overflowWidth) } else { chevrons[index] = place(Self.chevronWidth) }
        }
        segmentFrames = segments
        chevronFrames = chevrons
        overflowFrame = overflow
    }
}
