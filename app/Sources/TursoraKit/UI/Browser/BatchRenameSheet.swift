import AppKit

/// Finder's "Rename Finder Items" window, rebuilt as a sheet: the mode popup,
/// the fields of the chosen mode, and — Tursora's addition, as in Dolphin's
/// batch rename — a live preview of every old name and the name it becomes.
/// The sheet never mutates anything itself; it hands the plan to its owner.
final class BatchRenameSheetController: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {

    // A sheet is retained by nothing else once presented: keep it alive here,
    // and let the owner (and the smoke test) find the sheet a window is showing.
    // The parent is recorded when the sheet is presented, because NSWindow sets
    // sheetParent only once the presentation has actually started.
    private static var retained: [ObjectIdentifier: BatchRenameSheetController] = [:]
    static func presented(in parent: NSWindow) -> BatchRenameSheetController? {
        retained.values.first { $0.parentWindow === parent }
    }
    private(set) weak var parentWindow: NSWindow?
    private(set) var isDismissed = false

    let entries: [BatchRename.Entry]
    /// Directory path → names that directory already holds. Supplied by the
    /// owner; the sheet must not read the filesystem.
    let siblings: [String: Set<String>]
    var onApply: (([FileOperations.RenameRequest]) -> Void)?

    // Controls — internal so the smoke test can drive them like a user.
    let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let findField = NSTextField(string: "")
    let replaceField = NSTextField(string: "")
    let addTextField = NSTextField(string: "")
    let addWherePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let nameFormatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let formatWherePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let customFormatField = NSTextField(string: "")
    let startNumberField = NSTextField(string: "1")
    let exampleLabel = NSTextField(labelWithString: "Example: ")
    let messageLabel = NSTextField(labelWithString: "")
    private(set) lazy var renameButton = NSButton.push("Rename", target: self, action: #selector(performRename(_:)))
    private(set) lazy var cancelButton = NSButton.push("Cancel", target: self, action: #selector(cancelRename(_:)))
    let previewTable = NSTableView()

    private let replacePanel = NSGridView()
    private let addPanel = NSGridView()
    private let formatPanel = NSGridView()
    /// Finder shows "Start numbers at:" only for the numbering formats, and so
    /// does the hint about them.
    private(set) var numberingRows: [NSGridRow] = []
    /// `#` is not guessable, so the sheet says what it does rather than
    /// leaving it to the release notes.
    let formatHint: NSTextField = {
        let label = NSTextField(labelWithString: "A run of # becomes the number; its length sets the leading zeros.")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        return label
    }()

    private(set) var previewRows: [(old: String, new: String)] = []
    private(set) var problem: BatchRename.Problem?

    init(entries: [BatchRename.Entry], siblings: [String: Set<String>]) {
        self.entries = entries
        self.siblings = siblings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = BatchRename.sheetTitle
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Presentation

    static func present(_ entries: [BatchRename.Entry], siblings: [String: Set<String>], in parent: NSWindow,
                        onApply: @escaping ([FileOperations.RenameRequest]) -> Void) -> BatchRenameSheetController? {
        let controller = BatchRenameSheetController(entries: entries, siblings: siblings)
        guard let sheet = controller.window else { return nil }
        controller.onApply = onApply
        controller.parentWindow = parent
        retained[ObjectIdentifier(sheet)] = controller
        parent.beginSheet(sheet) { _ in controller.finish() }
        sheet.makeFirstResponder(controller.findField)
        return controller
    }

    /// Closes the sheet. The controller stops being "the sheet this window is
    /// showing" at once, even though ending a sheet finishes asynchronously.
    func dismiss() {
        guard let sheet = window, !isDismissed else { return }
        finish()
        if let parent = sheet.sheetParent { parent.endSheet(sheet) } else { sheet.close() }
    }

    /// Runs once, whether the sheet was closed by a button or by its parent.
    private func finish() {
        guard !isDismissed, let sheet = window else { return }
        isDismissed = true
        Self.retained.removeValue(forKey: ObjectIdentifier(sheet))
    }

    // MARK: - Layout (Finder's window, top to bottom)

    private func buildContent() {
        guard let content = window?.contentView else { return }
        modePopup.setChoices(BatchRename.ModeKind.allCases.map { ($0.rawValue, $0) })
        modePopup.target = self
        modePopup.action = #selector(modeChanged(_:))
        modePopup.setAccessibilityIdentifier("batchRenameMode")

        for popup in [addWherePopup, formatWherePopup] {
            popup.setChoices(BatchRename.Position.allCases.map { ($0.title, $0) })
            popup.target = self
            popup.action = #selector(fieldChanged(_:))
        }
        nameFormatPopup.setChoices(BatchRename.FormatKind.allCases.map { ($0.title, $0) })
        nameFormatPopup.target = self
        nameFormatPopup.action = #selector(fieldChanged(_:))

        for field in [findField, replaceField, addTextField, customFormatField, startNumberField] {
            field.delegate = self
            field.target = self
            field.action = #selector(fieldChanged(_:))
            field.isEditable = true
        }
        findField.setAccessibilityIdentifier("batchRenameFind")
        replaceField.setAccessibilityIdentifier("batchRenameReplace")
        addTextField.setAccessibilityIdentifier("batchRenameAddText")
        customFormatField.setAccessibilityIdentifier("batchRenameCustomFormat")
        startNumberField.setAccessibilityIdentifier("batchRenameStartNumber")

        buildPanels()

        exampleLabel.textColor = .secondaryLabelColor
        exampleLabel.font = .systemFont(ofSize: 11)
        messageLabel.textColor = .systemRed
        messageLabel.font = .systemFont(ofSize: 11)
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setAccessibilityIdentifier("batchRenameMessage")

        let preview = buildPreviewTable()

        renameButton.keyEquivalent = "\r"
        cancelButton.keyEquivalent = "\u{1b}"

        let header = NSStackView.row([NSTextField.heading(BatchRename.sheetTitle), modePopup])
        let buttons = NSStackView.row([messageLabel, NSView(), cancelButton, renameButton])
        let stack = NSStackView.column([header, replacePanel, addPanel, formatPanel, exampleLabel, preview, buttons], spacing: 10)
        content.pinToEdges(stack, insets: NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20))
        stack.stretch([preview, buttons])
        preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        applyMode()
    }

    private func buildPanels() {
        replacePanel.addRow(with: [NSTextField(labelWithString: "Find:"), findField])
        replacePanel.addRow(with: [NSTextField(labelWithString: "Replace with:"), replaceField])
        addPanel.addRow(with: [NSTextField(labelWithString: "Add Text:"), addTextField])
        addPanel.addRow(with: [NSTextField(labelWithString: "Where:"), addWherePopup])
        formatPanel.addRow(with: [NSTextField(labelWithString: "Name Format:"), nameFormatPopup])
        formatPanel.addRow(with: [NSTextField(labelWithString: "Where:"), formatWherePopup])
        customFormatField.placeholderString = "Photo ###"
        formatPanel.addRow(with: [NSTextField(labelWithString: "Custom Format:"), customFormatField])
        numberingRows = [formatPanel.addRow(with: [NSTextField(labelWithString: ""), formatHint]),
                         formatPanel.addRow(with: [NSTextField(labelWithString: "Start numbers at:"), startNumberField])]
        for panel in [replacePanel, addPanel, formatPanel] {
            panel.rowSpacing = 8
            panel.columnSpacing = 8
            panel.column(at: 0).xPlacement = .trailing
            panel.translatesAutoresizingMaskIntoConstraints = false
            panel.column(at: 1).width = 320
        }
    }

    private func buildPreviewTable() -> NSScrollView {
        let old = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("old"))
        old.title = "Current Name"
        old.width = 220
        let new = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("new"))
        new.title = "New Name"
        new.width = 220
        previewTable.addTableColumn(old)
        previewTable.addTableColumn(new)
        previewTable.dataSource = self
        previewTable.delegate = self
        previewTable.rowSizeStyle = .custom
        previewTable.rowHeight = 18
        previewTable.usesAlternatingRowBackgroundColors = true
        previewTable.style = .plain
        previewTable.allowsEmptySelection = true
        previewTable.setAccessibilityIdentifier("batchRenamePreview")
        let scroll = NSScrollView()
        scroll.documentView = previewTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    // MARK: - Mode

    /// Which of Finder's three modes the popup shows.
    var modeKind: BatchRename.ModeKind { modePopup.choice() ?? .replace }

    func selectMode(_ kind: BatchRename.ModeKind) {
        modePopup.choose(kind)
        applyMode()
    }

    func selectFormatKind(_ kind: BatchRename.FormatKind) {
        nameFormatPopup.choose(kind)
        refresh()
    }

    /// The mode the controls currently describe.
    var mode: BatchRename.Mode {
        switch modeKind {
        case .replace:
            return .replace(find: findField.stringValue, replacement: replaceField.stringValue)
        case .add:
            return .add(text: addTextField.stringValue, position: addWherePopup.choice() ?? .afterName)
        case .format:
            return .format(kind: nameFormatPopup.choice() ?? .number, custom: customFormatField.stringValue,
                           start: startNumber ?? 1, position: formatWherePopup.choice() ?? .afterName)
        }
    }

    private var startNumber: Int? { Int(startNumberField.stringValue.trimmingCharacters(in: .whitespaces)) }

    private func applyMode() {
        replacePanel.isHidden = modeKind != .replace
        addPanel.isHidden = modeKind != .add
        formatPanel.isHidden = modeKind != .format
        refresh()
    }

    // MARK: - Live preview

    /// Sets a field the way typing does, preview included.
    func type(_ text: String, into field: NSTextField) {
        field.stringValue = text
        refresh()
    }

    func refresh() {
        let mode = mode, names = BatchRename.plan(entries, mode: mode)
        previewRows = zip(entries.map(\.name), names).map { (old: $0, new: $1) }
        problem = BatchRename.planningProblem(entries, mode: mode)
            ?? BatchRename.validate(names, for: entries, siblings: siblings)
        if case .format(let kind, _, _, _) = mode {
            numberingRows.forEach { $0.isHidden = kind == .date }
            if kind == .number, startNumber == nil {
                problem = .init(kind: .overflow, index: 0, name: startNumberField.stringValue)
            }
        }
        messageLabel.stringValue = problem?.message ?? ""
        renameButton.isEnabled = problem == nil
        exampleLabel.stringValue = "Example: " + (names.first ?? "")
        previewTable.reloadData()
    }

    /// The plan as rename requests, in selection order.
    var requests: [FileOperations.RenameRequest] {
        zip(entries, BatchRename.plan(entries, mode: mode)).map { .init(url: $0.url, newName: $1) }
    }

    // MARK: - Actions

    @objc private func modeChanged(_ sender: Any?) { applyMode() }
    @objc private func fieldChanged(_ sender: Any?) { refresh() }
    func controlTextDidChange(_ obj: Notification) { refresh() }

    @objc func performRename(_ sender: Any?) {
        refresh()
        guard problem == nil else { return }
        let plan = requests
        dismiss()
        onApply?(plan)
    }

    @objc func cancelRename(_ sender: Any?) { dismiss() }

    // MARK: - Preview table

    func numberOfRows(in tableView: NSTableView) -> Int { previewRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, previewRows.indices.contains(row) else { return nil }
        let isNew = tableColumn.identifier.rawValue == "new"
        let identifier = tableColumn.identifier
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView)
            ?? NSTableCellView.make(identifier: identifier, withIcon: false)
        let entry = previewRows[row]
        cell.textField?.stringValue = isNew ? entry.new : entry.old
        cell.textField?.textColor = isNew && entry.new != entry.old ? .labelColor : .secondaryLabelColor
        return cell
    }
}
