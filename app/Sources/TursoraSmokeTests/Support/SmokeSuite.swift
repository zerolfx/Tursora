import AppKit
@testable import TursoraKit

/// The `check` / `waitUntil` family.
///
/// The output format is fixed: `ok  <prefix><name>[ — detail]` on success and
/// `FAIL <prefix><name>[ — detail]` followed by `exit(1)` on the first failure.
/// `SmokeRunner` line-buffers stdout, so no helper needs `fflush`.
protocol SmokeChecks {
    /// Text printed between the `ok  ` / `FAIL` marker and the check name.
    static var checkPrefix: String { get }
}

/// One entry of `SmokeRunner.suites`. Every suite starts from the same preferences
/// (`SmokeRunner.applyPresets`) and leaves no window, file or hook behind.
protocol SmokeSuite: SmokeChecks {
    /// What `TURSORA_SMOKE_ONLY` and the result lines call it. It holds no comma.
    static var name: String { get }
    /// Runs every check. A thrown error fails the run, after `defer` cleanup.
    @MainActor static func run() async throws
}

/// A failed check raised where a suite must release fixtures (a live PTY,
/// a mounted volume) before the process exits; its description is the FAIL line.
struct SmokeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension SmokeChecks {
    static var checkPrefix: String { "" }

    /// Prints one result line and exits on the first failure. The detail
    /// autoclosure is only evaluated when non-empty output is printed.
    static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        let extra = detail()
        let message = "\(checkPrefix)\(name)\(extra.isEmpty ? "" : " — \(extra)")"
        guard ok else { print("FAIL \(message)"); exit(1) }
        SmokeReport.shared.passed(message)
    }

    /// Prints a failure line and exits.
    static func fail(_ name: String, _ detail: String = "") -> Never {
        check(name, false, detail)
        fatalError("unreachable")
    }

    /// Like `check`, but throws `SmokeFailure` instead of exiting so the
    /// caller can clean up before reporting; print the error and exit there.
    static func require(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") throws {
        guard ok else {
            let extra = detail()
            throw SmokeFailure("\(checkPrefix)\(name)\(extra.isEmpty ? "" : " — \(extra)")")
        }
        SmokeReport.shared.passed("\(checkPrefix)\(name)")
    }

    /// Polls `condition` on the main actor until it holds; silent on success,
    /// a failed check on timeout.
    @MainActor
    static func waitUntil(_ name: String, timeout: TimeInterval = 15, interval: UInt64 = 10_000_000,
                          detail: () -> String = { "" }, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { check(name, false, detail()); return }
            try? await Task.sleep(nanoseconds: interval)
        }
    }

    /// Polls like `waitUntil` but always records the outcome as a check, so
    /// suites that count the wait as a result keep their totals.
    @MainActor
    static func expectEventually(_ name: String, timeout: TimeInterval = 15, interval: UInt64 = 10_000_000,
                                 detail: () -> String = { "" }, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: interval) }
        let passed = condition()
        check(name, passed, passed ? "" : detail())
    }

    /// Throwing variant of `expectEventually` for suites that clean up fixtures
    /// before exiting; records `ok` on success.
    @MainActor
    static func requireEventually(_ name: String, timeout: TimeInterval = 15, interval: UInt64 = 10_000_000,
                                  detail: () -> String = { "" }, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw SmokeFailure("\(checkPrefix)\(name) — \(detail())") }
            try await Task.sleep(nanoseconds: interval)
        }
        try require(name, true)
    }

    /// Returns after every main-queue timer of `delay` or less that is already
    /// running has fired. For a timer that leaves no trace when it does nothing.
    @MainActor
    static func timersFired(within delay: TimeInterval) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { continuation.resume() }
        }
    }

    /// Lets queued main-queue work run before the next check.
    @MainActor
    static func drainMainQueue() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}

// MARK: - Panes and controls

