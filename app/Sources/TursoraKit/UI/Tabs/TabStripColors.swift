import AppKit

/// What the tab strip is painted with, worked out from the system colours of one appearance.
struct TabStripColors {
    let background: NSColor
    let rail: NSColor
    let selectedFill: NSColor
    let selectedBorder: NSColor
    let selectedText: NSColor
    let inactiveText: NSColor
    let hoverFill: NSColor
    let divider: NSColor
    /// The rule drawn between the two halves of a split tab's name.
    let titleDivider: NSColor
    let inactiveTitleDivider: NSColor

    init(appearance: NSAppearance, active: Bool) {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var base = NSColor.clear, label = NSColor.clear, secondary = NSColor.clear, text = NSColor.clear
        // Resolve semantic colors while the requested appearance is current.
        // Never retain a CGColor that becomes stale when the theme changes.
        appearance.performAsCurrentDrawingAppearance {
            func resolved(_ color: NSColor) -> NSColor { color.usingColorSpace(.sRGB) ?? color }
            base = resolved(.windowBackgroundColor)
            label = resolved(.labelColor)
            secondary = resolved(.secondaryLabelColor)
            text = resolved(.textBackgroundColor)
        }
        let opaqueLabel = label.withAlphaComponent(1)
        let raisedTarget = dark ? opaqueLabel : text.withAlphaComponent(1)
        background = base
        rail = base.blended(withFraction: dark ? 0.025 : 0.035, of: opaqueLabel) ?? base
        selectedFill = base.blended(withFraction: dark ? (active ? 0.13 : 0.075) : (active ? 0.88 : 0.45), of: raisedTarget) ?? base
        selectedBorder = label.withAlphaComponent(active ? 0.12 : 0.075)
        selectedText = label
        inactiveText = secondary
        hoverFill = label.withAlphaComponent(dark ? 0.07 : 0.045)
        divider = label.withAlphaComponent(0.1)
        titleDivider = label.withAlphaComponent(0.18)
        inactiveTitleDivider = label.withAlphaComponent(0.12)
    }
}
