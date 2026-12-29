import AppKit

/// A self-contained Settings page. Shell edits require Apply; appearance edits
/// update every existing terminal while preserving its process and input.
final class TerminalSettingsViewController: NSViewController {
    let preferences: TerminalPreferences
    let shellMode = NSPopUpButton(frame: .zero, pullsDown: false)
    let shellPath = NSTextField(string: "")
    private(set) lazy var applyShellButton = NSButton.push("Apply Shell", target: self, action: #selector(applyShell(_:)))
    private(set) lazy var terminalFollowsBrowserBox =
        NSButton(checkboxWithTitle: "Terminal follows the browser folder", target: self, action: #selector(changeFolderSync(_:)))
    private(set) lazy var browserFollowsShellBox =
        NSButton(checkboxWithTitle: "Browser follows the shell folder", target: self, action: #selector(changeFolderSync(_:)))
    let fontPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let fontSize = NSTextField(string: "12")
    let sizeStepper = NSStepper()
    let themePicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let foregroundField = NSTextField(string: "")
    let backgroundField = NSTextField(string: "")
    private(set) lazy var applyColorsButton = NSButton.push("Apply Colors", target: self, action: #selector(applyColors(_:)))
    let preview = NSTextField(labelWithString: "Tursora ~/Projects % ls\nDocuments  Images  Notes.txt")
    let message = NSTextField.detail("")
    private(set) lazy var resetButton =
        NSButton.push("Restore Terminal Defaults", target: self, action: #selector(restoreDefaults(_:)))
    let unavailableNote = NSTextField.detail("Turn on Terminal panel in General to change these settings. A hidden session keeps running in the meantime.")
    /// Mirrors Settings ▸ General ▸ Terminal panel. With the panel switched off
    /// there is nothing on this page to configure, so it shows what is saved
    /// and accepts no edits, rather than applying them somewhere unreachable.
    var isAvailable = true {
        didSet { if isViewLoaded, isAvailable != oldValue { applyAvailability() } }
    }
    private var observer: NotificationToken?
    private var displayedConfiguration: TerminalPreferences.Configuration?

    init(preferences: TerminalPreferences = .shared) {
        self.preferences = preferences
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = AppearanceObservingView(flipped: true)
        view = root
        root.onAppearanceChanged = { [weak self] in self?.refreshPreview() }
        let title = NSTextField.heading("Terminal")
        let shellNote = NSTextField.detail("Shell changes apply the next time you open or restart a terminal. Running sessions keep their shell.")
        shellMode.setChoices([("System Login Shell", TerminalPreferences.ShellMode.system), ("Custom Shell", .custom)])
        wire(shellMode, #selector(changeShellMode(_:)))
        shellPath.placeholderString = "/bin/zsh"
        shellPath.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        shellPath.cell?.sendsActionOnEndEditing = false
        wire(shellPath, #selector(applyShell(_:)))
        let shellRow = NSStackView.row([shellPath, applyShellButton])
        terminalFollowsBrowserBox.toolTip = "Browsing to a folder asks the running shell to change directory. zsh applies it at an idle prompt; bash and fish apply it at the next prompt you draw. Nothing is ever typed into the shell, and unfinished input is preserved."
        browserFollowsShellBox.toolTip = "A folder you change in the shell moves the window's active pane, while the terminal panel is visible."
        shellPath.setContentHuggingPriority(.defaultLow, for: .horizontal)
        shellPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let fonts = NSFontManager.shared.availableFonts.filter {
            NSFont(name: $0, size: 12).map(TerminalPreferences.Configuration.isMonospaced) == true
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        fontPicker.setChoices([("System Monospaced", "")] + fonts.map { ($0, $0) })
        wire(fontPicker, #selector(changeFont(_:)))
        fontPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fontSize.alignment = .right
        fontSize.cell?.sendsActionOnEndEditing = true
        wire(fontSize, #selector(changeFontSize(_:)))
        sizeStepper.minValue = 8
        sizeStepper.maxValue = 36
        sizeStepper.increment = 1
        sizeStepper.valueWraps = false
        wire(sizeStepper, #selector(stepFontSize(_:)))
        fontSize.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let fontRow = NSStackView.row([label("Font"), fontPicker, fontSize, label("pt"), sizeStepper])
        fontPicker.setContentHuggingPriority(.defaultLow, for: .horizontal)

        themePicker.setChoices(TerminalPreferences.Theme.allCases.map { ($0.title, $0) })
        wire(themePicker, #selector(changeTheme(_:)))
        let themeRow = NSStackView.row([label("Colors"), themePicker])
        for field in [foregroundField, backgroundField] {
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            field.cell?.sendsActionOnEndEditing = false
            field.widthAnchor.constraint(equalToConstant: 86).isActive = true
            wire(field, #selector(applyColors(_:)))
        }
        let colorsRow = NSStackView.row([label("Text"), foregroundField, label("Background"), backgroundField, applyColorsButton])
        let appearanceNote = NSTextField.detail("Font and colors update open terminals immediately. Custom colors use #RRGGBB; programs can still choose their own ANSI colors.")
        preview.isSelectable = false
        preview.isBordered = false
        preview.drawsBackground = true
        preview.wantsLayer = true
        preview.maximumNumberOfLines = 2
        preview.lineBreakMode = .byClipping
        preview.heightAnchor.constraint(equalToConstant: 100).isActive = true
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.textColor = .systemRed
        message.setContentHuggingPriority(.defaultLow, for: .vertical)
        message.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true

        let form = NSStackView.column([title, unavailableNote, shellMode, shellRow, shellNote,
                                       terminalFollowsBrowserBox, browserFollowsShellBox, fontRow, themeRow,
                                       colorsRow, appearanceNote, preview, message, resetButton], spacing: 12)
        root.pinToEdges(form, insets: .settingsPage, stretchesDown: false)
        form.stretch([unavailableNote, shellRow, shellNote, fontRow, appearanceNote, preview, message])
        observer = preferences.notificationCenter.observe(.tursoraTerminalPreferencesChanged, object: preferences) { [weak self] _ in
            self?.refreshControls()
        }
        refreshControls()
    }

    private func wire(_ control: NSControl, _ action: Selector) { control.target = self; control.action = action }
    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        return label
    }

    private func refreshControls(force: Bool = false) {
        let value = preferences.configuration, previous = displayedConfiguration
        func isOutdated<Value: Equatable>(_ setting: KeyPath<TerminalPreferences.Configuration, Value>) -> Bool {
            force || previous?[keyPath: setting] != value[keyPath: setting]
        }
        // Do not discard unsubmitted shell or color text when another setting
        // changes or a different Settings window broadcasts an appearance edit.
        if isOutdated(\.shellMode) || isOutdated(\.customShell) {
            shellMode.choose(value.shellMode)
            shellPath.stringValue = value.customShell
        }
        if isOutdated(\.fontName) {
            fontPicker.selectItem(at: 0)  // the system font, unless the saved one is listed
            fontPicker.choose(value.fontName)
        }
        if isOutdated(\.fontSize) {
            fontSize.doubleValue = value.fontSize
            sizeStepper.doubleValue = value.fontSize
        }
        if isOutdated(\.theme) { themePicker.choose(value.theme) }
        if isOutdated(\.foreground) || isOutdated(\.background) {
            foregroundField.stringValue = value.foreground
            backgroundField.stringValue = value.background
        }
        if isOutdated(\.terminalFollowsBrowser) { terminalFollowsBrowserBox.state = value.terminalFollowsBrowser ? .on : .off }
        if isOutdated(\.browserFollowsShell) { browserFollowsShellBox.state = value.browserFollowsShell ? .on : .off }
        displayedConfiguration = value
        applyAvailability()
        refreshPreview()
    }

    /// The single place every control's enabled state is decided: its own rule
    /// (a custom shell, a custom colour scheme) and then the panel switch above it.
    private func applyAvailability() {
        unavailableNote.isHidden = isAvailable
        shellMode.isEnabled = isAvailable
        setShellControlsEnabled(shellMode.choice() == TerminalPreferences.ShellMode.custom)
        for control in [terminalFollowsBrowserBox, browserFollowsShellBox, fontPicker,
                        fontSize, sizeStepper, themePicker, resetButton] {
            control.isEnabled = isAvailable
        }
        for control in [foregroundField, backgroundField, applyColorsButton] {
            control.isEnabled = isAvailable && preferences.configuration.theme == .custom
        }
    }

    /// `custom` is the shell mode the page is showing, which is not yet the
    /// saved one while an entered path waits for Apply Shell.
    private func setShellControlsEnabled(_ custom: Bool) {
        shellPath.isEnabled = isAvailable && custom
        applyShellButton.isEnabled = isAvailable && custom
        shellPath.toolTip = custom ? "Absolute path to the shell executable; no command arguments."
            : "Current system login shell: \(TerminalLaunchConfiguration.userShell)"
    }

    private func refreshPreview() {
        guard isViewLoaded else { return }
        let value = preferences.configuration
        let colors = value.colors(for: view.effectiveAppearance)
        preview.font = value.font
        preview.textColor = colors.foreground
        preview.backgroundColor = colors.background
    }

    @discardableResult
    private func save(_ edit: (inout TerminalPreferences.Configuration) -> Void) -> Bool {
        var value = preferences.configuration
        edit(&value)
        do {
            try preferences.set(value)
            message.stringValue = ""
            refreshControls()
            return true
        } catch {
            message.stringValue = error.localizedDescription
            return false
        }
    }

    @objc func changeShellMode(_ sender: Any?) {
        if shellMode.choice() == TerminalPreferences.ShellMode.system { _ = save { $0.shellMode = .system } }
        else {
            setShellControlsEnabled(true)
            message.stringValue = "Enter the shell path, then choose Apply Shell."
        }
    }

    @objc func applyShell(_ sender: Any?) {
        let path = shellPath.stringValue
        if let error = TerminalPreferences.shellValidationError(path) {
            message.stringValue = error
            return
        }
        _ = save { $0.shellMode = .custom; $0.customShell = path }
    }
    /// Both directions save at once: neither changes a running shell's own
    /// state, only whether folders are exchanged with it from now on.
    @objc func changeFolderSync(_ sender: Any?) {
        let forward = terminalFollowsBrowserBox.state == .on
        let reverse = browserFollowsShellBox.state == .on
        _ = save { $0.terminalFollowsBrowser = forward; $0.browserFollowsShell = reverse }
    }
    @objc func changeFont(_ sender: Any?) {
        guard let name: String = fontPicker.choice() else { return }
        _ = save { $0.fontName = name }
    }
    @objc func changeFontSize(_ sender: Any?) {
        guard let size = TerminalPreferences.parseFontSize(fontSize.stringValue), size.isFinite else {
            message.stringValue = "Use a font size from 8 to 36 points."
            return
        }
        if save({ $0.fontSize = size }) {
            fontSize.doubleValue = preferences.configuration.fontSize
            sizeStepper.doubleValue = preferences.configuration.fontSize
        }
    }
    @objc func stepFontSize(_ sender: Any?) { _ = save { $0.fontSize = sizeStepper.doubleValue } }
    @objc func changeTheme(_ sender: Any?) {
        guard let theme: TerminalPreferences.Theme = themePicker.choice() else { return }
        _ = save { $0.theme = theme }
    }
    @objc func applyColors(_ sender: Any?) {
        let foreground = foregroundField.stringValue
        let background = backgroundField.stringValue
        if save({ $0.foreground = foreground; $0.background = background }) {
            foregroundField.stringValue = preferences.configuration.foreground
            backgroundField.stringValue = preferences.configuration.background
        }
    }
    @objc func restoreDefaults(_ sender: Any?) {
        preferences.reset()
        message.stringValue = ""
        refreshControls(force: true)
    }
}
