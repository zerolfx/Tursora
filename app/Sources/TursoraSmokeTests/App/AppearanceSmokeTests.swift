import AppKit
@testable import TursoraKit

/// Exercise existing layer surfaces across appearance changes without changing
/// the application's or the user's system appearance preference.
enum AppearanceSmokeTests: SmokeSuite {
    static let name = "Appearance"
    static let checkPrefix = "appearance: "
    private static let light = NSAppearance(named: .aqua)!
    private static let dark = NSAppearance(named: .darkAqua)!

    @MainActor static func run() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        await semanticLayer(in: window)
        await transferCard(in: window)
        await completionPopup(over: window)
        try await activePaneIndicator()
    }

    @MainActor private static func semanticLayer(in window: NSWindow) async {
        let surface = AdaptiveLayerView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        surface.semanticBackgroundColor = .windowBackgroundColor
        surface.semanticBorderColor = .separatorColor
        func isPainted(for appearance: NSAppearance) -> Bool {
            matches(surface.layer?.backgroundColor, .windowBackgroundColor, in: appearance)
                && matches(surface.layer?.borderColor, .separatorColor, in: appearance)
        }
        window.appearance = light
        window.contentView = surface
        window.orderFront(nil)
        // Resolve under a deliberately different ambient appearance: layers
        // must follow their owner even when another window is being drawn.
        dark.performAsCurrentDrawingAppearance { surface.updateLayer() }
        let lightFill = surface.layer?.backgroundColor
        check("semantic layer resolves its own light appearance", isPainted(for: light))
        window.appearance = dark
        let darkRendered = await rendered(surface) { isPainted(for: dark) }
        check("attached semantic layer redraws after a dark appearance change", darkRendered)
        check("light and dark surface fills differ", lightFill != surface.layer?.backgroundColor)
        window.appearance = light
        let lightRendered = await rendered(surface) { isPainted(for: light) }
        check("attached semantic layer redraws when light appearance returns", lightRendered)
    }

    @MainActor private static func transferCard(in window: NSWindow) async {
        window.contentView = NSView()
        let task = TransferTask(sources: [URL(fileURLWithPath: "/tmp/appearance-source")],
                                destination: URL(fileURLWithPath: "/tmp"), kind: .copy)
        let row = TransferTaskRowView(task: task)
        window.contentView?.pinToEdges(row)
        for appearance in [light, dark, light] {
            window.appearance = appearance
            let didRender = await rendered(row) { matches(row.layer?.borderColor, .separatorColor, in: appearance) }
            check("transfer card border follows \(appearance.name.rawValue)", didRender)
        }
    }

    @MainActor private static func completionPopup(over window: NSWindow) async {
        let popup = CompletionPopup()
        defer { popup.hide() }
        let candidates = ["Documents/", "Downloads/"]
        let anchor = NSRect(x: 80, y: 240, width: 240, height: 24)
        window.appearance = light
        popup.show(candidates, below: anchor, in: window)
        popup.moveSelection(by: 1)
        for appearance in [light, dark, light] {
            window.appearance = appearance
            let surface = popup.list.card
            let didRender = await rendered(surface) {
                uses(appearance, surface)
                    && matches(surface.layer?.backgroundColor, .windowBackgroundColor, in: appearance)
                    && matches(surface.layer?.borderColor, .separatorColor, in: appearance)
            }
            check("open completion popup follows parent \(appearance.name.rawValue)", didRender)
            check("completion appearance change preserves candidates and selection",
                  popup.candidates == candidates && popup.selectedCandidate == candidates[0])
        }
        popup.hide()
        window.appearance = dark
        popup.show(candidates, below: anchor, in: window)
        let reopened = await rendered(popup.list.card) {
            matches(popup.list.card.layer?.backgroundColor, .windowBackgroundColor, in: dark)
        }
        check("completion popup reopened after a hidden theme change uses the new appearance", reopened)
    }

    @MainActor private static func activePaneIndicator() async throws {
        let workspace = try SmokeWorkspace("appearance")
        defer { workspace.remove() }
        let browser = workspace.openWindow(key: true).browser
        await listed(browser, at: workspace.root)
        browser.setActiveIndicator(true)
        let indicator = browser.activeIndicator
        for appearance in [light, dark, light] {
            browser.view.appearance = appearance
            let didRender = await rendered(indicator) {
                uses(appearance, indicator) && matches(indicator.layer?.backgroundColor, .controlAccentColor, in: appearance)
            }
            check("active pane indicator follows \(appearance.name.rawValue)", didRender)
        }
        browser.setActiveIndicator(false)
        let cleared = await rendered(indicator) { indicator.layer?.backgroundColor?.alpha == 0 }
        check("inactive pane indicator remains transparent", cleared)
    }

    /// Appearance invalidation is delivered through AppKit's display cycle.
    /// Check actual layer output while yielding the main run loop, without
    /// forcing needsDisplay or directly invoking the updateLayer override.
    @MainActor private static func rendered(_ view: NSView, matches condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        repeat {
            view.window?.contentView?.layoutSubtreeIfNeeded()
            view.window?.displayIfNeeded()
            view.displayIfNeeded()
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return condition()
    }

    @MainActor private static func uses(_ appearance: NSAppearance, _ view: NSView) -> Bool {
        let names: [NSAppearance.Name] = [.aqua, .darkAqua]
        return view.effectiveAppearance.bestMatch(from: names) == appearance.bestMatch(from: names)
    }

    private static func matches(_ actual: CGColor?, _ color: NSColor, in appearance: NSAppearance) -> Bool {
        var expected: CGColor?
        appearance.performAsCurrentDrawingAppearance { expected = color.cgColor }
        return actual != nil && actual == expected
    }
}
