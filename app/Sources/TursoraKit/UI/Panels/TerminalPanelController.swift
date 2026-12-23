import AppKit
import SwiftTerm

/// One retained panel owns one interactive PTY. Directory synchronization uses
/// a shell-side line-editor channel, never synthetic terminal input.
final class TerminalPanelController: NSViewController, LocalProcessTerminalViewDelegate {
    /// Display state is explicit: navigation must not erase a process exit.
    enum State: Equatable {
        case ready, running, ended
        /// `reason` when there is no shell to start.
        case failedToStart(reason: String? = nil)
    }
    private(set) var state = State.ready
    private(set) var folders: TerminalFolderFollowing
    private(set) var terminalView: LocalProcessTerminalView?
    private let terminalContainer = NSView()
    private(set) lazy var header = PanelHeader(title: "Terminal", closeLabel: "Hide Terminal",
                                               target: self, action: #selector(closePanel(_:)))
    let restartButton = NSButton(title: "", target: nil, action: nil)
    private var localHostNames: Set<String>
    private let kernelHostName: () -> String?
    private let preferences: TerminalPreferences
    private var preferencesObserver: NotificationToken?
    private var isShutDown = false
    private var shutdownGeneration: UInt64 = 0
    private var activitySession: TerminalActivity.Session?
    private var stoppingProcess: LocalProcess?
    private var directorySync: TerminalDirectorySync?
    var onClose: (() -> Void)?
    /// A local folder the shell reported that neither the browser nor this
    /// panel asked for. The window navigates its active pane; the panel itself
    /// never reads or writes the filesystem for it.
    var onShellDirectoryChanged: ((URL) -> Void)?

    var isRunning: Bool { terminalView?.process.running == true }
    func activitySnapshot() -> TerminalActivitySnapshot {
        guard let process = terminalView?.process ?? stoppingProcess, process.shellPid > 0 else { return .idle }
        if activitySession == nil, process.running { activitySession = TerminalActivity.Session(process: process) }
        guard let activitySession else {
            // The library's running flag can become false on EOF before exit.
            // An uninspectable process therefore needs conservative confirmation.
            return TerminalActivitySnapshot(tasks: [], informationUnavailable: process.running || TerminalActivity.isAlive(process.shellPid))
        }
        return activitySession.snapshot()
    }

    init(initialDirectory: URL, localHostNames: Set<String> = TerminalFolderReport.localHostNames,
         preferences: TerminalPreferences = .shared,
         kernelHostName: @escaping () -> String? = { TerminalFolderReport.kernelHostName }) {
        folders = TerminalFolderFollowing(destination: initialDirectory)
        self.localHostNames = localHostNames
        self.kernelHostName = kernelHostName
        self.preferences = preferences
        super.init(nibName: nil, bundle: nil)
        preferencesObserver = preferences.notificationCenter.observe(.tursoraTerminalPreferencesChanged, object: preferences) { [weak self] _ in
            self?.applyAppearancePreferences()
            self?.applyDirectorySyncPreferences()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        directorySync?.invalidate()
        if let process = terminalView?.process { TerminalProcessLifecycle.stop(process, session: activitySession) }
    }

    override func loadView() {
        let root = AppearanceObservingView()
        root.onAppearanceChanged = { [weak self] in self?.applyAppearancePreferences() }
        view = root
        restartButton.bezelStyle = .inline
        restartButton.isBordered = false
        restartButton.controlSize = .small
        restartButton.target = self
        restartButton.action = #selector(restartHere(_:))
        header.closeButton.toolTip = "Hide Terminal; its shell and tasks keep running"
        header.insertArrangedSubview(restartButton, at: header.arrangedSubviews.count - 1)
        header.install(in: view, above: terminalContainer)
        updateHeader()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        startIfNeeded()
    }

    /// Hidden panels retain the same channel. A busy/editor-owned request stays
    /// pending in the shell until its next safe primary prompt.
    func followDirectory(_ url: URL) {
        guard TerminalFolderReport.localDirectory(url.absoluteString, localHostNames: localHostNames) != nil else { return }
        send(folders.browserMoved(to: url, followsBrowser: preferences.configuration.terminalFollowsBrowser))
        if isViewLoaded { updateHeader() }
    }

    /// The header explains both directions as they are now.
    private func applyDirectorySyncPreferences() {
        if !preferences.configuration.terminalFollowsBrowser { send(folders.stopFollowingBrowser()) }
        if isViewLoaded { updateHeader() }
    }

    private func send(_ request: TerminalFolderFollowing.Request?) {
        guard let directorySync else { return }
        switch request {
        case .go(let url): directorySync.request(url)
        case .stay(let url, let withdrawing):
            if withdrawing { directorySync.withdrawRequest() }
            // Its path can name another folder by now, which the channel
            // finds out, off the main thread.
            directorySync.request(url, unlessEnteredBy: terminalView?.process.shellPid)
        case .withdraw: directorySync.withdrawRequest()
        case nil: break
        }
    }

    /// Dolphin only mirrors its terminal while the panel is on screen; a hidden
    /// panel keeps its shell but stops steering the file views.
    private var isPanelVisible: Bool {
        isViewLoaded && view.window != nil && !view.isHiddenOrHasHiddenAncestor
    }

    func focus() {
        startIfNeeded()
        if let terminalView { view.window?.makeFirstResponder(terminalView) }
    }

    func shutdown(completion: (() -> Void)? = nil) {
        shutdownGeneration &+= 1
        isShutDown = true
        directorySync?.invalidate()
        directorySync = nil
        folders.reset()
        let process = terminalView?.process ?? stoppingProcess
        if let terminalView {
            terminalView.processDelegate = nil
            terminalView.removeFromSuperview()
        }
        terminalView = nil
        state = .ready
        guard let process else { completion?(); return }
        stoppingProcess = process
        TerminalProcessLifecycle.stop(process, session: activitySession) { [weak self] in
            if self?.stoppingProcess === process {
                self?.stoppingProcess = nil
                self?.activitySession = nil
            }
            completion?()
        }
    }

    private func startIfNeeded() {
        guard !isShutDown, terminalView == nil, !RunMode.isHeadless,
              AppPreferences.shared.experimentalTerminalEnabled, isViewLoaded, view.window != nil, !view.isHidden else { return }
        start(in: folders.destination)
    }

    private func start(in directory: URL) {
        guard !RunMode.isHeadless, AppPreferences.shared.experimentalTerminalEnabled else { return }
        var configuration: TerminalLaunchConfiguration
        do { configuration = try launchConfiguration(in: directory) }
        catch {
            state = .failedToStart(reason: error.localizedDescription + " Open Settings → Terminal to choose a shell.")
            updateHeader()
            return
        }
        let terminal = LocalProcessTerminalView(frame: terminalContainer.bounds)
        installTerminal(terminal, in: directory)
        do {
            if let sync = try TerminalDirectorySync.make(shell: configuration.shell, environment: ProcessInfo.processInfo.environment) {
                configuration = TerminalLaunchConfiguration.make(directory: directory, shell: configuration.shell,
                                                                 shellArguments: sync.shellArguments, environment: sync.environment)
                installDirectorySynchronization(sync, for: terminal)
            }
        } catch {
            folders.channelFailed(error)
        }
        terminal.startProcess(executable: configuration.executable, args: configuration.arguments,
                              environment: configuration.environment, currentDirectory: directory.path)
        activitySession = TerminalActivity.Session(process: terminal.process, expectedShell: configuration.shell)
        if !terminal.process.running { state = .failedToStart() }
        updateHeader()
        view.window?.makeFirstResponder(terminal)
    }

    /// Resolve again for each start; a stored executable may since have moved.
    func launchConfiguration(in directory: URL, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> TerminalLaunchConfiguration {
        let shell = try preferences.configuration.resolvedShell()
        return TerminalLaunchConfiguration.make(directory: directory, shell: shell, environment: environment)
    }

    private func applyAppearancePreferences() {
        guard let terminalView, isViewLoaded else { return }
        let value = preferences.configuration
        let font = value.font
        // SwiftTerm resets selection and cell geometry when assigning a font.
        // A shell-only edit must preserve both.
        if terminalView.font.fontName != font.fontName || terminalView.font.pointSize != font.pointSize {
            terminalView.font = font
        }
        let colors = value.colors(for: view.effectiveAppearance)
        terminalView.nativeBackgroundColor = colors.background
        terminalView.nativeForegroundColor = colors.foreground
        terminalView.caretColor = colors.foreground
        terminalView.needsDisplay = true
    }

    /// Attaching a terminal view is separate from launching its process, so a
    /// view and its delegate identity can be verified without a user shell.
    func installTerminal(_ terminal: LocalProcessTerminalView, in directory: URL) {
        guard !isShutDown, terminal !== terminalView else { return }
        _ = view
        directorySync?.invalidate()
        directorySync = nil
        folders.reset(launchedIn: directory)
        // The kernel name can follow the network, and the next shell reports
        // the current one.
        if let name = kernelHostName() { localHostNames.insert(name) }
        if let previous = terminalView {
            previous.processDelegate = nil
            TerminalProcessLifecycle.stop(previous.process, session: activitySession)
            previous.removeFromSuperview()
        }
        terminal.processDelegate = self
        terminalContainer.pinToEdges(terminal)
        terminalView = terminal
        activitySession = TerminalActivity.Session(process: terminal.process)
        applyAppearancePreferences()
        state = .running
        updateHeader()
    }

    /// Also used by controlled PTY tests. A callback belongs to this exact view
    /// and channel; shutdown/replacement invalidates all queued file activity.
    func installDirectorySynchronization(_ sync: TerminalDirectorySync, for terminal: LocalProcessTerminalView) {
        guard !isShutDown, terminal === terminalView else { sync.invalidate(); return }
        directorySync?.invalidate()
        directorySync = sync
        sync.onChange = { [weak self, weak terminal, weak sync] update in
            guard let self, let sync, self.directorySync === sync, terminal === self.terminalView,
                  !self.isShutDown, self.state == .running else { return }
            self.folders.channelUpdated(update)
            self.updateHeader()
        }
        send(folders.channelOpened(sync.kind, followsBrowser: preferences.configuration.terminalFollowsBrowser))
        updateHeader()
    }

    @objc private func restartHere(_ sender: Any?) {
        guard !isShutDown, TerminalTaskConfirmation.confirm(action: .restart, activities: [activitySnapshot()]) else { return }
        guard !RunMode.isHeadless else { return }
        restartSession { [weak self] destination in self?.start(in: destination) }
    }

    /// A later close/quit invalidates this request while process cleanup is
    /// pending. The launch callback also lets smoke tests verify that barrier
    /// without starting a user-configured shell.
    func restartSession(start: @escaping (URL) -> Void) {
        let destination = folders.destination
        let generation = shutdownGeneration &+ 1
        shutdown { [weak self] in
            guard let self, self.shutdownGeneration == generation else { return }
            self.isShutDown = false
            start(destination)
        }
    }

    @objc private func closePanel(_ sender: Any?) { onClose?() }

    private func updateHeader() {
        let detail = state.detail(folders, preferences.configuration)
        header.titleLabel.toolTip = detail
        header.titleLabel.setAccessibilityHelp(detail)
        if case .failedToStart(.some) = state { header.titleLabel.textColor = .systemRed } else { header.titleLabel.textColor = .secondaryLabelColor }
        restartButton.image = NSImage(systemSymbolName: state == .running ? "arrow.clockwise" : "play", accessibilityDescription: state.actionTitle)
        restartButton.setAccessibilityLabel(state.actionTitle)
        restartButton.setAccessibilityHelp(detail)
        restartButton.toolTip = "\(state.actionTitle). \(state.actionDetail(destination: folders.destination)) \(detail)"
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // Do not let terminal output trigger filesystem navigation.
        guard !isShutDown, source === terminalView, state == .running,
              let url = TerminalFolderReport.localDirectory(directory, localHostNames: localHostNames) else { return }
        let isNews = folders.shellReported(url)
        directorySync?.shellReported(url)
        updateHeader()
        if isNews, preferences.configuration.browserFollowsShell, isPanelVisible { onShellDirectoryChanged?(url) }
    }
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard !isShutDown, source === terminalView else { return }
        directorySync?.invalidate()
        directorySync = nil
        folders.channelClosed()
        state = .ended
        updateHeader()
    }
}

extension TerminalPanelController.State {
    var actionTitle: String { self == .running ? "Restart Terminal" : "Start Terminal" }

    func actionDetail(destination: URL) -> String {
        (self == .running ? "Ends this shell and its tasks, then starts in" : "Starts a shell in") + " \(destination.path)."
    }

    func detail(_ folders: TerminalFolderFollowing, _ preferences: TerminalPreferences.Configuration) -> String {
        switch self {
        case .ready: return "Ready to start."
        case .running: return folders.status(preferences)
        case .ended: return "Session ended. Output is kept below."
        case .failedToStart(let reason): return reason ?? "Could not start the terminal."
        }
    }
}
