import AppKit
import Darwin
import SwiftTerm
@testable import TursoraKit

/// Header/delegate checks use terminal views without processes. PTY checks use
/// an isolated /bin/sh and never read the user's shell configuration.
enum TerminalSmokeTests: SmokeSuite {
    static let name = "Terminal"
    static let checkPrefix = "terminal: "

    static func run() async throws {
        let files = try SmokeWorkspace("terminal")
        defer { files.remove() }
        let directory = try files.folder("quoted ' folder; $HOME")
        launchChecks(in: directory)
        presentationChecks(in: directory)
        panelChecks(in: directory, destination: files.root)
        headerChecks(in: directory, destination: files.root)
        try await ptyChecks(in: directory, second: files.folder("quoted ' folder; $HOME/second"), home: files.root)
        try await eofBeforeExitCallback(in: files.root)
    }

    private static func launchChecks(in directory: URL) {
        let configuration = TerminalLaunchConfiguration.make(directory: directory, shell: "/bin/sh", environment: ["PATH": "/usr/bin:/bin"])
        check("directory and shell are separate argv values", configuration.arguments[3] == directory.path && configuration.arguments[4] == "/bin/sh" && !configuration.arguments[1].contains(directory.path))
        check("wrapper refuses a failed directory change", configuration.arguments[1].contains("cd -- \"$1\" || exit 1"))
        check("terminal capabilities are explicit", configuration.environment.contains("TERM=xterm-256color") && configuration.environment.contains("COLORTERM=truecolor"))
    }

    private static func presentationChecks(in directory: URL) {
        let destination = directory.appendingPathComponent("second", isDirectory: true)
        let preferences = TerminalPreferences.Configuration()
        typealias State = TerminalPanelController.State
        var folders = TerminalFolderFollowing(destination: destination)
        folders.reset(launchedIn: directory)
        check("a launch path is not claimed as the shell's own report", !State.running.detail(folders, preferences).contains("Shell folder: ") && folders.shellFolder == directory)
        check("restart destination is visible independently of shell location", State.running.actionDetail(destination: destination) == "Ends this shell and its tasks, then starts in \(destination.path)." && folders.shellFolder == directory)
        _ = folders.shellReported(destination)
        check("a reported cwd has an explicit shell label", State.running.detail(folders, preferences).hasPrefix("Shell folder: \(destination.path). "))
        check("ended sessions offer Start while preserving their status", State.ended.detail(folders, preferences) == "Session ended. Output is kept below." && State.ended.actionTitle == "Start Terminal" && State.ended.actionDetail(destination: directory) == "Starts a shell in \(directory.path).")
        let failed = State.failedToStart()
        let failure = failed.detail(folders, preferences)
        _ = folders.browserMoved(to: directory, followsBrowser: true)
        check("failed starts survive destination changes", failure == "Could not start the terminal." && failed.detail(folders, preferences) == failure && failed.actionDetail(destination: destination).contains("second"))
        check("a shell that cannot be resolved says why", State.failedToStart(reason: "No such shell").detail(folders, preferences) == "No such shell")

        let hosts: Set<String> = ["fixture-mac.local", "fixture-mac"]
        let valid = ["file:///tmp/Folder%20Name", "file://localhost/tmp/Folder%20Name", "file://FIXTURE-MAC.local/tmp/Folder%20Name"]
        check("local and known-host OSC paths decode safely", valid.allSatisfy { TerminalFolderReport.localDirectory($0, localHostNames: hosts)?.path == "/tmp/Folder Name" })
        let invalid = ["https://localhost/tmp", "file://other-mac.local/tmp", "file://user@localhost/tmp", "file://localhost:42/tmp", "file:///tmp/%00bad", "file:///tmp/name?query", "file:///tmp/name#fragment", "relative/path", "file:relative"]
        check("remote, decorated and malformed OSC paths are ignored", invalid.allSatisfy { TerminalFolderReport.localDirectory($0, localHostNames: hosts) == nil })
        check("missing cwd reports do not invent a location", TerminalFolderReport.localDirectory(nil, localHostNames: hosts) == nil)
    }

