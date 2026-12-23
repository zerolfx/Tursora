import AppKit

/// "Sharing & Permissions:" — owner, group and everyone with Finder's four privileges.
final class InfoPermissionsPane: InfoPane, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    private lazy var accessSummary = wrappingText(FileInfo.accessSummary(for: url))
    private var permissions: FileInfo.Permissions?

    init(url: URL, window: NSWindow?) {
        permissions = FileInfo.permissions(of: url)
        super.init(key: "sharing", title: "Sharing & Permissions:", url: url, window: window)
    }

    override func makeContent() -> NSView {
        accessSummary.textColor = .secondaryLabelColor
        for (identifier, title, width) in [("name", "Name", 150), ("privilege", "Privilege", 108)] as [(String, String, CGFloat)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.rowHeight = 20
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.dataSource = self
        table.delegate = self

        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        scroll.heightAnchor.constraint(equalToConstant: 3 * 20 + 26).isActive = true
        let rows = NSStackView.column([accessSummary, scroll], spacing: 6)
        rows.stretch([scroll])
        return rows
    }

    func numberOfRows(in tableView: NSTableView) -> Int { permissions == nil ? 0 : FileInfo.Who.allCases.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let permissions else { return nil }
        let who = FileInfo.Who.allCases[row]
        if tableColumn?.identifier.rawValue == "name" {
            let cell = NSTableCellView.make(identifier: NSUserInterfaceItemIdentifier("permName"), withIcon: true)
            let symbol = who == .owner ? "person.crop.circle" : who == .group ? "person.2.circle" : "globe"
            cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            cell.textField?.stringValue = FileInfo.displayName(for: who, permissions)
            cell.textField?.font = Self.font
            return cell
        }
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = .small
        popup.font = Self.font
        popup.isBordered = false
        popup.setChoices(FileInfo.Privilege.allCases.map { ($0.rawValue, $0) })
        popup.choose(permissions.privilege(who))
        popup.tag = row
        popup.target = self
        popup.action = #selector(privilegeChanged(_:))
        popup.isEnabled = permissions.isOwnedByMe
        return popup
    }

    @objc private func privilegeChanged(_ sender: NSPopUpButton) {
        if let privilege: FileInfo.Privilege = sender.choice() { setPrivilege(privilege, for: FileInfo.Who.allCases[sender.tag]) }
    }

    func setPrivilege(_ privilege: FileInfo.Privilege, for who: FileInfo.Who) {
        guard let current = permissions else { return }
        let mode = FileInfo.mode(current.mode, setting: privilege, for: who, isFolder: current.isFolder)
        change { try FileInfo.setMode(mode, of: $0) }
        permissions = FileInfo.permissions(of: url)
        table.reloadData()
        accessSummary.stringValue = FileInfo.accessSummary(for: url)
    }
}
