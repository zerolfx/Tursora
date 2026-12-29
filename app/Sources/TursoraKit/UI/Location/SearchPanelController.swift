import AppKit

/// Pane-owned search conditions. Query execution and filesystem access belong to the browser/model.
final class SearchPanelController: NSViewController, NSTextFieldDelegate {
    /// The text of the toolbar's search field, which is this panel's Name condition.
    private(set) var nameQuery = ""
    let contentField = NSTextField(string: "")
    let scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let kindPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Where a content search looks. Only meaningful with text in Content,
    /// so it is disabled until there is some.
    let contentSourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let datePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) lazy var optionsButton = Self.button("Search Options…", target: self, action: #selector(showOptions(_:)))
    private(set) lazy var cancelButton = Self.button("Cancel", target: self, action: #selector(cancel(_:)))
    private(set) lazy var clearButton = Self.button("Clear", target: self, action: #selector(clear(_:)))
    private(set) lazy var closeButton = Self.button("Close", target: self, action: #selector(close(_:)))
    private(set) lazy var savedDisclosure = Self.button("Saved Searches", target: self, action: #selector(toggleSavedSearches(_:)))
    let savedSearches: SavedSearchesRow
    let afterCheckbox = NSButton(checkboxWithTitle: "Since", target: nil, action: nil)
    let beforeCheckbox = NSButton(checkboxWithTitle: "Before", target: nil, action: nil)
    let afterPicker = NSDatePicker()
    let beforePicker = NSDatePicker()
    let statusLabel = NSTextField.detail("Search this folder and its subfolders.", size: 11)
    let scopeLabel = NSTextField(labelWithString: "")

    var onSearch: ((SearchRequest) -> Void)?
    var onCancel: (() -> Void)?
    var onClear: (() -> Void)?
    var onClose: (() -> Void)?
    var onShowOptions: (() -> Void)?
    var onFocusName: (() -> Void)?
    private(set) var isRunning = false
    private(set) var isShowingOptions = false
    private(set) var rootURL = FileManager.default.homeDirectoryForCurrentUser
    private let progress = NSProgressIndicator()
    private let customDateRows = NSStackView.column([], spacing: 4)
    private let compactRows = NSStackView.row([], spacing: 5)
    private let optionRows = NSStackView.column([], spacing: 5)
    private var pendingSearch: DispatchWorkItem?
    private var pendingSearchGeneration = 0
    private var isSubmittingDraft = false
    private static let indexedTextExplanation = "Searches text indexed by macOS; only supported files. Unindexed or excluded files may be missing."
    private static let scanExplanation = "Reads the files themselves, so folders macOS has not indexed are searched too. Slower, and it skips binary files."

    init(store: SavedSearchStore = .shared) {
        savedSearches = SavedSearchesRow(store: store)
        super.init(nibName: nil, bundle: nil)
        savedSearches.conditions = { [weak self] in
            guard let request = self?.currentRequest, self?.isValid(request) == true else { return nil }
            return request
        }
        savedSearches.onOpen = { [weak self] request in
            self?.present(request: request)
            self?.search(nil)
        }
        savedSearches.onMessage = { [weak self] message, isError in self?.showStatus(message, isError: isError) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let background = NSVisualEffectView()
        background.material = .headerView
        background.blendingMode = .withinWindow
        background.state = .followsWindowActiveState
        view = background

        let currentFolder = NSTextField(labelWithString: "Current Folder")
        currentFolder.font = .systemFont(ofSize: 11)
        currentFolder.textColor = .secondaryLabelColor
        currentFolder.lineBreakMode = .byTruncatingTail
        currentFolder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        optionsButton.toolTip = "Search subfolders or add search conditions"
        [currentFolder, NSView(), optionsButton].forEach(compactRows.addArrangedSubview)
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        closeButton.toolTip = "Close search and return to the folder"
        savedDisclosure.setButtonType(.pushOnPushOff)
        savedDisclosure.toolTip = "Save, open, or delete saved search conditions"
        let header = Self.row([progress, NSView(), savedDisclosure, closeButton])

        configureField(contentField, placeholder: "Text contains", label: "Search File Contents")
        contentField.toolTip = Self.indexedTextExplanation
        configureField(savedSearches.nameField, placeholder: "Name this saved search", label: "Saved Search Name")

        scopePopup.setChoices([("This Folder + Subfolders", SearchScope.currentFolder), ("Home Folder + Subfolders", .home)])
        scopePopup.target = self
        scopePopup.action = #selector(scopeChanged(_:))
        scopePopup.setAccessibilityLabel("Search Scope")
        scopeLabel.font = .systemFont(ofSize: 11)
        scopeLabel.textColor = .secondaryLabelColor
        scopeLabel.lineBreakMode = .byTruncatingMiddle
        scopeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopeLabel.setAccessibilityLabel("Search Root Folder")

        contentSourcePopup.setChoices(ContentSource.allCases.map { ($0.title, $0) })
        contentSourcePopup.setAccessibilityLabel("Search File Contents Using")
        contentSourcePopup.target = self
        contentSourcePopup.action = #selector(conditionsChanged(_:))
        kindPopup.setChoices(SearchKind.allCases.map { ($0.title, $0) })
        kindPopup.setAccessibilityLabel("Search File Type")
        kindPopup.target = self
        kindPopup.action = #selector(conditionsChanged(_:))
        datePopup.setChoices(SearchDateChoice.allCases.map { ($0.title, $0) })
        datePopup.setAccessibilityLabel("Search Modification Date")
        datePopup.target = self
        datePopup.action = #selector(dateChanged(_:))
        let conditions = Self.row([kindPopup, datePopup])
        kindPopup.widthAnchor.constraint(equalTo: datePopup.widthAnchor).isActive = true

        for (checkbox, picker) in [(afterCheckbox, afterPicker), (beforeCheckbox, beforePicker)] {
            checkbox.target = self
            checkbox.action = #selector(dateChanged(_:))
            checkbox.widthAnchor.constraint(equalToConstant: 66).isActive = true
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = [.yearMonthDay, .hourMinute]
            picker.dateValue = Calendar.current.startOfDay(for: Date())
            picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            picker.setAccessibilityLabel(checkbox === afterCheckbox ? "Modified Since" : "Modified Before")
            picker.target = self
            picker.action = #selector(conditionsChanged(_:))
            let dateRow = Self.row([checkbox, picker])
            customDateRows.addArrangedSubview(dateRow)
            customDateRows.stretch([dateRow])
        }
        afterPicker.toolTip = "Include files modified at or after this date and time"
        beforePicker.toolTip = "Exclude files modified at or after this date and time"
        customDateRows.isHidden = true

        cancelButton.isEnabled = false
        clearButton.toolTip = "Cancel the current query and clear name, content, type, and date conditions"
        let actions = Self.row([cancelButton, clearButton, NSView()])
        savedSearches.isHidden = true
        statusLabel.maximumNumberOfLines = 3
        statusLabel.setAccessibilityIdentifier("searchStatus")
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let rows: [NSView] = [header, labeled("Content", contentField),
                              labeled("Using", contentSourcePopup),
                              labeled("In", scopePopup), scopeLabel, conditions, customDateRows,
                              actions, savedSearches, statusLabel]
        rows.forEach(optionRows.addArrangedSubview)
        optionRows.stretch(rows)
        let stack = NSStackView.column([compactRows, optionRows], spacing: 5)
        stack.stretch([compactRows, optionRows])
        stack.setContentHuggingPriority(.required, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        // The browser collapses this hidden pane accessory to zero height.
        // Its content can retain its natural height without conflicting with that constraint.
        let bottom = stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            bottom,
        ])
        for popup in [scopePopup, kindPopup, datePopup] {
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        updateScopeLabel()
        updatePresentation()
    }

    /// Controls side by side, spaced as everywhere in the panel.
    static func row(_ views: [NSView]) -> NSStackView { .row(views, spacing: 5) }

    private func labeled(_ text: String, _ control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.widthAnchor.constraint(equalToConstant: 46).isActive = true
        return Self.row([label, control])
    }

    private func configureField(_ field: NSTextField, placeholder: String, label: String) {
        field.placeholderString = placeholder
        field.setAccessibilityLabel(label)
        field.cell?.sendsActionOnEndEditing = false
        field.delegate = self
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    /// A small button that keeps its own width, as everywhere in the panel.
    static func button(_ title: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton.push(title, target: target, action: action)
        button.controlSize = .small
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func configure(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
        _ = view
        updateScopeLabel()
    }

    func present(request: SearchRequest) {
        _ = view
        cancelPendingSearch()
        let previous = currentRequest
        let keepsDateChoice = previous.modifiedAfter == request.modifiedAfter
            && previous.modifiedBefore == request.modifiedBefore
        let shownDateChoice = dateChoice
        rootURL = request.rootURL
        nameQuery = request.name
        if contentField.stringValue != request.content { contentField.stringValue = request.content }
        scopePopup.choose(request.scope)
        kindPopup.choose(request.kind)
        contentSourcePopup.choose(request.contentSource)
        syncContentSourceAvailability()
        let hasDates = request.modifiedAfter != nil || request.modifiedBefore != nil
        // The panel's own draft comes back with the choice still on screen:
        // Custom Dates… has no bounds yet when it starts its first search.
        datePopup.choose(isSubmittingDraft ? shownDateChoice : !hasDates ? .any : keepsDateChoice ? shownDateChoice : .custom)
        afterCheckbox.state = request.modifiedAfter == nil ? .off : .on
        beforeCheckbox.state = request.modifiedBefore == nil ? .off : .on
        if let date = request.modifiedAfter { afterPicker.dateValue = date }
        if let date = request.modifiedBefore { beforePicker.dateValue = date }
        updateDateControls()
        updateScopeLabel()
    }

    var currentRequest: SearchRequest {
        _ = view
        var dates = dateChoice.bounds()
        if dateChoice == .custom {
            dates.after = afterCheckbox.state == .on ? afterPicker.dateValue : nil
            dates.before = beforeCheckbox.state == .on ? beforePicker.dateValue : nil
        }
        return SearchRequest(rootURL: rootURL, scope: scope, name: nameQuery, content: contentText, contentSource: contentSource,
                             kind: kindPopup.choice() ?? .any, modifiedAfter: dates.after, modifiedBefore: dates.before)
    }

    private var contentText: String { contentField.currentEditor()?.string ?? contentField.stringValue }
    private var scope: SearchScope { scopePopup.choice() ?? .currentFolder }
    private var contentSource: ContentSource { contentSourcePopup.choice() ?? .index }
    private var dateChoice: SearchDateChoice { datePopup.choice() ?? .any }

    /// The setting only means something with text to look for, and its tooltip
    /// explains the trade-off the user is choosing between.
    func syncContentSourceAvailability() {
        contentSourcePopup.isEnabled = !contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        contentSourcePopup.toolTip = contentSource == .index ? Self.indexedTextExplanation : Self.scanExplanation
        contentField.toolTip = contentSourcePopup.toolTip
    }

    func setShowsOptions(_ shown: Bool) {
        _ = view
        isShowingOptions = shown
        if !shown { cancelPendingSearch() }
        updatePresentation()
    }

    private func updatePresentation() {
        compactRows.isHidden = isShowingOptions
        optionRows.isHidden = !isShowingOptions
    }

    @objc private func showOptions(_ sender: Any?) { onShowOptions?() }

    func setNameQuery(_ text: String, scheduleSearch: Bool = true) {
        let changed = nameQuery != text
        nameQuery = text
        if !scheduleSearch { cancelPendingSearch() } else if changed { self.scheduleSearch() }
    }

    func cancelPendingSearch() {
        pendingSearchGeneration += 1
        pendingSearch?.cancel()
        pendingSearch = nil
        cancelButton.isEnabled = isRunning
    }

    func scheduleSearch() {
        cancelPendingSearch()
        guard isShowingOptions else { return }
        guard !clearIfEmpty(currentRequest) else { return }
        let generation = pendingSearchGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isShowingOptions, self.pendingSearchGeneration == generation else { return }
            self.search(nil)
        }
        pendingSearch = work
        cancelButton.isEnabled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: work)
    }

    func update(status: String, resultCount: Int, isRunning: Bool, usesIndex: Bool = false, isError: Bool = false) {
        _ = view
        self.isRunning = isRunning
        cancelButton.isEnabled = isRunning || pendingSearch != nil
        if isRunning { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        var text = "\(resultCount) \(resultCount == 1 ? "result" : "results")"
        // The index boundary comes first: a long error or path can exceed the
        // compact status area's three lines.
        if usesIndex { text += " · \(Self.indexedTextExplanation)\n\(status)" } else if !status.isEmpty { text += " · \(status)" }
        showStatus(text, isError: isError)
    }

    @objc func search(_ sender: Any?) {
        cancelPendingSearch()
        let request = currentRequest
        guard !clearIfEmpty(request) else { return }
        guard isValid(request) else { return }
        isSubmittingDraft = true
        defer { isSubmittingDraft = false }
        onSearch?(request)
    }

    @objc func cancel(_ sender: Any?) { cancelPendingSearch(); onCancel?() }

    @objc func clear(_ sender: Any?) {
        cancelPendingSearch()
        let scope = scope
        onClear?()
        present(request: SearchRequest(rootURL: rootURL, scope: scope))
        showStatus("Conditions cleared. Enter a filename or add search conditions.")
        onFocusName?()
    }

    @objc func close(_ sender: Any?) { cancelPendingSearch(); onClose?() }

    @objc func toggleSavedSearches(_ sender: Any?) {
        savedSearches.isHidden = savedDisclosure.state != .on
        if !savedSearches.isHidden { savedSearches.refresh() }
    }

    @objc private func scopeChanged(_ sender: Any?) {
        updateScopeLabel()
        conditionsChanged(sender)
    }

    @objc private func conditionsChanged(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .keyDown, [36, 76].contains(event.keyCode) {
            search(sender)
        } else { scheduleSearch() }
    }

    private func updateScopeLabel() {
        let url = scope == .home ? FileManager.default.homeDirectoryForCurrentUser : rootURL
        scopeLabel.stringValue = url.path
        scopeLabel.toolTip = "Search recursively in \(url.path). Packages and ZIP contents are excluded."
    }

    @objc private func dateChanged(_ sender: Any?) {
        updateDateControls()
        conditionsChanged(sender)
    }

    private func updateDateControls() {
        customDateRows.isHidden = dateChoice != .custom
        afterPicker.isEnabled = afterCheckbox.state == .on
        beforePicker.isEnabled = beforeCheckbox.state == .on
    }

    /// Says what is wrong with the conditions, if anything.
    private func isValid(_ request: SearchRequest) -> Bool {
        guard let error = request.validationError else { return true }
        showStatus(error, isError: true)
        return false
    }

    /// Clearing the toolbar must not turn an empty query into a recursive
    /// enumeration of the entire selected scope.
    private func clearIfEmpty(_ request: SearchRequest) -> Bool {
        guard request.isEmpty else { return false }
        onClear?()
        showStatus("Enter a filename or add search conditions.")
        return true
    }

    private func showStatus(_ message: String, isError: Bool = false) {
        statusLabel.stringValue = message
        statusLabel.toolTip = message
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if control === savedSearches.nameField { savedSearches.saveButton.performClick(nil) }
            else { search(nil) }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if isRunning { cancelButton.performClick(nil) } else { closeButton.performClick(nil) }
            return true
        }
        return false
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === contentField else { return }
        syncContentSourceAvailability()
        if let editor = contentField.currentEditor() as? NSTextView, editor.hasMarkedText() {
            cancelPendingSearch()
            return
        }
        scheduleSearch()
    }

    deinit { pendingSearch?.cancel() }
}
