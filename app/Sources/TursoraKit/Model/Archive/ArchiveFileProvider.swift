import Foundation

/// Lists folders inside mounted ZIPs, and leaves every other one to `base`.
final class ArchiveFileProvider: FileProvider {
    let base: FileProvider
    let workspace: ArchiveWorkspace
    init(base: FileProvider, workspace: ArchiveWorkspace = .shared) {
        self.base = base
        self.workspace = workspace
    }
    var homeURL: URL { base.homeURL }
    func displayName(for url: URL) -> String {
        workspace.locate(url).archiveURL == nil ? base.displayName(for: url) : workspace.logicalURL(for: url).lastPathComponent
    }
    func listDirectory(_ url: URL) throws -> [FileItem] {
        guard let session = workspace.locate(url).mounted?.session else { return try base.listDirectory(url) }
        let physical = try workspace.physicalURL(for: url)
        // Each row's logical URL is the folder's plus its name: resolving
        // every row's physical URL back would touch the disk once per row.
        let logical = workspace.logicalURL(for: physical)
        // Rows only: listing never extracts (D102).
        return try session.entries(in: physical).map { entry in
            FileItem(archiveEntry: entry, logicalURL: logical.appendingPathComponent(entry.name, isDirectory: false),
                     session: session)
        }
    }
}
