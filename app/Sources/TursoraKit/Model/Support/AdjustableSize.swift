import Foundation

extension Double {
    /// The nearest value in `range`; `fallback` for infinity and what is not a number.
    func clamped(to range: ClosedRange<Double>, or fallback: Double) -> Double {
        isFinite ? min(range.upperBound, max(range.lowerBound, self)) : fallback
    }
}

/// Something the user can drag: how far, and where it is until then. The view
/// that is dragged and the file that remembers it take both from here.
struct AdjustableSize {
    let range: ClosedRange<Double>
    let standard: Double

    func clamped(_ value: Double) -> Double { value.clamped(to: range, or: standard) }
}