@MainActor
extension SmokeChecks {
    static func samePath(_ lhs: URL?, _ rhs: URL?) -> Bool {
        lhs?.resolvingSymlinksInPath().standardizedFileURL.path == rhs?.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Waits until `pane` shows the contents of `url` and nothing else. Pass the
    /// `generation` seen before a change when the old listing would also match,
    /// and `names` when the change is in what the folder holds.
    static func listed(_ pane: BrowserViewController, at url: URL, after generation: Int = 0,
                       names: Set<String>? = nil) async {
        await waitUntil("listing \(url.lastPathComponent)", detail: { listingDetail(pane, expected: url) }) {
            samePath(pane.currentURL, url) && samePath(pane.model.url, url)
                && pane.model.generation > generation && !pane.hasListingError
                && !pane.isPreparingArchive && !pane.model.isSearchResults
                && pane.model.items.allSatisfy { samePath($0.url.deletingLastPathComponent(), url) }
                && (names == nil || Set(pane.model.items.map(\.name)) == names)
        }
        pane.view.layoutSubtreeIfNeeded()
    }

    private static func listingDetail(_ pane: BrowserViewController, expected: URL) -> String {
        "expected \(expected.path); current \(pane.currentURL?.path ?? "nil"); model \(pane.model.url?.path ?? "nil"); "
            + "generation \(pane.model.generation); error \(pane.hasListingError); items \(pane.model.items.map(\.url.path))"
    }

    /// Waits until the search in `pane` has finished and its results are listed.
    static func searched(_ pane: BrowserViewController, _ name: String = "search finishes") async {
        await waitUntil(name, detail: { pane.searchSession.status.message }) {
            pane.isSearching && pane.model.isSearchResults && !pane.searchSession.status.isSearching
        }
        guard case .finished = pane.searchSession.status else { fail("\(name) without an error", pane.searchSession.status.message) }
        pane.view.layoutSubtreeIfNeeded()
    }

    /// Sends the control's action to its target through the application, as a click does.
    static func dispatch(_ control: NSControl) {
        guard let action = control.action else { fail("\(type(of: control)) has an action") }
        check("\((control as? NSButton)?.title ?? "\(type(of: control))") dispatches through its actual control target",
              NSApp.sendAction(action, to: control.target, from: control))
    }
}

extension NSMenu {
    /// The first item with `action`, in this menu or a submenu.
    func firstItem(action: Selector) -> NSMenuItem? {
        for item in items {
            if item.action == action { return item }
            if let found = item.submenu?.firstItem(action: action) { return found }
        }
        return nil
    }
}

extension MainWindowController {
    private func toolbarView(_ name: String) -> NSView? {
        window?.toolbar?.items.first { $0.itemIdentifier.rawValue == "tursora.\(name)" }?.view
    }
    func toolbarButton(_ name: String) -> NSButton? { toolbarView(name) as? NSButton }
    /// The view mode the toolbar shows as chosen.
    var toolbarViewMode: ViewMode? {
        guard let control = toolbarView("viewMode") as? NSSegmentedControl,
              ViewMode.menuOrder.indices.contains(control.selectedSegment) else { return nil }
        return ViewMode.menuOrder[control.selectedSegment]
    }
}

extension BrowserViewController {
    /// The menu of a right click on `items`, or beside them.
    func buildContextMenu(for items: [FileItem]) -> NSMenu {
        let menu = FileContextMenu(pane: self)
        menu.build(for: items)
        return menu
    }
}

extension FileListViewController {
    func expand(_ node: FileNode) { tableView.expandItem(node) }
    func collapse(_ node: FileNode) { tableView.collapseItem(node) }
    func isExpanded(_ node: FileNode) -> Bool { tableView.isItemExpanded(node) }
}

extension FileViewController {
    /// Selects the items with these names: the folder's own first, then those in
    /// folders opened in place.
    func select(names: [String]) {
        let shown = model.items + selectionScopeItems
        select(urls: names.compactMap { name in shown.first { $0.name == name }?.url })
    }
    func select(name: String?) { select(names: name.map { [$0] } ?? []) }
}
