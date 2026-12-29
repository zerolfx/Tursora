import AppKit

enum TabContextAction: CaseIterable {
    case newTab, detach, rename, closeOthers, closeLeft, closeRight, close

    var title: String {
        switch self {
        case .newTab: return "New Tab"
        case .detach: return "Detach Tab"
        case .rename: return "Rename Tab"
        case .closeOthers: return "Close Other Tabs"
        case .closeLeft: return "Close Tabs to the Left"
        case .closeRight: return "Close Tabs to the Right"
        case .close: return "Close Tab"
        }
    }
}

extension TabsController {
    func tabContextMenu(at index: Int) -> NSMenu? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        let menu = NSMenu()
        // The rows keep the clicked page: another tab can close or move, or
        // another menu be built, before one of them is chosen.
        for action in TabContextAction.allCases {
            if action == .rename || action == .closeOthers { menu.addItem(.separator()) }
            menu.addRow(action.title, enabled: canPerformTabAction(action, on: page)) { [weak self] in
                self?.performTabAction(action, on: page)
            }
        }
        return menu
    }

    func canPerformTabAction(_ action: TabContextAction, on page: TabPage) -> Bool {
        guard let index = pages.firstIndex(where: { $0 === page }) else { return false }
        switch action {
        case .newTab: return !page.active.isPreparingArchive
        case .detach: return onDetachTab != nil && !page.panes.contains(where: \.isPreparingArchive)
        case .rename: return true
        case .closeOthers: return pages.count > 1
        case .closeLeft: return index > 0
        case .closeRight: return index < pages.count - 1
        case .close: return pages.count > 1 || onCloseLastTab != nil
        }
    }

    func performTabAction(_ action: TabContextAction, on page: TabPage) {
        guard canPerformTabAction(action, on: page),
              let index = pages.firstIndex(where: { $0 === page }) else { return }
        switch action {
        case .newTab:
            let location = TabPaneSnapshot(page.active)
            let pane = newTab(at: location.url)
            location.restore(in: pane)
        case .detach:
            guard onDetachTab?(TabSnapshot(page)) == true else { return }
            // Tasks keep their original owner. Closing the last source tab uses
            // the normal window delegate, including cancellation and cleanup.
            if let now = pages.firstIndex(where: { $0 === page }), !closeTab(at: now) { onCloseLastTab?() }
        case .rename:
            requestTabTitle(for: page)
        case .closeOthers, .closeLeft, .closeRight:
            let left = pages[..<index], right = pages[(index + 1)...]
            let targets = Array(action == .closeLeft ? left : action == .closeRight ? right : left + right)
            // Select the clicked survivor if the current page is being closed;
            // otherwise leave the existing current page and its focus intact.
            if targets.contains(where: { $0 === currentPage }) { selectTab(at: index) }
            for target in targets.reversed() {
                if let now = pages.firstIndex(where: { $0 === target }) { closeTab(at: now) }
            }
        case .close:
            if !closeTab(at: index) { onCloseLastTab?() }
        }
    }

    private func requestTabTitle(for page: TabPage) {
        let completion: (String?) -> Void = { [weak self, weak page] title in
            guard let self, let page, let title else { return }
            self.setTitle(title, for: page)
        }
        if let renameTabTitleProvider {
            renameTabTitleProvider(page.tabTitle.plain, completion)
            return
        }
        guard let window = view.window else { return }
        let field = NSTextField(string: page.customTitle ?? "")
        field.placeholderString = page.automaticTabTitle.plain
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        let alert = Alerts.make("Rename Tab", "Enter a name for this tab. Leave it empty to use the folder names.",
                                buttons: ["Rename", "Cancel"])
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        Alerts.ask(alert, on: window, headless: false) { if $0 { completion(field.stringValue) } }
    }
}
