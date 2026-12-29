import AppKit

/// The window's menu commands: AppKit finds them on the responder chain, and a
/// shortcut is stored under the name of its method. The commands on files are
/// rows of `FileCommand`; the methods here only name them.
extension MainWindowController: NSMenuItemValidation, NSToolbarItemValidation {

    // MARK: - Going somewhere

    @objc func goBack(_ sender: Any?) { browser.goBack() }
    @objc func goForward(_ sender: Any?) { browser.goForward() }
    @objc func goUp(_ sender: Any?) { browser.goUp() }
    @objc func goHome(_ sender: Any?) { browser.goHome() }
    @objc func goTrash(_ sender: Any?) { browser.goTrash() }
    @objc func reload(_ sender: Any?) { browser.reloadForgettingArchiveFailures() }
    @objc func editLocation(_ sender: Any?) { tabs.addressBar.beginEditing() }
    @objc func connectToServer(_ sender: Any?) {
        let initiatingPane = browser
        ServerConnectionController.show(relativeTo: window) { [weak initiatingPane] url in
            guard let initiatingPane, initiatingPane.view.window != nil else { return }
            initiatingPane.navigate(to: url)
        }
    }

    // MARK: - Files

    @objc func openSelection(_ sender: Any?) { FileCommand.open.run(in: browser) }
    @objc func newFolder(_ sender: Any?) { FileCommand.newFolder.run(in: browser) }
    @objc func compressSelection(_ sender: Any?) { FileCommand.compress.run(in: browser) }
    @objc func extractSelection(_ sender: Any?) { FileCommand.extract.run(in: browser) }
    @objc func getInfo(_ sender: Any?) { FileCommand.getInfo.run(in: browser) }
    @objc func getSummaryInfo(_ sender: Any?) { browser.getSummaryInfo(sender) }
    @objc func showInspector(_ sender: Any?) { browser.showInspector(sender) }
    /// A row of the toolbar's More menu, which carries the command it stands for.
    @objc func performFileAction(_ sender: NSMenuItem) { fileCommand(of: sender)?.run(in: browser) }

    private func fileCommand(of row: NSMenuItem) -> FileCommand? {
        (row.representedObject as? String).flatMap(FileCommand.init(rawValue:))
    }

    // MARK: - Searching

    @objc func showSearch(_ sender: Any?) { browser.showSearch() }
    @objc func focusFilter(_ sender: Any?) { filterField.focus() }

    // MARK: - Tabs and panes

    @objc func newTab(_ sender: Any?) { tabs.performTabAction(.newTab, on: tabs.currentPage) }
    @objc func closeTab(_ sender: Any?) {
        if !tabs.closeCurrentTab() { window?.performClose(sender) }
    }
    @objc func reopenClosedTab(_ sender: Any?) { tabs.reopenClosedTab() }
    @objc func nextTab(_ sender: Any?) { tabs.selectNext() }
    @objc func previousTab(_ sender: Any?) { tabs.selectPrevious() }
    @objc func toggleSplit(_ sender: Any?) { tabs.toggleSplit() }
    @objc func focusOtherPane(_ sender: Any?) { tabs.focusOtherPane() }

    // MARK: - How a folder is shown

    @objc func showViewOptions(_ sender: Any?) {
        let options = viewOptions ?? ViewOptionsWindowController(owner: self)
        viewOptions = options
        options.show()
    }
    @objc func toggleHiddenFiles(_ sender: Any?) { browser.showsHiddenFiles.toggle() }
    @objc func sortBy(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let key = DirectoryModel.SortKey(rawValue: raw) else { return }
        browser.setSort(key: key, ascending: browser.model.ascending)
    }
    @objc func toggleSortOrder(_ sender: Any?) {
        browser.setSort(key: browser.model.sortKey, ascending: !browser.model.ascending)
    }
    // Favorites keeps keyboard focus in the sidebar. Window-level fallbacks
    // keep grouping available when the active browser is not in the responder chain.
    @objc func groupBy(_ sender: NSMenuItem) { browser.groupBy(sender) }
    @objc func toggleGroups(_ sender: Any?) { browser.toggleGroups(sender) }
    @objc func rememberFolderViews(_ sender: Any?) { browser.viewSettings.store.setPolicy(.perDirectory) }
    @objc func useUnifiedFolderView(_ sender: Any?) { browser.viewSettings.store.setPolicy(.unified) }
    @objc func useCurrentViewAsDefault(_ sender: Any?) { browser.viewSettings.useAsDefault() }
    @objc func restoreFolderViewDefaults(_ sender: Any?) { browser.viewSettings.resetToDefault() }
    @objc func toggleCalculateAllSizes(_ sender: Any?) {
        browser.viewSettings.setCalculatesAllSizes(!browser.model.folderSizes.calculatesAllSizes)
    }

