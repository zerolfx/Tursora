import AppKit
@testable import TursoraKit

/// A suite that compares what panes show with what is on disk.
protocol FileSuite: SmokeSuite {}

extension FileSuite {
    /// Whether an item is there. A symbolic link is, wherever it leads.
    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    static func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    /// Everything in a folder, hidden names included, sorted.
    static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// Where some items are, to compare a selection or a result whatever its order.
    static func paths(_ urls: [URL]) -> Set<String> { Set(urls.map(\.standardizedFileURL.path)) }

    /// Navigates and waits for the listing this starts, not for an older one of the same folder.
    @MainActor
    static func navigate(_ pane: BrowserViewController, to url: URL, names: Set<String>? = nil) async {
        let generation = pane.model.generation
        pane.navigate(to: url)
        await listed(pane, at: url, after: generation, names: names)
    }

    /// An item to ask a menu validator about.
    @MainActor
    static func menuItem(_ action: Selector) -> NSMenuItem { NSMenuItem(title: "", action: action, keyEquivalent: "") }
}
