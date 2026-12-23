import Foundation

extension Notification.Name {
    static let tursoraPreferencesChanged = Notification.Name("Tursora.preferencesChanged")
}

/// Application settings are separate from per-pane view and navigation state.
final class AppPreferences {
    static let shared = AppPreferences()

    /// An on/off setting by its defaults key. Every one of them starts on.
    private enum Flag: String {
        case showFileExtensions, restoreWorkspaceOnLaunch, experimentalTerminalEnabled, experimentalZIPBrowsingEnabled
    }

    private let defaults: UserDefaults
    let notificationCenter: NotificationCenter

    init(defaults: UserDefaults = AppDefaults.shared, notificationCenter: NotificationCenter = .default) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
    }

    var showFileExtensions: Bool {
        get { self[.showFileExtensions] }
        set { self[.showFileExtensions] = newValue }
    }
    var restoreWorkspaceOnLaunch: Bool {
        get { self[.restoreWorkspaceOnLaunch] }
        set { self[.restoreWorkspaceOnLaunch] = newValue }
    }
    var experimentalTerminalEnabled: Bool {
        get { self[.experimentalTerminalEnabled] }
        set { self[.experimentalTerminalEnabled] = newValue }
    }
    var experimentalZIPBrowsingEnabled: Bool {
        get { self[.experimentalZIPBrowsingEnabled] }
        set { self[.experimentalZIPBrowsingEnabled] = newValue }
    }

    private subscript(flag: Flag) -> Bool {
        get { defaults.object(forKey: flag.rawValue) == nil || defaults.bool(forKey: flag.rawValue) }
        set {
            let changes = self[flag] != newValue
            // Record explicit choices even when they match today's default.
            // Future default changes must not overwrite that intent.
            if changes || defaults.object(forKey: flag.rawValue) == nil { defaults.set(newValue, forKey: flag.rawValue) }
            if changes { notificationCenter.post(name: .tursoraPreferencesChanged, object: self) }
        }
    }
}
