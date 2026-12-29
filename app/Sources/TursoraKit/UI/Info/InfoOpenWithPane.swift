import AppKit
import UniformTypeIdentifiers

/// "Open with:" — the default app, the others, "Other…", and Change All.
final class InfoOpenWithPane: InfoPane {
    let applications = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Lists the applications again in whichever pane the window shows by then:
    /// a sheet can outlast this one.
    private let refresh: () -> Void

    init(url: URL, window: NSWindow?, refresh: @escaping () -> Void) {
        self.refresh = refresh
        super.init(key: "openWith", title: "Open with:", url: url, window: window)
    }

    override func makeContent() -> NSView {
        applications.controlSize = .small
        applications.font = Self.font
        applications.target = self
        applications.action = #selector(chooseListed(_:))
        listApplications()
        let hint = wrappingText("Use this application to open all documents like this one.")
        hint.textColor = .secondaryLabelColor
        let changeAll = NSButton.push("Change All…", target: self, action: #selector(changeAll(_:)))
        changeAll.controlSize = .small
        changeAll.font = Self.font
        let rows = NSStackView.column([applications, hint, changeAll], spacing: 6)
        rows.stretch([applications])
        return rows
    }

    func listApplications() {
        applications.removeAllItems()
        let (standard, others) = FileInfo.applications(toOpen: url)
        func add(_ app: URL, suffix: String = "") {
            applications.addItem(withTitle: FileManager.default.displayName(atPath: app.path) + suffix)
            applications.lastItem?.representedObject = app
            applications.lastItem?.image = .fileIcon(app, size: 16)
        }
        if let standard {
            add(standard, suffix: " (default)")
            applications.menu?.addItem(.separator())
        }
        for app in others { add(app) }
        if standard == nil, others.isEmpty {
            applications.addItem(withTitle: "No Applications")
            applications.lastItem?.isEnabled = false
        }
        applications.menu?.addItem(.separator())
        applications.addItem(withTitle: "Other…")
        applications.selectItem(at: 0)
    }

    private var selectedApplication: URL? { applications.choice() }

    @objc private func chooseListed(_ sender: Any?) {
        if let app = selectedApplication {
            setDefault(app, forAllOfType: false)
        } else if applications.titleOfSelectedItem == "Other…" {
            chooseOther()
        }
    }

    // The sheets keep the pane, so the answer reaches the item it was given for.

    private func chooseOther() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        panel.message = "Choose an application to open the document “\(url.lastPathComponent)”."
        Alerts.ask(panel, on: window) { app in
            if let app { self.setDefault(app, forAllOfType: false) } else { self.refresh() }
        }
    }

    @objc private func changeAll(_ sender: Any?) {
        guard let app = selectedApplication else { return }
        let appName = FileManager.default.displayName(atPath: app.path)
        let ext = url.pathExtension
        let alert = Alerts.make("Are you sure you want to change all your similar documents to open with the application “\(appName)”?",
                                ext.isEmpty ? "This change will apply to all documents of this kind."
                                            : "This change will apply to all documents with extension “.\(ext)”.",
                                buttons: ["Continue", "Cancel"])
        Alerts.ask(alert, on: window, headless: false) { accepted in
            if accepted { self.setDefault(app, forAllOfType: true) }
        }
    }

    /// Per-file (LaunchServices xattr) or for the whole content type.
    private func setDefault(_ app: URL, forAllOfType all: Bool) {
        let done: (Error?) -> Void = { error in
            DispatchQueue.main.async {
                if let error { self.report(error) }
                self.refresh()
            }
        }
        if all {
            let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? UTType(filenameExtension: url.pathExtension)
            guard let type else { done(nil); return }
            NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type, completion: done)
        } else {
            NSWorkspace.shared.setDefaultApplication(at: app, toOpenFileAt: url, completion: done)
        }
    }
}
