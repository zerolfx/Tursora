import AppKit

/// Saves the conditions shown above it under a name, and opens or deletes the
/// saved ones. Deleting removes conditions only; no file is touched.
final class SavedSearchesRow: NSStackView, NSMenuDelegate {
    let nameField = NSTextField(string: "")
    private(set) lazy var saveButton = SearchPanelController.button("Save", target: self, action: #selector(save(_:)))
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) lazy var openButton = SearchPanelController.button("Open", target: self, action: #selector(openSelected(_:)))
    private(set) lazy var deleteButton = SearchPanelController.button("Delete", target: self, action: #selector(deleteSelected(_:)))

    /// The conditions to save; nil when they are not valid, which has then been said.
    var conditions: (() -> SearchRequest?)?
    var onOpen: ((SearchRequest) -> Void)?
    var onMessage: ((_ message: String, _ isError: Bool) -> Void)?
    private let store: SavedSearchStore
    private var storeObserver: NotificationToken?

    init(store: SavedSearchStore) {
        self.store = store
        super.init(frame: .zero)
        saveButton.toolTip = "Save the conditions and folder shown above"
        openButton.toolTip = "Restore and run the selected saved search"
        deleteButton.toolTip = "Delete only the saved conditions; files are unchanged"
        popup.setAccessibilityLabel("Saved Searches")
        popup.menu?.delegate = self
        popup.target = self
        popup.action = #selector(selectionChanged(_:))
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        orientation = .vertical
        alignment = .leading
        spacing = 5
        let lines = [SearchPanelController.row([nameField, saveButton]), SearchPanelController.row([popup, openButton, deleteButton])]
        lines.forEach(addArrangedSubview)
        stretch(lines)
        storeObserver = NotificationCenter.default.observe(SavedSearchStore.didChange, queue: .main) { [weak self] _ in self?.refresh() }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func save(_ sender: Any?) {
        let name = (nameField.currentEditor()?.string ?? nameField.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            onMessage?("Enter a name to save these search conditions.", true)
            window?.makeFirstResponder(nameField)
            return
        }
        guard let request = conditions?() else { return }
        let item = store.save(name: name, request: request)
        refresh(selecting: item.id)
        onMessage?("Saved “\(item.name)”.", false)
    }

    @objc private func openSelected(_ sender: Any?) {
        guard let item = selected else { refresh(); return }
        nameField.stringValue = item.name
        onOpen?(item.request)
    }

    @objc private func deleteSelected(_ sender: Any?) {
        guard let item = selected else { refresh(); return }
        store.delete(id: item.id)
        refresh()
        onMessage?("Deleted saved conditions “\(item.name)”.", false)
    }

    private var selectedID: UUID? { popup.choice() }
    private var selected: SavedSearch? { selectedID.flatMap { id in store.items.first { $0.id == id } } }

    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }

    func refresh(selecting id: UUID? = nil) {
        let selectedID = id ?? self.selectedID
        let items = store.items
        popup.removeAllItems()
        popup.addItem(withTitle: items.isEmpty ? "No Saved Searches" : "Saved Searches…")
        let counts = Dictionary(grouping: items, by: \.name).mapValues(\.count)
        var occurrences: [String: Int] = [:]
        for item in items {
            // Explicit menu items preserve separate identities even when names repeat.
            let occurrence = (occurrences[item.name] ?? 0) + 1
            occurrences[item.name] = occurrence
            let count = counts[item.name] ?? 1
            let title = count > 1 ? "\(item.name) (\(occurrence) of \(count))" : item.name
            let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            menuItem.representedObject = item.id
            menuItem.toolTip = summary(item.request)
            popup.menu?.addItem(menuItem)
        }
        if let selectedID { popup.choose(selectedID) }
        selectionChanged(nil)
    }

    @objc private func selectionChanged(_ sender: Any?) {
        let selected = selected
        openButton.isEnabled = selected != nil
        deleteButton.isEnabled = selected != nil
        popup.toolTip = selected.map { summary($0.request) } ?? "Choose saved conditions, then Open"
    }

    private func summary(_ request: SearchRequest) -> String {
        var lines = [request.effectiveRootURL.path,
                     request.trimmedName.isEmpty ? "Any filename" : "Name contains: \(request.name)",
                     request.trimmedContent.isEmpty ? "No content condition" : "Content contains: \(request.content)",
                     request.kind.title]
        if let date = request.modifiedAfter {
            lines.append("Since: " + DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short))
        }
        if let date = request.modifiedBefore {
            lines.append("Before: " + DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short))
        }
        return lines.joined(separator: "\n")
    }
}