    private static func panelChecks(in directory: URL, destination: URL) {
        let controller = TerminalPanelController(initialDirectory: directory)
        _ = controller.view
        controller.followDirectory(destination)
        controller.focus()
        check("view creation and directory following never launch in smoke mode", !controller.isRunning && controller.terminalView == nil && controller.folders.destination == destination)
        controller.shutdown()
        controller.shutdown()
        check("shutdown before launch is idempotent", !controller.isRunning)
    }

    private static func headerChecks(in directory: URL, destination: URL) {
        let controller = TerminalPanelController(initialDirectory: directory, localHostNames: ["fixture-mac.local"])
        let window = NSWindow(showing: controller, width: 560, height: 180)
        defer { controller.shutdown(); window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        check("opening header never starts a shell in smoke mode", controller.terminalView == nil && !controller.isRunning)
        check("compact header exposes Start through accessibility and tooltip", controller.restartButton.accessibilityLabel() == "Start Terminal" && controller.restartButton.toolTip?.contains(directory.path) == true && controller.restartButton.title.isEmpty)

        let original = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 560, height: 120))
        controller.installTerminal(original, in: directory)
        check("view installation is separate from process launch", original.process.shellPid == 0 && !controller.isRunning)
        controller.followDirectory(destination)
        check("unsupported session keeps cwd and explains pending target in tooltip", controller.folders.shellFolder?.path == directory.path && controller.header.titleLabel.toolTip?.contains("needs zsh, bash or fish") == true && controller.restartButton.toolTip?.contains(destination.path) == true)
        controller.hostCurrentDirectoryUpdate(source: original, directory: "file://fixture-mac.local/tmp/Shell%20Folder")
        check("active source updates the accessible shell folder", controller.folders.shellFolder?.path == "/tmp/Shell Folder" && controller.header.titleLabel.toolTip?.contains("Shell folder: /tmp/Shell Folder") == true && controller.folders.destination == destination)
        controller.hostCurrentDirectoryUpdate(source: original, directory: "file://other-mac.local/tmp/Foreign")
        check("remote-host report cannot alter visible shell state", controller.folders.shellFolder?.path == "/tmp/Shell Folder")

        let replacement = LocalProcessTerminalView(frame: original.frame)
        controller.installTerminal(replacement, in: destination)
        controller.hostCurrentDirectoryUpdate(source: original, directory: "file:///tmp/Stale")
        controller.processTerminated(source: original, exitCode: 0)
        check("old view callbacks cannot replace a restarted session", controller.terminalView === replacement && controller.folders.shellFolder?.path == destination.path && controller.state == .running && original.superview == nil)
        controller.processTerminated(source: replacement, exitCode: 0)
        let ended = controller.header.titleLabel.toolTip
        controller.followDirectory(directory)
        controller.hostCurrentDirectoryUpdate(source: replacement, directory: "file:///tmp/TooLate")
        check("navigation and late cwd reports preserve natural exit", controller.header.titleLabel.toolTip == ended && ended?.contains("Session ended") == true && controller.folders.shellFolder?.path == destination.path && controller.restartButton.accessibilityLabel() == "Start Terminal")
        check("natural exit keeps output view and next target in tooltip", controller.terminalView === replacement && replacement.superview != nil && controller.restartButton.toolTip?.contains(directory.path) == true && controller.folders.destination == directory)

