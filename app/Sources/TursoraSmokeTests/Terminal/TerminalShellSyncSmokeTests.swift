import AppKit
import SwiftTerm
@testable import TursoraKit

/// Both directions of terminal ↔ browser folder sync, for every integrated
/// shell. Real zsh, bash and (when installed) fish sessions run in an owned
/// HOME with their own startup files, in TerminalShellSessions.swift.
enum TerminalShellSyncSmokeTests: SmokeSuite {
    static let name = "Terminal shell sync"
    static let checkPrefix = "terminal shell sync: "
    static let fishPath = "/opt/homebrew/bin/fish"

    static func run() async throws {
        try pureChecks()
        try preferenceChecks()
        try await panelChecks()
        try await newerReportChecks()
        try await lateAnswerChecks()
        try await panelRequestChecks()
        try await panelPreferenceChecks()
        try await windowChecks()
        try await shellSessions()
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
                    TerminalFolderReport.localDirectory("file:///private/tmp/Shell%20Folder", localHostNames: hosts)?.path
                        == "/private/tmp/Shell Folder")
        try require("dot segments in a reported path are still resolved",
                    TerminalFolderReport.localDirectory("file:///tmp/one/../two", localHostNames: hosts)?.path == "/tmp/two")
        try require("the same folder under both spellings is one folder",
                    TerminalFolderReport.isSameDirectory(URL(fileURLWithPath: "/private/tmp", isDirectory: true),
                                                              URL(fileURLWithPath: "/tmp", isDirectory: true)))

        // The shells put gethostname() into their OSC 7 URLs; ProcessInfo's
        // reverse-DNS name can differ from it (an ISP's name for the uplink),
        // and the kernel name must stay accepted regardless.
        try require("the machine's own kernel hostname is always accepted as local",
                    TerminalFolderReport.kernelHostName.map { TerminalFolderReport.localHostNames.contains($0) } == true)
        if let kernelName = TerminalFolderReport.kernelHostName {
            try require("a report from the kernel hostname resolves to a local folder",
                        TerminalFolderReport.localDirectory("file://\(kernelName)/tmp",
                                                                 localHostNames: TerminalFolderReport.localHostNames)?.path == "/tmp")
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
        let zsh = TerminalShellIntegration.zshIntegration(directory: root, token: token)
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

    @MainActor
    private static func preferenceChecks() throws {
        let store = TerminalPreferences.fresh()
        try require("both directions are on by default",
                    store.configuration.terminalFollowsBrowser && store.configuration.browserFollowsShell)

        // A configuration written before the directions existed keeps the shell
        // and appearance the user chose instead of resetting everything.
        let legacy = ##"{"shellMode":"custom","customShell":"/bin/bash","fontName":"","fontSize":15,"theme":"dark","foreground":"#E6E6E6","background":"#17191D"}"##
        AppDefaults.shared.set(Data(legacy.utf8), forKey: TerminalPreferences.storageKey)
        let migrated = store.configuration
        try require("an older stored configuration keeps its shell and gains both directions on",
                    migrated.customShell == "/bin/bash" && migrated.fontSize == 15 && migrated.theme == .dark
                    && migrated.terminalFollowsBrowser && migrated.browserFollowsShell)

        let page = TerminalSettingsViewController(preferences: store)
        let second = TerminalSettingsViewController(preferences: store)
        let window = NSWindow(showing: page, width: 540, height: 660)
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
        dispatch(page.browserFollowsShellBox)
        try require("turning the reverse direction off saves and reaches another settings page",
                    !store.configuration.browserFollowsShell && store.configuration.terminalFollowsBrowser
                    && second.browserFollowsShellBox.state == .off && second.terminalFollowsBrowserBox.state == .on)
        page.terminalFollowsBrowserBox.state = .off
        dispatch(page.terminalFollowsBrowserBox)
        let reloaded = TerminalPreferences()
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
        try await withPanel(hosts: ["fixture-mac.local", "fixture-mac"]) { panel, store, terminal in
            var reports: [URL] = []
            panel.onShellDirectoryChanged = { reports.append($0) }
            panel.installTerminal(terminal, in: folder("Start"))

            panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file://fixture-mac.local/tmp/Shell%20Folder")
            try require("a folder only the shell knows is offered to the browser",
                        reports.map(\.path) == ["/tmp/Shell Folder"] && panel.folders.shellFolder?.path == "/tmp/Shell Folder")
            panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file://other-mac.local/tmp/Remote")
            try require("a remote-host report never navigates", reports.count == 1)

            // The browser asking for a folder, and the shell confirming it, is this
            // panel's own round trip: it must not navigate the pane again.
            panel.followDirectory(folder("Requested"))
            panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Requested")
            try require("the shell confirming this panel's own request cannot loop back",
                        reports.count == 1 && panel.folders.shellFolder?.path == "/tmp/Requested")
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
                        reports.count == 2 && panel.folders.shellFolder?.path == "/tmp/While Hidden")
            panel.view.isHidden = false
            panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/After%20Showing")
            try require("showing the panel again resumes the reverse direction",
                        reports.map(\.path).last == "/tmp/After Showing" && reports.count == 3)

            var value = store.configuration
            value.browserFollowsShell = false
            try store.set(value)
            panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Preference%20Off")
            try require("the reverse direction turned off reports nothing to the browser",
                        reports.count == 3 && panel.folders.shellFolder?.path == "/tmp/Preference Off")
            value.browserFollowsShell = true
            value.terminalFollowsBrowser = false
            try store.set(value)
            let ignored = folder("Not Requested")
            panel.followDirectory(ignored)
            try require("the forward direction turned off still retargets restart and explains itself",
                        panel.folders.destination == ignored && panel.header.titleLabel.toolTip?.contains("does not follow browsing folders") == true)
            panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file:///tmp/Elsewhere")
            try require("the reverse direction still works while the forward one is off",
                        reports.map(\.path).last == "/tmp/Elsewhere")
        }
    }

