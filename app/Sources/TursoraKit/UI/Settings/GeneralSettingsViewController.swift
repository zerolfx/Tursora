import AppKit

/// Settings ▸ General. Every choice applies at once, and the page follows
/// changes made elsewhere.
final class GeneralSettingsViewController: NSViewController {
    private(set) lazy var restoreWorkspaceCheckbox = checkbox("Reopen windows and tabs on launch", \.restoreWorkspaceOnLaunch)
    let workspaceSaveMessage = NSTextField.detail("")
    private(set) lazy var retryWorkspaceSave =
        NSButton.push("Retry Saving Workspace", target: self, action: #selector(retrySavingWorkspace(_:)))
    let defaultFileManager = DefaultFileManagerSection()
    private(set) lazy var extensionsCheckbox = checkbox("Show all filename extensions", \.showFileExtensions)
    let folderViewPolicy = NSPopUpButton(frame: .zero, pullsDown: false)
    let folderViewSaveMessage = NSTextField.detail("")
    private(set) lazy var retryFolderViewSave =
        NSButton.push("Retry Saving View Settings", target: self, action: #selector(retrySavingFolderViews(_:)))
    private(set) lazy var terminalCheckbox = checkbox("Terminal panel", \.experimentalTerminalEnabled)
    private(set) lazy var zipCheckbox = checkbox("Browse ZIP archives", \.experimentalZIPBrowsingEnabled)

    private typealias Preference = ReferenceWritableKeyPath<AppPreferences, Bool>
    private var checkboxes: [NSButton: Preference] = [:]
    private let preferences: AppPreferences
    private let viewPropertiesStore: DirectoryViewPropertiesStore
    private let workspaceStore: WorkspaceSessionStore
    private var observers: [NotificationToken] = []

    init(preferences: AppPreferences, viewPropertiesStore: DirectoryViewPropertiesStore, workspaceStore: WorkspaceSessionStore) {
        self.preferences = preferences
        self.viewPropertiesStore = viewPropertiesStore
        self.workspaceStore = workspaceStore
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = FlippedView()
        workspaceSaveMessage.textColor = .systemRed
        folderViewPolicy.setChoices([("Remember Each Folder", DirectoryViewPropertiesStore.Policy.perDirectory),
                                     ("Use One View for All Folders", .unified)])
        folderViewPolicy.target = self
        folderViewPolicy.action = #selector(changeFolderViewPolicy(_:))
        folderViewPolicy.setAccessibilityLabel("Folder View Settings")

        let rows: [NSView] = [
            NSTextField.heading("Startup"), restoreWorkspaceCheckbox,
            NSTextField.detail("Restore your windows, tabs and split panes. Turning this off clears the saved workspace."),
            workspaceSaveMessage, retryWorkspaceSave, NSBox.separator(),
            NSTextField.heading("Opening folders"), defaultFileManager,
            NSTextField.heading("General"), extensionsCheckbox,
            NSTextField.detail("Applies to file labels. Files keep their original names."), NSBox.separator(),
            NSTextField.heading("Folder View Settings"), folderViewPolicy,
            NSTextField.detail("Remember view mode, sorting, icon sizes, groups, hidden files and previews. Use View → Folder View Settings to save a default or reset a folder. In Remember Each Folder mode, open panes keep their own view until you revisit the folder."),
            folderViewSaveMessage, retryFolderViewSave, NSBox.separator(),
            NSTextField.heading("Terminal & ZIP"),
            terminalCheckbox, NSTextField.detail("Adds the Terminal button to the toolbar and Show Terminal to the View menu; with this off both are gone and the Terminal settings accept no changes. Hidden sessions keep running, including when this option is off. Re-enable it to return to the session. Customize its shell and appearance in Terminal, and its shortcut in Shortcuts."),
            zipCheckbox, NSTextField.detail("Open ZIP files read-only in the current pane. Use Extract when you want to unpack the archive."),
        ]
        let form = NSStackView.column(rows, spacing: 9)
        view.pinToEdges(form, insets: .settingsPage)
        // Labels, checkboxes and pop-ups fill the page; a push button must not.
        // Stretched to the full width it reads as a banner rather than a
        // button, and its title floats in the middle of an empty bar.
        form.stretch(rows.filter { $0 !== retryWorkspaceSave && $0 !== retryFolderViewSave })

        let refresh: (Notification) -> Void = { [weak self] _ in self?.refresh() }
        observers = [
            preferences.notificationCenter.observe(.tursoraPreferencesChanged, object: preferences, queue: .main, using: refresh),
            NotificationCenter.default.observe(DirectoryViewPropertiesStore.didChange, object: viewPropertiesStore, queue: .main, using: refresh),
            NotificationCenter.default.observe(WorkspaceSessionStore.didChange, object: workspaceStore, queue: .main, using: refresh),
        ]
        self.refresh()
    }

    private func checkbox(_ title: String, _ preference: Preference) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: self, action: #selector(savePreference(_:)))
        checkboxes[box] = preference
        return box
    }

    func refresh() {
        for (box, preference) in checkboxes { box.state = preferences[keyPath: preference] ? .on : .off }
        defaultFileManager.sync()
        workspaceSaveMessage.stringValue = workspaceStore.lastError ?? ""
        workspaceSaveMessage.isHidden = workspaceStore.lastError == nil
        retryWorkspaceSave.isHidden = workspaceStore.lastError == nil
        retryWorkspaceSave.title = preferences.restoreWorkspaceOnLaunch ? "Retry Saving Workspace" : "Retry Clearing Saved Workspace"
        let error = viewPropertiesStore.lastWriteError
        folderViewSaveMessage.stringValue = error.map {
            "View settings could not be saved. Changes are available for this session. " + $0.localizedDescription
        } ?? "Settings are stored by Tursora; no files are added to your folders."
        folderViewSaveMessage.textColor = error == nil ? .secondaryLabelColor : .systemRed
        retryFolderViewSave.isHidden = error == nil
        folderViewPolicy.choose(viewPropertiesStore.policy)
    }

    @objc private func savePreference(_ sender: NSButton) {
        guard let preference = checkboxes[sender] else { return }
        preferences[keyPath: preference] = sender.state == .on
    }

    @objc private func retrySavingWorkspace(_ sender: Any?) {
        NotificationCenter.default.post(name: .tursoraWorkspaceSaveRequested, object: workspaceStore)
    }

    @objc private func changeFolderViewPolicy(_ sender: NSPopUpButton) {
        sender.choice().map(viewPropertiesStore.setPolicy)
    }

    @objc private func retrySavingFolderViews(_ sender: Any?) {
        try? viewPropertiesStore.flush()
        refresh()
    }
}
