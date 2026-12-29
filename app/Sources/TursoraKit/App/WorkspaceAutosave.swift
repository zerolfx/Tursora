import Foundation

extension Notification.Name {
    static let tursoraWorkspaceSaveRequested = Notification.Name("Tursora.workspaceSaveRequested")
}

/// Keeps the saved workspace in step with the windows that are open: read once
/// at launch, written shortly after something changed and again at quit.
final class WorkspaceAutosave {
    private enum Phase { case idle, running, terminating }

    private let store: WorkspaceSessionStore
    private let preferences: AppPreferences
    /// The windows as they are now.
    private let capture: () -> WorkspaceSessionState
    private var phase = Phase.idle
    /// Keep an unreadable/newer file intact until an explicit retry
    /// or toggling the preference starts a new saved workspace.
    private var canReplaceSaved = true
    private var lastObserved: WorkspaceSessionState?
    private var restores: Bool
    private var pendingSave: DispatchWorkItem?
    private var observers: [NotificationToken] = []

    init(store: WorkspaceSessionStore, preferences: AppPreferences, capture: @escaping () -> WorkspaceSessionState) {
        self.store = store
        self.preferences = preferences
        self.capture = capture
        restores = preferences.restoreWorkspaceOnLaunch
        observers = [
            preferences.notificationCenter.observe(.tursoraPreferencesChanged, object: preferences, queue: .main) { [weak self] _ in
                self?.preferencesChanged()
            },
            NotificationCenter.default.observe(.tursoraWorkspaceSaveRequested, object: store, queue: .main) { [weak self] _ in self?.retry() },
        ]
    }
    deinit { pendingSave?.cancel() }

    /// `open` restores the windows it is given. Later calls do nothing.
    func begin(opening open: (WorkspaceSessionState) -> Void) {
        guard phase == .idle else { return }
        open(savedWorkspace())
        phase = .running
        lastObserved = capture()
    }

    private func savedWorkspace() -> WorkspaceSessionState {
        guard preferences.restoreWorkspaceOnLaunch else {
            store.clear()
            return WorkspaceSessionState()
        }
        switch store.load() {
        case .loaded(let state): return state
        case .missing: break
        case .unsupported, .corrupt, .readError: canReplaceSaved = false
        }
        return WorkspaceSessionState()
    }

    func windowsChanged() {
        guard phase == .running, preferences.restoreWorkspaceOnLaunch, canReplaceSaved else { return }
        let state = capture()
        guard state != lastObserved else { return }
        lastObserved = state
        pendingSave?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: task)
    }

    @discardableResult
    func save(replacingUnreadable: Bool = false) -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        guard phase != .idle, preferences.restoreWorkspaceOnLaunch else { return false }
        if replacingUnreadable { canReplaceSaved = true }
        guard canReplaceSaved else { return false }
        let state = capture()
        lastObserved = state
        return store.save(state)
    }

    /// The last automatic save: closing the windows afterwards must not empty it.
    func prepareForTermination() {
        guard phase != .terminating else { return }
        if phase == .running { phase = .terminating }
        if preferences.restoreWorkspaceOnLaunch { save() }
        else { store.flush() } // Retry a previously failed clear on quit.
    }

    /// What Settings asks for after a save or a clear failed.
    private func retry() {
        guard phase != .idle else { return }
        if preferences.restoreWorkspaceOnLaunch { save(replacingUnreadable: true) } else { store.clear() }
    }

    private func preferencesChanged() {
        guard restores != preferences.restoreWorkspaceOnLaunch else { return }
        restores.toggle()
        retry()
    }
}
