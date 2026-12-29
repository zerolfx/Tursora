import AppKit

/// How a pane shows a folder, remembered for that folder or for all of them.
/// Read before a listing begins, and saved whenever the user changes it.
final class PaneViewSettings {
    /// Posted with the pane when anything in its `properties` has changed.
    static let didChange = Notification.Name("Tursora.viewOptionsPropertiesChanged")

    let store: DirectoryViewPropertiesStore
    /// What the settings are saved under; nil for places that have none of their own.
    private(set) var key: String?
    private unowned var pane: BrowserViewController!
    /// The settings the pane last took up, and what the user has changed since.
    /// The sort, the grouping, hidden files and folder sizes are read from the
    /// model instead, which owns them.
    private var chosen: DirectoryViewProperties
    private var lastSaved: DirectoryViewProperties?
    private var isApplying = false
    private var storeChanges: NotificationToken?

    init(store: DirectoryViewPropertiesStore, initialURL: URL) {
        self.store = store
        chosen = store.properties(forKey: Self.key(for: initialURL))
    }

    /// Virtual locations never acquire a key, including physical ZIP snapshots.
    static func key(for url: URL) -> String? {
        DirectoryViewPropertiesStore.directoryKey(for: url, isVirtual: ArchiveWorkspace.shared.locate(url).archiveURL != nil)
    }

    var viewMode: ViewMode { chosen.viewMode }
    var zoomIndex: Int { chosen.zoomIndex(for: chosen.viewMode) }
    var showsPreviews: Bool { chosen.showPreviews }
    var lastGroupKey: GroupKey { chosen.lastGroupKey }

    var properties: DirectoryViewProperties {
        var properties = chosen
        let model = pane.model
        properties.arrangement = model.arrangement
        properties.calculateAllSizes = model.folderSizes.calculatesAllSizes
        return properties
    }

    // MARK: - Changing

    /// Changes what `properties` does not read from the model; the caller puts it on screen and saves.
    func choose(_ change: (inout DirectoryViewProperties) -> Void) { change(&chosen) }

    /// The same for what only the file view shows: put on screen and saved here.
    func change(_ edit: (inout DirectoryViewProperties) -> Void) {
        let before = chosen
        edit(&chosen)
        guard chosen != before else { return }
        pane.restorer.restyling { pane.syncFileView() }
        save()
    }

    func isColumnVisible(_ column: ListColumn) -> Bool { !column.isOptional || chosen.listColumns.contains(column.rawValue) }

    func setColumn(_ column: ListColumn, visible: Bool) {
        guard column.isOptional else { return }
        change { settings in
            let others = settings.listColumns.filter { $0 != column.rawValue }
            settings.listColumns = visible ? (others + [column.rawValue]).sorted() : others
        }
    }

    /// Whether the user can give the columns of the view on screen other widths.
    var hasColumnWidths: Bool {
        switch pane.viewMode {
        case .details, .columns: return true
        case .icons: return false
        }
    }

    /// Those of the view on screen; the other keeps its own.
    func resetColumnWidths() {
        change { settings in
            switch settings.viewMode {
            case .details: settings.listColumnWidths = [:]
            case .columns: settings.columnViewWidths = []
            case .icons: break
            }
        }
    }

    /// "Calculate all sizes" applies to an ordinary folder listing, never to a
    /// ZIP's extracted contents or a search result set.
    var canCalculateAllSizes: Bool { canSave && pane.model.folderSizes.allowsRecursiveSizes }

    /// The model redraws the rows by itself.
    func setCalculatesAllSizes(_ on: Bool) {
        guard canCalculateAllSizes, on != pane.model.folderSizes.calculatesAllSizes else { return }
        pane.model.folderSizes.calculatesAllSizes = on
        save()
    }

    // MARK: - Saving

    /// Search keeps its originating URL for navigation, but its temporary view
    /// must never overwrite that folder or react to folder-policy broadcasts.
    var canSave: Bool { key != nil && !pane.isPreparingArchive && !pane.isSearching && !pane.model.isSearchResults }

    func save() {
        guard !isApplying else { return }
        if canSave, let key, properties != lastSaved {
            let properties = properties
            lastSaved = properties
            store.save(properties, forKey: key)
        }
        NotificationCenter.default.post(name: Self.didChange, object: pane)
    }

    func useAsDefault() {
        if canSave { store.setDefault(properties) }
    }

    func resetToDefault() {
        guard canSave, let key else { return }
        store.reset(key: key)
        reapply()
    }

    // MARK: - Applying

    /// Read from the in-memory library before listing begins. No asynchronous
    /// property callback can race a newer navigation or mutate its history.
    func follow(_ url: URL) {
        key = Self.key(for: url)
        reapply()
    }

    /// Before the pane shows anything, so that its first listing arrives in the remembered view.
    func attach(to pane: BrowserViewController) {
        self.pane = pane
        pane.model.arrangement = chosen.arrangement
        storeChanges = NotificationCenter.default.observe(DirectoryViewPropertiesStore.didChange, object: store, queue: .main) {
            [weak self] in self?.storeDidChange($0)
        }
    }

    private func storeDidChange(_ note: Notification) {
        guard canSave, let key else { return }
        switch DirectoryViewPropertiesStore.change(in: note) {
        case .writeStatus, nil: return
        case .reset(let folder): guard folder == key else { return }
        case .defaults: guard store.policy == .unified || !store.hasOverride(forKey: key) else { return }
        case .policy: break
        }
        reapply()
    }

    private func reapply() {
        let properties = store.properties(forKey: key), model = pane.model
        isApplying = true
        let selected = pane.fileView.selectedItems.map(\.url)
        var position = pane.fileView.scrollPosition
        // A list that comes back into view returns to its columns' place too.
        position.listHorizontal = pane.fileList.horizontalScrollOffset
        let changesMode = properties.viewMode != viewMode
        chosen = properties
        // A ZIP's extracted listing never gets a recursive walk; its counts
        // still come from one directory read.
        model.folderSizes.allowsRecursiveSizes = !pane.isBrowsingArchive
        model.folderSizes.calculatesAllSizes = properties.calculateAllSizes
        // Arrange the final model before mounting a previously inactive list.
        // Expanding obsolete groups can otherwise scroll its name column away.
        model.arrangement = properties.arrangement
        if changesMode { pane.showFileView() } else { pane.syncFileView() }
        pane.fileView.select(urls: selected)
        if pane.isViewLoaded { pane.view.layoutSubtreeIfNeeded() }
        pane.fileView.scrollPosition = position
        lastSaved = properties
        isApplying = false
        pane.host?.viewModeDidChange(in: pane)
    }
}
