import AppKit

/// What the window does with a folder picked in the sidebar. Places and the
/// folder tree take the same ones, so both offer the same commands.
struct LocationActions {
    var open: (URL) -> Void = { _ in }
    var openInNewTab: (URL) -> Void = { _ in }
    var openInOtherPane: (URL) -> Void = { _ in }
    /// Files dropped onto the folder: (urls, destination folder, .move or .copy).
    var dropFiles: ([URL], URL, NSDragOperation) -> Void = { _, _, _ in }

    /// Every row keeps the folder that was actually right-clicked: clickedRow
    /// is transient during menu tracking and model reloads.
    func addRows(to menu: NSMenu, for url: URL) {
        menu.addRow("Open") { open(url) }
        menu.addRow("Open in New Tab") { openInNewTab(url) }
        menu.addRow("Open in Other Pane") { openInOtherPane(url) }
    }
}
