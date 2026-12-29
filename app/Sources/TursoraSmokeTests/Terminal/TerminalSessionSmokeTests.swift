import AppKit
import Darwin
import SwiftTerm
@testable import TursoraKit

/// A private workspace and a controlled /bin/sh PTY exercise retention and
/// destructive-action guards. No user shell files or actual app quit is used.
enum TerminalSessionSmokeTests: SmokeSuite {
    static let name = "Terminal session"
    static let checkPrefix = "terminal sessions: "

    static func run() async throws {
        try confirmationChecks()
        AppPreferences.shared.experimentalTerminalEnabled = true
        let application = try TerminalApplication("terminal-session")
        defer { application.remove() }
        let owner = application.delegate, root = application.files.root
        let next = try application.files.folder("next")
        guard let controller = owner.windowControllers.first, let window = controller.window else {
            throw SmokeFailure("\(checkPrefix)private workspace creates a window")
        }
        try await requireEventually("private workspace loads") { controller.browser.model.generation > 0 }
        try require("initial workspace can be saved", owner.autosave.save())
        window.contentView?.layoutSubtreeIfNeeded()
        try require("initial footer has no terminal control and creates no session", hasNoFooterButton(controller) && controller.terminal.panel == nil)
        controller.toggleTerminal(nil)
        guard let panel = controller.terminal.panel else { throw SmokeFailure("\(checkPrefix)terminal panel opens") }
        try require("terminal action opens the panel without a headless shell", controller.terminal.isVisible && panel.terminalView == nil)
        let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 240))
        panel.installTerminal(terminal, in: root)
        terminal.process.startPlainShell(home: root)
        let shellPID = terminal.process.shellPid
        try require("controlled session has a real owned PTY", shellPID > 0 && terminal.process.running && isatty(terminal.process.childfd) == 1)
        // macOS /bin/sh is Bash; its interactive history expansion would
        // interpret the later $!; assignment before parameter expansion.
        terminal.process.send("set +H; stty -echo; printf '\\n__SESSION_%s__\\n' READY\n")
        try await waitFor("__SESSION_READY__", in: terminal)
        try await requireEventually("an idle interactive shell needs no task warning") { !panel.activitySnapshot().requiresConfirmation }

        // Keep a background job at the shell prompt: foreground-only checks
        // would miss it even though hiding or closing could still kill it.
        terminal.process.send("/bin/sleep 60 & TURSORA_JOB=$!; printf '\\n__BACKGROUND_PID_%s__\\n' \"$TURSORA_JOB\"\n")
        try await requireEventually("background task PID is reported", detail: { terminal.text }) { backgroundPID(in: terminal) != nil }
        guard let jobPID = backgroundPID(in: terminal) else { throw SmokeFailure("\(checkPrefix)owned background task PID") }
        try await requireEventually("background work is detected at the shell prompt") {
            terminal.process.shellOwnsTerminal && panel.activitySnapshot().tasks.contains { $0.pid == jobPID }
        }
        try require("running terminal work adds no footer control", hasNoFooterButton(controller))
        controller.toggleTerminal(nil)
        try require("hide retains the controller, view and running PID", !controller.terminal.isVisible && controller.terminal.panel === panel
            && panel.terminalView === terminal && terminal.process.shellPid == shellPID && TerminalActivity.isAlive(jobPID))
        terminal.process.send("kill -STOP \"$TURSORA_JOB\"; printf '\\n__STOPPED_%s__\\n' JOB\n")
        try await waitFor("__STOPPED_JOB__", in: terminal)
        try await requireEventually("controlled background job is stopped") { panel.activitySnapshot().tasks.contains { $0.pid == jobPID && $0.isStopped } }
        try require("stopped work still requires shutdown confirmation", panel.activitySnapshot().requiresConfirmation)
        terminal.process.send("kill -CONT \"$TURSORA_JOB\"; printf '\\n__RESUMED_%s__\\n' JOB\n")
        try await waitFor("__RESUMED_JOB__", in: terminal)
        try await requireEventually("controlled background job resumes") { panel.activitySnapshot().tasks.contains { $0.pid == jobPID && !$0.isStopped } }
        terminal.process.send("printf '\\n__HIDDEN_%s__\\n' OUTPUT\n")
        try await waitFor("__HIDDEN_OUTPUT__", in: terminal)
        controller.toggleTerminal(nil)
        try require("reopening restores the same output and background task", controller.terminal.isVisible && controller.terminal.panel === panel
            && panel.terminalView === terminal && terminal.process.shellPid == shellPID && terminal.text.contains("__HIDDEN_OUTPUT__")
            && TerminalActivity.isAlive(jobPID))
        terminal.process.send("printf '\\n__RETAINED_%s__\\n' INPUT")
        controller.terminal.hide()
        controller.toggleTerminal(nil)
        terminal.process.send("\n")
        try await waitFor("__RETAINED_INPUT__", in: terminal)
        try require("hide and reopen preserve unfinished shell input", terminal.process.shellPid == shellPID && TerminalActivity.isAlive(jobPID))

        AppPreferences.shared.experimentalTerminalEnabled = false
        try require("Settings disable hides without ending retained work", !controller.terminal.isVisible && controller.terminal.panel === panel
            && panel.terminalView === terminal && terminal.process.running && TerminalActivity.isAlive(jobPID))
        controller.toggleTerminal(nil)
        try require("disabled terminal action does not reveal or replace the session", !controller.terminal.isVisible && controller.terminal.panel === panel)
        AppPreferences.shared.experimentalTerminalEnabled = true
        controller.toggleTerminal(nil)
        try require("Settings re-enable reuses the previous PTY", controller.terminal.isVisible && controller.terminal.panel === panel
            && terminal.process.shellPid == shellPID && terminal.text.contains("__RETAINED_INPUT__"))
        panel.onClose?()
        try require("panel close control only hides the live session", !controller.terminal.isVisible && controller.terminal.panel === panel && TerminalActivity.isAlive(jobPID))

        let idleWindow = owner.newWindow(at: root, show: false)
        idleWindow.toggleTerminal(nil)
        try await requireEventually("second window loads independently") { idleWindow.browser.model.generation > 0 }

        var quitRequests = 0
        var quitSawBackground = false
        var quitSawBothSessions = false
        var nestedQuitDenied = false
        owner.terminalTaskConfirmation = { [weak owner] action, activities in
            quitRequests += 1
            quitSawBackground = action == .quit && activities.contains { $0.tasks.contains { $0.pid == jobPID } }
            quitSawBothSessions = activities.count == 2 && activities.contains { !$0.requiresConfirmation }
            nestedQuitDenied = owner?.confirmTerminalTermination() == false
            return false
        }
        try require("application quit cancellation sees hidden background tasks", owner.applicationShouldTerminate(NSApp) == .terminateCancel
            && quitSawBackground && quitRequests == 1)
        try require("quit guard aggregates busy hidden and idle visible windows", quitSawBothSessions && idleWindow.terminal.isVisible)
        try require("reentrant quit confirmation is denied without a second prompt", nestedQuitDenied && quitRequests == 1)
        try require("a later quit request can ask again after cancellation", owner.applicationShouldTerminate(NSApp) == .terminateCancel && quitRequests == 2)
        try require("cancelled quit leaves the hidden session running", !controller.terminal.isVisible && controller.terminal.panel === panel
            && terminal.process.running && TerminalActivity.isAlive(jobPID))
        controller.tabs.newTab(at: next)
        try await requireEventually("new tab loads after cancelled quit") { controller.browser.model.generation > 0 }
        let expectedWorkspace = owner.currentWorkspaceState
        try await requireEventually("workspace autosave continues after cancelled quit") {
            if case .loaded(let saved) = application.workspace.load() { return saved == expectedWorkspace }
            return false
        }
        try require("hidden navigation preserves the session directory", panel.folders.shellFolder == root
            && panel.folders.destination == next && terminal.process.shellPid == shellPID)
        owner.terminalTaskConfirmation = { action, activities in action == .quit && activities.contains(where: \.requiresConfirmation) }
        try require("quit approval guard does not itself destroy sessions", owner.confirmTerminalTermination()
            && controller.terminal.panel === panel && terminal.process.running && TerminalActivity.isAlive(jobPID))

        var closeRequests = 0
        var closeSawBackground = false
        var nestedCloseDenied = false
        controller.terminal.taskConfirmation = { [weak controller, weak window] action, activities in
            closeRequests += 1
            closeSawBackground = action == .closeWindow && activities.contains { $0.tasks.contains { $0.pid == jobPID } }
            if let window { nestedCloseDenied = controller?.windowShouldClose(window) == false }
            return false
        }
        window.performClose(nil)
        try require("window close cancellation checks hidden background tasks", closeSawBackground && closeRequests == 1
            && owner.windowControllers.contains { $0 === controller } && controller.terminal.panel === panel && TerminalActivity.isAlive(jobPID))
        try require("reentrant window close is denied without a second prompt", nestedCloseDenied && closeRequests == 1)
        controller.terminal.taskConfirmation = { action, activities in action == .closeWindow && activities.contains(where: \.requiresConfirmation) }
        window.performClose(nil)
        try await requireEventually("approved close removes the window and retained terminal") {
            !owner.windowControllers.contains { $0 === controller } && controller.terminal.panel == nil && panel.terminalView == nil
        }
        try await requireEventually("approved close ends and reaps its shell and background task") {
            !TerminalActivity.isAlive(shellPID) && !TerminalActivity.isAlive(jobPID) && !terminal.process.running && terminal.process.childfd == -1
        }
        try require("approved session shutdown leaves no unreaped shell", isReaped(shellPID))

        // The remaining window exercises natural exit rather than synthesizing
        // a delegate callback. Ending the shell still preserves its output.
        guard let endedPanel = idleWindow.terminal.panel else { throw SmokeFailure("\(checkPrefix)second panel remains owned") }
        let endedTerminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 240))
        endedPanel.installTerminal(endedTerminal, in: root)
        endedTerminal.process.startPlainShell(home: root)
        endedTerminal.process.send("set +H; stty -echo; printf '\\n__ENDED_%s__\\n' READY\n")
        try await waitFor("__ENDED_READY__", in: endedTerminal)
        endedTerminal.process.send("printf '\\n__RETAINED_%s__\\n' OUTPUT; exit\n")
        try await requireEventually("natural shell exit preserves final output") {
            !endedTerminal.process.running && endedPanel.state == .ended && endedTerminal.text.contains("__RETAINED_OUTPUT__")
        }
        idleWindow.toggleTerminal(nil)
        idleWindow.toggleTerminal(nil)
        try require("ended-session terminal actions preserve the original view and final output", idleWindow.terminal.isVisible
            && endedPanel.terminalView === endedTerminal && !endedTerminal.process.running && endedTerminal.text.contains("__RETAINED_OUTPUT__")
            && hasNoFooterButton(idleWindow))
    }

    private static func hasNoFooterButton(_ controller: MainWindowController) -> Bool {
        controller.tabs.pages.flatMap(\.panes).allSatisfy { pane in
            !pane.statusBar.subviews.contains { $0 is NSButton }
        }
    }

    private static func confirmationChecks() throws {
        let busy = TerminalActivitySnapshot(tasks: [.init(pid: 42, name: "sleep\u{1b}", isStopped: false)], informationUnavailable: false)
        for action in [TerminalTaskConfirmation.Action.quit, .closeWindow, .restart] {
            let alert = TerminalTaskConfirmation.makeAlert(action: action, activities: [busy])
            try require("\(action) confirmation defaults to Cancel", alert.buttons.count == 2 && alert.buttons[0].title == "Cancel"
                && alert.buttons[0].keyEquivalent == "\r" && alert.buttons[1].keyEquivalent.isEmpty && alert.buttons[1].hasDestructiveAction)
            try require("\(action) confirmation identifies hidden tasks without raw controls", alert.informativeText.contains("hidden")
                && alert.informativeText.contains("sleep") && !alert.informativeText.contains("\u{1b}"))
        }
        let unknown = TerminalActivitySnapshot(tasks: [], informationUnavailable: true)
        try require("unavailable activity information is explicit", TerminalTaskConfirmation.makeAlert(action: .quit, activities: [unknown])
            .informativeText.contains("could not be checked"))
        try require("idle sessions pass without a dialog", TerminalTaskConfirmation.confirm(action: .quit, activities: [.idle]))
        try require("headless active and unknown sessions cancel instead of opening a modal", !TerminalTaskConfirmation.confirm(action: .quit, activities: [busy])
            && !TerminalTaskConfirmation.confirm(action: .closeWindow, activities: [unknown]))
    }

    private static func backgroundPID(in terminal: LocalProcessTerminalView) -> pid_t? {
        let text = terminal.text
        guard let start = text.range(of: "__BACKGROUND_PID_"), let end = text.range(of: "__", range: start.upperBound..<text.endIndex) else { return nil }
        return pid_t(text[start.upperBound..<end.lowerBound])
    }
    @MainActor
    private static func waitFor(_ marker: String, in terminal: LocalProcessTerminalView) async throws {
        try await requireEventually("PTY receives \(marker)", detail: { terminal.text }) { terminal.text.contains(marker) }
    }
}
