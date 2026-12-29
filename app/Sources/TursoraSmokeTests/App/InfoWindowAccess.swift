import AppKit
@testable import TursoraKit

/// What the suites read and drive in an Info window, through its header and panes.
extension InfoWindowController {
    var displayedName: String { header.name.stringValue }
    var displayedHeaderSize: String { header.size.stringValue }
    var isSizeFinished: Bool { displayedHeaderSize != "--" }
    var sectionKeys: [String] { sections.map(\.key) }
    func section(_ key: String) -> InfoSection? { sections.first { $0.key == key } }
    func value(for label: String) -> String? { panes.lazy.compactMap { $0.values[label] }.first?.stringValue }

    func setLocked(_ on: Bool) { set(pane(InfoGeneralPane.self)?.lockedBox, on) }

    var nameFieldValue: String? { pane(InfoNamePane.self)?.field.stringValue }
    /// Puts the cursor in the name field, as a click would.
    func beginEditingName() { if let field = pane(InfoNamePane.self)?.field { window?.makeFirstResponder(field) } }
    func typeName(_ text: String) { pane(InfoNamePane.self)?.field.stringValue = text }
    func commitRename(_ name: String) { pane(InfoNamePane.self)?.commit(name) }
    func setHiddenExtension(_ on: Bool) { set(pane(InfoNamePane.self)?.hiddenExtensionBox, on) }

    var shownComment: String? { pane(InfoCommentsPane.self)?.textView.string }
    func typeComment(_ text: String) { pane(InfoCommentsPane.self)?.textView.string = text }

    var openWithTitles: [String] { pane(InfoOpenWithPane.self)?.applications.itemTitles ?? [] }
    var openWithChoice: String? { pane(InfoOpenWithPane.self)?.applications.titleOfSelectedItem }
    func chooseOpenWith(_ title: String) {
        guard let menu = pane(InfoOpenWithPane.self)?.applications.menu else { return }
        menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
    }

    var permissionRowCount: Int { pane(InfoPermissionsPane.self)?.table.numberOfRows ?? 0 }
    func setPrivilege(_ privilege: FileInfo.Privilege, for who: FileInfo.Who) {
        pane(InfoPermissionsPane.self)?.setPrivilege(privilege, for: who)
    }

    private func set(_ checkbox: NSButton?, _ on: Bool) {
        guard let checkbox else { return }
        checkbox.state = on ? .on : .off
        checkbox.sendAction(checkbox.action, to: checkbox.target)
    }
}
