import AppKit
@testable import TursoraKit

/// Checks readable geometry, overflow routing, and adaptive tab rendering.
enum TabAppearanceSmokeTests: SmokeSuite {
    static let name = "Tab appearance"
    static let checkPrefix = "tab appearance: "

    @MainActor static func run() async throws {
        geometry()
        softWidthCap()
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 720, height: TabBarView.height))
        let window = NSWindow(contentRect: bar.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = bar
        defer { window.close() }
        let titles = ["Design | Delivery", "A long folder name with a recognizable ending", "Research"]
        bar.reload(titles: titles, selected: 1, toolTips: ["/Design\n/Delivery", "/Long", "/Research"])
        bar.layoutSubtreeIfNeeded()
        for index in titles.indices {
            let frame = bar.frame(of: bar.items[index])
            let label = bar.frame(of: bar.items[index].label)
            let close = bar.frame(of: bar.items[index].closeButton)
            check("title \(index) reserves symmetrical space", abs(label.midX - frame.midX) < 1)
            check("close \(index) has usable target", close.width >= 20 && close.height >= 20)
            check("hit test \(index)", bar.tabIndex(at: NSPoint(x: frame.midX, y: frame.midY)) == index)
        }
        let titleBeforeHover = bar.frame(of: bar.items[0].label)
        bar.items[0].hovered = true
        check("hover reveals close without moving title", bar.items[0].closeButton.isHidden == false && bar.frame(of: bar.items[0].label) == titleBeforeHover)
        bar.items[0].hovered = false
        check("leaving a background tab hides close", bar.items[0].closeButton.isHidden == true)
        check("full split tooltip retained", bar.toolTips[0] == "/Design\n/Delivery")

        let many = (0..<20).map { "Folder \($0)" }
        overflow(bar, titles: many)
        splitTitleDivider(bar)
        mouseInteractions(bar, window: window, titles: many)
        bar.reload(titles: titles, selected: 1)
        bar.frame.size.width = 720
        bar.layoutSubtreeIfNeeded()
        check("closing overflow restores visible geometry", !bar.geometry.isOverflowing && abs(bar.scrollOffset) < 1)
        palettes(bar, window: window)
    }

    private static func overflow(_ bar: TabBarView, titles many: [String]) {
        bar.frame.size.width = 400
        bar.reload(titles: many, selected: 19)
        bar.layoutSubtreeIfNeeded()
        let layout = bar.geometry
        let selected = bar.frame(of: bar.items[19])
        check("overflow reveals last selected tab", layout.isOverflowing && layout.viewportFrame.contains(selected))
        check("scrolled selection hit test uses viewport coordinates", bar.tabIndex(at: NSPoint(x: selected.midX, y: selected.midY)) == 19)
        check("add button cannot resolve to an offscreen tab", bar.tabIndex(at: NSPoint(x: layout.addButtonFrame.midX, y: layout.addButtonFrame.midY)) == nil)
        let menu = bar.overflowMenu()
        check("overflow menu includes every title", menu.items.map(\.title) == many)
        check("overflow menu marks current page", menu.items.indices.filter { menu.items[$0].state == .on } == [19])
        var chosen: Int?
        bar.onSelect = { chosen = $0 }
        func choose(_ item: NSMenuItem) {
            if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        }
        choose(menu.items[2])
        check("overflow menu routes clicked tab", chosen == 2)
        bar.reload(titles: many, selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("switching back reveals first page", bar.geometry.viewportFrame.contains(bar.frame(of: bar.items[0])))
        bar.scroll(to: 500)
        let offset = bar.scrollOffset
        bar.reload(titles: many, selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("unrelated reload preserves user scroll", abs(bar.scrollOffset - offset) < 1)
        chosen = nil
        choose(menu.items[2])
        check("stale overflow menu never selects another page", chosen == nil)
        choose(bar.overflowMenu().items[0])
        bar.layoutSubtreeIfNeeded()
        check("choosing current tab reveals it after manual scrolling", bar.geometry.viewportFrame.contains(bar.frame(of: bar.items[0])))
    }

    private static func palettes(_ bar: TabBarView, window: NSWindow) {
        var fills: [CGFloat] = []
        for appearanceName: NSAppearance.Name in [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .aqua] {
            let appearance = NSAppearance(named: appearanceName)!
            window.appearance = appearance
            bar.needsDisplay = true
            bar.displayIfNeeded()
            for active in [true, false] {
                let colors = TabStripColors(appearance: appearance, active: active)
                check("\(appearanceName.rawValue) active=\(active) selected text is readable", contrast(colors.selectedText, colors.selectedFill) >= 4.5)
                check("\(appearanceName.rawValue) active=\(active) inactive text is readable", contrast(colors.inactiveText, colors.rail) >= 3)
                check("\(appearanceName.rawValue) active=\(active) selection has a distinct surface", abs(luminance(colors.selectedFill) - luminance(colors.rail)) > 0.015)
            }
            let color = TabStripColors(appearance: appearance, active: true).background
            fills.append(luminance(color))
            guard let bitmap = bar.bitmapImageRepForCachingDisplay(in: bar.bounds) else {
                fail("\(appearanceName.rawValue) produces a bitmap")
            }
            bar.cacheDisplay(in: bar.bounds, to: bitmap)
            check("\(appearanceName.rawValue) produces rendered content", bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
            let sampled = bitmap.colorAt(x: 1, y: bitmap.pixelsHigh / 2)!
            // The cached bitmap can come back tagged NSCalibratedRGB (generic, gamma 1.8)
            // rather than sRGB while its pixel values are still the sRGB components the
            // view filled with: 236/255 for windowBackgroundColor on an M4 under macOS 26.
            // Converting that tag through sRGB shifts the luminance by ~0.03, past the
            // tolerance, so compare the components as drawn.
            let edge = NSColor(srgbRed: sampled.redComponent, green: sampled.greenComponent, blue: sampled.blueComponent, alpha: 1)
            check("\(appearanceName.rawValue) redraws the actual strip background", abs(luminance(edge) - luminance(color)) < 0.025,
                  "edge=\(luminance(edge)) expected=\(luminance(color)) pixel=\(sampled)")
            let actualLabel = bar.items[1].label.textColor!
            let expectedLabel = TabStripColors(appearance: appearance, active: window.isKeyWindow).selectedText
            check("\(appearanceName.rawValue) refreshes the existing label", abs(luminance(actualLabel) - luminance(expectedLabel)) < 0.001)
        }
        check("light and dark produce different surfaces", fills[0] - fills[1] > 0.4)
        check("switching back restores original palette", abs(fills[0] - fills[4]) < 0.001)
    }

    private static func mouseInteractions(_ bar: TabBarView, window: NSWindow, titles: [String]) {
        bar.reload(titles: titles, selected: 19)
        bar.layoutSubtreeIfNeeded()
        let frame = bar.frame(of: bar.items[18])
        let start = NSPoint(x: frame.midX, y: frame.midY)
        var target = bar.hitTest(start)
        while let view = target, view !== bar, view.accessibilityRole() != .radioButton { target = view.superview }
        guard let target, target !== bar else { fail("scrolled tab has an actionable hit target") }
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: bar.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        var selected: Int?, dropped: Int?, moved: (Int, Int)?
        bar.onSelect = { selected = $0 }
        bar.onDropOutside = { index, _ in dropped = index }
        bar.onMove = { moved = ($0, $1) }
        target.mouseDown(with: event(.leftMouseDown, start))
        check("mouse down preserves the split drop destination", selected == nil)
        let below = NSPoint(x: start.x, y: -20)
        target.mouseDragged(with: event(.leftMouseDragged, below))
        target.mouseUp(with: event(.leftMouseUp, below))
        check("vertical drag from scrolled tab reports original identity", dropped == 18 && selected == nil)
        target.mouseDown(with: event(.leftMouseDown, start))
        target.mouseUp(with: event(.leftMouseUp, start))
        check("ordinary tab click still selects on release", selected == 18)
        selected = nil
        target.mouseDown(with: event(.leftMouseDown, start))
        let to = NSPoint(x: start.x - bar.geometry.tabWidth, y: start.y)
        target.mouseDragged(with: event(.leftMouseDragged, to))
        target.mouseUp(with: event(.leftMouseUp, to))
        check("reorder after scroll reports model indices", moved?.0 == 18 && moved?.1 == 17 && selected == nil)
        bar.reload(titles: titles, selected: 19)
        bar.layoutSubtreeIfNeeded()
        target.mouseDown(with: event(.leftMouseDown, start))
        target.mouseDragged(with: event(.leftMouseDragged, to))
        moved = nil
        bar.reload(titles: ["Survivor"], selected: 0)
        target.mouseUp(with: event(.leftMouseUp, to))
        check("model reload cancels an in-flight reorder safely", moved == nil && bar.titles == ["Survivor"])
    }

    /// A tab stops growing well before the window edge, but the cap yields to a
    /// title that needs the room, and New Tab follows the tabs it adds to (D79).
    private static func softWidthCap() {
        let height = TabBarView.height
        let lone = TabStripLayout(width: 1600, height: height, tabCount: 1)
        check("a lone tab stops at the preferred width instead of filling the strip",
              lone.tabWidth == TabStripLayout.preferredTabWidth, "\(lone.tabWidth)")
        check("New Tab follows a lone tab instead of sitting at the trailing edge",
              lone.addButtonFollowsTabs
                  && abs(lone.addButtonFrame.minX - (lone.viewportFrame.maxX + TabStripLayout.controlGap)) < 0.01,
              "add=\(lone.addButtonFrame.minX) viewport=\(lone.viewportFrame.maxX)")
        check("New Tab nowhere near the trailing edge of a mostly empty strip",
              lone.addButtonFrame.maxX < 1600 / 3, "\(lone.addButtonFrame.maxX)")
        check("a short title never shrinks a tab below the preferred width",
              TabStripLayout(width: 1600, height: height, tabCount: 1, naturalTabWidth: 60).tabWidth
                  == TabStripLayout.preferredTabWidth)
        let long = TabStripLayout(width: 1600, height: height, tabCount: 1, naturalTabWidth: 360)
        check("a long title passes the preferred width when the strip has the room",
              long.tabWidth == 360, "\(long.tabWidth)")
        check("no title grows a tab past the ceiling",
              TabStripLayout(width: 1600, height: height, tabCount: 1, naturalTabWidth: 5000).tabWidth
                  == TabStripLayout.maximumTabWidth)
        let pair = TabStripLayout(width: 1600, height: height, tabCount: 2, naturalTabWidth: 300)
        check("every tab keeps one width, so a drag hit test stays uniform",
              pair.tabWidth == 300 && pair.frameForTab(1).minX - pair.frameForTab(0).minX == pair.tabWidth)
        let crowded = TabStripLayout(width: 900, height: height, tabCount: 5, naturalTabWidth: 400)
        check("a crowded strip shares its room equally rather than honouring the title",
              crowded.tabWidth < TabStripLayout.preferredTabWidth, "\(crowded.tabWidth)")
        check("tabs that fill the strip leave New Tab at the trailing edge",
              !crowded.addButtonFollowsTabs
                  && abs(crowded.addButtonFrame.maxX - (900 - TabStripLayout.horizontalInset)) < 0.01)
        let packed = TabStripLayout(width: 400, height: height, tabCount: 20)
        check("an overflowing strip keeps New Tab beside the overflow control",
              packed.isOverflowing && !packed.addButtonFollowsTabs
                  && packed.addButtonFrame.minX > packed.overflowButtonFrame!.minX)
    }

    /// A split name is divided by a drawn rule that runs the height of the tab,
    /// not by a "|" character sitting on the text baseline (D78).
    private static func splitTitleDivider(_ bar: TabBarView) {
        bar.frame.size.width = 720
        let split = TabTitle(left: "Design", right: "Delivery")
        bar.reload(titles: [split, TabTitle("Research")], selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("a plain tab draws no rule", bar.items[1].dividerFrame == nil)
        check("a plain tab has no trailing name", bar.items[1].trailingLabel.isHidden)
        let item = bar.items[0]
        guard let divider = item.dividerFrame, !item.trailingLabel.isHidden else {
            fail("a split tab draws a rule between its two names", "no rule or trailing label")
        }
        let leading = bar.frame(of: item.label), rule = bar.convert(divider, from: item)
        let trailing = bar.frame(of: item.trailingLabel), tab = bar.frame(of: item)
        check("a split tab draws a rule between its two names",
              leading.maxX <= rule.minX + 0.01 && rule.maxX <= trailing.minX + 0.01,
              "\(leading) \(rule) \(trailing)")
        check("the rule runs the height of the tab rather than the height of the text",
              rule.height >= tab.height - 1.01 && rule.minY <= tab.minY + 0.51 && rule.height > leading.height,
              "rule=\(rule) tab=\(tab) text=\(leading)")
        check("the rule is a hairline", rule.width == TabBarView.titleDividerWidth)
        check("the rule keeps air on both sides",
              abs(rule.minX - leading.maxX - TabBarView.titleDividerGap) < 0.01
                  && abs(trailing.minX - rule.maxX - TabBarView.titleDividerGap) < 0.01)
        check("both names are visible and never overlap",
              leading.width > 0 && trailing.width > 0 && leading.maxX <= trailing.minX)
        check("the pair sits centred in the tab",
              abs((leading.minX + trailing.maxX) / 2 - tab.midX) < 1,
              "\(leading.minX) \(trailing.maxX) \(tab.midX)")
        check("no name carries the separator character",
              !bar.tabTitles[0].left.contains("|") && !(bar.tabTitles[0].right?.contains("|") ?? false))
        check("the plain form still joins for tooltips and renaming", bar.titles[0] == "Design | Delivery")
        // The owner chose the plain rule over dimming the inactive side, so
        // neither half may be rendered as the quieter one (D78).
        bar.reload(titles: [split, TabTitle(left: "Notes", right: "Drafts")], selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("both halves of a split name render in the same colour",
              bar.items[0].label.textColor == bar.items[0].trailingLabel.textColor
                  && bar.items[1].label.textColor == bar.items[1].trailingLabel.textColor)
        check("a background split tab dims both halves together, not one of them",
              bar.items[1].label.textColor != bar.items[0].label.textColor)
        check("a background split tab still draws its rule", bar.items[1].dividerFrame != nil)
        let colors = TabStripColors(appearance: NSAppearance(named: .aqua)!, active: true)
        check("the divider is quieter on a background tab than on the selected one",
              colors.titleDivider.alphaComponent > colors.inactiveTitleDivider.alphaComponent)

        // Two long names share the room; a short one keeps all it needs.
        let wide = String(repeating: "Wide ", count: 20), narrow = "Doc"
        bar.reload(titles: [TabTitle(left: wide, right: wide)], selected: 0)
        bar.layoutSubtreeIfNeeded()
        let halves = [item.label, item.trailingLabel].map(\.frame.width)
        check("two long names are truncated to the same width", abs(halves[0] - halves[1]) < 1, "\(halves)")
        bar.reload(titles: [TabTitle(left: narrow, right: wide)], selected: 0)
        bar.layoutSubtreeIfNeeded()
        let short = item.label.frame
        check("a short name is not truncated beside a long one",
              short.width < item.frame.width / 3 && short.width > 0, "\(short.width)")
        check("the long name takes the room the short one leaves", item.trailingLabel.frame.width > short.width * 2)
        // A name must render whole when the tab has room for it. NSTextField
        // insets its text inside its cell, so a label framed at the raw glyph
        // width truncates with an ellipsis even in a half-empty tab — the exact
        // failure D78 exists to remove. The cell reports that itself.
        bar.reload(titles: [TabTitle(left: "Documents", right: "Downloads")], selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("neither half of a split name is truncated when the tab has room",
              isFullyShown(item.label) && isFullyShown(item.trailingLabel),
              "tab=\(bar.geometry.tabWidth) leading=\(item.label.frame.width) trailing=\(item.trailingLabel.frame.width)")
        bar.reload(titles: [TabTitle("Documents")], selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("a plain name is not truncated either", isFullyShown(item.label))

        // The strip must do its own measuring. Every check above this point
        // survives `naturalTabWidth` returning 0, because a fair share binds
        // below the preferred width in those fixtures. This one does not: at one
        // tab in a 720 pt strip the share is 672, so the measurement decides.
        bar.reload(titles: [TabTitle("Doc")], selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("a short title settles a lone tab at the preferred width",
              bar.geometry.tabWidth == TabStripLayout.preferredTabWidth, "\(bar.geometry.tabWidth)")
        bar.reload(titles: [TabTitle(left: wide, right: wide)], selected: 0)
        bar.layoutSubtreeIfNeeded()
        let measured = bar.geometry.tabWidth
        check("the strip measures a long title and grows the tab past the preferred width",
              measured > TabStripLayout.preferredTabWidth && measured <= TabStripLayout.maximumTabWidth,
              "\(measured)")
        // And the measurement must count the divider, not just the two names.
        let pair = ("Quarterly Planning", "Delivery Review")
        bar.reload(titles: [TabTitle(left: pair.0, right: pair.1)], selected: 0)
        bar.layoutSubtreeIfNeeded()
        let splitWidth = bar.geometry.tabWidth
        bar.reload(titles: [TabTitle(pair.0)], selected: 0)
        bar.layoutSubtreeIfNeeded()
        check("a split tab is wider than the same tab unsplit", splitWidth > bar.geometry.tabWidth,
              "split=\(splitWidth) plain=\(bar.geometry.tabWidth)")
    }

    private static func geometry() {
        let finiteChecks = SmokeCheckGroup(name: "finite nonnegative geometry across strip sizes", prefix: checkPrefix)
        let newTabChecks = SmokeCheckGroup(name: "new tab remains outside viewport", prefix: checkPrefix)
        let readableChecks = SmokeCheckGroup(name: "titles remain readable", prefix: checkPrefix)
        let tabOverlapChecks = SmokeCheckGroup(name: "tab slots never overlap", prefix: checkPrefix)
        let documentChecks = SmokeCheckGroup(name: "document contains last tab", prefix: checkPrefix)
        let overflowChecks = SmokeCheckGroup(name: "overflow controls never overlap", prefix: checkPrefix)
        for width: CGFloat in [0, 50, 240, 400, 720, 1200, 1800] {
            for count in [0, 1, 2, 3, 8, 40] {
                let layout = TabStripLayout(width: width, height: TabBarView.height, tabCount: count)
                finiteChecks.check(layout.tabWidth.isFinite && layout.tabWidth >= 0 && layout.viewportFrame.width >= 0 && layout.contentWidth >= 0,
                                   "width=\(width), tabCount=\(count)")
                guard width >= 240, count > 0 else { continue }
                newTabChecks.check(layout.viewportFrame.maxX <= layout.addButtonFrame.minX, "width=\(width), tabCount=\(count)")
                readableChecks.check(layout.tabWidth >= 120, "width=\(width), tabCount=\(count)")
                let frames = (0..<count).map { layout.frameForTab($0) }
                tabOverlapChecks.check(zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 0.01 },
                                       "width=\(width), tabCount=\(count)")
                documentChecks.check(frames.last!.maxX <= layout.contentWidth + 0.01, "width=\(width), tabCount=\(count)")
                if let overflow = layout.overflowButtonFrame {
                    overflowChecks.check(overflow.minX >= layout.viewportFrame.maxX && overflow.maxX <= layout.addButtonFrame.minX,
                                         "width=\(width), tabCount=\(count)")
                }
            }
        }
        finiteChecks.finish()
        newTabChecks.finish()
        readableChecks.finish()
        tabOverlapChecks.finish()
        documentChecks.finish()
        overflowChecks.finish()
    }

    /// Whether the label renders its whole string. Asks the cell, which is the
    /// only authority on where AppKit actually clips: it offers an expansion
    /// frame exactly when it judges its own text clipped.
    private static func isFullyShown(_ field: NSTextField) -> Bool {
        field.cell!.expansionFrame(withFrame: field.bounds, in: field).isEmpty
    }

    private static func luminance(_ color: NSColor) -> CGFloat {
        guard let c = color.usingColorSpace(.sRGB) else { return -1 }
        func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }

    private static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        guard let foreground = a.usingColorSpace(.sRGB), let background = b.usingColorSpace(.sRGB) else { return 0 }
        let alpha = foreground.alphaComponent
        let rendered = NSColor(srgbRed: foreground.redComponent * alpha + background.redComponent * (1 - alpha),
                               green: foreground.greenComponent * alpha + background.greenComponent * (1 - alpha),
                               blue: foreground.blueComponent * alpha + background.blueComponent * (1 - alpha), alpha: 1)
        let x = luminance(rendered), y = luminance(background)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

extension TabBarView {
    /// Where a tab, or a part of one, is in the strip's own coordinates.
    func frame(of part: NSView) -> NSRect { convert(part.bounds, from: part) }
}

private extension TabBarView {
    var scrollOffset: CGFloat { items[0].enclosingScrollView!.contentView.bounds.minX }
    func reload(titles: [TabTitle], selected: Int) { reload(titles: titles, selected: selected, toolTips: titles.map(\.plain)) }
    func reload(titles: [String], selected: Int, toolTips: [String]? = nil) {
        reload(titles: titles.map { TabTitle($0) }, selected: selected, toolTips: toolTips ?? titles)
    }
}
