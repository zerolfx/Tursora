import AppKit
@testable import TursoraKit

/// The part of the suite that types into real shells.
@MainActor
extension TerminalShellSyncSmokeTests {
    static func shellSessions() async throws {
        try await zshSession()
        try await TypedFolderSession("zsh", shell: "/bin/zsh", startupFile: ".zshrc", startup: "PROMPT='ZCD> '\nbindkey -e\n").run()
        try await promptSession("bash", shell: "/bin/bash", prompt: "BSYNC>", startupFile: ".bash_profile",
                                startup: "PS1='BSYNC> '\nexport TURSORA_STARTUP=bash\n",
                                startupCheck: "the temporary rcfile reads the user's own bash startup file")
        try await TypedFolderSession("bash", shell: "/bin/bash", startupFile: ".bash_profile", startup: "PS1='BCD> '\n").run()
        // A startup file may make an unset variable an error.
        try await TypedFolderSession("zsh with no_unset", shell: "/bin/zsh", startupFile: ".zshrc",
                                     startup: "PROMPT='ZCD> '\nbindkey -e\nsetopt no_unset\n").run()
        try await TypedFolderSession("bash with set -u", shell: "/bin/bash", startupFile: ".bash_profile",
                                     startup: "PS1='BCD> '\nset -u\n").run()
        guard TerminalPreferences.isExecutableFile(fishPath) else {
            check("fish session skipped: \(fishPath) is not installed", true)
            return
        }
        try await promptSession("fish", shell: fishPath, prompt: "FSYNC>", startupFile: ".config/fish/config.fish",
                                startup: "set -g fish_greeting ''\nfunction fish_prompt\n    printf 'FSYNC> '\nend\nset -gx TURSORA_STARTUP fish\n",
                                startupCheck: "the init command leaves the user's own config.fish in charge")
        try await TypedFolderSession("fish", shell: fishPath, startupFile: ".config/fish/config.fish",
                                     startup: "set -g fish_greeting ''\nfunction fish_prompt\n    printf 'FCD> '\nend\n").run()
    }

    private static func zshSession() async throws {
        let fixture = try ShellFixture(self, label: "zsh", shell: "/bin/zsh")
        defer { fixture.remove() }
        try fixture.files.file(".zshrc", "PROMPT='ZSYNC> '\nPROMPT2='MORE> '\nbindkey -e\nbuiltin export TURSORA_STARTUP=zsh\n")
        try fixture.start()
        try await fixture.requireEventually("zsh reaches its own prompt in the launch folder") {
            fixture.output.contains("ZSYNC>") && fixture.panel.folders.shellFolder?.path == fixture.home.path
        }
        try await fixture.requireEventually("zsh acknowledges the launch request") {
            fixture.panel.folders.state == .synchronized
        }

        let manual = try fixture.folder("shell chose this")
        fixture.send("builtin cd -- 'shell chose this'\n")
        try await fixture.requireEventually("a cd typed in zsh reports its folder over OSC 7") {
            fixture.reports.map(\.path) == [manual.path]
        }
        try require("the OSC 7 report is the shell's real folder", fixture.panel.folders.shellFolder?.path == manual.path)

        let browsed = try fixture.folder("browser chose this")
        fixture.panel.followDirectory(browsed)
        try await fixture.requireEventually("zsh follows the browser at an idle prompt") { fixture.isSynchronized(at: browsed) }
        try require("following the browser does not bounce back into a navigation", fixture.reports.count == 1)

        let hidden = try fixture.folder("hidden cd")
        fixture.panel.view.isHidden = true
        fixture.send("builtin cd -- '../hidden cd'\n")
        try await fixture.requireEventually("a hidden panel still tracks the shell folder") {
            fixture.panel.folders.shellFolder?.path == hidden.path
        }
        try require("a hidden panel does not navigate the browser", fixture.reports.count == 1)
        fixture.panel.view.isHidden = false

        var value = fixture.store.configuration
        value.browserFollowsShell = false
        try fixture.store.set(value)
        let disabled = try fixture.folder("preference off")
        fixture.send("builtin cd -- '../preference off'\n")
        try await fixture.requireEventually("the shell folder still shows with the reverse direction off") {
            fixture.panel.folders.shellFolder?.path == disabled.path
        }
        try require("the reverse direction turned off navigates nothing", fixture.reports.count == 1)
        value.browserFollowsShell = true
        try fixture.store.set(value)

        // What the window does after a reverse navigation: it points the panel
        // at the same folder, which must not produce another report.
        fixture.panel.followDirectory(disabled)
        fixture.send("\n")
        try await fixture.requireEventually("a prompt after the browser caught up reports nothing new") {
            fixture.panel.folders.state == .synchronized
        }
        try require("browser and shell settle without a loop", fixture.reports.count == 1 && fixture.panel.folders.shellFolder?.path == disabled.path)
        try require("the user's own startup file still ran", fixture.output.contains("ZSYNC>"))
        await fixture.stop()
    }

