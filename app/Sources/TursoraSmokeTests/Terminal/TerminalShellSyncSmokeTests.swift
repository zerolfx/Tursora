import AppKit
import Darwin
import SwiftTerm
@testable import TursoraKit

/// Both directions of terminal ↔ browser folder sync, for every integrated
/// shell. Real zsh, bash and (when installed) fish sessions run in an owned
/// HOME with their own startup files; the user's shell configuration and
/// preferences are never read or written.
enum TerminalShellSyncSmokeTests: SmokeSuite {
    static let checkPrefix = "terminal shell sync: "
    static let fishPath = "/opt/homebrew/bin/fish"

    static func run(completion: @escaping () -> Void) {
        Task { @MainActor in
            do {
                print("== terminal shell sync ==")
                try pureChecks()
                try preferenceChecks()
                try await panelChecks()
                try await newerReportChecks()
                try await panelRequestChecks()
                try await panelPreferenceChecks()
                try await windowChecks()
                try await zshSession()
                try await typedFolderSession(label: "zsh", shell: "/bin/zsh", startupFile: ".zshrc",
                                             startup: "PROMPT='ZCD> '\nbindkey -e\n")
                try await bashSession()
                try await typedFolderSession(label: "bash", shell: "/bin/bash", startupFile: ".bash_profile",
                                             startup: "PS1='BCD> '\n")
                // A startup file may make an unset variable an error.
                try await typedFolderSession(label: "zsh with no_unset", shell: "/bin/zsh", startupFile: ".zshrc",
                                             startup: "PROMPT='ZCD> '\nbindkey -e\nsetopt no_unset\n")
                try await typedFolderSession(label: "bash with set -u", shell: "/bin/bash", startupFile: ".bash_profile",
                                             startup: "PS1='BCD> '\nset -u\n")
                try await fishSession()
                if TerminalPreferences.isExecutableFile(fishPath) {
                    try await typedFolderSession(label: "fish", shell: fishPath, startupFile: ".config/fish/config.fish",
                                                 startup: "set -g fish_greeting ''\nfunction fish_prompt\n    printf 'FCD> '\nend\n")
                }
                completion()
            } catch {
                // `require` already embeds the prefix into a SmokeFailure.
                print("FAIL \(error is SmokeFailure ? "" : checkPrefix)\(error)")
                exit(1)
            }
        }
    }

    // MARK: - Pure helpers

    private static func pureChecks() throws {
        let kinds = ["/bin/zsh": TerminalShellIntegration.Kind.zsh, "/usr/local/bin/zsh": .zsh,
                     "/bin/bash": .bash, "/opt/homebrew/bin/bash": .bash, fishPath: .fish]
        try require("each integrated shell is recognised by executable name",
                    kinds.allSatisfy { TerminalShellIntegration.kind(forShell: $0.key) == $0.value })
        try require("uninstrumented shells stay plain interactive sessions",
                    ["/bin/sh", "/bin/ksh", "/bin/tcsh", "/tmp/zsh-copy", ""].allSatisfy { TerminalShellIntegration.kind(forShell: $0) == nil })
        try require("only zsh can act on a request at an idle prompt",
                    TerminalShellIntegration.Kind.zsh.appliesRequestsWhileIdle
                    && !TerminalShellIntegration.Kind.bash.appliesRequestsWhileIdle
                    && !TerminalShellIntegration.Kind.fish.appliesRequestsWhileIdle)

        // Foundation's file-URL standardization drops a leading /private, which
        // would rename the folder the shell actually reported.
        let hosts: Set<String> = ["fixture-mac.local"]
        try require("a reported path under /private keeps the shell's own spelling",
                    TerminalPanelPresentation.localDirectory("file:///private/tmp/Shell%20Folder", localHostNames: hosts)?.path
                        == "/private/tmp/Shell Folder")
        try require("dot segments in a reported path are still resolved",
                    TerminalPanelPresentation.localDirectory("file:///tmp/one/../two", localHostNames: hosts)?.path == "/tmp/two")
        try require("the same folder under both spellings is one folder",
                    TerminalPanelPresentation.isSameDirectory(URL(fileURLWithPath: "/private/tmp", isDirectory: true),
                                                              URL(fileURLWithPath: "/tmp", isDirectory: true)))

        // The shells put gethostname() into their OSC 7 URLs; ProcessInfo's
        // reverse-DNS name can differ from it (an ISP's name for the uplink),
        // and the kernel name must stay accepted regardless.
        try require("the machine's own kernel hostname is always accepted as local",
                    TerminalPanelPresentation.kernelHostName.map { TerminalPanelPresentation.localHostNames.contains($0) } == true)
        if let kernelName = TerminalPanelPresentation.kernelHostName {
            try require("a report from the kernel hostname resolves to a local folder",
                        TerminalPanelPresentation.localDirectory("file://\(kernelName)/tmp",
                                                                 localHostNames: TerminalPanelPresentation.localHostNames)?.path == "/tmp")
        }

        let directory = URL(fileURLWithPath: "/tmp/quoted ' folder; $HOME", isDirectory: true)
        let configuration = TerminalLaunchConfiguration.make(directory: directory, shell: "/bin/bash",
                                                            shellArguments: ["-i", "--rcfile", "/tmp/rc file"],
                                                            environment: ["PATH": "/usr/bin:/bin"])
        try require("integration arguments stay separate argv values after the shell",
                    Array(configuration.arguments.suffix(3)) == ["-i", "--rcfile", "/tmp/rc file"]
                    && configuration.arguments[3] == directory.path && configuration.arguments[4] == "/bin/bash"
                    && !configuration.arguments[1].contains("--rcfile"))
        try require("the wrapper still refuses a failed directory change",
                    configuration.arguments[1].contains("cd -- \"$1\" || exit 1"))
        // bash stops looking for long options at the first short one, so an
        // integration file passed after -i would be parsed as short options.
        let bashSync = try TerminalDirectorySync.make(shell: "/bin/bash", environment: [:])
        defer { bashSync?.invalidate() }
        try require("bash receives its integration file before any short option",
                    bashSync?.shellArguments.first == "--rcfile" && bashSync?.shellArguments.last == "-i"
                    && bashSync?.shellArguments.count == 3
                    && bashSync?.environment.keys.contains("ZDOTDIR") == false)
        let fishSync = try TerminalDirectorySync.make(shell: fishPath, environment: [:])
        defer { fishSync?.invalidate() }
        try require("fish stays an interactive login shell",
                    fishSync?.shellArguments.first == "--init-command" && fishSync?.shellArguments.last == "-il")

        let token = "abc123"
        let root = URL(fileURLWithPath: "/tmp/' quoted", isDirectory: true)
        let zsh = TerminalDirectorySync.integrationScript(directory: root, token: token)
        try require("zsh reports its folder from the precmd hook",
                    zsh.contains("_ts_\(token)_osc7") && zsh.contains("]7;file://") && zsh.contains("precmd_functions+=(_ts_\(token)_prompt)"))
        try require("zsh percent-encodes reported bytes rather than characters",
                    zsh.contains("no_multibyte") && zsh.contains("printf -v hex '%%%02X'"))

        let bash = TerminalShellIntegration.bashRunCommands(directory: root, token: token)
        try require("bash reads the user's own startup files first, in login order",
                    bash.contains("/etc/profile") && bash.contains("\"$HOME/.bash_profile\" \"$HOME/.bash_login\" \"$HOME/.profile\" \"$HOME/.bashrc\""))
        try require("bash keeps an existing PROMPT_COMMAND and adds the hook",
                    bash.contains("PROMPT_COMMAND=\"$PROMPT_COMMAND\"") && bash.contains("_ts_\(token)_prompt"))
        try require("bash reads the request as NUL-delimited data, never as commands",
                    bash.contains("read -r -d '' number") && bash.contains("builtin cd -- \"$target\"")
                    && !bash.contains("eval") && !bash.contains("$(") )
        try require("bash preserves the exit status the prompt shows",
                    bash.contains("local _ts_\(token)_status=$?") && bash.contains("return $_ts_\(token)_status"))

        let fish = TerminalShellIntegration.fishInitCommand(directory: root, token: token)
        try require("fish reports on every PWD change and again at each prompt",
                    fish.contains("_ts_\(token)_osc7 --on-variable PWD")
                    && fish.contains("function _ts_\(token)_prompt --on-event fish_prompt")
                    && fish.contains("    _ts_\(token)_osc7\nend"))
        try require("fish keeps path separators unescaped in the reported file URL",
                    fish.contains("string escape --style=url") && fish.contains("'%2[Ff]'"))
        try require("fish reads the request as data and never evaluates it",
                    fish.contains("read --null --local target") && fish.contains("builtin cd \"$target\"") && !fish.contains("eval"))
        for (name, script) in [("zsh", zsh), ("bash", bash), ("fish", fish)] {
            try require("\(name) quotes only its own channel path and claims no signals",
                        script.contains("'/tmp/'\\''" + " quoted'") && !script.contains("kill ") && !script.contains("trap "))
        }
    }