        window.contentView?.layoutSubtreeIfNeeded()
        let bounds = controller.view.bounds
        let actionFrame = controller.view.convert(controller.restartButton.bounds, from: controller.restartButton)
        let titleFrame = controller.view.convert(controller.header.titleLabel.bounds, from: controller.header.titleLabel)
        check("single compact header leaves more room for output", bounds.contains(actionFrame) && bounds.contains(titleFrame) && replacement.frame.height >= 145 && abs(actionFrame.midY - titleFrame.midY) < 5,
              "bounds=\(bounds) action=\(actionFrame) title=\(titleFrame) terminal=\(replacement.frame)")
        controller.shutdown()
        controller.hostCurrentDirectoryUpdate(source: replacement, directory: "file:///tmp/AfterClose")
        controller.processTerminated(source: replacement, exitCode: 1)
        check("closed panel rejects late source callbacks", controller.terminalView == nil && controller.folders.shellFolder == nil && !controller.isRunning)
    }

    @MainActor
    private static func ptyChecks(in directory: URL, second: URL, home: URL) async throws {
        try await PTYProbe.running({ $0.startPlainShell(home: home, in: directory) }) { probe, _ in
            let process = probe.process
            func received(_ marker: String) async throws {
                try await requireEventually("receives \(marker)", detail: { probe.output }) { probe.output.contains("\r\n\(marker)\r\n") }
            }
            try require("starts a real owned PTY", process.running && process.shellPid > 0 && isatty(process.childfd) == 1)
            process.send("stty -echo; test -t 0 && printf '\\n__PTY_READY__\\n'\n")
            try await received("__PTY_READY__")
            probe.clearOutput()
            process.send("pwd; cd second; pwd; printf '\\n__PTY_CD__\\n'\n")
            try await received("__PTY_CD__")
            try require("interactive pwd and cd preserve special-character initial path",
                        probe.output.contains(directory.path) && probe.output.contains(second.path))

            probe.clearOutput()
            process.send("sleep 30\n")
            try await requireEventually("child command owns the foreground PTY") { tcgetpgrp(process.childfd) > 0 && !process.shellOwnsTerminal }
            process.send("\u{3}")
            try await requireEventually("Control-C restores the shell foreground group", detail: {
                let job = tcgetpgrp(process.childfd)
                return "fg=\(job) shell=\(process.shellPid) out=\(probe.output.debugDescription) "
                    + (ignoresInterrupt(job) ? "the job inherited an ignored SIGINT: start the run in the foreground" : "the job accepts SIGINT")
            }) { process.shellOwnsTerminal }
            process.send("printf '\\n__PTY_INTERRUPT__\\n'\n")
            try await received("__PTY_INTERRUPT__")
            try require("Control-C interrupts a foreground command and returns to shell", process.running)

            let pid = process.shellPid
            await process.stop()
            try require("shutdown closes the PTY and reaps its shell", !process.running && process.childfd == -1 && isReaped(pid))
        }
    }

    /// Whether no keystroke can interrupt `pid`. A run started in the background
    /// (`nohup … &`) ignores SIGINT, and so does every job of the shells it starts.
    private static func ignoresInterrupt(_ pid: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        return sysctl(&mib, 4, &info, &size, nil, 0) == 0 && size > 0
            && info.kp_proc.p_sigignore & (sigset_t(1) << sigset_t(SIGINT - 1)) != 0
    }

    /// A shell can close its terminal before the callback that reports its exit
    /// runs. Holding the callback's queue keeps the suite between the two.
    @MainActor
    private static func eofBeforeExitCallback(in directory: URL) async throws {
        let delivery = DispatchQueue(label: "tursora-terminal-exit-regression")
        delivery.suspend()
        defer { delivery.resume() }
        let probe = PTYProbe(queue: delivery), process = probe.process
        let ready = directory.appendingPathComponent("eof-ready")
        // The shell prints nothing: output would wait for the suspended queue,
        // and the read queue would never reach EOF. It says it is ready with a file.
        process.startProcess(executable: "/bin/sh", args: ["-c", "stty -echo; : > \"$1\"; read tursora_exit; exit 0", "tursora-eof", ready.path],
                             environment: ["PATH=/usr/bin:/bin", "HOME=\(directory.path)", "ENV=/dev/null"],
                             currentDirectory: directory.path)
        let pid = process.shellPid
        var session: TerminalActivity.Session?
        defer { TerminalProcessLifecycle.stop(probe.process, session: session) }
        try await requireEventually("EOF fixture captures its shell identity while alive", detail: {
            "pid=\(pid), running=\(process.running), record=\(String(describing: TerminalActivity.readProcess(pid))), owner=\(getpid()), ready=\(FileManager.default.fileExists(atPath: ready.path))"
        }) {
            guard FileManager.default.fileExists(atPath: ready.path), let record = TerminalActivity.readProcess(pid) else { return false }
            return process.running && !record.isZombie && record.parentPID == getpid() && record.sessionID == record.pid
        }
        session = TerminalActivity.Session(process: process)
        process.send("exit\n")
        try await requireEventually("EOF precedes the suspended exit callback") {
            !process.running && TerminalActivity.readProcess(pid)?.isZombie == true
        }
        try require("unreaped zombie retains its captured birth identity", session != nil && TerminalActivity.readProcess(pid)?.identity == session?.shell)
        await process.stop(session: session)
        try require("closing after EOF still reaps the owned shell", isReaped(pid))
    }
}
