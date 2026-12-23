import AppKit
@testable import TursoraKit

/// A workspace with a Trash of its own, which the whole app takes for the
/// user's until `remove()`: no check may list, fill or empty the real one.
@MainActor
final class TrashFixture {
    let workspace: SmokeWorkspace
    /// Spelled the way `TrashOrigins` records paths, so its answers compare by path.
    let root: URL
    /// The folder checks trash from.
    let origin: URL
    /// Made with the first item that goes there.
    let trash: URL

    init(_ suite: String) throws {
        workspace = try SmokeWorkspace(suite)
        try workspace.folder("origin")
        root = URL(fileURLWithPath: TrashLocation.canonicalPath(workspace.root), isDirectory: true)
        origin = root.appendingPathComponent("origin", isDirectory: true)
        trash = root.appendingPathComponent("Trash", isDirectory: true)
        TrashLocation.userTrashOverride = trash
    }

    @discardableResult
    func folder(_ path: String) throws -> URL {
        try workspace.folder(path)
        return root.appendingPathComponent(path, isDirectory: true)
    }

    @discardableResult
    func file(_ path: String, _ contents: String = "") throws -> URL {
        try workspace.file(path, contents)
        return root.appendingPathComponent(path)
    }

    /// The path Put Back has for the item of this name in the Trash.
    func recordedOrigin(of name: String) -> String? {
        TrashOrigins.shared.origin(ofTrashed: trash.appendingPathComponent(name))?.path
    }

    func remove() {
        TrashLocation.userTrashOverride = nil
        BrowserViewController.emptyTrashConfirmation = nil
        BrowserViewController.deleteConfirmation = nil
        workspace.remove()
    }
}