    /// bash and fish act on a request only when they draw their next prompt.
    private static func promptSession(_ name: String, shell: String, prompt: String, startupFile: String,
                                      startup: String, startupCheck: String) async throws {
        let fixture = try ShellFixture(self, label: name, shell: shell)
        defer { fixture.remove() }
        try fixture.files.file(startupFile, startup)
        try fixture.start()
        try await fixture.requireEventually("\(name) reaches its own prompt and reports the launch folder", timeout: 25) {
            fixture.output.contains(prompt) && fixture.panel.folders.shellFolder?.path == fixture.home.path
        }
        fixture.send("printf '%s' \"$TURSORA_STARTUP\" > \"$HOME/startup\"\n")
        try await fixture.requireEventually(startupCheck) { fixture.read("startup") == name }
        if fixture.sync.kind == .fish {
            fixture.send("status is-login; and printf yes > \"$HOME/login\"\n")
            try await fixture.requireEventually("fish runs as a login shell") { fixture.read("login") == "yes" }
        }

        let browsed = try fixture.folder("browser chose this")
        fixture.panel.followDirectory(browsed)
        try await Task.sleep(nanoseconds: 400_000_000)
        try require("\(name) leaves an idle shell alone until the next prompt",
                    fixture.panel.folders.shellFolder?.path == fixture.home.path && fixture.panel.folders.state == .waiting
                    && fixture.panel.header.titleLabel.toolTip?.contains("next prompt you draw") == true)
        fixture.send("\n")
        try await fixture.requireEventually("\(name) applies the request when the next prompt is drawn") { fixture.isSynchronized(at: browsed) }
        try require("applying the browser's request does not navigate back", fixture.reports.isEmpty)

        let manual = try fixture.folder("shell chose this")
        fixture.send("builtin cd '../shell chose this'\n")
        try await fixture.requireEventually("a cd typed in \(name) reports its folder over OSC 7") {
            fixture.reports.map(\.path) == [manual.path]
        }
        // What the window does after a reverse navigation: it points the panel
        // at the same folder, which must not produce another report.
        fixture.panel.followDirectory(manual)
        fixture.send("\n")
        try await fixture.requireEventually("\(name) and the browser settle without a loop") { fixture.isSynchronized(at: manual) }
        try require("a consumed request does not undo the user's own cd", fixture.reports.count == 1)
        await fixture.stop()
    }
}

/// Folders typed at a real prompt while the browser follows them, with no
/// empty line in between: a leftover request shows at the very next prompt.
@MainActor
private final class TypedFolderSession {
    private let label: String
    private let fixture: ShellFixture
    private let one: URL, two: URL, browsed: URL
    private var probes = 0

    init(_ label: String, shell: String, startupFile: String, startup: String) throws {
        self.label = label
        fixture = try ShellFixture(TerminalShellSyncSmokeTests.self, label: label + "-typed", shell: shell)
        fixture.browserFollows = true
        try fixture.files.file(startupFile, startup)
        one = try fixture.folder("one")
        two = try fixture.folder("two")
        browsed = try fixture.folder("browsed")
    }

    func run() async throws {
        defer { fixture.remove() }
        try fixture.start()
        try await settled("the session starts in the launch folder", at: fixture.home)
        try await typedFolders()
        try await browsingAwayAndBack()
        try await requestForTheCurrentFolder()
        try await nonASCIIFolder()
        try await replacedFolders()
        try await lateReport()
        let output = fixture.output
        try require("the hook runs without an error of its own",
                    !["unbound variable", "parameter not set", "_ts_"].contains { output.contains($0) }, output)
        await fixture.stop()
    }