    /// A panel in a window of its own, at default preferences.
    @MainActor
    private static func withPanel(hosts: Set<String> = ["fixture-mac"], kernelHostName: @escaping () -> String? = { nil },
                                  _ body: (TerminalPanelController, TerminalPreferences, LocalProcessTerminalView) async throws -> Void) async throws {
        let store = TerminalPreferences.fresh()
        let panel = TerminalPanelController(initialDirectory: folder("Start"), localHostNames: hosts, preferences: store,
                                            kernelHostName: kernelHostName)
        let window = NSWindow(showing: panel, width: 560, height: 200)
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

    /// Waits until `request`, or nothing, is what the shell would read next.
    @MainActor
    private static func requireRequest(_ name: String, in sync: TerminalDirectorySync, is request: String?) async throws {
        try await requireEventually(name, detail: { "request=\(sync.pendingRequest ?? "none")" }) { sync.pendingRequest == request }
    }

    /// The browser can ask about a folder when the shell has already reported
    /// the next one. Requests are numbered, so an unwanted first one shows.
    @MainActor
    private static func newerReportChecks() async throws {
        let files = try SmokeWorkspace("terminal-shell-sync-report")
        defer { files.remove() }
        // They must exist: folders are told apart by what is on disk.
        let passed = try files.folder("passed"), next = try files.folder("next")
        let sync = try bashChannel()
        defer { sync.invalidate() }
        sync.shellReported(passed)
        sync.shellReported(next)
        sync.request(passed, unlessEnteredBy: getpid())
        sync.request(folder("Browsed"))
        try await requireRequest("a folder the shell has already left again is not asked for", in: sync, is: "1 /tmp/Browsed")
    }

    private static func zshChannel() throws -> TerminalDirectorySync {
        guard let sync = try TerminalDirectorySync.make(shell: "/bin/zsh", environment: [:]) else {
            throw SmokeFailure("\(checkPrefix)zsh has a folder integration")
        }
        return sync
    }

    /// Answers in the shell's place, and returns when the channel has read the
    /// answer and the main thread has yet to hear of it.
    private static func answer(_ number: Int, in directory: URL, to sync: TerminalDirectorySync) throws {
        let token = sync.directory.lastPathComponent.split(separator: "-").last ?? ""
        try Data("\(token)\0\(number)\0ok\0\(directory.path)\0".utf8)
            .write(to: sync.directory.appendingPathComponent("response"), options: .atomic)
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// zsh answers at every prompt, so an answer can be on its way when the
    /// browser asks for a folder. No shell reads these channels.
    @MainActor
    private static func lateAnswerChecks() async throws {
        let sync = try zshChannel()
        defer { sync.invalidate() }
        var updates: [TerminalDirectorySync.Update] = []
        sync.onChange = { updates.append($0) }
        try answer(0, in: folder("Asked"), to: sync)
        sync.request(folder("Browsed"))
        sync.request(folder("Asked"))
        try await requireEventually("the shell's folder is told while two requests are out", timeout: 5) {
            updates.contains { $0.directory == folder("Asked") } && updates.count > 2
        }
        try require("an answer from before a request is not taken for its answer",
                    updates.first?.state == nil && updates.allSatisfy { $0.state == nil || $0.state == .waiting }, "\(updates)")

        // Three cds pasted at once: the browser follows the second while the
        // shell's answer to the first is still on its way. A request for the
        // second would then undo the third.
        try await withPanel { panel, _, terminal in
            let sync = try zshChannel()
            panel.installTerminal(terminal, in: folder("Start"))
            panel.installDirectorySynchronization(sync, for: terminal)
            panel.onShellDirectoryChanged = { [weak panel] in panel?.followDirectory($0) }
            try await requireRequest("the launch request is written", in: sync, is: "1 /tmp/Start")
            try answer(1, in: folder("Start"), to: sync)
            try await requireEventually("the launch request is answered", timeout: 5) { panel.folders.state == .synchronized }
            try answer(1, in: folder("First"), to: sync)
            DispatchQueue.main.async { report(folder("Second"), to: panel, from: terminal) }
            report(folder("First"), to: panel, from: terminal)
            try await requireEventually("the browser follows both typed folders", timeout: 5) {
                panel.folders.destination == folder("Second")
            }
            panel.followDirectory(folder("Browsed"))
            try await requireRequest("no folder typed at the prompt is asked for", in: sync, is: "2 /tmp/Browsed")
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
                        panel.folders.destination == folder("Typed") && panel.folders.state == .synchronized)
            panel.followDirectory(folder("Browsed"))
            try await requireRequest("the browser following a typed cd sends no request of its own", in: sync, is: "2 /tmp/Browsed")
            panel.followDirectory(folder("Typed"))
            try await requireEventually("browsing back to the shell's folder withdraws the unread request",
                                        detail: { "request=\(sync.pendingRequest ?? "none")" }) {
                sync.pendingRequest == nil && panel.folders.state == .synchronized
            }

            // The shell read the first request just before the second replaced it.
            reports = []
            panel.followDirectory(folder("Passed"))
            panel.followDirectory(folder("Browsed"))
            report(folder("Passed"), to: panel, from: terminal)
            try require("a late answer to a replaced request does not take the browser back",
                        reports.isEmpty && panel.folders.destination == folder("Browsed")
                        && panel.folders.state == .waiting, "\(reports.map(\.path))")
            report(folder("Browsed"), to: panel, from: terminal)
            report(folder("Passed"), to: panel, from: terminal)
            try require("a cd to that folder afterwards still moves the browser", reports == [folder("Passed")], "\(reports.map(\.path))")

            var value = store.configuration
            value.browserFollowsShell = false
            try store.set(value)
            report(folder("Elsewhere"), to: panel, from: terminal)
            try require("a shell that left an answered request behind is not waiting for it",
                        panel.folders.state == .synchronized
                        && panel.header.titleLabel.toolTip?.contains("pending") == false, panel.header.titleLabel.toolTip ?? "")
            panel.followDirectory(folder("Requested"))
            report(folder("Elsewhere"), to: panel, from: terminal)
            try require("an unanswered request keeps waiting",
                        panel.folders.state == .waiting && panel.header.titleLabel.toolTip?.contains("pending") == true)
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
                        panel.header.titleLabel.toolTip?.contains("does not follow browsing folders") == true)

            value.terminalFollowsBrowser = true
            try store.set(value)
            try require("turning the forward direction on updates the tooltip at once",
                        panel.header.titleLabel.toolTip?.contains("Follows browsing folders") == true
                        && panel.header.titleLabel.toolTip?.contains("moves the active pane") == true, panel.header.titleLabel.toolTip ?? "")
            panel.followDirectory(folder("Browsed"))
            try await requireRequest("no folder was handed to the shell while the direction was off", in: sync, is: "1 /tmp/Browsed")

            value.terminalFollowsBrowser = false
            try store.set(value)
            try require("turning the forward direction off updates the tooltip at once",
                        panel.header.titleLabel.toolTip?.contains("does not follow browsing folders") == true, panel.header.titleLabel.toolTip ?? "")
            try await requireRequest("turning the forward direction off withdraws an unread request", in: sync, is: nil)
            value.terminalFollowsBrowser = true
            value.browserFollowsShell = false
            try store.set(value)
            try require("turning the reverse direction off updates the tooltip at once",
                        panel.header.titleLabel.toolTip?.contains("Follows browsing folders") == true
                        && panel.header.titleLabel.toolTip?.contains("moves the active pane") == false, panel.header.titleLabel.toolTip ?? "")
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
    }

    // MARK: - The window's active pane

    @MainActor
    private static func windowChecks() async throws {
        AppPreferences.shared.experimentalTerminalEnabled = true
        // Windows give their panels the shared store.
        let preferences = TerminalPreferences.shared
        preferences.reset()
        let application = try TerminalApplication("terminal-shell-sync-window")
        defer { application.remove() }
        let root = application.files.root
        let first = try application.files.folder("first target"), second = try application.files.folder("second target")
        let third = try application.files.folder("third target"), fourth = try application.files.folder("fourth target")
        guard let controller = application.delegate.windowControllers.first, let window = controller.window else {
            throw SmokeFailure("\(checkPrefix)private workspace creates a window")
        }
        try await requireEventually("private workspace loads") { controller.browser.model.generation > 0 }
        controller.toggleTerminal(nil)
        guard let panel = controller.terminal.panel else { throw SmokeFailure("\(checkPrefix)terminal panel opens") }
        window.contentView?.layoutSubtreeIfNeeded()
        let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 200))
        panel.installTerminal(terminal, in: root)

