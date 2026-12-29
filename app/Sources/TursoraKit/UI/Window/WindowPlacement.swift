import AppKit

/// Where a window stands on the screen and what size it opens at.
enum WindowPlacement {
    /// What a window is given. AppKit raises it (measured: 380 points high), so
    /// the minimum in force is the window's own `minSize`.
    static let minimumSize = NSSize(width: 560, height: 360)
    /// The content size a new window opens at when no size is remembered.
    static let defaultContentSize = NSSize(width: 1000, height: 640)
    /// AppKit's frame autosave always writes UserDefaults.standard, even when
    /// our own stores use an isolated smoke/QA suite, so isolated runs use none.
    static var frameAutosaveName: String? { AppDefaults.isolatedDomain == nil ? "TursoraMainWindow" : nil }

    /// Sizes a new window, once its content controller and toolbar are attached
    /// (issue #40, D116). Attaching the content shrinks the window to its
    /// minimum, and with the autosave name already set AppKit would save that as
    /// the remembered frame. So the default size comes after it, and the
    /// remembered frame over that. The autosave name has one owner: a second
    /// window reads the remembered frame without owning it (the application
    /// cascades its position). A remembered frame at the minimum was saved in the
    /// wrong order by an earlier version, and is discarded.
    ///
    /// The smoke suite passes its own `restore`, since AppKit's autosave writes
    /// the real domain.
    static func applyInitialFrame(to window: NSWindow, restore: (NSWindow) -> Void = restoreRememberedFrame) {
        window.setContentSize(defaultContentSize)
        window.center()
        restore(window)
        if let saved = descriptorSize(window.frameDescriptor), isCollapsedFrame(saved, minimum: window.minSize) {
            window.setContentSize(defaultContentSize)
            window.center()
        }
    }

    private static func restoreRememberedFrame(of window: NSWindow) {
        guard let frameAutosaveName else { return }
        // Only the first window owns the name; every window reads the frame.
        _ = window.setFrameAutosaveName(frameAutosaveName)
        window.setFrameUsingName(frameAutosaveName)
    }

    /// Places `window` one cascade step down from `last`, and never moves
    /// `last`. `cascadeTopLeft(from:)` first positions its own receiver, so
    /// asking `last` for the step would move it to where it already is. Even
    /// that untiles a window tiled with Window ▸ Move & Resize, measured in the
    /// packaged app: File ▸ New Window would put the first window back to its
    /// untiled size, which AppKit then saves as the remembered frame (D116).
    static func cascade(_ window: NSWindow, from last: NSWindow) {
        // Asked of `window` placed on `last`'s corner, the step is the one
        // `last` would give. Set, not cascaded again: a second
        // `cascadeTopLeft` pushes a window that reaches into the Dock up above
        // `last` instead of down from it.
        let next = window.cascadeTopLeft(from: NSPoint(x: last.frame.minX, y: last.frame.maxY))
        window.setFrameTopLeftPoint(next)
    }

    /// The size in a frame descriptor ("x y width height screen…"), the form
    /// AppKit saves; it leaves the toolbar out, so it is not `frame.size`.
    static func descriptorSize(_ descriptor: String) -> NSSize? {
        let fields = descriptor.split(separator: " ").compactMap { Double($0) }
        guard fields.count >= 4 else { return nil }
        return NSSize(width: fields[2], height: fields[3])
    }

    /// A remembered frame no larger than the window's minimum in both
    /// directions is the one issue #40 saved, not a size anybody chose.
    static func isCollapsedFrame(_ size: NSSize, minimum: NSSize) -> Bool {
        size.width <= minimum.width && size.height <= minimum.height
    }

    // MARK: - A saved desktop

    /// Window frames are screen coordinates, including the title bar. Reconnect a
    /// saved desktop to today's displays without depending on screen identities.
    static func constrainedFrame(_ proposed: NSRect, visibleFrames: [NSRect], minimumSize: NSSize) -> NSRect {
        let screens = visibleFrames.filter {
            $0.width.isFinite && $0.height.isFinite && $0.minX.isFinite && $0.minY.isFinite
                && $0.width > 0 && $0.height > 0
        }
        let finite = proposed.minX.isFinite && proposed.minY.isFinite
            && proposed.width.isFinite && proposed.height.isFinite && proposed.width > 0 && proposed.height > 0
        guard !screens.isEmpty else {
            return finite ? proposed : NSRect(origin: .zero, size: minimumSize)
        }
        let source = finite ? proposed : NSRect(origin: screens[0].origin, size: minimumSize)
        let screen = screens.max { a, b in
            let aa = intersectionArea(source, a), ba = intersectionArea(source, b)
            if aa != ba { return aa < ba }
            return distanceSquared(source, a) > distanceSquared(source, b)
        } ?? screens[0]
        let width = min(screen.width, max(minimumSize.width, source.width))
        let height = min(screen.height, max(minimumSize.height, source.height))
        return NSRect(x: min(screen.maxX - width, max(screen.minX, source.minX)),
                      y: min(screen.maxY - height, max(screen.minY, source.minY)),
                      width: width, height: height)
    }

    private static func intersectionArea(_ a: NSRect, _ b: NSRect) -> CGFloat {
        let intersection = a.intersection(b)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private static func distanceSquared(_ a: NSRect, _ b: NSRect) -> CGFloat {
        let dx = a.midX - b.midX, dy = a.midY - b.midY
        return dx * dx + dy * dy
    }
}