    // MARK: Stages. Each one starts where the one before left the shell.

    private func typedFolders() async throws {
        try await browse(to: one)
        fixture.send("cd ..\n")
        try await requireEventually("leaving a folder the browser chose moves the browser") {
            fixture.reports.map(\.path) == [fixture.home.path]
        }
        try await settled("the shell is back in the launch folder", at: fixture.home)
        fixture.send("cd one\n")
        try await settled("a typed cd leaves nothing outstanding", at: one)
        fixture.send("cd ../two\n")
        try await requireShell(in: two, "a second typed cd is not undone at its own prompt")
        try await settled("the browser follows the second cd", at: two)
        fixture.send("cd -\n")
        try await requireShell(in: one, "cd - returns to the previous folder")
        try await settled("the browser follows cd -", at: one)
    }

    private func browsingAwayAndBack() async throws {
        fixture.panel.followDirectory(browsed)
        fixture.panel.followDirectory(one)
        try await settled("browsing away and back leaves the shell where it is", at: one)
        if !appliesRequestsWhileIdle {
            try await requireEventually("the superseded request is withdrawn", timeout: 5) { pendingRequest == nil }
        }
        fixture.send("cd ../two\n")
        try await requireShell(in: two, "a cd typed after browsing away and back is not undone")
        try await settled("the browser follows that cd", at: two)
    }

    /// A request for the folder the shell is in must not become the folder
    /// cd - returns to. zsh gets one when it is busy; bash and fish when the
    /// user types the way to the browsed folder before their prompt does.
    private func requestForTheCurrentFolder() async throws {
        if appliesRequestsWhileIdle {
            try await runCommand("a command owns the terminal")
            fixture.panel.followDirectory(browsed)
            fixture.panel.followDirectory(two)
            // A shell that read the first request would really have been there.
            try await requested("only the last folder is still requested", two)
            fixture.send("\u{4}")
            try await settled("browsing away and back during a command leaves the shell where it is", at: two)
            fixture.send("cd -\n")
            try await requireShell(in: one, "cd - still knows the previous folder")
        } else {
            fixture.panel.followDirectory(browsed)
            try await requireEventually("the browsed folder is requested", timeout: 5) { pendingRequest != nil }
            fixture.send("cd ../browsed\n")
            try await settled("the typed cd answers the browser's request", at: browsed)
            fixture.send("cd -\n")
            try await requireShell(in: two, "cd - still knows the previous folder")
        }
    }

    private func nonASCIIFolder() async throws {
        let unicode = try fixture.folder("雪 é unicode")
        try await browse(to: unicode)
        fixture.send("cd ../one\n")
        try await settled("leaving a non-ASCII folder is reported", at: one)
        fixture.send("cd ../*unicode\n")
        try await requireEventually("a cd into a non-ASCII folder moves the browser") { fixture.reports.last?.path == unicode.path }
    }

    /// A folder can be replaced while the shell sits in it: built again,
    /// extracted again, or trashed and made anew. $PWD keeps naming it, but
    /// the shell is in the old one until it enters the new one.
    private func replacedFolders() async throws {
        let build = try fixture.folder("build")
        try await enter(build)
        // An idle zsh would leave with the browser and come back by itself.
        if appliesRequestsWhileIdle { try await runCommand("a command owns the terminal again") }
        fixture.panel.followDirectory(fixture.home)
        try FileManager.default.moveItem(at: build, to: fixture.home.appendingPathComponent("build before"))
        _ = try fixture.folder("build")
        try await requireShellFollows(to: build, inPlaceOf: "moved", nextPrompt: appliesRequestsWhileIdle ? "\u{4}" : "\n")

        // The same without a request from before: the browser is elsewhere.
        var separate = fixture.store.configuration
        separate.browserFollowsShell = false
        try fixture.store.set(separate)
        try await enter(build)
        try FileManager.default.removeItem(at: build)
        _ = try fixture.folder("build")
        try await requireShellFollows(to: build, inPlaceOf: "deleted", nextPrompt: appliesRequestsWhileIdle ? "" : "\n")
        separate.browserFollowsShell = true
        try fixture.store.set(separate)
    }

