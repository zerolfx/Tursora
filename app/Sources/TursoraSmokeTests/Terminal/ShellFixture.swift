import AppKit
import SwiftTerm
@testable import TursoraKit

/// A real shell with an owned HOME, started the way the panel starts one: only
/// the startup files are the suite's. The user's shell configuration is never read.
@MainActor
final class ShellFixture {
    let suite: any SmokeChecks.Type
    let shell: String
    let files: SmokeWorkspace
    let panel: TerminalPanelController
    let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 220))
    let sync: TerminalDirectorySync
    let store = TerminalPreferences.fresh()
    private let window: NSWindow
    /// The folders the panel offered to the browser.
    var reports: [URL] = []
    /// Hands every reported folder back, as the window does when it navigates.
    var browserFollows = false

    /// `zdotdir` is a folder inside HOME that the environment names to zsh.
    init(_ suite: any SmokeChecks.Type, label: String, shell: String, zdotdir: String? = nil) throws {
        self.suite = suite
        self.shell = shell
        files = try SmokeWorkspace("shell-\(label)")
        let home = files.root
        var environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null",
                           "TERM_PROGRAM": "Tursora", "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path]
        environment["ZDOTDIR"] = zdotdir.map { home.appendingPathComponent($0).path }
        guard let sync = try TerminalDirectorySync.make(shell: shell, environment: environment) else {
            throw SmokeFailure("\(shell) has a folder integration")
        }
        self.sync = sync
        panel = TerminalPanelController(initialDirectory: home, preferences: store)
        window = NSWindow(showing: panel, width: 900, height: 260)
        panel.installTerminal(terminal, in: home)
        panel.onShellDirectoryChanged = { [weak self] url in
            guard let self else { return }
            self.reports.append(url)
            if self.browserFollows { self.panel.followDirectory(url) }
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    var home: URL { files.root }
    var output: String { terminal.text }

    func start() throws {
        panel.installDirectorySynchronization(sync, for: terminal)
        let launch = TerminalLaunchConfiguration.make(directory: home, shell: shell,
                                                      shellArguments: sync.shellArguments, environment: sync.environment)
        terminal.startProcess(executable: launch.executable, args: launch.arguments,
                              environment: launch.environment, currentDirectory: home.path)
        guard terminal.process.running else { throw SmokeFailure("\(shell) starts a real owned PTY") }
    }

    func folder(_ name: String) throws -> URL { try files.folder(name) }
    func send(_ text: String) { terminal.process.send(text) }
    func readData(_ name: String) -> Data? { try? Data(contentsOf: home.appendingPathComponent(name)) }
    func read(_ name: String) -> String? { readData(name).flatMap { String(data: $0, encoding: .utf8) } }

    /// Whether the shell answered the last request and is in `url`.
    func isSynchronized(at url: URL) -> Bool {
        panel.folders.state == .synchronized && panel.folders.shellFolder?.path == url.path
    }

    /// The suite's `requireEventually`, telling where the shell was when it gives up.
    func requireEventually(_ name: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        try await suite.requireEventually(name, timeout: timeout, detail: { state }, condition)
    }

    private var state: String {
        "shell=\(shell) folder=\(panel.folders.shellFolder?.path ?? "nil") update=\(String(describing: panel.folders.state)) "
            + "reports=\(reports.map(\.path)) output=\(output.suffix(600))"
    }

    func stop() async { await withCheckedContinuation { continuation in panel.shutdown { continuation.resume() } } }

    func remove() {
        panel.shutdown()
        window.close()
        sync.invalidate()
        files.remove()
    }
}

extension TerminalDirectorySync {
    /// The outstanding request as the shell would read it. Its number counts
    /// every request ever sent, so an unwanted earlier one cannot go unseen.
    var pendingRequest: String? {
        (try? Data(contentsOf: directory.appendingPathComponent("request")))
            .map { $0.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ") }
    }
}
