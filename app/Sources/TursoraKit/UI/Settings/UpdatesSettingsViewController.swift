import AppKit

/// Settings ▸ Updates.
final class UpdatesSettingsViewController: NSViewController {
    private(set) lazy var automaticChecksCheckbox =
        NSButton(checkboxWithTitle: "Automatically check for updates", target: self, action: #selector(toggleAutomaticChecks(_:)))
    private(set) lazy var automaticDownloadsCheckbox =
        NSButton(checkboxWithTitle: "Automatically download and install updates", target: self, action: #selector(toggleAutomaticDownloads(_:)))
    private(set) lazy var checkButton =
        NSButton.push("Check for Updates…", target: updater, action: #selector(AppUpdater.checkForUpdates(_:)))
    let status = NSTextField.detail("")
    private let updater: AppUpdater
    private var observer: NotificationToken?

    init(updater: AppUpdater) {
        self.updater = updater
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        let detail = NSTextField.detail("Check for new versions daily. Downloaded updates are verified before installation. Automatic installation is off by default; when enabled, updates can install when you quit Tursora.")
        let form = NSStackView.column([NSTextField.heading("Software Updates"), automaticChecksCheckbox, automaticDownloadsCheckbox,
                                       detail, checkButton, status], spacing: 14)
        view.pinToEdges(form, insets: .settingsPage, stretchesDown: false)
        form.stretch([detail, status])
        observer = updater.notificationCenter.observe(AppUpdater.didChange, object: updater, queue: .main) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    private func refresh() {
        automaticChecksCheckbox.state = updater.automaticallyChecksForUpdates ? .on : .off
        automaticChecksCheckbox.isEnabled = updater.isAvailable
        automaticDownloadsCheckbox.state = updater.automaticallyDownloadsUpdates ? .on : .off
        automaticDownloadsCheckbox.isEnabled = updater.allowsAutomaticUpdates
        checkButton.isEnabled = updater.canCheckForUpdates
        status.stringValue = updater.statusText
    }

    // The updater ignores a value it cannot take, so the box is read back.

    @objc private func toggleAutomaticChecks(_ sender: NSButton) {
        updater.automaticallyChecksForUpdates = sender.state == .on
        refresh()
    }

    @objc private func toggleAutomaticDownloads(_ sender: NSButton) {
        updater.automaticallyDownloadsUpdates = sender.state == .on
        refresh()
    }
}
