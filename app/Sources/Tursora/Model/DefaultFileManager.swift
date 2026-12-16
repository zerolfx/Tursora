import AppKit
import UniformTypeIdentifiers

/// Whether Tursora is the default file manager.
///
/// macOS has no user-facing "default file manager" setting the way it has one
/// for the browser or mail. It has two separate roles a file manager can hold:
///
/// - **The folder role:** the handler for `public.folder`, which `open <dir>`
///   and any application opening a folder URL go through. Tursora asks for it
///   through `NSWorkspace.setDefaultApplication(at:toOpen:)`, so the user sees
///   macOS's own confirmation (D86). macOS 26 and later refuse that request
///   for every application, Finder included, and ignore a hand-written
///   `LSHandlers` entry for the type, so the role stays with Finder (D114, D115).
/// - **The file viewer:** `NSFileViewer` in the user's global defaults, which
///   AppKit reads in every application when it shows a file — Show in Finder,
///   Reveal in Finder, `open -R`. The named application receives the item as
///   an ordinary open request. Still honoured where the folder role is refused,
///   so it is what "Set Tursora as Default" can still claim there (D115).
///
/// Double-clicking a folder in Finder's own window consults neither.
///
/// Nothing here caches: the answer is whatever the system says right now,
/// because the user can change either role in another application at any time.
enum DefaultFileManager {

    /// The type a folder is opened as.
    static let folderType = UTType.folder

    /// The application macOS currently opens a folder with, if any.
    static func currentHandlerURL(workspace: NSWorkspace = .shared) -> URL? {
        workspace.urlForApplication(toOpen: folderType)
    }

    /// The name shown to the user for whatever currently holds the role, so a
    /// settings line can say what it would be replacing.
    static func currentHandlerName(workspace: NSWorkspace = .shared) -> String? {
        currentHandlerURL(workspace: workspace).map {
            FileManager.default.displayName(atPath: $0.path)
        }
    }

    /// Whether the running application is that handler.
    ///
    /// Compared by bundle identifier rather than by URL: the same application
    /// has a different path when it is run from a build folder, from a disk
    /// image or from /Applications, and a path comparison would then report
    /// "not the default" for an application that is.
    static func isCurrent(workspace: NSWorkspace = .shared,
                          bundle: Bundle = .main) -> Bool {
        guard let identifier = bundle.bundleIdentifier,
              let handler = currentHandlerURL(workspace: workspace),
              let handlerBundle = Bundle(url: handler),
              let handlerIdentifier = handlerBundle.bundleIdentifier else { return false }
        return handlerIdentifier == identifier
    }

    /// Why LaunchServices will refuse to register this bundle as the handler,
    /// or nil when nothing is in the way.
    ///
    /// Worth reporting *before* the request, because the system's own error for
    /// all of these is `NSCocoaErrorDomain` 256, "The file couldn't be opened."
    /// — measured — which tells the user nothing they can act on.
    enum LocationProblem: Equatable {
        /// No bundle identifier: the bare executable, not an application.
        case notAnApplication
        /// A temporary location. App Translocation puts a quarantined copy —
        /// which is what an ad-hoc-signed app opened from a downloaded disk
        /// image is — under a private temporary path it cannot be registered
        /// from.
        case temporary
        /// Opened straight from a disk image, which is mounted read-only.
        case readOnlyVolume

        var explanation: String {
            switch self {
            case .notAnApplication:
                return "Tursora has to be running from an application bundle to become the default."
            case .temporary:
                return "Move Tursora to your Applications folder and open it from there. "
                    + "macOS will not let an application running from a temporary location become "
                    + "the default, and a copy opened straight from a downloaded disk image runs "
                    + "from one."
            case .readOnlyVolume:
                return "Copy Tursora to your Applications folder and open it from there. "
                    + "An application running from a disk image cannot become the default."
            }
        }
    }

