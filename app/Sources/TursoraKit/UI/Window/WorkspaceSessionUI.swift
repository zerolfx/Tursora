import AppKit

extension WorkspacePaneState {
    /// A real directory named .zip remains a directory. When an offline path
    /// cannot be identified as an archive, preserve it for the inline error.
    var workspaceRestorationURL: URL {
        let workspace = ArchiveWorkspace.shared
        let logical = workspace.logicalURL(for: url)
        if !AppPreferences.shared.experimentalZIPBrowsingEnabled,
           let archive = workspace.locate(logical).archiveURL {
            return archive.deletingLastPathComponent()
        }
        return logical
    }

    func restoreWorkspacePane(in pane: BrowserViewController) {
        let destination = workspaceRestorationURL
        // Cancel deferred initial navigation before starting a result model.
        pane.navigate(to: destination)
        if destination.isSameItem(as: url), let search {
            pane.startSearch(search)
        }
        if destination.isSameItem(as: url), let viewState {
            pane.restorer.restore(viewState.sanitized(), of: destination, search: search != nil)
        }
    }
}

extension BrowserViewController {
    var workspacePaneState: WorkspacePaneState {
        WorkspacePaneState(url: navigator.requestedURL,
                           search: isSearching ? searchSession.request : nil,
                           viewState: restorer.snapshot?.state ?? capturedWorkspaceViewState)
    }
}

extension TabPage {
    var workspaceTabState: WorkspaceTabState {
        WorkspaceTabState(panes: panes.map(\.workspacePaneState), activePaneIndex: activeIndex,
                          customTitle: customTitle, splitFraction: workspaceSplitFraction)
    }

    func restoreWorkspaceTab(_ state: WorkspaceTabState) {
        guard let first = state.panes.first else { return }
        first.restoreWorkspacePane(in: panes[0])
        if state.panes.count > 1 {
            let right = split(with: state.panes[1].workspaceRestorationURL)
            state.panes[1].restoreWorkspacePane(in: right)
        }
        customTitle = state.customTitle
        setWorkspaceSplitFraction(state.splitFraction)
        if panes.indices.contains(state.activePaneIndex) { activate(panes[state.activePaneIndex]) }
    }
}