    private func enter(_ build: URL) async throws {
        fixture.send("cd ../one\n")
        try await settled("the shell goes to the folder before", at: one)
        fixture.send("cd ../build\n")
        try await settled("the shell enters the folder", at: build)
        // The channel looks at the reported folder on its own queue, in
        // turn. That has happened once the answered request is gone.
        fixture.sync.withdrawRequest()
        try await requireEventually("the answered request is cleared away", timeout: 5) { pendingRequest == nil }
    }

    private func requireShellFollows(to build: URL, inPlaceOf replaced: String, nextPrompt: String) async throws {
        fixture.panel.followDirectory(build)
        try await requested("the folder in place of the \(replaced) one is requested", build)
        await TerminalShellSyncSmokeTests.drainMainQueue() // The panel is told before the request can be read.
        if !appliesRequestsWhileIdle {
            let toolTip = fixture.panel.header.titleLabel.toolTip ?? ""
            try require("the header does not claim that the shell is in the new folder yet",
                        fixture.panel.folders.state == .waiting && toolTip.contains("pending"), toolTip)
        }
        fixture.send(nextPrompt)
        try await settled("the shell answers for the \(replaced) folder", at: build)
        fixture.send("printf %s here > landed\n")
        try await requireEventually("the shell enters the folder that took the place of the \(replaced) one", timeout: 10) {
            FileManager.default.fileExists(atPath: build.appendingPathComponent("landed").path)
        }
        fixture.send("cd -\n")
        try await requireShell(in: one, "cd - still knows the folder before the \(replaced) one")
    }

    /// The shell runs ahead of its own reports when several cds are pasted.
    /// One that is handled late must not send the shell back to it.
    private func lateReport() async throws {
        try await browse(to: two)
        guard let number = pendingRequest?.split(separator: " ").first.flatMap({ Int($0) }) else {
            throw SmokeFailure("\(TerminalShellSyncSmokeTests.checkPrefix)\(label): the last request is still on disk")
        }
        // A shell at its prompt could still be reporting `two`; a busy one has.
        try await runCommand("a command keeps the shell from reporting")
        await TerminalShellSyncSmokeTests.drainMainQueue()
        TerminalShellSyncSmokeTests.report(one, to: fixture.panel, from: fixture.terminal)
        try require("the browser follows a report the shell has already left behind", fixture.panel.folders.destination.path == one.path)
        fixture.panel.followDirectory(browsed)
        try await requireEventually("the browser following a report asks for nothing", timeout: 5) {
            pendingRequest == "\(number + 1) " + browsed.path
        }
    }

    // MARK: Steps

    private var appliesRequestsWhileIdle: Bool { fixture.sync.kind.appliesRequestsWhileIdle }
    private var pendingRequest: String? { fixture.sync.pendingRequest }

    private func require(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") throws {
        try TerminalShellSyncSmokeTests.require("\(label): \(name)", ok, detail())
    }

    private func requireEventually(_ name: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        try await fixture.requireEventually("\(label): \(name)", timeout: timeout, condition)
    }

    private func settled(_ name: String, at url: URL) async throws {
        try await requireEventually(name) { fixture.isSynchronized(at: url) }
    }

    private func requested(_ name: String, _ url: URL) async throws {
        try await requireEventually(name, timeout: 5) { pendingRequest?.hasSuffix(" " + url.path) == true }
    }

    /// Navigates the browser and brings the shell along: zsh applies a request
    /// at once, bash and fish need a prompt.
    private func browse(to url: URL) async throws {
        fixture.panel.followDirectory(url)
        if !appliesRequestsWhileIdle {
            try await requested("the request for \(url.lastPathComponent) is written", url)
            fixture.send("\n")
        }
        try await settled("the shell follows the browser to \(url.lastPathComponent)", at: url)
    }

    /// Asks the shell itself, rather than what it reported.
    private func requireShell(in url: URL, _ name: String) async throws {
        probes += 1
        let file = "where-\(probes)"
        fixture.send("printf %s \"$PWD\" > \"$HOME/\(file)\"\n")
        try await requireEventually(name) { fixture.read(file) == url.path }
    }

    /// Keeps the shell busy until it is sent an end of file.
    private func runCommand(_ name: String) async throws {
        fixture.send("cat\n")
        try await requireEventually(name, timeout: 10) { !fixture.terminal.process.shellOwnsTerminal }
    }
}
