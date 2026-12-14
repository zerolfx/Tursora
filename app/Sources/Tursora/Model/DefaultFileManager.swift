import AppKit
import UniformTypeIdentifiers

/// Whether Tursora is the application macOS opens a folder with.
///
/// macOS has no user-facing "default file manager" setting the way it has one
/// for the browser or mail. What it has is the handler for the `public.folder`
/// content type, which is what a double-clicked folder, an "open the enclosing
/// folder" action and `open <dir>` all go through. Other file managers have
/// long set it by writing `NSFileViewer` and a `LSHandlers` entry into
/// LaunchServices' own preferences; Tursora asks the system instead, through
/// `NSWorkspace.setDefaultApplication(at:toOpen:)`, so the user sees macOS's
/// own confirmation and nothing is written behind their back (D86).
///
/// On macOS 26 that call refuses `public.folder` outright — measured on 26.7.2
/// with Finder itself as the target, so it is not about Tursora's bundle — and
/// the refusal is recognised and explained rather than passed through (D114).
///
/// Nothing here caches: the answer is whatever LaunchServices says right now,
/// because the user can change it in another application at any time.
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
    /// `paramErr` (-50) underneath. Measured on macOS 26.7.2 with Finder as the
    /// target, so no change to how Tursora is built or installed avoids it
    /// (issue #38: an installed copy in /Applications got exactly this).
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
                return "This version of macOS does not let any application change which application "
                    + "opens folders — it refuses even Finder — so Tursora cannot take over that role. "
                    + DefaultFileManager.refusalWorkaround
            }
        }
    }

    /// The settings line and its button, given everything that decides them.
    /// Pure, so every combination is checked without touching LaunchServices.
    struct SettingsLine: Equatable {
        var status: String
        var buttonEnabled: Bool
        var buttonTitle: String
    }

    static func settingsLine(isCurrent: Bool, currentName: String?, problem: LocationProblem?,
                             refused: Bool, isClaiming: Bool) -> SettingsLine {
        if isCurrent {
            return SettingsLine(status: statusText(isCurrent: true, currentName: currentName),
                                buttonEnabled: false, buttonTitle: "Tursora Is the Default")
        }
        let title = "Set Tursora as Default"
        // Say why the button cannot work before it is pressed.
        if let problem {
            return SettingsLine(status: problem.explanation, buttonEnabled: false, buttonTitle: title)
        }
        let status = statusText(isCurrent: false, currentName: currentName)
        // Once macOS has refused, every later request is refused the same way:
        // the button stays off and the line keeps saying why.
        if refused {
            return SettingsLine(status: status + " macOS does not let Tursora change that. " + refusalWorkaround,
                                buttonEnabled: false, buttonTitle: title)
        }
        // Never re-enable while the system's confirmation is still up: any
        // unrelated refresh would otherwise arm a second concurrent request.
        return SettingsLine(status: status, buttonEnabled: !isClaiming, buttonTitle: title)
    }

    /// What the settings line says, given the current state. Pure, so the
    /// wording is checked without touching LaunchServices.
    static func statusText(isCurrent: Bool, currentName: String?) -> String {
        if isCurrent { return "Tursora opens folders." }
        guard let currentName, !currentName.isEmpty else {
            return "Folders open in another application."
        }
        return "Folders open in \(currentName)."
    }
}
