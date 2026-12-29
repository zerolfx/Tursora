import AppKit

/// Every error and question the application puts in front of the user goes
/// through here, because a headless run must never open a dialog: it would
/// hang, and hide what the dialog says. There the text is printed instead, and
/// a question gets the answer its caller declared.
enum Alerts {
    static func make(_ title: String, _ text: String = "", style: NSAlert.Style = .warning,
                     buttons: [String] = []) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = style
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert
    }

    // MARK: - Telling

    /// `context` names the operation in the log of a headless run.
    static func report(_ error: Error, context: String, on window: NSWindow? = nil) {
        guard !RunMode.isHeadless else { print("ERROR \(context): \(error)"); return }
        if window == nil { NSApp.presentError(error) } else { show(NSAlert(error: error), on: window) }
    }

    static func report(_ failures: [FileOperations.Failure]) {
        guard !failures.isEmpty else { return }
        let lines = failures.map { "\($0.url.lastPathComponent): \($0.error.localizedDescription)" }
        guard !RunMode.isHeadless else {
            lines.forEach { print("File operation failed: \($0)") }
            return
        }
        make(failures.count == 1 ? "“\(failures[0].url.lastPathComponent)” couldn’t be processed."
                                 : "\(failures.count) items couldn’t be processed.",
             lines.prefix(5).joined(separator: "\n")).runModal()
    }

    /// A sheet on `window`; an alert of its own when the window is gone or
    /// closed, where nobody would see the sheet.
    static func show(_ alert: NSAlert, on window: NSWindow?) {
        ask(alert, on: window, headless: false) { _ in }
    }

    // MARK: - Asking

    /// Whether the user chose `accepting`, the first button unless the alert
    /// puts Cancel there. `headless` is the answer when nobody can be asked.
    static func confirm(_ alert: NSAlert, headless: Bool,
                        accepting: NSApplication.ModalResponse = .alertFirstButtonReturn) -> Bool {
        guard !RunMode.isHeadless else { log(alert, answer: headless); return headless }
        return alert.runModal() == accepting
    }

    static func ask(_ alert: NSAlert, on window: NSWindow?, headless: Bool, answer: @escaping (Bool) -> Void) {
        guard !RunMode.isHeadless else { log(alert, answer: headless); answer(headless); return }
        if let window, window.isVisible {
            alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
        } else {
            answer(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    /// Nothing is chosen on a headless run.
    static func ask(_ panel: NSOpenPanel, on window: NSWindow?, answer: @escaping (URL?) -> Void) {
        guard !RunMode.isHeadless else { print("   [open panel] \(panel.message ?? "")"); answer(nil); return }
        let reply = { (response: NSApplication.ModalResponse) in answer(response == .OK ? panel.url : nil) }
        if let window { panel.beginSheetModal(for: window, completionHandler: reply) } else { reply(panel.runModal()) }
    }

    private static func log(_ alert: NSAlert, answer: Bool) {
        print("   [alert] \(alert.messageText) \(alert.informativeText)"
              + (alert.buttons.count > 1 ? " — \(answer ? "accepted" : "declined") on a headless run" : ""))
    }
}
