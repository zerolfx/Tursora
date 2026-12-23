import AppKit

final class ShortcutsSettingsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let searchField = NSSearchField()
    let tableView = NSTableView()
    let recorder = ShortcutRecorderButton()
    let message = NSTextField.detail("")
    let selectionLabel = NSTextField(wrappingLabelWithString: "")
    private(set) lazy var clearButton = NSButton.push("Clear", target: self, action: #selector(clearSelected(_:)))
    private(set) lazy var resetButton = NSButton.push("Reset", target: self, action: #selector(resetSelected(_:)))
    private(set) lazy var resetAllButton = NSButton.push("Reset All Shortcuts", target: self, action: #selector(resetAll(_:)))
    let store: ShortcutStore
    private(set) var visibleActions = ShortcutCatalog.actions
    private(set) var selectedID = ShortcutCatalog.filterID
    private var isUpdatingSelection = false
    private var observer: NotificationToken?

    init(store: ShortcutStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        observer = store.notificationCenter.observe(.tursoraShortcutsChanged, object: store, queue: .main) { [weak self] _ in self?.refresh() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        searchField.placeholderString = "Find a command"
        searchField.delegate = self
        searchField.setAccessibilityLabel("Find a keyboard shortcut command")
        let detail = NSTextField.detail("Select a command, click its shortcut, then press a new combination. Command shortcuts work throughout the app; Control-only and function keys stay with text fields and the shell while typing. File View keys apply only to the file list or icons.")
        let command = NSTableColumn(identifier: .init("command"))
        command.title = "Command"; command.width = 350; command.minWidth = 180
        let shortcut = NSTableColumn(identifier: .init("shortcut"))
        shortcut.title = "Shortcut"; shortcut.width = 130; shortcut.minWidth = 100
        tableView.addTableColumn(command); tableView.addTableColumn(shortcut)
        tableView.dataSource = self; tableView.delegate = self
        tableView.rowHeight = 40; tableView.style = .inset
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.allowsEmptySelection = false
        tableView.setAccessibilityLabel("Application keyboard shortcuts")
        let scroll = NSScrollView()
        scroll.documentView = tableView; scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        selectionLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        recorder.onRecord = { [weak self] shortcut in self?.apply(shortcut) ?? false }
        recorder.setAccessibilityLabel("Record selected command shortcut")
        let edit = NSStackView.row([recorder, clearButton, resetButton, NSView()])
        message.textColor = .systemRed
        let footer = NSTextField.detail("Clear the current owner before reusing a shortcut. Escape cancels recording; use Control–Escape or another combination to change archive cancellation. macOS shortcuts and standard text-editing, completion, selection and terminal controls remain managed by their own views.", size: 11)
        let form = NSStackView.column([detail, searchField, scroll, selectionLabel, edit, message, resetAllButton, footer], spacing: 12)
        view.pinToEdges(form, insets: .settingsPage)
        form.stretch([detail, searchField, scroll, selectionLabel, edit, message, footer])
        NSLayoutConstraint.activate([
            recorder.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            message.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
        refresh()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleActions.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleActions.indices.contains(row) else { return nil }
        let action = visibleActions[row]
        if tableColumn?.identifier.rawValue == "shortcut" {
            let text = NSTextField(labelWithString: store.shortcut(for: action.id)?.displayString ?? "—")
            text.font = .systemFont(ofSize: 13)
            return text
        }
        let title = NSTextField(labelWithString: action.title)
        let category = NSTextField(labelWithString: action.category)
        title.lineBreakMode = .byTruncatingTail
        category.font = .systemFont(ofSize: 10); category.textColor = .secondaryLabelColor
        return NSStackView.column([title, category], spacing: 1)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelection, visibleActions.indices.contains(tableView.selectedRow) else { return }
        recorder.stopRecording()
        selectedID = visibleActions[tableView.selectedRow].id
        message.stringValue = ""
        refreshSelection()
    }

    func controlTextDidChange(_ obj: Notification) { filterCommands(searchField.stringValue) }

    func filterCommands(_ query: String) {
        recorder.stopRecording()
        let intendedID = selectedID
        isUpdatingSelection = true
        defer { isUpdatingSelection = false }
        visibleActions = ShortcutCatalog.actions.filter {
            query.isEmpty || ($0.category + " " + $0.title).localizedCaseInsensitiveContains(query)
        }
        tableView.reloadData()
        if let row = visibleActions.firstIndex(where: { $0.id == intendedID }) {
            selectedID = intendedID
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else if let first = visibleActions.first {
            selectedID = first.id
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        message.stringValue = ""
        refreshSelection()
    }

    func revealSelectedCommand() {
        view.layoutSubtreeIfNeeded()
        tableView.scrollRowToVisible(tableView.selectedRow)
    }

    func refresh() {
        guard isViewLoaded else { return }
        let id = selectedID
        isUpdatingSelection = true
        defer { isUpdatingSelection = false }
        tableView.reloadData()
        if let row = visibleActions.firstIndex(where: { $0.id == id }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        selectedID = id
        refreshSelection()
    }

    private func refreshSelection() {
        let action = visibleActions.first { $0.id == selectedID }
        selectionLabel.stringValue = action.map { $0.category + " → " + $0.title } ?? "No matching commands"
        recorder.isEnabled = action != nil; clearButton.isEnabled = action != nil; resetButton.isEnabled = action != nil
        recorder.shortcut = store.shortcut(for: selectedID)
    }

    /// Saves a change to the selected command, or says why it was refused.
    private func attempt(_ change: () throws -> Void) -> Bool {
        do { try change() } catch {
            message.stringValue = error.localizedDescription
            return false
        }
        message.stringValue = ""
        refresh()
        return true
    }

    private func apply(_ shortcut: Shortcut?) -> Bool {
        attempt { try store.set(shortcut, for: selectedID, menu: NSApp.mainMenu) }
    }

    @objc func clearSelected(_ sender: Any?) { recorder.stopRecording(); _ = apply(nil) }
    @objc func resetSelected(_ sender: Any?) { recorder.stopRecording(); _ = attempt { try store.reset(selectedID) } }
    @objc func resetAll(_ sender: Any?) {
        recorder.stopRecording(); store.resetAll(); message.stringValue = ""; refresh()
    }
    override func viewWillDisappear() { super.viewWillDisappear(); recorder.stopRecording() }
}