    private static func preferenceChecks() throws {
        let suite = "Tursora.TerminalShellSyncSmoke." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw SmokeFailure("\(checkPrefix)isolated defaults suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalPreferences.Store(defaults: defaults, notificationCenter: NotificationCenter())
        try require("both directions are on by default",
                    store.configuration.terminalFollowsBrowser && store.configuration.browserFollowsShell)

        // A configuration written before the directions existed keeps the shell
        // and appearance the user chose instead of resetting everything.
        let legacy = ##"{"shellMode":"custom","customShell":"/bin/bash","fontName":"","fontSize":15,"theme":"dark","foreground":"#E6E6E6","background":"#17191D"}"##
        defaults.set(Data(legacy.utf8), forKey: TerminalPreferences.storageKey)
        let migrated = store.configuration
        try require("an older stored configuration keeps its shell and gains both directions on",
                    migrated.customShell == "/bin/bash" && migrated.fontSize == 15 && migrated.theme == .dark
                    && migrated.terminalFollowsBrowser && migrated.browserFollowsShell)

        let page = TerminalSettingsViewController(preferences: store)
        let second = TerminalSettingsViewController(preferences: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 660), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = page
        window.setContentSize(NSSize(width: 540, height: 660))
        defer { window.close() }
        _ = second.view
        try require("Terminal settings offer Finder-neutral wording for both directions",
                    page.terminalFollowsBrowserBox.title == "Terminal follows the browser folder"
                    && page.browserFollowsShellBox.title == "Browser follows the shell folder")
        try require("the forward checkbox explains when bash and fish apply a request",
                    page.terminalFollowsBrowserBox.toolTip?.contains("next prompt you draw") == true
                    && page.terminalFollowsBrowserBox.toolTip?.contains("Nothing is ever typed into the shell") == true)
        try require("the reverse checkbox explains that it needs a visible panel",
                    page.browserFollowsShellBox.toolTip?.contains("visible") == true)

        page.browserFollowsShellBox.state = .off
        guard let action = page.browserFollowsShellBox.action,
              NSApp.sendAction(action, to: page.browserFollowsShellBox.target, from: page.browserFollowsShellBox) else {
            throw SmokeFailure("\(checkPrefix)reverse checkbox dispatches its action")
        }
        try require("turning the reverse direction off saves and reaches another settings page",
                    !store.configuration.browserFollowsShell && store.configuration.terminalFollowsBrowser
                    && second.browserFollowsShellBox.state == .off && second.terminalFollowsBrowserBox.state == .on)
        page.terminalFollowsBrowserBox.state = .off
        _ = NSApp.sendAction(action, to: page.terminalFollowsBrowserBox.target, from: page.terminalFollowsBrowserBox)
        let reloaded = TerminalPreferences.Store(defaults: defaults, notificationCenter: NotificationCenter())
        try require("both directions round-trip through storage",
                    !reloaded.configuration.terminalFollowsBrowser && !reloaded.configuration.browserFollowsShell)
        page.restoreDefaults(nil)
        try require("Restore Terminal Defaults turns both directions back on",
                    store.configuration.terminalFollowsBrowser && store.configuration.browserFollowsShell
                    && page.terminalFollowsBrowserBox.state == .on && second.browserFollowsShellBox.state == .on)

        window.contentView?.layoutSubtreeIfNeeded()
        for box in [page.terminalFollowsBrowserBox, page.browserFollowsShellBox] {
            let frame = page.view.convert(box.bounds, from: box)
            try require("direction checkbox fits the 540-point settings page: \(box.title)",
                        frame.width > 0 && page.view.bounds.contains(frame), "bounds=\(page.view.bounds) control=\(frame)")
        }
    }

    // MARK: - Panel behaviour without a shell

    @MainActor
    private static func panelChecks() async throws {
        let suite = "Tursora.TerminalShellSyncSmokePanel." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw SmokeFailure("\(checkPrefix)isolated panel defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalPreferences.Store(defaults: defaults, notificationCenter: NotificationCenter())
        let hosts: Set<String> = ["fixture-mac.local", "fixture-mac"]
        let start = URL(fileURLWithPath: "/tmp/Start", isDirectory: true)
        let panel = TerminalPanelController(initialDirectory: start, localHostNames: hosts, preferences: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = panel
        window.setContentSize(NSSize(width: 560, height: 200))
        defer { panel.shutdown(); window.close() }
        var reports: [URL] = []
        panel.onShellDirectoryChanged = { reports.append($0) }
        let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 560, height: 140))
        panel.installTerminal(terminal, in: start)
        window.contentView?.layoutSubtreeIfNeeded()

        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file://fixture-mac.local/tmp/Shell%20Folder")
        try require("a folder only the shell knows is offered to the browser",
                    reports.map(\.path) == ["/tmp/Shell Folder"] && panel.sessionDirectory?.path == "/tmp/Shell Folder")
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file://other-mac.local/tmp/Remote")
        try require("a remote-host report never navigates", reports.count == 1)

        // The browser asking for a folder, and the shell confirming it, is this
        // panel's own round trip: it must not navigate the pane again.
        let requested = URL(fileURLWithPath: "/tmp/Requested", isDirectory: true)
        panel.followDirectory(requested)
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Requested")
        try require("the shell confirming this panel's own request cannot loop back",
                    reports.count == 1 && panel.sessionDirectory?.path == "/tmp/Requested")
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Requested/")
        try require("a differently spelled report of the same folder is still the same request", reports.count == 1)
        // Every prompt reports, and fish reports twice; only a move is news.
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Elsewhere")
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Elsewhere")
        try require("a folder reported again at the next prompt does not navigate twice",
                    reports.map(\.path) == ["/tmp/Shell Folder", "/tmp/Elsewhere"])

        panel.view.isHidden = true
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/While%20Hidden")
        try require("a hidden panel keeps its shell folder but stops steering the browser",
                    reports.count == 2 && panel.sessionDirectory?.path == "/tmp/While Hidden")
        panel.view.isHidden = false
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/After%20Showing")
        try require("showing the panel again resumes the reverse direction",
                    reports.map(\.path).last == "/tmp/After Showing" && reports.count == 3)

        var value = store.configuration
        value.browserFollowsShell = false
        try store.set(value)
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Preference%20Off")
        try require("the reverse direction turned off reports nothing to the browser",
                    reports.count == 3 && panel.sessionDirectory?.path == "/tmp/Preference Off")
        value.browserFollowsShell = true
        value.terminalFollowsBrowser = false
        try store.set(value)
        let ignored = URL(fileURLWithPath: "/tmp/Not Requested", isDirectory: true)
        panel.followDirectory(ignored)
        try require("the forward direction turned off still retargets restart and explains itself",
                    panel.pendingDirectory == ignored && panel.titleLabel.toolTip?.contains("does not follow browsing folders") == true)
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Elsewhere")
        try require("the reverse direction still works while the forward one is off",
                    reports.map(\.path).last == "/tmp/Elsewhere")
        await drainMainQueue()
    }

    /// A panel in a window of its own, with isolated preferences.
    @MainActor
    private static func withPanel(hosts: Set<String> = ["fixture-mac"], kernelHostName: @escaping () -> String? = { nil },
                                  _ body: (TerminalPanelController, TerminalPreferences.Store, LocalProcessTerminalView) async throws -> Void) async throws {
        let suite = "Tursora.TerminalShellSyncSmokeRequests." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw SmokeFailure("\(checkPrefix)isolated request defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalPreferences.Store(defaults: defaults, notificationCenter: NotificationCenter())
        let panel = TerminalPanelController(initialDirectory: folder("Start"), localHostNames: hosts, preferences: store,
                                            kernelHostName: kernelHostName)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = panel
        defer { panel.shutdown(); window.close() }
        try await body(panel, store, LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 560, height: 140)))
    }

