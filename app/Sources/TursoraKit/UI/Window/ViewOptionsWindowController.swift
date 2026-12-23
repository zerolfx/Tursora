import AppKit

/// One modeless panel per browser window. Every action resolves its owner's
/// active pane at execution, so a tab or split change cannot edit the old pane.
final class ViewOptionsWindowController: NSWindowController, NSWindowDelegate {
    private weak var browserOwner: MainWindowController?
    private var observers: [NotificationToken] = []
    let locationLabel = NSTextField(labelWithString: "")
    let modeControl = NSPopUpButton()
    let sortControl = NSPopUpButton()
    let directionControl = NSPopUpButton()
    let groupControl = NSPopUpButton()
    let zoomControl = NSPopUpButton()
    let policyControl = NSPopUpButton()
    private(set) lazy var hiddenControl = NSButton(checkboxWithTitle: "Show Hidden Files", target: self, action: #selector(changeHidden(_:)))
    private(set) lazy var previewsControl = NSButton(checkboxWithTitle: "Show icon preview", target: self, action: #selector(changePreviews(_:)))
    private(set) lazy var sizesControl = NSButton(checkboxWithTitle: "Calculate all sizes", target: self, action: #selector(changeSizes(_:)))
    private(set) lazy var defaultButton = NSButton.push("Use Current Settings as Default", target: self, action: #selector(useDefault(_:)))
    private(set) lazy var resetButton = NSButton.push("Restore Folder Defaults", target: self, action: #selector(resetFolder(_:)))
    private(set) lazy var resetWidthsButton = NSButton.push("Reset Column Widths", target: self, action: #selector(resetWidths(_:)))
    private(set) var columnControls: [ListColumn: NSButton] = [:]
    private let scopeLabel = NSTextField.detail("", size: 11)

    init(owner: MainWindowController) {
        self.browserOwner = owner
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 430, height: 620),
                            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "View Options"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        super.init(window: panel)
        panel.delegate = self
        buildContent()
        observers = [
            NotificationCenter.default.observe(PaneViewSettings.didChange, queue: .main) { [weak self] notification in
                guard let self, let pane = notification.object as? BrowserViewController,
                      pane === self.browserOwner?.browser else { return }
                self.refresh()
            },
            NotificationCenter.default.observe(DirectoryViewPropertiesStore.didChange, object: owner.browser.viewSettings.store, queue: .main) { [weak self] _ in
                // Pane observers may still be restoring the new properties.
                DispatchQueue.main.async { self?.refresh() }
            },
        ]
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        refresh()
        if window?.isVisible != true, let frame = browserOwner?.window?.frame, let panel = window {
            panel.setFrameTopLeftPoint(NSPoint(x: max(0, frame.maxX - panel.frame.width - 24), y: frame.maxY - 48))
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { refresh() }

    private func buildContent() {
        guard let content = window?.contentView else { return }
        let stack = NSStackView.column([], spacing: 8)
        content.pinToEdges(stack, insets: NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20), stretchesDown: false)
        func add(_ view: NSView) {
            stack.addArrangedSubview(view)
            stack.stretch([view])
        }
        locationLabel.font = .boldSystemFont(ofSize: 13)
        locationLabel.lineBreakMode = .byTruncatingMiddle
        add(locationLabel)
        modeControl.setChoices(ViewMode.allCases.map { ($0.title, $0) })
        // The panel's own order, not that of the Sort By menus.
        sortControl.setChoices(DirectoryModel.SortKey.allCases(startingWith: .name, .kind, .size).map { ($0.title, $0) })
        directionControl.setChoices([("Ascending", true), ("Descending", false)])
        groupControl.setChoices(GroupKey.allCases.map { ($0.title, $0) })
        policyControl.setChoices([("Remember each folder", DirectoryViewPropertiesStore.Policy.perDirectory),
                                  ("Use shared settings", .unified)])
        let entries: [(String, NSPopUpButton, Selector)] = [
            ("View:", modeControl, #selector(changeMode(_:))),
            ("Sort By:", sortControl, #selector(changeSort(_:))),
            ("Order:", directionControl, #selector(changeDirection(_:))),
            ("Group By:", groupControl, #selector(changeGroup(_:))),
            ("Icon size:", zoomControl, #selector(changeZoom(_:))),
            ("Folder views:", policyControl, #selector(changePolicy(_:))),
        ]
        let grid = NSGridView(views: entries.map { [NSTextField(labelWithString: $0.0), $0.1] })
        grid.rowSpacing = 6
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        for (_, control, action) in entries { control.target = self; control.action = action }
        add(grid)
        [hiddenControl, previewsControl, sizesControl].forEach(add)
        add(NSTextField(labelWithString: "Show Columns:"))
        let columns = ListColumn.optional
        var rows: [[NSView]] = []
        for pairStart in stride(from: 0, to: columns.count, by: 2) {
            var row: [NSView] = []
            for index in pairStart..<min(columns.count, pairStart + 2) {
                let column = columns[index]
                let button = NSButton(checkboxWithTitle: column.title, target: self, action: #selector(changeColumn(_:)))
                columnControls[column] = button
                row.append(button)
            }
            if row.count == 1 { row.append(NSView()) }
            rows.append(row)
        }
        let columnGrid = NSGridView(views: rows)
        columnGrid.rowSpacing = 5
        add(columnGrid)
        [resetWidthsButton, defaultButton, resetButton].forEach(add)
        add(scopeLabel)
        content.layoutSubtreeIfNeeded()
        // Let native controls determine the height; neither system font
        // metrics nor wrapping in the scope explanation should clip buttons.
        window?.setContentSize(NSSize(width: 430, height: max(620, stack.fittingSize.height + 36)))
    }

    func refresh() {
        guard let pane = browserOwner?.browser else { return }
        let properties = pane.viewSettings.properties
        locationLabel.stringValue = pane.model.isSearchResults ? "Search Results" : pane.currentURL.map { $0.lastPathComponent.isEmpty ? "/" : $0.lastPathComponent } ?? "View Options"
        locationLabel.toolTip = pane.currentURL?.path
        modeControl.choose(pane.viewMode)
        sortControl.choose(properties.sortKey)
        directionControl.choose(properties.ascending)
        groupControl.choose(properties.groupKey)
        zoomControl.setChoices(ZoomLevel.sizes(for: pane.viewMode).enumerated().map { ("\(Int($1)) pt", $0) })
        zoomControl.choose(pane.zoomIndex)
        hiddenControl.state = properties.showHidden ? .on : .off
        previewsControl.state = properties.showPreviews ? .on : .off
        sizesControl.state = properties.calculateAllSizes ? .on : .off
        sizesControl.isEnabled = pane.viewSettings.canCalculateAllSizes
        for (column, control) in columnControls {
            control.state = pane.viewSettings.isColumnVisible(column) ? .on : .off
            control.isEnabled = pane.viewMode == .details
        }
        let perDirectory = pane.viewSettings.store.policy == .perDirectory
        policyControl.choose(pane.viewSettings.store.policy)
        defaultButton.isEnabled = pane.viewSettings.canSave
        resetButton.isEnabled = pane.viewSettings.canSave && perDirectory
        resetWidthsButton.isEnabled = pane.viewSettings.hasColumnWidths
        scopeLabel.stringValue = !pane.viewSettings.canSave
            ? "Changes here last only in this pane. Folder defaults are unavailable for search and archive contents."
            : (perDirectory ? "Changes are saved for this folder. Other open panes keep their current view until they revisit it."
                            : "Changes update shared settings for ordinary folders. Remembered folder settings are retained.")
    }

    /// Runs a command on the pane the panel is about, then shows what came of it.
    private func edit(_ change: (BrowserViewController) -> Void) {
        guard let pane = browserOwner?.browser else { return }
        change(pane)
        refresh()
    }

    @objc private func changeMode(_ sender: NSPopUpButton) { edit { pane in sender.choice().map(pane.setViewMode) } }
    @objc private func changeSort(_ sender: NSPopUpButton) {
        edit { pane in sender.choice().map { pane.setSort(key: $0, ascending: pane.model.ascending) } }
    }
    @objc private func changeDirection(_ sender: NSPopUpButton) {
        edit { pane in sender.choice().map { pane.setSort(key: pane.model.sortKey, ascending: $0) } }
    }
    @objc private func changeGroup(_ sender: NSPopUpButton) { edit { pane in sender.choice().map(pane.setGroupKey) } }
    @objc private func changeZoom(_ sender: NSPopUpButton) { edit { pane in sender.choice().map(pane.setZoomIndex) } }
    @objc private func changePolicy(_ sender: NSPopUpButton) { edit { pane in sender.choice().map(pane.viewSettings.store.setPolicy) } }
    @objc private func changeHidden(_ sender: NSButton) { edit { $0.showsHiddenFiles = sender.state == .on } }
    @objc private func changePreviews(_ sender: NSButton) { edit { $0.setShowsPreviews(sender.state == .on) } }
    @objc private func changeSizes(_ sender: NSButton) { edit { $0.viewSettings.setCalculatesAllSizes(sender.state == .on) } }
    @objc private func changeColumn(_ sender: NSButton) {
        guard let column = columnControls.first(where: { $0.value === sender })?.key else { return }
        edit { $0.viewSettings.setColumn(column, visible: sender.state == .on) }
    }
    @objc private func resetWidths(_ sender: Any?) { edit { $0.viewSettings.resetColumnWidths() } }
    @objc private func useDefault(_ sender: Any?) { edit { $0.viewSettings.useAsDefault() } }
    @objc private func resetFolder(_ sender: Any?) { edit { $0.viewSettings.resetToDefault() } }
}
