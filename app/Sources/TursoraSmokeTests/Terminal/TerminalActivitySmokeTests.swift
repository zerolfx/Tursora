import AppKit
import Darwin
import SwiftTerm
@testable import TursoraKit

/// Real task fixtures run in isolated shells without user startup files. The
/// separate session suite covers the window's retain/hide/confirmation path.
enum TerminalActivitySmokeTests: SmokeSuite {
    static let name = "Terminal activity"
    static let checkPrefix = "terminal activity: "

    static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("terminal-activity")
        defer { try? FileManager.default.removeItem(at: root) }
        pureChecks()
        try shellNameChecks(root)
        await restartCancellationChecks(root)
        try await jobChecks(root)
        try await execChecks(root)
        try await scriptShellChecks(root)
        try await orphanChecks(root)
    }

    @MainActor
    private static func restartCancellationChecks(_ root: URL) async {
        let panel = TerminalPanelController(initialDirectory: root)
        panel.installTerminal(LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 500, height: 120)), in: root)
        var launches: [URL] = []
        panel.restartSession { launches.append($0) }
        var finalShutdownFinished = false
        panel.shutdown { finalShutdownFinished = true }
        await expectEventually("explicit shutdown completes while an earlier restart is pending") { finalShutdownFinished }
        check("close or quit suppresses a pending restart launch", launches.isEmpty && panel.terminalView == nil && !panel.isRunning)

        let replacement = TerminalPanelController(initialDirectory: root)
        replacement.installTerminal(LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 500, height: 120)), in: root)
        replacement.restartSession { launches.append($0) }
        await expectEventually("an uncancelled restart launches once after cleanup") { launches.count == 1 }
        check("restart retains the requested destination through asynchronous cleanup", launches == [root])
        replacement.shutdown()
    }

    private static func pureChecks() {
        typealias Record = TerminalActivity.ProcessRecord
        let shell = TerminalActivity.Identity(pid: 710001, startedSeconds: 100, startedMicroseconds: 2)
        func record(_ pid: Int32, _ parent: Int32, _ session: Int32, _ name: String,
                    status: Int32 = SRUN, seconds: UInt64 = 101) -> Record {
            Record(identity: pid == shell.pid && seconds == 101 ? shell : .init(pid: pid, startedSeconds: seconds, startedMicroseconds: 2),
                   parentPID: parent, sessionID: session, name: name, status: UInt32(status))
        }
        let idle = record(shell.pid, getpid(), shell.pid, "sh")
        let foreground = record(710002, shell.pid, shell.pid, "sleep")
        let background = record(710003, shell.pid, shell.pid, "worker")
        let stopped = record(710004, shell.pid, shell.pid, "editor", status: SSTOP)
        let orphan = record(710005, 1, shell.pid, "nohup")
        let changedSession = record(710006, background.pid, 710006, "child")
        let detached = record(710007, 1, 710007, "detached")
        let zombie = record(710008, shell.pid, shell.pid, "finished", status: SZOMB)
        let unrelated = record(710009, getpid(), getpgrp(), "unrelated")
        let members = TerminalActivity.Session.members(of: shell, in: [idle, foreground, background, stopped, orphan, changedSession, detached, zombie, unrelated])
        let activity = TerminalActivity.Session.classify(shell: shell, members: members, shellNames: ["sh"], informationUnavailable: false)
        check("classifier includes foreground, background, stopped, orphan and descendant jobs", Set(activity.tasks.map(\.pid)) == Set([foreground.pid, background.pid, stopped.pid, orphan.pid, changedSession.pid]))
        check("classifier identifies stopped work and excludes unrelated sessions and zombies", activity.tasks.filter(\.isStopped).map(\.pid) == [stopped.pid] && activity.requiresConfirmation)
        check("idle interactive shell does not require confirmation", !TerminalActivity.Session.classify(shell: shell, members: [idle], shellNames: ["sh"], informationUnavailable: false).requiresConfirmation)
        check("unavailable relevant process information requires confirmation", TerminalActivity.Session.classify(shell: shell, members: [idle], shellNames: ["sh"], informationUnavailable: true).requiresConfirmation)
        let exec = record(shell.pid, getpid(), shell.pid, "sleep")
        check("exec'ed command at shell PID is active work", TerminalActivity.Session.classify(shell: shell, members: [exec], shellNames: ["sh"], informationUnavailable: false).tasks.map(\.pid) == [shell.pid])
        let reused = record(shell.pid, getpid(), shell.pid, "sh", seconds: 999)
        check("reused leader PID cannot transfer ownership to a different process", TerminalActivity.Session.members(of: shell, in: [reused, foreground]).isEmpty)
        check("shutdown requires the captured birth identity before signalling or reaping a child", TerminalActivity.ownsShell(idle, expected: shell) && !TerminalActivity.ownsShell(reused, expected: shell) && !TerminalActivity.ownsShell(idle, expected: nil))
        check("unreadable leader metadata cannot be mistaken for an idle session", TerminalActivity.Session.missingShellInformation(shell: shell, table: .init(records: [], unavailablePIDs: [shell.pid], isComplete: true), shellIsAlive: true))
        check("missing live leader remains unknown even if enumeration claims completeness", TerminalActivity.Session.missingShellInformation(shell: shell, table: .init(records: [], unavailablePIDs: [], isComplete: true), shellIsAlive: true))
        guard let current = TerminalActivity.readProcess(getpid()) else { fail("own process metadata is available") }
        let stale = Record(identity: .init(pid: current.pid, startedSeconds: current.identity.startedSeconds + 1, startedMicroseconds: current.identity.startedMicroseconds), parentPID: current.parentPID, sessionID: current.sessionID, name: current.name, status: current.status)
        check("signal helper rejects the app and mismatched birth identities", !TerminalActivity.signal(current, 0) && !TerminalActivity.signal(stale, 0))
    }

    /// A configured shell may run under another name than its path suggests.
    private static func shellNameChecks(_ root: URL) throws {
        let binary = root.appendingPathComponent("oils-for-unix"), link = root.appendingPathComponent("osh")
        let long = root.appendingPathComponent("a-very-long-shell-executable-name-over-31-bytes")
        let script = root.appendingPathComponent("script-shell")
        for url in [binary, long] { try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: url) }
        try Data("#!/usr/bin/env python3\n".utf8).write(to: script)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)
        let linked = TerminalActivity.Session.idleShellNames(for: link.path)
        check("a symlinked shell is idle under its own name and its target's", linked.names == ["osh", "oils-for-unix"] && !linked.isScript, "\(linked)")
        let truncated = TerminalActivity.Session.idleShellNames(for: long.path)
        check("a long shell name is also recognised as the kernel shortens it",
              truncated.names.contains("a-very-long-shell-executable-na") && !truncated.isScript, "\(truncated)")
        let interpreted = TerminalActivity.Session.idleShellNames(for: script.path)
        check("a script is known to run under its interpreter's name", interpreted.isScript, "\(interpreted)")
        check("a missing shell file is not a script", !TerminalActivity.Session.idleShellNames(for: root.path + "/missing").isScript)

        let shell = TerminalActivity.Identity(pid: 710101, startedSeconds: 100, startedMicroseconds: 2)
        func record(_ identity: TerminalActivity.Identity, _ name: String, status: Int32 = SRUN) -> TerminalActivity.ProcessRecord {
            .init(identity: identity, parentPID: getpid(), sessionID: shell.pid, name: name, status: UInt32(status))
        }
        let child = record(.init(pid: 710102, startedSeconds: 101, startedMicroseconds: 2), "worker")
        func tasks(_ members: [TerminalActivity.ProcessRecord]) -> [pid_t] {
            TerminalActivity.Session.classify(shell: shell, members: members, shellNames: interpreted.names,
                                              shellNameIsUnknown: interpreted.isScript, informationUnavailable: false).tasks.map(\.pid)
        }
        check("an idle script shell is not a task under its interpreter's name", tasks([record(shell, "Python")]).isEmpty)
        check("a script shell's jobs and a stopped script shell still are",
              tasks([record(shell, "Python"), child]) == [child.pid] && tasks([record(shell, "Python", status: SSTOP)]) == [shell.pid])
    }

    @MainActor
    private static func jobChecks(_ root: URL) async throws {
        try await withIdleShell(in: root) { probe, session in
            let process = probe.process
            try require("real idle PTY shell does not warn", !session.snapshot().requiresConfirmation)
            process.send("/bin/sleep 30\n")
            try await requireEventually("foreground job is detected independently of shell PID") {
                !process.shellOwnsTerminal && session.snapshot().tasks.contains { $0.name == "sleep" }
            }
            process.send("\u{1a}")
            try await requireEventually("Control-Z leaves a stopped task at an idle shell prompt") {
                process.shellOwnsTerminal && session.snapshot().tasks.contains(where: \.isStopped)
            }
            process.send("bg\nprintf '\\n__BACKGROUND_READY__\\n'\n")
            try await requireEventually("background job continues while shell owns the foreground") {
                probe.output.contains("\r\n__BACKGROUND_READY__\r\n") && process.shellOwnsTerminal
                    && session.snapshot().tasks.contains { $0.name == "sleep" && !$0.isStopped }
            }
            process.send("/bin/sh -c 'trap \"\" HUP; /bin/sleep 30' &\nprintf '\\n__HUP_IGNORED__\\n'\n")
            try await requireEventually("additional HUP-ignoring background work starts") {
                probe.output.contains("\r\n__HUP_IGNORED__\r\n") && session.snapshot().tasks.filter { $0.name == "sleep" }.count >= 2
            }

            let sentinel = Process()
            sentinel.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sentinel.arguments = ["30"]
            try sentinel.run()
            defer { if sentinel.isRunning { sentinel.terminate() }; sentinel.waitUntilExit() }
            let members = session.ownedProcesses().filter { !$0.isZombie }
            let shellPID = process.shellPid
            var firstFinished = false
            var secondFinished = false
            var allFinished = false
            TerminalProcessLifecycle.stop(process, session: session) { firstFinished = true }
            TerminalProcessLifecycle.stop(process, session: session) { secondFinished = true }
            TerminalProcessLifecycle.whenAllStopped { allFinished = true }
            try require("duplicate callers and the global shutdown barrier wait for cleanup", !firstFinished && !secondFinished && !allFinished)
            try await requireEventually("owned shell shutdown and all completion barriers finish") { firstFinished && secondFinished && allFinished }
            try await requireEventually("foreground and HUP-ignoring background jobs all stop") { members.allSatisfy(noLongerRunning) }
            try require("shutdown does not signal an unrelated sibling process", sentinel.isRunning && kill(sentinel.processIdentifier, 0) == 0)
            try require("shutdown reaps only its direct shell child", isReaped(shellPID) && process.childfd == -1 && !process.running)
        }
    }

    @MainActor
    private static func execChecks(_ root: URL) async throws {
        try await withIdleShell(in: root) { probe, session in
            let shell = session.shell
            probe.process.send("exec /bin/sleep 30\n")
            try await requireEventually("real exec preserves shell PID but still requires confirmation") {
                tcgetpgrp(probe.process.childfd) == shell.pid
                    && session.snapshot().tasks.contains { $0.pid == shell.pid && $0.name == "sleep" }
            }
            await probe.process.stop(session: session)
            try require("exec'ed command is reaped during confirmed shutdown", TerminalActivity.readProcess(shell.pid) == nil)
        }
    }

    @MainActor
    private static func scriptShellChecks(_ root: URL) async throws {
        // tail stands in for an interpreter that no list of shells names.
        let script = root.appendingPathComponent("idle-script-shell")
        try "#!/usr/bin/tail -f\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        try await PTYProbe.running({
            $0.startProcess(executable: script.path, args: [], environment: ["PATH=/usr/bin:/bin"], currentDirectory: root.path)
        }) { probe, unnamed in
            try await requireEventually("a script shell runs under its interpreter's name") {
                TerminalActivity.readProcess(probe.process.shellPid)?.name == "tail"
            }
            let session = TerminalActivity.Session(process: probe.process, expectedShell: script.path)!
            try require("an idle script shell needs no confirmation once it is the configured one",
                        unnamed.snapshot().requiresConfirmation && !session.snapshot().requiresConfirmation, "\(session.snapshot().tasks)")
        }
    }

    @MainActor
    private static func orphanChecks(_ root: URL) async throws {
        try await withIdleShell(in: root) { probe, session in
            probe.process.send("/bin/sh -c 'trap \"\" HUP; /bin/sleep 30' &\nprintf '\\n__ORPHAN_READY__\\n'\n")
            try await requireEventually("orphan fixture owns HUP-ignoring work") {
                probe.output.contains("\r\n__ORPHAN_READY__\r\n") && session.snapshot().tasks.contains { $0.name == "sleep" }
            }
            let jobs = session.ownedProcesses().filter { $0.pid != session.shell.pid && !$0.isZombie }
            probe.process.send("exit\n")
            try await requireEventually("shell can exit while a background task retains the PTY session") {
                TerminalActivity.readProcess(session.shell.pid) == nil && session.snapshot().requiresConfirmation
            }
            await probe.process.stop(session: session)
            try await requireEventually("natural shell exit does not abandon retained session jobs") { jobs.allSatisfy(noLongerRunning) }
        }
    }

    private static func noLongerRunning(_ record: TerminalActivity.ProcessRecord) -> Bool {
        guard let current = TerminalActivity.readProcess(record.pid) else { return true }
        return current.identity != record.identity || current.isZombie
    }

    @MainActor
    private static func withIdleShell(in root: URL, _ body: (PTYProbe, TerminalActivity.Session) async throws -> Void) async throws {
        try await PTYProbe.running({ $0.startPlainShell(home: root) }) { probe, session in
            probe.process.send("stty -echo; printf '\\n__ACTIVITY_READY__\\n'\n")
            try await requireEventually("controlled shell is ready") { probe.output.contains("\r\n__ACTIVITY_READY__\r\n") }
            try await body(probe, session)
        }
    }
}