    // MARK: - Around the tabs

    @objc func togglePreviewPane(_ sender: Any?) { preview.toggle() }
    @objc func toggleTerminal(_ sender: Any?) { terminal.toggle() }
    @objc func toggleSidebar(_ sender: Any?) { sidebarPane.toggle() }
    @objc func toggleFoldersPanel(_ sender: Any?) {
        let show = !isFoldersPanelVisible
        if show, sidebarPane.isCollapsed { sidebarPane.toggle() }
        sidebar.setFoldersPanelVisible(show)
        if let folder = browser.folderOnDisk { sidebar.foldersPanel?.follow(folder) }
        onSessionChanged?()
    }
    @objc func showCommandPalette(_ sender: Any?) { commandPalette.show() }
    var isFoldersPanelVisible: Bool { sidebar.foldersVisible && !sidebarPane.isCollapsed }

    // MARK: - Validation

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let command = FileCommand(menuAction: item.action) { return command.validate(item, in: browser) }
        switch item.action {
        case #selector(togglePreviewPane(_:)):
            item.title = preview.isVisible ? "Hide Preview" : "Show Preview"
            item.state = preview.isVisible ? .on : .off
            return true
        case #selector(toggleTerminal(_:)):
            item.title = terminal.toggleTitle
            item.state = terminal.isVisible ? .on : .off
            return AppPreferences.shared.experimentalTerminalEnabled
        case #selector(goBack(_:)):     return browser.canGoBack
        case #selector(goForward(_:)):  return browser.canGoForward
        case #selector(goUp(_:)):       return browser.canGoUp
        case #selector(showInspector(_:)): return !browser.isBrowsingArchive && browser.currentURL != nil
        case #selector(performFileAction(_:)): return fileCommand(of: item)?.validate(item, in: browser) ?? false
        case #selector(toggleHiddenFiles(_:)):
            item.state = browser.showsHiddenFiles ? .on : .off
            return true
        case #selector(closeTab(_:)):
            item.title = tabs.count > 1 ? "Close Tab" : "Close Window"
            return true
        case #selector(reopenClosedTab(_:)): return tabs.canReopenClosedTab
        case #selector(toggleSplit(_:)):
            item.title = tabs.splitActionTitle
            return true
        case #selector(focusOtherPane(_:)): return tabs.isSplit
        case #selector(toggleSidebar(_:)):
            item.title = sidebarPane.isCollapsed ? "Show Sidebar" : "Hide Sidebar"
            return true
        case #selector(toggleFoldersPanel(_:)):
            item.title = isFoldersPanelVisible ? "Hide Folders" : "Show Folders"
            item.state = isFoldersPanelVisible ? .on : .off
            return true
        case #selector(showSearch(_:)): return browser.currentURL != nil && !browser.isBrowsingArchive && !browser.isPreparingArchive
        case #selector(focusFilter(_:)):
            item.state = browser.isFiltering ? .on : .off; return true
        case #selector(nextTab(_:)), #selector(previousTab(_:)): return tabs.count > 1
        case #selector(sortBy(_:)):
            item.state = (item.representedObject as? String) == browser.model.sortKey.rawValue ? .on : .off
            return true
        case #selector(toggleSortOrder(_:)):
            item.state = browser.model.ascending ? .on : .off
            return true
        case #selector(rememberFolderViews(_:)):
            item.state = browser.viewSettings.store.policy == .perDirectory ? .on : .off
            return true
        case #selector(useUnifiedFolderView(_:)):
            item.state = browser.viewSettings.store.policy == .unified ? .on : .off
            return true
        case #selector(useCurrentViewAsDefault(_:)): return browser.viewSettings.canSave
        case #selector(restoreFolderViewDefaults(_:)):
            return browser.viewSettings.canSave && browser.viewSettings.store.policy == .perDirectory
        case #selector(toggleCalculateAllSizes(_:)):
            item.state = browser.model.folderSizes.calculatesAllSizes ? .on : .off
            return browser.viewSettings.canCalculateAllSizes
        case #selector(getSummaryInfo(_:)), #selector(groupBy(_:)), #selector(toggleGroups(_:)):
            return browser.validateMenuItem(item)
        default: return true
        }
    }

    /// Of the buttons AppKit validates, only Enclosing Folder can be out of
    /// reach; `WindowToolbar.sync` sees to the others.
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        item.action != #selector(goUp(_:)) || browser.canGoUp
    }
}