    private static func folder(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/" + name, isDirectory: true) }

    private static func bashChannel() throws -> TerminalDirectorySync {
        guard let sync = try TerminalDirectorySync.make(shell: "/bin/bash", environment: [:]) else {
            throw SmokeFailure("\(checkPrefix)bash has a folder integration")
        }
        return sync
    }

    /// The outstanding request as the shell would read it. Its number counts
    /// every request ever sent, so an unwanted earlier one cannot go unseen.
    private static func pendingRequest(_ sync: TerminalDirectorySync) -> String? {
        (try? Data(contentsOf: sync.directory.appendingPathComponent("request")))
            .map { $0.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ") }
    }

    /// The browser can ask about a folder when the shell has already reported
    /// the next one. Requests are numbered, so an unwanted first one shows.
    private static func newerReportChecks() async throws {
        let root = try SmokeFixtures.temporaryDirectory("terminal-shell-sync-report")
        defer { try? FileManager.default.removeItem(at: root) }
        // They must exist: folders are told apart by what is on disk.
        let passed = root.appendingPathComponent("passed", isDirectory: true), next = root.appendingPathComponent("next", isDirectory: true)
        for url in [passed, next] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let sync = try bashChannel()
        defer { sync.invalidate() }
        sync.shellReported(passed)
        sync.shellReported(next)
        sync.request(passed, unlessEnteredBy: getpid())
        sync.request(folder("Browsed"))
        try await requireEventually("a folder the shell has already left again is not asked for",
                                    detail: { "request=\(pendingRequest(sync) ?? "none")" }) {
            pendingRequest(sync) == "1 /tmp/Browsed"
        }
    }

    /// Which reports and navigations leave a request behind. The channel is
    /// real, but no shell reads it: every report is sent from here.
    @MainActor
    private static func panelRequestChecks() async throws {
        try await withPanel { panel, store, terminal in
            let sync = try bashChannel()
            panel.installTerminal(terminal, in: folder("Start"))
            panel.installDirectorySynchronization(sync, for: terminal)
            // What the window does: it navigates, and hands the folder back.
            var reports: [URL] = []
            panel.onShellDirectoryChanged = { [weak panel] in reports.append($0); panel?.followDirectory($0) }
            report(folder("Start"), to: panel, from: terminal)
            report(folder("Typed"), to: panel, from: terminal)
            try require("the browser following a typed cd leaves nothing outstanding",
                        panel.pendingDirectory == folder("Typed") && panel.directorySyncUpdate?.state == .synchronized)
            panel.followDirectory(folder("Browsed"))
            try await requireEventually("the browser following a typed cd sends no request of its own",
                                        detail: { "request=\(pendingRequest(sync) ?? "none")" }) {
                pendingRequest(sync) == "2 /tmp/Browsed"
            }
            panel.followDirectory(folder("Typed"))
            try await requireEventually("browsing back to the shell's folder withdraws the unread request",
                                        detail: { "request=\(pendingRequest(sync) ?? "none")" }) {
                pendingRequest(sync) == nil && panel.directorySyncUpdate?.state == .synchronized
            }

            // The shell read the first request just before the second replaced it.
            reports = []
            panel.followDirectory(folder("Passed"))
            panel.followDirectory(folder("Browsed"))
            report(folder("Passed"), to: panel, from: terminal)
            try require("a late answer to a replaced request does not take the browser back",
                        reports.isEmpty && panel.pendingDirectory == folder("Browsed")
                        && panel.directorySyncUpdate?.state == .waiting, "\(reports.map(\.path))")
            report(folder("Browsed"), to: panel, from: terminal)
            report(folder("Passed"), to: panel, from: terminal)
            try require("a cd to that folder afterwards still moves the browser", reports == [folder("Passed")], "\(reports.map(\.path))")

            var value = store.configuration
            value.browserFollowsShell = false
            try store.set(value)
            report(folder("Elsewhere"), to: panel, from: terminal)
            try require("a shell that left an answered request behind is not waiting for it",
                        panel.directorySyncUpdate?.state == .synchronized
                        && panel.titleLabel.toolTip?.contains("pending") == false, panel.titleLabel.toolTip ?? "")
            panel.followDirectory(folder("Requested"))
            report(folder("Elsewhere"), to: panel, from: terminal)
            try require("an unanswered request keeps waiting",
                        panel.directorySyncUpdate?.state == .waiting && panel.titleLabel.toolTip?.contains("pending") == true)
        }
    }

    @MainActor
    private static func panelPreferenceChecks() async throws {
        try await withPanel { panel, store, terminal in
            var reports: [URL] = []
            panel.onShellDirectoryChanged = { [weak panel] in reports.append($0); panel?.followDirectory($0) }
            var value = store.configuration
            value.terminalFollowsBrowser = false
            try store.set(value)
            let sync = try bashChannel()
            panel.installTerminal(terminal, in: folder("Start"))
            panel.installDirectorySynchronization(sync, for: terminal)
            panel.followDirectory(folder("Browsed"))
            report(folder("Start"), to: panel, from: terminal)
            try require("the first prompt in the launch folder does not take the browser back there", reports.isEmpty, "\(reports.map(\.path))")
            report(folder("Elsewhere"), to: panel, from: terminal)
            report(folder("Start"), to: panel, from: terminal)
            try require("with the forward direction off the shell can move the browser back to its launch folder",
                        reports == [folder("Elsewhere"), folder("Start")], "\(reports.map(\.path))")
            try require("the tooltip names the direction that is off",
                        panel.titleLabel.toolTip?.contains("does not follow browsing folders") == true)

            value.terminalFollowsBrowser = true
            try store.set(value)
            try require("turning the forward direction on updates the tooltip at once",
                        panel.titleLabel.toolTip?.contains("Follows browsing folders") == true
                        && panel.titleLabel.toolTip?.contains("moves the active pane") == true, panel.titleLabel.toolTip ?? "")
            panel.followDirectory(folder("Browsed"))
            try await requireEventually("no folder was handed to the shell while the direction was off",
                                        detail: { "request=\(pendingRequest(sync) ?? "none")" }) {
                pendingRequest(sync) == "1 /tmp/Browsed"
            }

            value.terminalFollowsBrowser = false
            try store.set(value)
            try require("turning the forward direction off updates the tooltip at once",
                        panel.titleLabel.toolTip?.contains("does not follow browsing folders") == true, panel.titleLabel.toolTip ?? "")
            try await requireEventually("turning the forward direction off withdraws an unread request") { pendingRequest(sync) == nil }
            value.terminalFollowsBrowser = true
            value.browserFollowsShell = false
            try store.set(value)
            try require("turning the reverse direction off updates the tooltip at once",
                        panel.titleLabel.toolTip?.contains("Follows browsing folders") == true
                        && panel.titleLabel.toolTip?.contains("moves the active pane") == false, panel.titleLabel.toolTip ?? "")
        }

        var kernelName = "old-mac"
        try await withPanel(hosts: ["old-mac"], kernelHostName: { kernelName }) { panel, _, terminal in
            var reports: [String] = []
            panel.onShellDirectoryChanged = { reports.append($0.path) }
            panel.installTerminal(terminal, in: folder("Start"))
            kernelName = "new-mac"
            let restarted = LocalProcessTerminalView(frame: terminal.frame)
            panel.installTerminal(restarted, in: folder("Start"))
            panel.hostCurrentDirectoryUpdate(source: restarted, directory: "file://new-mac/tmp/Renamed")
            try require("a shell started after the machine was renamed is still local", reports == ["/tmp/Renamed"], "\(reports)")
            panel.hostCurrentDirectoryUpdate(source: restarted, directory: "file://other-mac/tmp/Remote")
            try require("another machine stays remote after a rename", !reports.contains("/tmp/Remote"))
        }
        await drainMainQueue()
    }

    // MARK: - The window's active pane

    @MainActor
    private static func windowChecks() async throws {
        let manager = FileManager.default
        let root = try SmokeFixtures.temporaryDirectory("terminal-shell-sync-window").resolvingSymlinksInPath()
        let first = root.appendingPathComponent("first target", isDirectory: true)
        let second = root.appendingPathComponent("second target", isDirectory: true)
        let third = root.appendingPathComponent("third target", isDirectory: true)
        let fourth = root.appendingPathComponent("fourth target", isDirectory: true)
        for url in [first, second, third, fourth] { try manager.createDirectory(at: url, withIntermediateDirectories: true) }
        let suite = "Tursora.TerminalShellSyncSmokeWindow." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw SmokeFailure("\(checkPrefix)isolated window defaults") }
        let preferences = AppPreferences.Store(defaults: defaults, notificationCenter: NotificationCenter())
        let workspace = WorkspaceSessionStore(fileURL: nil)
        let owner = AppDelegate(provider: SmokeFixtures.EmptyProvider(homeURL: root),
                                updater: AppUpdater(driver: nil, unavailableReason: "Terminal shell sync test"),
                                workspaceStore: workspace, preferences: preferences,
                                viewPropertiesStore: DirectoryViewPropertiesStore(fileURL: root.appendingPathComponent("views.json")))
        let savedEnabled = AppPreferences.experimentalTerminalEnabled
        let savedTerminalPreferences = AppDefaults.shared.object(forKey: TerminalPreferences.storageKey)
        AppPreferences.experimentalTerminalEnabled = true
        // Panels created by a window use the shared store; start it from the
        // documented defaults and put the user's own value back afterwards.
        TerminalPreferences.shared.reset()
        defer {
            for controller in owner.windowControllers {
                controller.shutdownTerminal()
                controller.close()
            }
            AppPreferences.experimentalTerminalEnabled = savedEnabled
            AppDefaults.shared.set(savedTerminalPreferences, forKey: TerminalPreferences.storageKey)
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: root)
        }
        owner.beginWorkspaceSession(showWindows: false)
        guard let controller = owner.windowControllers.first, let window = controller.window else {
            throw SmokeFailure("\(checkPrefix)private workspace creates a window")
        }
        try await requireEventually("private workspace loads", timeout: 15, interval: 30_000_000) { controller.browser.model.generation > 0 }
        controller.toggleTerminal(nil)
        guard let panel = controller.terminalPanel else { throw SmokeFailure("\(checkPrefix)terminal panel opens") }
        window.contentView?.layoutSubtreeIfNeeded()
        let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 200))
        panel.installTerminal(terminal, in: root)

        controller.browser.setViewMode(.details)
        report(first, to: panel, from: terminal)
        try require("a shell folder moves the active pane in the details view",
                    controller.browser.currentURL?.path == first.path && panel.pendingDirectory.path == first.path)
        controller.browser.setViewMode(.icons)
        report(second, to: panel, from: terminal)
        try require("a shell folder moves the active pane in the icon view",
                    controller.browser.currentURL?.path == second.path)

        controller.tabs.toggleSplit()
        guard let inactive = controller.tabs.currentPage.inactive else { throw SmokeFailure("\(checkPrefix)split creates a second pane") }
        let otherURL = inactive.currentURL
        report(third, to: panel, from: terminal)
        try require("only the active pane of a split follows the shell",
                    controller.browser.currentURL?.path == third.path && inactive.currentURL?.path == otherURL?.path
                    && controller.browser !== inactive)
        controller.tabs.focusOtherPane()
        report(fourth, to: panel, from: terminal)
        try require("switching the active pane switches which pane follows",
                    controller.browser === inactive && inactive.currentURL?.path == fourth.path)

        let newTab = controller.tabs.newTab(at: root)
        report(first, to: panel, from: terminal)
        try require("a new tab's pane follows the shell once it is current",
                    controller.browser === newTab && newTab.currentURL?.path == first.path)

        // Only a change of folder is a request: a search and the folder already
        // on screen announce the same location again, to refresh the chrome.
        let sync = try bashChannel()
        panel.installDirectorySynchronization(sync, for: terminal)
        try await requireEventually("the window's launch request is written") { pendingRequest(sync) == "1 " + first.path }
        // The shell answers and then leaves without the browser: a folder it is
        // still in is not asked for anyway, whatever the window hands over.
        var separate = TerminalPreferences.shared.configuration
        separate.browserFollowsShell = false
        try TerminalPreferences.shared.set(separate)
        report(first, to: panel, from: terminal)
        report(third, to: panel, from: terminal)
        controller.browser.showSearch()
        controller.browser.searchPanel.onClear?()
        controller.browser.closeSearch()
        controller.browser.navigate(to: first)
        controller.browser.navigate(to: second)
        try await requireEventually("a search or the same folder again never pulls the shell back",
                                    detail: { "request=\(pendingRequest(sync) ?? "none")" }) {
            pendingRequest(sync) == "2 " + second.path
        }

        // A new pane is announced before it has a folder to show.
        report(second, to: panel, from: terminal)
        report(third, to: panel, from: terminal)
        let sameTab = controller.tabs.newTab(at: second)
        try await requireEventually("the new tab shows its folder") { sameTab.currentURL?.path == second.path }
        controller.tabs.toggleSplit()
        let samePane = controller.browser
        try await requireEventually("the new pane shows its folder") { samePane !== sameTab && samePane.currentURL?.path == second.path }
        controller.tabs.newTab(at: first)
        try await requireEventually("only a new tab in another folder is handed to the shell",
                                    detail: { "request=\(pendingRequest(sync) ?? "none")" }) {
            pendingRequest(sync) == "3 " + first.path
        }
        separate.browserFollowsShell = true
        try TerminalPreferences.shared.set(separate)
        controller.browser.navigate(to: first)

        controller.hideTerminal()
        report(second, to: panel, from: terminal)
        try require("hiding the terminal stops the window from following it",
                    controller.browser.currentURL?.path == first.path && panel.sessionDirectory?.path == second.path)
        await drainMainQueue()
    }

    private static func report(_ url: URL, to panel: TerminalPanelController, from terminal: LocalProcessTerminalView) {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "/._-")
        let encoded = url.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? url.path
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file://" + encoded)
    }

    // MARK: - Real sessions

    @MainActor
    private static func zshSession() async throws {
        let fixture = try ShellFixture(label: "zsh", shell: "/bin/zsh")
        defer { fixture.dispose() }
        try fixture.writeStartupFile(".zshrc", "PROMPT='ZSYNC> '\nPROMPT2='MORE> '\nbindkey -e\nbuiltin export TURSORA_STARTUP=zsh\n")
        try fixture.start()
        try await fixture.requireEventually("zsh reaches its own prompt in the launch folder", timeout: 20) {
            fixture.output.contains("ZSYNC>") && fixture.panel.sessionDirectory?.path == fixture.root.path
        }
        try await fixture.requireEventually("zsh acknowledges the launch request", timeout: 20) {
            fixture.panel.directorySyncUpdate?.state == .synchronized
        }

        let manual = try fixture.folder("shell chose this")
        fixture.send("builtin cd -- 'shell chose this'\n")
        try await fixture.requireEventually("a cd typed in zsh reports its folder over OSC 7", timeout: 20) {
            fixture.reports.map(\.path) == [manual.path]
        }
        try require("the OSC 7 report is the shell's real folder", fixture.panel.sessionDirectory?.path == manual.path)

        let browsed = try fixture.folder("browser chose this")
        fixture.panel.followDirectory(browsed)
        try await fixture.requireEventually("zsh follows the browser at an idle prompt", timeout: 20) {
            fixture.panel.directorySyncUpdate?.state == .synchronized && fixture.panel.sessionDirectory?.path == browsed.path
        }
        try require("following the browser does not bounce back into a navigation", fixture.reports.count == 1)

        let hidden = try fixture.folder("hidden cd")
        fixture.panel.view.isHidden = true
        fixture.send("builtin cd -- '../hidden cd'\n")
        try await fixture.requireEventually("a hidden panel still tracks the shell folder", timeout: 20) {
            fixture.panel.sessionDirectory?.path == hidden.path
        }
        try require("a hidden panel does not navigate the browser", fixture.reports.count == 1)
        fixture.panel.view.isHidden = false

        var value = fixture.store.configuration
        value.browserFollowsShell = false
        try fixture.store.set(value)
        let disabled = try fixture.folder("preference off")
        fixture.send("builtin cd -- '../preference off'\n")
        try await fixture.requireEventually("the shell folder still shows with the reverse direction off", timeout: 20) {
            fixture.panel.sessionDirectory?.path == disabled.path
        }
        try require("the reverse direction turned off navigates nothing", fixture.reports.count == 1)
        value.browserFollowsShell = true
        try fixture.store.set(value)

        // What the window does after a reverse navigation: it points the panel
        // at the same folder, which must not produce another report.
        fixture.panel.followDirectory(disabled)
        fixture.send("\n")
        try await fixture.requireEventually("a prompt after the browser caught up reports nothing new", timeout: 20) {
            fixture.panel.directorySyncUpdate?.state == .synchronized
        }
        try require("browser and shell settle without a loop", fixture.reports.count == 1 && fixture.panel.sessionDirectory?.path == disabled.path)
        try require("the user's own startup file still ran", fixture.output.contains("ZSYNC>"))
        await fixture.stop()
    }

    @MainActor
    private static func bashSession() async throws {
        let fixture = try ShellFixture(label: "bash", shell: "/bin/bash")
        defer { fixture.dispose() }
        try fixture.writeStartupFile(".bash_profile", "PS1='BSYNC> '\nexport TURSORA_STARTUP=bash\n")
        try fixture.start()
        try await fixture.requireEventually("bash reaches its own prompt and reports the launch folder", timeout: 20) {
            fixture.output.contains("BSYNC>") && fixture.panel.sessionDirectory?.path == fixture.root.path
        }
        fixture.send("printf '%s' \"$TURSORA_STARTUP\" > \"$HOME/startup\"\n")
        try await fixture.requireEventually("the temporary rcfile reads the user's own bash startup file", timeout: 20) {
            fixture.read("startup") == "bash"
        }

        let browsed = try fixture.folder("browser chose this")
        fixture.panel.followDirectory(browsed)
        try await Task.sleep(nanoseconds: 400_000_000)
        try require("bash leaves an idle shell alone until the next prompt",
                    fixture.panel.sessionDirectory?.path == fixture.root.path && fixture.panel.directorySyncUpdate?.state == .waiting
                    && fixture.panel.titleLabel.toolTip?.contains("next prompt you draw") == true)
        fixture.send("\n")
        try await fixture.requireEventually("bash applies the request when the next prompt is drawn", timeout: 20) {
            fixture.panel.sessionDirectory?.path == browsed.path && fixture.panel.directorySyncUpdate?.state == .synchronized
        }
        try require("applying the browser's request does not navigate back", fixture.reports.isEmpty)

        let manual = try fixture.folder("shell chose this")
        fixture.send("builtin cd -- '../shell chose this'\n")
        try await fixture.requireEventually("a cd typed in bash reports its folder over OSC 7", timeout: 20) {
            fixture.reports.map(\.path) == [manual.path]
        }
        // What the window does after a reverse navigation: it points the panel
        // at the same folder, which must not produce another report.
        fixture.panel.followDirectory(manual)
        fixture.send("\n")
        try await fixture.requireEventually("bash and the browser settle without a loop", timeout: 20) {
            fixture.panel.directorySyncUpdate?.state == .synchronized && fixture.panel.sessionDirectory?.path == manual.path
        }
        try require("a consumed request does not undo the user's own cd", fixture.reports.count == 1)
        await fixture.stop()
    }

    @MainActor
    private static func fishSession() async throws {
        guard TerminalPreferences.isExecutableFile(fishPath) else {
            check("fish session skipped: \(fishPath) is not installed", true)
            return
        }
        let fixture = try ShellFixture(label: "fish", shell: fishPath)
        defer { fixture.dispose() }
        try fixture.writeStartupFile(".config/fish/config.fish",
                                     "set -g fish_greeting ''\nfunction fish_prompt\n    printf 'FSYNC> '\nend\nset -gx TURSORA_STARTUP fish\n")
        try fixture.start()
        try await fixture.requireEventually("fish reaches its own prompt and reports the launch folder", timeout: 25) {
            fixture.output.contains("FSYNC>") && fixture.panel.sessionDirectory?.path == fixture.root.path
        }
        fixture.send("printf '%s' \"$TURSORA_STARTUP\" > \"$HOME/startup\"\n")
        try await fixture.requireEventually("the init command leaves the user's own config.fish in charge", timeout: 20) {
            fixture.read("startup") == "fish"
        }
        fixture.send("status is-login; and printf yes > \"$HOME/login\"\n")
        try await fixture.requireEventually("fish runs as a login shell", timeout: 20) { fixture.read("login") == "yes" }

        let browsed = try fixture.folder("browser chose this")
        fixture.panel.followDirectory(browsed)
        try await Task.sleep(nanoseconds: 400_000_000)
        try require("fish leaves an idle shell alone until the next prompt",
                    fixture.panel.sessionDirectory?.path == fixture.root.path && fixture.panel.directorySyncUpdate?.state == .waiting)
        fixture.send("\n")
        try await fixture.requireEventually("fish applies the request when the next prompt is drawn", timeout: 20) {
            fixture.panel.sessionDirectory?.path == browsed.path && fixture.panel.directorySyncUpdate?.state == .synchronized
        }
        try require("applying the browser's request does not navigate back", fixture.reports.isEmpty)

        let manual = try fixture.folder("shell chose this")
        fixture.send("builtin cd '../shell chose this'\n")
        try await fixture.requireEventually("a cd typed in fish reports its folder over OSC 7", timeout: 20) {
            fixture.reports.map(\.path) == [manual.path]
        }
        fixture.panel.followDirectory(manual)
        fixture.send("\n")
        try await fixture.requireEventually("fish and the browser settle without a loop", timeout: 20) {
            fixture.panel.directorySyncUpdate?.state == .synchronized && fixture.panel.sessionDirectory?.path == manual.path
        }
        try require("a consumed request does not undo the user's own cd", fixture.reports.count == 1)
        await fixture.stop()
    }

    /// Folders typed at a real prompt while the browser follows them, with no
    /// empty line in between: a leftover request shows at the very next prompt.
    @MainActor
    private static func typedFolderSession(label: String, shell: String, startupFile: String, startup: String) async throws {
        let fixture = try ShellFixture(label: label + "-typed", shell: shell)
        defer { fixture.dispose() }
        try fixture.writeStartupFile(startupFile, startup)
        fixture.browserFollows = true
        let one = try fixture.folder("one"), two = try fixture.folder("two"), browsed = try fixture.folder("browsed")
        let unicode = try fixture.folder("雪 é unicode")
        func settled(_ name: String, at url: URL) async throws {
            try await fixture.requireEventually("\(label): \(name)", timeout: 20) {
                fixture.panel.sessionDirectory?.path == url.path && fixture.panel.directorySyncUpdate?.state == .synchronized
            }
        }
        /// zsh applies a request at once; bash and fish need a prompt.
        func browse(to url: URL) async throws {
            fixture.panel.followDirectory(url)
            if !fixture.sync.kind.appliesRequestsWhileIdle {
                try await fixture.requireEventually("\(label): the request for \(url.lastPathComponent) is written", timeout: 5) {
                    pendingRequest(fixture.sync)?.hasSuffix(" " + url.path) == true
                }
                fixture.send("\n")
            }
            try await settled("the shell follows the browser to \(url.lastPathComponent)", at: url)
        }
        var step = 0
        func requireShell(in url: URL, _ name: String) async throws {
            step += 1
            let file = "where-\(step)"
            fixture.send("printf %s \"$PWD\" > \"$HOME/\(file)\"\n")
            try await fixture.requireEventually("\(label): \(name)", timeout: 20) { fixture.read(file) == url.path }
        }

        try fixture.start()
        try await settled("the session starts in the launch folder", at: fixture.root)
        try await browse(to: one)
        fixture.send("cd ..\n")
        try await fixture.requireEventually("\(label): leaving a folder the browser chose moves the browser", timeout: 20) {
            fixture.reports.map(\.path) == [fixture.root.path]
        }
        try await settled("the shell is back in the launch folder", at: fixture.root)
        fixture.send("cd one\n")
        try await settled("a typed cd leaves nothing outstanding", at: one)
        fixture.send("cd ../two\n")
        try await requireShell(in: two, "a second typed cd is not undone at its own prompt")
        try await settled("the browser follows the second cd", at: two)
        fixture.send("cd -\n")
        try await requireShell(in: one, "cd - returns to the previous folder")
        try await settled("the browser follows cd -", at: one)

        fixture.panel.followDirectory(browsed)
        fixture.panel.followDirectory(one)
        try await settled("browsing away and back leaves the shell where it is", at: one)
        if !fixture.sync.kind.appliesRequestsWhileIdle {
            try await fixture.requireEventually("\(label): the superseded request is withdrawn", timeout: 5) { pendingRequest(fixture.sync) == nil }
        }
        fixture.send("cd ../two\n")
        try await requireShell(in: two, "a cd typed after browsing away and back is not undone")
        try await settled("the browser follows that cd", at: two)

        // A request for the folder the shell is in must not become the folder
        // cd - returns to. zsh gets one when it is busy; bash and fish when the
        // user types the way to the browsed folder before their prompt does.
        if fixture.sync.kind.appliesRequestsWhileIdle {
            fixture.send("cat\n")
            try await fixture.requireEventually("\(label): a command owns the terminal", timeout: 10) {
                tcgetpgrp(fixture.terminal.process.childfd) != fixture.terminal.process.shellPid
            }
            fixture.panel.followDirectory(browsed)
            fixture.panel.followDirectory(two)
            // A shell that read the first request would really have been there.
            try await fixture.requireEventually("\(label): only the last folder is still requested", timeout: 5) {
                pendingRequest(fixture.sync)?.hasSuffix(" " + two.path) == true
            }
            fixture.send("\u{4}")
            try await settled("browsing away and back during a command leaves the shell where it is", at: two)
            fixture.send("cd -\n")
            try await requireShell(in: one, "cd - still knows the previous folder")
        } else {
            fixture.panel.followDirectory(browsed)
            try await fixture.requireEventually("\(label): the browsed folder is requested", timeout: 5) { pendingRequest(fixture.sync) != nil }
            fixture.send("cd ../browsed\n")
            try await settled("the typed cd answers the browser's request", at: browsed)
            fixture.send("cd -\n")
            try await requireShell(in: two, "cd - still knows the previous folder")
        }

        try await browse(to: unicode)
        fixture.send("cd ../one\n")
        try await settled("leaving a non-ASCII folder is reported", at: one)
        fixture.send("cd ../*unicode\n")
        try await fixture.requireEventually("\(label): a cd into a non-ASCII folder moves the browser", timeout: 20) {
            fixture.reports.last?.path == unicode.path
        }

        // A folder can be replaced while the shell sits in it: built again,
        // extracted again, or trashed and made anew. $PWD keeps naming it, but
        // the shell is in the old one until it enters the new one.
        let build = try fixture.folder("build")
        func enterBuildFromOne() async throws {
            fixture.send("cd ../one\n")
            try await settled("the shell goes to the folder before", at: one)
            fixture.send("cd ../build\n")
            try await settled("the shell enters the folder", at: build)
            // The channel looks at the reported folder on its own queue, in
            // turn. That has happened once the answered request is gone.
            fixture.sync.withdrawRequest()
            try await fixture.requireEventually("\(label): the answered request is cleared away", timeout: 5) { pendingRequest(fixture.sync) == nil }
        }
        func requireShellFollowsToNewBuild(_ name: String, nextPrompt: String) async throws {
            fixture.panel.followDirectory(build)
            try await fixture.requireEventually("\(label): the folder in place of the \(name) one is requested", timeout: 5) {
                pendingRequest(fixture.sync)?.hasSuffix(" " + build.path) == true
            }
            await drainMainQueue() // The panel is told before the request can be read.
            if !fixture.sync.kind.appliesRequestsWhileIdle {
                try require("\(label): the header does not claim that the shell is in the new folder yet",
                            fixture.panel.directorySyncUpdate?.state == .waiting && fixture.panel.titleLabel.toolTip?.contains("pending") == true,
                            fixture.panel.titleLabel.toolTip ?? "")
            }
            fixture.send(nextPrompt)
            try await settled("the shell answers for the \(name) folder", at: build)
            fixture.send("printf %s here > landed\n")
            try await fixture.requireEventually("\(label): the shell enters the folder that took the place of the \(name) one", timeout: 10) {
                FileManager.default.fileExists(atPath: build.appendingPathComponent("landed").path)
            }
            fixture.send("cd -\n")
            try await requireShell(in: one, "cd - still knows the folder before the \(name) one")
        }

        try await enterBuildFromOne()
        // An idle zsh would leave with the browser and come back by itself.
        if fixture.sync.kind.appliesRequestsWhileIdle {
            fixture.send("cat\n")
            try await fixture.requireEventually("\(label): a command owns the terminal again", timeout: 10) {
                tcgetpgrp(fixture.terminal.process.childfd) != fixture.terminal.process.shellPid
            }
        }
        fixture.panel.followDirectory(fixture.root)
        try FileManager.default.moveItem(at: build, to: fixture.root.appendingPathComponent("build before"))
        _ = try fixture.folder("build")
        try await requireShellFollowsToNewBuild("moved", nextPrompt: fixture.sync.kind.appliesRequestsWhileIdle ? "\u{4}" : "\n")

        // The same without a request from before: the browser is elsewhere.
        var separate = fixture.store.configuration
        separate.browserFollowsShell = false
        try fixture.store.set(separate)
        try await enterBuildFromOne()
        try FileManager.default.removeItem(at: build)
        _ = try fixture.folder("build")
        try await requireShellFollowsToNewBuild("deleted", nextPrompt: fixture.sync.kind.appliesRequestsWhileIdle ? "" : "\n")
        separate.browserFollowsShell = true
        try fixture.store.set(separate)

        // The shell runs ahead of its own reports when several cds are pasted.
        // One that is handled late must not send the shell back to it.
        try await browse(to: two)
        guard let number = pendingRequest(fixture.sync)?.split(separator: " ").first.flatMap({ Int($0) }) else { throw SmokeFailure("\(checkPrefix)\(label): the last request is still on disk") }
        report(one, to: fixture.panel, from: fixture.terminal)
        try require("\(label): the browser follows a report the shell has already left behind", fixture.panel.pendingDirectory.path == one.path)
        fixture.panel.followDirectory(browsed)
        try await fixture.requireEventually("\(label): the browser following a report asks for nothing", timeout: 5) {
            pendingRequest(fixture.sync) == "\(number + 1) " + browsed.path
        }
        try require("\(label): the hook runs without an error of its own",
                    !["unbound variable", "parameter not set", "_ts_"].contains { fixture.output.contains($0) }, fixture.output)
        await fixture.stop()
    }

    // MARK: - Fixture

    /// One real PTY with an owned HOME. The panel, channel and launch path are
    /// exactly the production ones; only the startup files are this fixture's.
    @MainActor
    private final class ShellFixture {
        let root: URL
        let shell: String
        let panel: TerminalPanelController
        let terminal: LocalProcessTerminalView
        let sync: TerminalDirectorySync
        let store: TerminalPreferences.Store
        let window: NSWindow
        private let suite: String
        private let defaults: UserDefaults
        var reports: [URL] = []
        /// Hands every reported folder back, as the window does when it navigates.
        var browserFollows = false

        init(label: String, shell: String) throws {
            self.shell = shell
            root = try SmokeFixtures.temporaryDirectory("terminal-shell-sync-\(label)").resolvingSymlinksInPath()
            suite = "Tursora.TerminalShellSyncSmoke.\(label)." + UUID().uuidString
            guard let defaults = UserDefaults(suiteName: suite) else { throw SmokeFailure("isolated \(label) defaults") }
            self.defaults = defaults
            store = TerminalPreferences.Store(defaults: defaults, notificationCenter: NotificationCenter())
            let environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null",
                               "TERM_PROGRAM": "Tursora", "XDG_CONFIG_HOME": root.appendingPathComponent(".config").path]
            guard let sync = try TerminalDirectorySync.make(shell: shell, environment: environment) else {
                throw SmokeFailure("\(shell) has a folder integration")
            }
            self.sync = sync
            panel = TerminalPanelController(initialDirectory: root, preferences: store)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = panel
            window.setContentSize(NSSize(width: 900, height: 260))
            terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 220))
            panel.installTerminal(terminal, in: root)
            panel.onShellDirectoryChanged = { [weak self] url in
                guard let self else { return }
                self.reports.append(url)
                if self.browserFollows { self.panel.followDirectory(url) }
            }
            window.contentView?.layoutSubtreeIfNeeded()
        }

        func writeStartupFile(_ name: String, _ contents: String) throws {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }

        func start() throws {
            panel.installDirectorySynchronization(sync, for: terminal)
            let launch = TerminalLaunchConfiguration.make(directory: root, shell: shell,
                                                          shellArguments: sync.shellArguments, environment: sync.environment)
            terminal.startProcess(executable: launch.executable, args: launch.arguments,
                                  environment: launch.environment, currentDirectory: root.path)
            guard terminal.process.running else { throw SmokeFailure("\(shell) starts a real owned PTY") }
        }

        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            return url
        }
        func send(_ value: String) { terminal.process.send(data: Array(value.utf8)[...]) }
        var output: String { String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self) }
        func read(_ name: String) -> String? {
            (try? Data(contentsOf: root.appendingPathComponent(name))).flatMap { String(data: $0, encoding: .utf8) }
        }
        func requireEventually(_ name: String, timeout: TimeInterval, _ condition: @escaping () -> Bool) async throws {
            try await TerminalShellSyncSmokeTests.requireEventually(name, timeout: timeout, interval: 30_000_000,
                                                                    detail: { "shell=\(self.shell) folder=\(String(describing: self.panel.sessionDirectory?.path)) update=\(String(describing: self.panel.directorySyncUpdate)) reports=\(self.reports.map(\.path)) output=\(self.output.suffix(600))" },
                                                                    condition)
        }
        func stop() async { await withCheckedContinuation { continuation in panel.shutdown { continuation.resume() } } }
        func dispose() {
            panel.shutdown()
            window.close()
            sync.invalidate()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
