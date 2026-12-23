import AppKit

/// The terminal under the tabs. Hiding it detaches only the view: the session
/// goes on until its window closes or the application quits.
final class TerminalPane {
    private unowned let owner: MainWindowController
    private let splitController: NSSplitViewController
    private(set) var panel: TerminalPanelController?
    private var item: NSSplitViewItem?
    private var rememberedHeight: CGFloat?
    var taskConfirmation: TerminalTaskConfirmation.Decision = TerminalTaskConfirmation.confirm
    private var isConfirmingClose = false

    init(window: MainWindowController, in splitController: NSSplitViewController) {
        owner = window
        self.splitController = splitController
    }

    var isVisible: Bool { item != nil }
    var toggleTitle: String { isVisible ? "Hide Terminal" : "Show Terminal" }

    func toggle() {
        guard AppPreferences.shared.experimentalTerminalEnabled else { return }
        if isVisible { hide() } else { show() }
    }

    private func show() {
        let panel = panel ?? TerminalPanelController(initialDirectory: owner.browser.folderOnDisk ?? owner.provider.homeURL)
        panel.onClose = { [weak self] in self?.hide() }
        panel.onShellDirectoryChanged = { [weak self] url in self?.shellMoved(to: url) }
        self.panel = panel
        let item = NSSplitViewItem(viewController: panel)
        item.minimumThickness = 120
        item.preferredThicknessFraction = 0.32
        self.item = item
        splitController.addSplitViewItem(item)
        let height = splitController.view.bounds.height
        let desired = rememberedHeight ?? height * 0.32
        splitController.splitView.setPosition(max(180, height - max(120, desired)), ofDividerAt: 0)
        owner.toolbar.syncTerminal()
        panel.focus()
    }

    func hide() {
        guard let item else { return }
        rememberedHeight = panel?.view.bounds.height
        splitController.removeSplitViewItem(item)
        self.item = nil
        owner.toolbar.syncTerminal()
        owner.focusBrowser()
    }

    /// Asked before the window closes. False while the question is already up.
    func confirmClose() -> Bool {
        guard !isConfirmingClose else { return false }
        isConfirmingClose = true
        defer { isConfirmingClose = false }
        return taskConfirmation(.closeWindow, panel.map { [$0.activitySnapshot()] } ?? [])
    }

    /// Ends the session, after the task confirmation has been accepted.
    func shutdown(completion: (() -> Void)? = nil) {
        hide()
        let panel = panel
        self.panel = nil
        if let panel { panel.shutdown(completion: completion) }
        else { completion?() }
    }

    /// A search or the folder already shown announces the same location
    /// again. That is not a request, and must not undo a cd in the shell.
    /// Nor is a new pane, announced before it has a folder to show.
    func followBrowser() {
        guard let folder = owner.browser.folderOnDisk,
              !TerminalFolderReport.isSameDirectory(folder, panel?.folders.destination) else { return }
        panel?.followDirectory(folder)
    }

    /// Reverse folder sync. The shell reported a directory nobody asked it for,
    /// so the window's active pane follows through the ordinary navigation path;
    /// the terminal panel never touches the filesystem itself.
    private func shellMoved(to url: URL) {
        guard isVisible, !TerminalFolderReport.isSameDirectory(url, owner.browser.folderOnDisk) else { return }
        owner.browser.navigate(to: url)
    }
}
