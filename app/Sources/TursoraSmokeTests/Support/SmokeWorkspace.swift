import AppKit
@testable import TursoraKit

/// One suite's own folder, folder-view store and windows, removed together in the
/// order that leaves nothing behind: a pane's late save would otherwise recreate
/// the folder it was deleted from.
///
///     let workspace = try SmokeWorkspace("rename")
///     defer { workspace.remove() }
@MainActor
final class SmokeWorkspace {
    /// The suite's files, and nothing else. The path is physical, so it compares
    /// equal to the ones a listing reports.
    let root: URL
    let viewProperties: DirectoryViewPropertiesStore
    private let container: URL
    private var windows: [MainWindowController] = []

    init(_ suite: String) throws {
        container = try SmokeFixtures.temporaryDirectory(suite).resolvingSymlinksInPath()
        root = container.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        viewProperties = DirectoryViewPropertiesStore(fileURL: container.appendingPathComponent("Views/state.json"))
    }

    func openWindow(at url: URL? = nil, provider: FileProvider = LocalFileProvider(), places: PlacesModel = PlacesModel(),
                    size: NSSize = NSSize(width: 1100, height: 700), key: Bool = false) -> MainWindowController {
        let window = MainWindowController(provider: provider, places: places, initialURL: url ?? root,
                                          viewPropertiesStore: viewProperties)
        window.window?.setContentSize(size)
        if key { window.window?.makeKeyAndOrderFront(nil) }
        windows.append(window)
        return window
    }

    /// Creates the folder, and any missing parent, at a path relative to `root`.
    @discardableResult
    func folder(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes the file, and any missing parent, at a path relative to `root`.
    @discardableResult
    func file(_ path: String, _ contents: String = "") throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func close(_ window: MainWindowController) {
        for pane in window.tabs.pages.flatMap(\.panes) {
            pane.newItemRenamer.cancel()
            pane.fileView.endRename(commit: false)
            pane.model.folderSizes.cancel()
            pane.model.folderSizes.onUpdate = nil
            pane.model.onChange = nil
            pane.model.onLoadSuccess = nil
            pane.onWorkspaceSessionChanged = nil
        }
        window.window?.undoManager?.removeAllActions()
        window.close()
        windows.removeAll { $0 === window }
    }

    func remove() {
        windows.forEach(close)
        try? viewProperties.flush()
        try? FileManager.default.removeItem(at: container)
    }
}
