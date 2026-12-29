import AppKit
@testable import TursoraKit

/// Runs the suites in order, each from the same preferences, and exits non-zero
/// on the first failure. CI and sandboxed terminals cannot look at the screen, so
/// the suites drive the real window, model and controls and report assertions.
@MainActor
enum SmokeRunner: SmokeChecks {
    static let suites: [any SmokeSuite.Type] = [
        PreferencesIsolationSmokeTests.self,
        DockMenuSmokeTests.self,
        DirectoryViewPropertiesSmokeTests.self,
        MergedFoldersSmokeTests.self,
        ViewOptionsSmokeTests.self,
        DirectoryLoadingSmokeTests.self,
        PathCompletionSmokeTests.self,
        FileMutationSafetySmokeTests.self,
        SortColumnSizesSmokeTests.self,
        MarkdownRendererSmokeTests.self,
        IconAssetsSmokeTests.self,
        ServerConnectionSmokeTests.self,
        SettingsSmokeTests.self,
        UpdateSmokeTests.self,
        WorkspaceSessionModelSmokeTests.self,
        PreviewPaneSmokeTests.self,
        ColumnViewSmokeTests.self,
        WorkspaceSessionSmokeTests.self,
        WorkspaceRaceSmokeTests.self,
        WorkspaceContinuitySmokeTests.self,
        TabAppearanceSmokeTests.self,
        InfoDisclosureSmokeTests.self,
        AppearanceSmokeTests.self,
        TextThumbnailSmokeTests.self,
        TransferSmokeTests.self,
        ArchiveOperationsSmokeTests.self,
        ArchiveTreeSmokeTests.self,
        ArchiveToolSmokeTests.self,
        ArchiveMetadataSmokeTests.self,
        ArchiveMaterializerSmokeTests.self,
        ArchiveSessionSmokeTests.self,
        ArchiveProtectionSmokeTests.self,
        ArchiveWorkspaceSmokeTests.self,
        ArchivePreparationSmokeTests.self,
        ArchiveBrowserSmokeTests.self,
        ExtractTaskSmokeTests.self,
        CompressionTaskSmokeTests.self,
        LazyArchiveSmokeTests.self,
        ArchiveOpenSmokeTests.self,
        ArchivePreviewSmokeTests.self,
        ArchiveDragSmokeTests.self,
        ArchivePrefetchSmokeTests.self,
        ArchiveEvictionSmokeTests.self,
        ArchiveExportSmokeTests.self,
        SplitToolbarSmokeTests.self,
        FolderTreeSmokeTests.self,
        TrashSmokeTests.self,
        ShortcutSmokeTests.self,
        CommandPaletteSmokeTests.self,
        TerminalToolbarSmokeTests.self,
        TerminalSmokeTests.self,
        TerminalFolderFollowingSmokeTests.self,
        TerminalDirectorySyncSmokeTests.self,
        TerminalShellSyncSmokeTests.self,
        TerminalPreferencesSmokeTests.self,
        TerminalActivitySmokeTests.self,
        StatusBarSmokeTests.self,
        TerminalSessionSmokeTests.self,
        SearchEntrySmokeTests.self,
        ContentSearchSmokeTests.self,
        SearchSmokeTests.self,
        IntegratedSearchSmokeTests.self,
        PanePathsSmokeTests.self,
        TabActionsSmokeTests.self,
        BatchRenameSmokeTests.self,
        EverydayCommandsSmokeTests.self,
        DragAndDropSmokeTests.self,
        DelayedListingSmokeTests.self,
        NavigationSmokeTests.self,
        PreferencesIntegrationSmokeTests.self,
        InfoWindowSmokeTests.self,
        FavouritesAndHistorySmokeTests.self,
        SidebarContextSmokeTests.self,
        ArchiveMenuSmokeTests.self,
        RenameSmokeTests.self,
        FileOperationsSmokeTests.self,
        SplitAndTabDragSmokeTests.self,
        ViewModeSmokeTests.self,
        ListingStateSmokeTests.self,
    ]

    /// Holds the production preferences the closing check compares with, so every run includes it.
    private static let isolation = "Preferences isolation"

    static func run(_ window: MainWindowController) async {
        // Keep the last completed check available even if AppKit catches an
        // Objective-C exception before the asynchronous suite can report it.
        setvbuf(stdout, nil, _IOLBF, 0)
        atexit {
            try? DirectoryViewPropertiesStore.shared.flush()
            try? FileManager.default.removeItem(at: DirectoryViewPropertiesStore.shared.fileURL.deletingLastPathComponent())
            ArchiveWorkspace.shared.shutdownAll()
            try? FileManager.default.removeItem(at: TrashOrigins.shared.fileURL.deletingLastPathComponent())
        }
        // A ZIP's private copy is let go only when a check asks (D103), so no
        // suite loses a session to a timer mid-check.
        ArchiveWorkspace.shared.evictionSchedule = .manual
        ArchiveToolRecorder.shared.install()
        let only = selectedNames()
        if let only {
            let unknown = only.subtracting(suites.map { $0.name })
            check("TURSORA_SMOKE_ONLY names existing suites", unknown.isEmpty && !only.isEmpty,
                  "unknown: \(unknown.sorted()); suites: \(suites.map { $0.name })")
        }
        // Generation records completion, including an empty result or an error.
        await waitUntil("the first window lists its folder") { window.browser.model.generation > 0 }

        for suite in suites where only?.contains(suite.name) ?? true || suite.name == isolation {
            applyPresets()
            SmokeReport.shared.beginSuite(suite.name)
            do { try await suite.run() } catch { fail(suite.name, "\(error)") }
            SmokeReport.shared.endSuite()
        }
        // As when the application quits: the private copies go off the main thread.
        await withCheckedContinuation { closed in ArchiveWorkspace.shared.shutdownAll { closed.resume() } }
        finish(isFullRun: only == nil)
    }

    /// Suite names from `TURSORA_SMOKE_ONLY` (comma-separated), or nil for a full run.
    private static func selectedNames() -> Set<String>? {
        guard let value = ProcessInfo.processInfo.environment["TURSORA_SMOKE_ONLY"] else { return nil }
        return Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    /// The preferences every suite starts from: shipped defaults, but with the
    /// terminal and ZIP browsing off. A suite about either turns it on itself.
    private static func applyPresets() {
        guard let domain = AppDefaults.isolatedDomain else { fail("preferences are isolated") }
        AppDefaults.shared.removePersistentDomain(forName: domain)
        AppPreferences.shared.experimentalTerminalEnabled = false
        AppPreferences.shared.experimentalZIPBrowsingEnabled = false
        ShortcutStore.shared.resetAll()
        NotificationCenter.default.post(name: .tursoraPreferencesChanged, object: AppPreferences.shared)
    }

    /// Checks about the run as a whole, and the line that says it passed.
    private static func finish(isFullRun: Bool) -> Never {
        // Listing never extracts, and everything that does extracts off the main thread (D102).
        let runner = ArchiveToolRecorder.shared
        check("the archive tool never ran on the main thread in the whole run", runner.mainThreadInvocations == 0,
              "\(runner.mainThreadInvocations) of \(runner.invocations) runs")
        PreferencesIsolationSmokeTests.verifyProductionUnchanged()
        check("all grouped matrices completed", SmokeReport.shared.allGroupsFinished)
        SmokeReport.shared.finishRun()
        // Only a full run may print the line that counts.
        print(isFullRun ? "SMOKE TEST PASSED" : "SMOKE TEST FILTERED RUN PASSED")
        exit(0)
    }
}
