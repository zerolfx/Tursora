import AppKit

/// The command palette: a floating key panel centred over the window, with a
/// search field above a ranked list. Unlike `CompletionPopup` this panel *does*
/// become key, so typing lands in its own field; ↑/↓ move, Return runs, Esc
/// closes and hands focus back to the file view.
final class CommandPaletteController: NSObject, NSSearchFieldDelegate {
    private weak var host: MainWindowController?
    let list = FloatingPickList(level: .floating, takesKey: true, cornerRadius: 10, rowHeight: 26)
    let searchField = NSSearchField()
    private let emptyLabel = NSTextField(labelWithString: "No matching commands")

    private var entries: [PaletteEntry] = []
    private var enabledIDs = Set<String>()
    private(set) var matches: [PaletteMatch] = []

    private let fieldHeight: CGFloat = 30
    private let maximumRows = 10

    init(host: MainWindowController) {
        self.host = host
        super.init()
        list.rowView = { [unowned self] table, row in
            let id = NSUserInterfaceItemIdentifier("paletteRow")
            let cell = (table.makeView(withIdentifier: id, owner: nil) as? PaletteRowView) ?? PaletteRowView(identifier: id)
            cell.apply(matches[row], enabled: isEnabled(matches[row].entry))
            return cell
        }
        list.onClick = { [unowned self] row in
            list.select(row)
            activateSelection()
        }

        searchField.placeholderString = "Run a command or go to a folder"
        searchField.font = .systemFont(ofSize: 15)
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.sendsWholeSearchString = false
        searchField.sendsSearchStringImmediately = true
        searchField.setAccessibilityLabel("Command Palette Search")

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        let card = list.card, scroll = list.scroll, separator = NSBox.separator()
        for subview in [searchField, separator, scroll, emptyLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            searchField.heightAnchor.constraint(equalToConstant: fieldHeight - 8),
            separator.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            separator.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4),
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    // MARK: - Presentation

    var isVisible: Bool { list.panel.isVisible }
    var selectedEntry: PaletteEntry? { list.selectedRow.map { matches[$0].entry } }
    func isEnabled(_ entry: PaletteEntry) -> Bool { enabledIDs.contains(entry.id) }

    func show() {
        guard let host, let window = host.window else { return }
        rebuildEntries(for: host)
        applyQuery("")
        list.show(over: window)
        // Headless runs have no active application, so `makeKey` is a no-op
        // there; the field still becomes the panel's first responder.
        if NSApp.isActive { list.panel.makeKey() }
        list.panel.makeFirstResponder(searchField)
    }

    func close() {
        guard isVisible else { return }
        list.hide()
        guard let host, let window = host.window else { return }
        window.makeFirstResponder(host.browser.focusView)
        if NSApp.isActive { window.makeKey() }
    }

    /// Rebuilds the rows and their availability while the browser window is
    /// still key, so menu validation sees the real responder chain.
    private func rebuildEntries(for host: MainWindowController) {
        let favourites = host.places.sections.first { $0.title == CommandPalette.favouriteCategory }?.places ?? []
        entries = CommandPalette.entries(actions: ShortcutCatalog.actions,
                                         bindings: ShortcutStore.shared.bindings,
                                         favourites: favourites,
                                         recentFolders: Self.recentFolders(of: host.browser))
        CommandPaletteRunner.refreshValidation(NSApp.mainMenu)
        enabledIDs = Set(entries.filter { CommandPaletteRunner.isEnabled($0, in: host) }.map(\.id))
    }

    /// The active pane's history, nearest first, without the current folder.
    private static func recentFolders(of browser: BrowserViewController) -> [URL] {
        let entries = browser.history.backEntries() + browser.history.forwardEntries()
        let current = browser.currentURL?.itemPath
        return entries.map(\.entry.url).filter { $0.itemPath != current }
    }

    // MARK: - Query and selection

    func applyQuery(_ text: String) {
        if searchField.stringValue != text { searchField.stringValue = text }
        matches = CommandPalette.filter(entries, query: text)
        list.reload(rowCount: matches.count)
        if !matches.isEmpty { list.select(0) }
        emptyLabel.isHidden = !matches.isEmpty
        layoutPanel()
    }

    /// Runs the highlighted row. A disabled command is refused and the palette
    /// stays open, so the dimmed row explains itself instead of vanishing.
    @discardableResult
    func activateSelection() -> Bool {
        guard let host, let entry = selectedEntry else { return false }
        guard isEnabled(entry) else {
            if !RunMode.isHeadless { NSSound.beep() }
            return false
        }
        close()
        return CommandPaletteRunner.run(entry, in: host)
    }

    private func layoutPanel() {
        guard let window = host?.window else { return }
        let width = min(max(window.frame.width * 0.55, 420), 640)
        let rows = min(max(matches.count, 1), maximumRows)
        let height = fieldHeight + 10 + CGFloat(rows) * list.rowHeight + 4
        let origin = NSPoint(x: (window.frame.midX - width / 2).rounded(),
                             y: (window.frame.midY - height / 2 + window.frame.height * 0.12).rounded())
        list.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)))
    }

    // MARK: - Field editing

    func controlTextDidChange(_ notification: Notification) { applyQuery(searchField.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        handleCommand(selector)
    }

    /// The field editor's navigation commands, separated so the smoke suite can
    /// drive ↑/↓, Return and Esc without synthesising key events.
    @discardableResult
    func handleCommand(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): list.moveSelection(by: -1)
        case #selector(NSResponder.moveDown(_:)): list.moveSelection(by: 1)
        case #selector(NSResponder.insertNewline(_:)): activateSelection()
        case #selector(NSResponder.cancelOperation(_:)): close()
        default: return false
        }
        return true
    }
}