        controller.browser.setViewMode(.details)
        report(first, to: panel, from: terminal)
        try require("a shell folder moves the active pane in the details view",
                    controller.browser.currentURL?.path == first.path && panel.folders.destination.path == first.path)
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
        try await requireRequest("the window's launch request is written", in: sync, is: "1 " + first.path)
        // The shell answers and then leaves without the browser: a folder it is
        // still in is not asked for anyway, whatever the window hands over.
        var separate = preferences.configuration
        separate.browserFollowsShell = false
        try preferences.set(separate)
        report(first, to: panel, from: terminal)
        report(third, to: panel, from: terminal)
        controller.browser.showSearch()
        controller.browser.searchPanel.onClear?()
        controller.browser.closeSearch()
        controller.browser.navigate(to: first)
        controller.browser.navigate(to: second)
        try await requireRequest("a search or the same folder again never pulls the shell back", in: sync, is: "2 " + second.path)

        // A new pane is announced before it has a folder to show.
        report(second, to: panel, from: terminal)
        report(third, to: panel, from: terminal)
        let sameTab = controller.tabs.newTab(at: second)
        try await requireEventually("the new tab shows its folder") { sameTab.currentURL?.path == second.path }
        controller.tabs.toggleSplit()
        let samePane = controller.browser
        try await requireEventually("the new pane shows its folder") { samePane !== sameTab && samePane.currentURL?.path == second.path }
        controller.tabs.newTab(at: first)
        try await requireRequest("only a new tab in another folder is handed to the shell", in: sync, is: "3 " + first.path)
        separate.browserFollowsShell = true
        try preferences.set(separate)
        controller.browser.navigate(to: first)

        controller.terminal.hide()
        report(second, to: panel, from: terminal)
        try require("hiding the terminal stops the window from following it",
                    controller.browser.currentURL?.path == first.path && panel.folders.shellFolder?.path == second.path)
    }

    static func report(_ url: URL, to panel: TerminalPanelController, from terminal: LocalProcessTerminalView) {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "/._-")
        let encoded = url.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? url.path
        panel.hostCurrentDirectoryUpdate(source: terminal, directory: "file://" + encoded)
    }
}
