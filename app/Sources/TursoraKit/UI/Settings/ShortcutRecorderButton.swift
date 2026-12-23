import AppKit

/// Intercepts recording before menu dispatch, so pressing an existing command
/// reports a conflict instead of executing it (especially Quit or Close).
final class ShortcutRecorderButton: NSButton {
    var shortcut = AppPreferences.Shortcut.defaultFilter {
        didSet { if !isRecording { title = idleTitle } }
    }
    private var idleTitle: String { shortcut.keyEquivalent.isEmpty ? "Record Shortcut…" : shortcut.displayString }
    var onChange: ((AppPreferences.Shortcut) -> String?)?
    private(set) var isRecording = false
    private var keyMonitor: Any?

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        title = idleTitle
        toolTip = "Record shortcut; press Escape to cancel"
        target = self
        action = #selector(startRecording(_:))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { true }

    @objc func startRecording(_ sender: Any?) {
        guard !isRecording else { return }
        window?.makeFirstResponder(self)
        isRecording = true
        title = "Type shortcut…"
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecording, self.window?.isKeyWindow == true,
                  self.window?.firstResponder === self else { return event }
            self.capture(event)
            return nil
        }
    }

    func stopRecording() {
        isRecording = false
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        title = idleTitle
    }

    @discardableResult
    func record(keyEquivalent: String, modifierFlags: NSEvent.ModifierFlags) -> Bool {
        let value = AppPreferences.Shortcut(keyEquivalent: keyEquivalent, modifierFlags: modifierFlags)
        if let onChange {
            guard onChange(value) == nil else { return false }
        } else if value.validationError() != nil { return false }
        shortcut = value
        stopRecording()
        return true
    }

    private func capture(_ event: NSEvent) {
        if event.keyCode == 53 && event.modifierFlags.intersection(AppPreferences.Shortcut.supportedModifiers).isEmpty { stopRecording(); return }
        // The keyboard layout, rather than a US-keyboard table, determines the
        // unmodified character. Modifiers are persisted separately for NSMenu.
        let shortcut = AppPreferences.Shortcut.from(event)
        _ = record(keyEquivalent: shortcut.keyEquivalent, modifierFlags: shortcut.modifierFlags)
    }

    override func keyDown(with event: NSEvent) {
        if isRecording { capture(event) } else { super.keyDown(with: event) }
    }

    override func resignFirstResponder() -> Bool {
        stopRecording()
        return super.resignFirstResponder()
    }

    deinit { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) } }
}
