import AppKit

/// A small address window; the system presents authentication and mounts.
final class ServerConnectionController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private static let shared = ServerConnectionController()

    static func show(relativeTo parent: NSWindow?, onMount: @escaping (URL) -> Void) {
        guard !RunMode.isHeadless else { return }
        let controller = shared
        if !controller.isConnecting { controller.onMount = onMount }
        if let parent, let window = controller.window, !window.isVisible {
            window.setFrameOrigin(NSPoint(x: parent.frame.midX - window.frame.width / 2,
                                          y: parent.frame.midY - window.frame.height / 2))
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        if !controller.isConnecting { controller.window?.makeFirstResponder(controller.addressField) }
    }

    let addressField = NSTextField(string: "")
    let messageLabel = NSTextField.detail("")
    private(set) lazy var connectButton = NSButton.push("Connect", target: self, action: #selector(connect(_:)))
    private(set) lazy var cancelButton = NSButton.push("Cancel", target: self, action: #selector(cancel(_:)))
    private let progress = NSProgressIndicator()
    private let connection: ServerMounting
    private(set) var isConnecting = false
    var onMount: ((URL) -> Void)?
    private var generation = 0

    init(connection: ServerMounting = ServerConnection()) {
        self.connection = connection
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 490, height: 226),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Connect to Server"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.center()
        buildContent()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildContent() {
        guard let content = window?.contentView else { return }
        let label = NSTextField(labelWithString: "Server Address")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        addressField.placeholderString = "smb://server/share"
        addressField.setAccessibilityLabel("Server Address")
        // Ending field editing also happens on Cancel and window focus changes.
        // Only an explicit Return or Connect button may start a network mount.
        addressField.cell?.sendsActionOnEndEditing = false
        addressField.delegate = self
        let help = NSTextField.detail("Use SMB, NFS, WebDAV (https://), or legacy AFP. macOS handles sign-in; connected volumes appear in Locations.")
        messageLabel.textColor = .systemRed
        messageLabel.setAccessibilityIdentifier("serverConnectionMessage")
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        connectButton.keyEquivalent = "\r"
        cancelButton.keyEquivalent = "\u{1b}"
        let buttons = NSStackView.row([progress, NSView(), cancelButton, connectButton])
        let stack = NSStackView.column([label, addressField, help, messageLabel, buttons], spacing: 10)
        content.pinToEdges(stack, insets: NSEdgeInsets(top: 20, left: 20, bottom: 16, right: 20), stretchesDown: false)
        stack.stretch([addressField, help, messageLabel, buttons])
        messageLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
    }

    @objc func connect(_ sender: Any?) {
        guard !isConnecting else { return }
        let url: URL
        let address = addressField.currentEditor()?.string ?? addressField.stringValue
        do { url = try ServerConnection.validatedURL(address) }
        catch { showError(error); return }
        generation += 1
        let currentGeneration = generation
        setConnecting(true)
        messageLabel.stringValue = "Connecting… macOS may ask you to sign in."
        messageLabel.textColor = .secondaryLabelColor
        connection.mount(url) { [weak self] result in
            guard let self, self.generation == currentGeneration else { return }
            self.setConnecting(false)
            switch result {
            case .success(let urls):
                self.messageLabel.stringValue = ""
                self.close()
                if let first = urls.first { self.onMount?(first) }
            case .failure(let error):
                if ServerConnection.isCancellation(error) { self.messageLabel.stringValue = "" }
                else { self.showError(error) }
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === addressField else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            connectButton.performClick(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelButton.performClick(nil)
            return true
        }
        return false
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === addressField, !isConnecting else { return }
        messageLabel.stringValue = ""
    }

    private func showError(_ error: Error) {
        messageLabel.stringValue = error.localizedDescription
        messageLabel.textColor = .systemRed
    }

    private func setConnecting(_ connecting: Bool) {
        isConnecting = connecting
        addressField.isEnabled = !connecting
        connectButton.isEnabled = !connecting
        if connecting { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }

    @objc func cancel(_ sender: Any?) { close() }

    func windowWillClose(_ notification: Notification) {
        generation += 1
        connection.cancel()
        setConnecting(false)
        messageLabel.stringValue = ""
    }
}
