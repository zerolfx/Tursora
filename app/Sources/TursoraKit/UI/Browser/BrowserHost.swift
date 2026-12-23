import Foundation

extension Notification.Name {
    /// Posted by a browsing pane when its selection or location changes, so
    /// the Inspector can follow it. object: the BrowserViewController.
    static let tursoraSelectionChanged = Notification.Name("tursora.selectionChanged")
}

/// What a browsing pane needs from the window that hosts it.
protocol BrowserHost: AnyObject {
    var places: PlacesModel { get }
    var isSplit: Bool { get }
    /// The other pane shows a folder that takes files: not search results, a
    /// ZIP or the Trash.
    var canTransferToOtherPane: Bool { get }
    func openInNewTab(_ url: URL, activate: Bool)
    func openInNewWindow(_ url: URL)
    func openInOtherPane(_ url: URL)
    func transferToOtherPane(_ urls: [URL], move: Bool)
    func selectionDidChange(in pane: BrowserViewController)
    func contentsDidChange(in pane: BrowserViewController)
    func viewModeDidChange(in pane: BrowserViewController)
    func focusSearch(in pane: BrowserViewController)
}
