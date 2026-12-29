import AppKit
@testable import TursoraKit

/// A window as the next launch opens it: `state` comes back from JSON, and the folder
/// views from the file the last launch left. It starts at the workspace's root, whose
/// listing must not win over the restored ones.
@MainActor
struct RelaunchedWindow {
    let controller: MainWindowController
    private let workspace: SmokeWorkspace

    init(_ workspace: SmokeWorkspace, restoring state: WorkspaceWindowState) throws {
        self.workspace = workspace
        try workspace.viewProperties.flush()
        let views = DirectoryViewPropertiesStore(fileURL: workspace.viewProperties.fileURL)
        controller = MainWindowController(provider: LocalFileProvider(), places: PlacesModel(),
                                          initialURL: workspace.root, viewPropertiesStore: views)
        controller.window?.setContentSize(NSSize(width: 1100, height: 700))
        controller.window?.makeKeyAndOrderFront(nil)
        controller.restoreWorkspaceSession(try state.decodedCopy())
    }

    /// The workspace knows neither this window nor its store, so call this before `remove()`.
    func close() {
        workspace.close(controller)
        try? controller.tabs.viewPropertiesStore.flush()
    }
}

extension WorkspaceWindowState {
    /// The value another process reads from this one's JSON.
    func decodedCopy() throws -> WorkspaceWindowState {
        try JSONDecoder().decode(WorkspaceWindowState.self, from: JSONEncoder().encode(self))
    }
}
