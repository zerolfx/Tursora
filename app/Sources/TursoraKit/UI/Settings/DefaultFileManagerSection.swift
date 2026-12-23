import AppKit

/// "Opening folders" in Settings ▸ General: which application opens them now,
/// and the ways to change that.
///
/// macOS has no "default file manager" setting; what it has is the folder
/// role and the file viewer (`DefaultFileManager`). The button asks the
/// system for the folder role, which puts its own confirmation in front of
/// the user (D86); where macOS refuses it, Tursora asks for the file
/// viewer itself (D115).
final class DefaultFileManagerSection: NSStackView {
    let status = NSTextField.detail("")
    private(set) lazy var claimButton = NSButton.push("Set Tursora as Default", target: self, action: #selector(claim(_:)))
    /// Gives both roles back to Finder. Shown only while Tursora holds one.
    private(set) lazy var handBackButton = NSButton.push("Use Finder Again", target: self, action: #selector(handBack(_:)))
    private(set) lazy var buttons = NSStackView.row([claimButton, handBackButton])
    /// Where its alerts go. The section's own window is nil while another page is selected.
    weak var alertWindow: NSWindow?

    /// True while macOS's own confirmation for the folder role is up.
    private(set) var isClaimingFolderRole = false
    /// Set once macOS has refused the folder role (D114). Every later request
    /// would be refused the same way, so pressing again only offers the file
    /// viewer. Not persisted: nothing about the role is remembered across
    /// launches (D86), and a system update may lift the refusal.
    private(set) var folderRoleRefused = false

    /// Where the running bundle's location is judged. A seam for the smoke
    /// test, whose bare executable always has a location problem and would
    /// otherwise hide every other state of the line.
    var folderRoleLocationProblem: () -> DefaultFileManager.LocationProblem? = {
        DefaultFileManager.locationProblem()
    }
    /// Whether Tursora holds the folder role. A seam for the same reason.
    var holdsFolderRole: () -> Bool = { DefaultFileManager.isCurrent() }
    /// Where `NSFileViewer` is read and written. A headless run never touches
    /// the real one: it would change which application shows files for every
    /// other application on the machine.
    var fileViewerSetting: DefaultFileManager.FileViewerSetting =
        RunMode.isHeadless ? .inMemory() : .system
    /// The identifier written to `NSFileViewer`. The bare executable has none.
    var fileViewerIdentifier: () -> String? = { Bundle.main.bundleIdentifier }
    /// Tursora's own confirmation before it becomes the file viewer: unlike
    /// the folder role, macOS does not ask. A headless run prints the question
    /// and declines (AGENTS rule 2); the suite answers through this seam.
    lazy var confirmFileViewer: (@escaping (Bool) -> Void) -> Void = { [weak self] answer in
        Alerts.ask(Alerts.make("macOS keeps opening folders in Finder.",
                               DefaultFileManager.refusalExplanation + " " + DefaultFileManager.fileViewerOffer,
                               buttons: ["Use Tursora for Show in Finder", "Cancel"]),
                   on: self?.alertWindow, headless: false, answer: answer)
    }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 9
        setViews([status, buttons], in: .top)
        stretch([status])
        // A stack view hugs loosely by default, so in the page's column these
        // would soak up the window's spare height and float the buttons far
        // below the line they belong to.
        for stack in [self, buttons] { stack.setHuggingPriority(.required, for: .vertical) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var isFileViewer: Bool { DefaultFileManager.isFileViewer(fileViewerIdentifier(), setting: fileViewerSetting) }

    /// Reads the system rather than remembering: the user can change either
    /// role in another application, and a remembered answer would go stale
    /// without anything telling us.
    func sync() {
        let holds = holdsFolderRole()
        // LaunchServices refuses an application in a temporary or read-only
        // location, and its own error is "The file couldn't be opened." — which
        // sent the owner looking for a bug in Tursora rather than moving the
        // app — so the location is diagnosed before the button is pressed.
        let line = DefaultFileManager.settingsLine(
            holdsFolderRole: holds,
            isFileViewer: isFileViewer,
            currentName: holds ? nil : DefaultFileManager.currentHandlerName(),
            problem: holds ? nil : folderRoleLocationProblem(),
            refused: folderRoleRefused,
            isClaiming: isClaimingFolderRole)
        status.stringValue = line.status
        claimButton.isEnabled = line.buttonEnabled
        claimButton.title = line.buttonTitle
        handBackButton.isHidden = !line.handBackVisible
    }

    @objc func claim(_ sender: Any?) {
        guard !isClaimingFolderRole else { return }
        // macOS refuses the same way every time; asking again would only
        // repeat the refusal. What can still be had is the file viewer.
        if folderRoleRefused {
            offerFileViewer()
            return
        }
        isClaimingFolderRole = true
        claimButton.isEnabled = false
        DefaultFileManager.makeCurrent { [weak self] result in
            self?.finishClaimingFolderRole(result)
        }
    }

    /// Separate from the request so the smoke test can hand it a refusal
    /// without asking LaunchServices for anything.
    func finishClaimingFolderRole(_ result: Result<Void, Error>) {
        isClaimingFolderRole = false
        switch result {
        case .success:
            // The completion says the request was handled, not that the user
            // agreed: only a role actually held brings the file viewer with it.
            if holdsFolderRole() { claimFileViewer() }
        case .failure(let error):
            if case .refusedBySystem? = error as? DefaultFileManager.Failure {
                folderRoleRefused = true
                offerFileViewer()
                return
            }
            showFailure(error.localizedDescription)
        }
        // Either way the truth comes from the system, not from the result: the
        // user may have declined the system's confirmation.
        sync()
    }

    /// After a refusal: explain it, and offer the role macOS still honours.
    /// If Tursora already shows files there is nothing to offer, only to say.
    private func offerFileViewer() {
        sync()
        guard !isFileViewer else {
            showFailure(DefaultFileManager.refusalExplanation + " " + DefaultFileManager.fileViewerSentence + " "
                            + DefaultFileManager.refusalWorkaround,
                        title: "macOS keeps opening folders in Finder.")
            return
        }
        confirmFileViewer { [weak self] accepted in
            guard let self else { return }
            if accepted { self.claimFileViewer() }
            self.sync()
        }
    }

    private func claimFileViewer() {
        guard let identifier = fileViewerIdentifier() else { return }
        if !DefaultFileManager.makeFileViewer(identifier, setting: fileViewerSetting) {
            showFailure("The setting could not be saved.")
        }
    }

    /// Gives showing files back to Finder, and the folder role too where
    /// Tursora holds it — the only place that can be undone from inside the
    /// application, since macOS 26 asks no one before refusing it.
    @objc func handBack(_ sender: Any?) {
        if let identifier = fileViewerIdentifier(),
           !DefaultFileManager.handBackFileViewer(identifier, setting: fileViewerSetting) {
            showFailure("The setting could not be saved.")
        }
        if holdsFolderRole() {
            DefaultFileManager.handBackFolderRole { [weak self] result in
                if case .failure(let error) = result { self?.showFailure(error.localizedDescription) }
                self?.sync()
            }
        }
        sync()
    }

    private func showFailure(_ text: String, title: String = "Tursora could not become the default.") {
        Alerts.show(Alerts.make(title, text), on: alertWindow)
    }
}
