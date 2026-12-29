import AppKit

/// The pane's menu commands: AppKit finds them on the responder chain while a
/// file view has the keyboard, and a shortcut is stored under the name of its
/// method.
extension BrowserViewController: NSMenuItemValidation {

    // MARK: - Files

    @objc func newFolderWithSelection(_ sender: Any?) { FileCommand.newFolderWithSelection.run(in: self) }
    @objc func showPackageContents(_ sender: Any?) { FileCommand.showPackageContents.run(in: self) }
    @objc func quickLook(_ sender: Any?) { FileCommand.quickLook.run(in: self) }
    @objc func getInfo(_ sender: Any?) { FileCommand.getInfo.run(in: self) }
    @objc func renameSelection(_ sender: Any?) { FileCommand.rename.run(in: self) }
    @objc func duplicate(_ sender: Any?) { FileCommand.duplicate.run(in: self) }
    @objc func moveToTrash(_ sender: Any?) { FileCommand.trash.run(in: self) }
    @objc func putBackSelection(_ sender: Any?) { FileCommand.putBack.run(in: self) }
    @objc func deletePermanently(_ sender: Any?) { FileCommand.deleteImmediately.run(in: self) }
    @objc func emptyTrash(_ sender: Any?) { FileCommand.emptyTrash.run(in: self) }
    @objc func cut(_ sender: Any?) { FileCommand.cut.run(in: self) }
    @objc func copy(_ sender: Any?) { FileCommand.copy.run(in: self) }
    @objc func paste(_ sender: Any?) { FileCommand.paste.run(in: self) }
    @objc func moveItemsHere(_ sender: Any?) { FileCommand.moveItemsHere.run(in: self) }
    @objc func copyToOtherPane(_ sender: Any?) { FileCommand.copyToOtherPane.run(in: self) }
    @objc func moveToOtherPane(_ sender: Any?) { FileCommand.moveToOtherPane.run(in: self) }

    // MARK: - Get Info (⌘I), Show Inspector (⌥⌘I), Get Summary Info (⌃⌘I)

    /// Finder's targets: the selection, or the folder itself when nothing is selected.
    var infoTargets: [URL] {
        guard !isBrowsingArchive else { return [] }
        let selected = selectedURLs
        if !selected.isEmpty { return selected }
        return isSearching ? [] : currentURL.map { [$0] } ?? []
    }

    @objc func getSummaryInfo(_ sender: Any?) { InfoWindowController.showSummary(for: infoTargets, relativeTo: view.window) }
    @objc func showInspector(_ sender: Any?) {
        guard !isBrowsingArchive else { return }
        InfoWindowController.showInspector(relativeTo: view.window)
    }

    // MARK: - How the folder is shown

    func setZoomIndex(_ index: Int) { viewSettings.change { $0.setZoomIndex(index, for: $0.viewMode) } }

    func zoom(by step: Int) { setZoomIndex(zoomIndex + step) }
    func canZoom(by step: Int) -> Bool { ZoomLevel.sizes(for: viewMode).indices.contains(zoomIndex + step) }

    func setShowsPreviews(_ on: Bool) { viewSettings.change { $0.showPreviews = on } }

    func setSort(key: DirectoryModel.SortKey, ascending: Bool) { model.setSort(key: key, ascending: ascending) }

    var showsHiddenFiles: Bool {
        get { model.showHidden }
        set { model.showHidden = newValue }
    }

    @objc func viewAsIcons(_ sender: Any?) { setViewMode(.icons) }
    @objc func viewAsList(_ sender: Any?) { setViewMode(.details) }
    @objc func viewAsColumns(_ sender: Any?) { setViewMode(.columns) }
    @objc func zoomIn(_ sender: Any?) { zoom(by: 1) }
    @objc func zoomOut(_ sender: Any?) { zoom(by: -1) }
    @objc func zoomActualSize(_ sender: Any?) { setZoomIndex(ZoomLevel.defaultIndex(for: viewMode)) }
    @objc func togglePreviews(_ sender: Any?) { setShowsPreviews(!showsPreviews) }

    // MARK: - Groups (Finder's View ▸ Use Groups / Group By)

    func setGroupKey(_ key: GroupKey) {
        if key != .none { viewSettings.choose { $0.lastGroupKey = key } }
        model.groupKey = key
        viewSettings.save()
    }

    /// ⌃⌘0: off → back to the last key used (Kind at first); on → off.
    @objc func toggleGroups(_ sender: Any?) {
        setGroupKey(usesGroups ? .none : viewSettings.lastGroupKey)
    }

    @objc func groupBy(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let key = GroupKey(rawValue: raw) else { return }
        setGroupKey(key)
    }

    // MARK: - Validation

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let command = FileCommand(menuAction: item.action) { return command.validate(item, in: self) }
        if let mode = ViewMode.allCases.first(where: { $0.command == item.action }) {
            item.state = viewMode == mode ? .on : .off
            return true
        }
        switch item.action {
        case #selector(deselectAllFiles(_:)): return hasFileViewFocus && !fileView.selectedItems.isEmpty
        case #selector(invertFileSelection(_:)): return hasFileViewFocus && !fileView.selectionScopeItems.isEmpty
        case #selector(getSummaryInfo(_:)): return !infoTargets.isEmpty
        case #selector(showInspector(_:)): return !isBrowsingArchive
        case #selector(togglePreviews(_:)): item.state = showsPreviews ? .on : .off
        case #selector(toggleGroups(_:)): item.state = usesGroups ? .on : .off
        case #selector(groupBy(_:)): item.state = (item.representedObject as? String) == groupKey.rawValue ? .on : .off
        case #selector(zoomIn(_:)): return canZoom(by: 1)
        case #selector(zoomOut(_:)): return canZoom(by: -1)
        default: break
        }
        return true
    }
}

extension ViewMode {
    /// One command for each mode, because a shortcut is saved under the name of
    /// its command.
    var command: Selector {
        switch self {
        case .icons: return #selector(BrowserViewController.viewAsIcons(_:))
        case .details: return #selector(BrowserViewController.viewAsList(_:))
        case .columns: return #selector(BrowserViewController.viewAsColumns(_:))
        }
    }
}