    static func locationProblem(bundle: Bundle = .main) -> LocationProblem? {
        guard bundle.bundleIdentifier != nil else { return .notAnApplication }
        let url = bundle.bundleURL
        if (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true {
            return .readOnlyVolume
        }
        let path = url.resolvingSymlinksInPath().path
        // App Translocation mounts live under the private temporary tree too,
        // so one test covers both; the marker is checked first for clarity.
        if path.contains("/AppTranslocation/") { return .temporary }
        if path.hasPrefix("/private/var/folders/") || path.hasPrefix(NSTemporaryDirectory()) {
            return .temporary
        }
        return nil
    }

    /// Asks macOS to make this application the handler for folders. The system
    /// puts its own confirmation in front of the user, so this returns without
    /// having changed anything if they decline — the completion reports what
    /// the system decided, not what was requested.
    static func makeCurrent(workspace: NSWorkspace = .shared,
                            bundle: Bundle = .main,
                            completion: @escaping (Result<Void, Error>) -> Void) {
        if let problem = locationProblem(bundle: bundle) {
            completion(.failure(Failure.unusableLocation(problem))); return
        }
        guard let url = bundle.bundleURL as URL?, bundle.bundleIdentifier != nil else {
            completion(.failure(Failure.notAnApplication)); return
        }
        workspace.setDefaultApplication(at: url, toOpen: folderType) { error in
            DispatchQueue.main.async {
                if let error { completion(.failure(failure(from: error))) } else { completion(.success(())) }
            }
        }
    }

    /// Whether `error` is macOS refusing the folder role itself, rather than
    /// refusing this particular bundle.
    ///
    /// The system wraps it as `NSCocoaErrorDomain` 256, "The file couldn't be
    /// opened." — the same message a translocated bundle gets — with
    /// `paramErr` (-50) underneath. Measured on macOS 26.7.2 and 27.2.1 with
    /// Finder, Tursora and a stub bundle as the target, so no change to how
    /// Tursora is built or installed avoids it (issue #38: an installed copy
    /// in /Applications got exactly this).
    static func isSystemRefusal(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSCocoaErrorDomain, error.code == NSFileReadUnknownError,
              let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return underlying.domain == NSOSStatusErrorDomain && underlying.code == Int(paramErr)
    }

    /// The error the caller sees: a recognised refusal becomes one the user can
    /// read; anything else passes through untouched, so an unexpected failure
    /// still shows the system's own words.
    static func failure(from error: Error) -> Error {
        isSystemRefusal(error) ? Failure.refusedBySystem : error
    }

    /// Asks macOS to give folders back to Finder. Only reachable on a system
    /// that let Tursora take the role in the first place.
    static func handBackFolderRole(workspace: NSWorkspace = .shared,
                                   completion: @escaping (Result<Void, Error>) -> Void) {
        guard let finder = workspace.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
            completion(.success(())); return
        }
        workspace.setDefaultApplication(at: finder, toOpen: folderType) { error in
            DispatchQueue.main.async {
                if let error { completion(.failure(failure(from: error))) } else { completion(.success(())) }
            }
        }
    }

    // MARK: - The file viewer (`NSFileViewer`)

    /// Where the file viewer is kept: one key in the user's global defaults,
    /// the domain `defaults -g` reads and every application's AppKit consults.
    /// A seam, so the suite never changes which application shows this
    /// machine's files.
    struct FileViewerSetting {
        var read: () -> String?
        /// nil removes the key. Returns whether the change was saved.
        var write: (String?) -> Bool

        static let key = "NSFileViewer"

        /// Written through CFPreferences in the any-application domain:
        /// `UserDefaults.standard` would write Tursora's own domain, which no
        /// other application reads.
        static let system = FileViewerSetting(
            read: {
                CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication,
                                       kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
            },
            write: { value in
                CFPreferencesSetValue(key as CFString, value as CFString?, kCFPreferencesAnyApplication,
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                return CFPreferencesSynchronize(kCFPreferencesAnyApplication,
                                                kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            })

        /// Kept in memory only: for a headless run, and for the suite.
        static func inMemory(_ initial: String? = nil) -> FileViewerSetting {
            final class Box { var value: String? }
            let box = Box()
            box.value = initial
            return FileViewerSetting(read: { box.value }, write: { box.value = $0; return true })
        }
    }

    /// Whether `identifier` is the file viewer. Bundle identifiers are
    /// case-insensitive to LaunchServices, so the comparison is too.
    static func isFileViewer(_ identifier: String?, setting: FileViewerSetting) -> Bool {
        guard let identifier, let current = setting.read() else { return false }
        return current.caseInsensitiveCompare(identifier) == .orderedSame
    }

    /// Makes `identifier` the file viewer. Returns whether it now is: the
    /// answer is read back rather than taken from the write.
    @discardableResult
    static func makeFileViewer(_ identifier: String, setting: FileViewerSetting) -> Bool {
        _ = setting.write(identifier)
        return isFileViewer(identifier, setting: setting)
    }

    /// Gives showing files back to Finder by removing the key — but only when
    /// it names `identifier`: another file manager the user chose since is
    /// theirs to keep. Returns whether `identifier` no longer holds the role.
    @discardableResult
    static func handBackFileViewer(_ identifier: String, setting: FileViewerSetting) -> Bool {
        if isFileViewer(identifier, setting: setting) { _ = setting.write(nil) }
        return !isFileViewer(identifier, setting: setting)
    }

    // MARK: - Wording

    /// Why the folder role cannot be had. Measured, not inferred: the request
    /// is refused with Finder itself as the target.
    static let refusalExplanation = "This version of macOS does not let any application change which "
        + "application opens folders. It refuses even Finder."

    /// What the file viewer gives instead, and what it does not.
    static let fileViewerOffer = "Tursora can still be where other applications show you a file: "
        + "Show in Finder, Reveal in Finder and “open -R” will open Tursora with the item selected. "
        + "Folders opened any other way keep opening in Finder."

    /// The one-line state of the file viewer, for the settings line.
    static let fileViewerSentence = "Show in Finder in other applications opens Tursora."

    /// What is left to the user when macOS will not hand over the role. Both
    /// routes reach `application(_:open:)`; the reporter of #38 confirmed the
    /// Terminal one (`open -b`) on the same system that refused.
    static let refusalWorkaround = "To open a folder in Tursora, drop it on Tursora's Dock icon, "
        + "or run “open -a Tursora” followed by the folder in Terminal."

    enum Failure: LocalizedError {
        case notAnApplication
        case unusableLocation(LocationProblem)
        /// macOS refused to change the application that opens folders.
        case refusedBySystem

        var errorDescription: String? {
            switch self {
            case .notAnApplication:
                return LocationProblem.notAnApplication.explanation
            case .unusableLocation(let problem):
                return problem.explanation
            case .refusedBySystem:
                return DefaultFileManager.refusalExplanation + " " + DefaultFileManager.refusalWorkaround
            }
        }
    }

    /// The settings line and its buttons, given everything that decides them.
    /// Pure, so every combination is checked without touching the system.
    struct SettingsLine: Equatable {
        var status: String
        var buttonEnabled: Bool
        var buttonTitle: String
        /// "Use Finder Again": shown while Tursora holds either role.
        var handBackVisible: Bool
    }

    static func settingsLine(holdsFolderRole: Bool, isFileViewer: Bool, currentName: String?,
                             problem: LocationProblem?, refused: Bool, isClaiming: Bool) -> SettingsLine {
        let handBack = holdsFolderRole || isFileViewer
        if holdsFolderRole && isFileViewer {
            return SettingsLine(status: "Tursora opens folders and shows files for other applications.",
                                buttonEnabled: false, buttonTitle: "Tursora Is the Default",
                                handBackVisible: true)
        }
        // After a refusal, pressing again cannot change the folder role; what
        // it still offers is the file viewer, and the title says so.
        let title = refused && !holdsFolderRole ? "Use Tursora for Show in Finder" : "Set Tursora as Default"
        // Say why the button cannot work before it is pressed.
        if let problem, !holdsFolderRole {
            return SettingsLine(status: problem.explanation, buttonEnabled: false, buttonTitle: title,
                                handBackVisible: handBack)
        }
        var status = statusText(isCurrent: holdsFolderRole, currentName: currentName)
        if refused && !holdsFolderRole { status += " macOS does not let any application change that." }
        if isFileViewer {
            status += " " + fileViewerSentence
        } else if refused && !holdsFolderRole {
            status += " " + refusalWorkaround
        }
        // Nothing is left to claim once macOS has refused the folder role and
        // Tursora already shows files. Never re-enable while a request is
        // outstanding either: any unrelated refresh would otherwise arm a
        // second concurrent one.
        let nothingLeft = refused && isFileViewer
        return SettingsLine(status: status, buttonEnabled: !isClaiming && !nothingLeft,
                            buttonTitle: title, handBackVisible: handBack)
    }

    /// What the settings line says about the folder role. Pure, so the
    /// wording is checked without touching LaunchServices.
    static func statusText(isCurrent: Bool, currentName: String?) -> String {
        if isCurrent { return "Tursora opens folders." }
        guard let currentName, !currentName.isEmpty else {
            return "Folders open in another application."
        }
        return "Folders open in \(currentName)."
    }
}
