import AppKit
import Darwin
import SwiftTerm
@testable import TursoraKit

/// A process on a PTY of its own, outside any view, and everything it printed.
final class PTYProbe: LocalProcessDelegate {
    private let queue: DispatchQueue?
    lazy var process = LocalProcess(delegate: self, dispatchQueue: queue)
    private(set) var output = ""

    /// `queue` receives the output and the exit callback.
    init(queue: DispatchQueue? = nil) { self.queue = queue }

    func dataReceived(slice: ArraySlice<UInt8>) { output += String(decoding: slice, as: UTF8.self) }
    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {}
    func getWindowSize() -> winsize { winsize(ws_row: 24, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0) }

    func clearOutput() { output = "" }

    /// Runs `body` beside a process that `start` launches. The process and its
    /// jobs are gone afterwards, also when a check in `body` throws: the run
    /// exits on that error, and a job that ignores the hang-up would outlive it.
    @MainActor
    static func running(_ start: (LocalProcess) -> Void,
                        _ body: (PTYProbe, TerminalActivity.Session) async throws -> Void) async throws {
        let probe = PTYProbe()
        start(probe.process)
        guard let session = TerminalActivity.Session(process: probe.process) else { throw SmokeFailure("a PTY fixture starts") }
        do { try await body(probe, session) } catch {
            await probe.process.stop(session: session)
            throw error
        }
        await probe.process.stop(session: session)
    }
}

extension LocalProcess {
    /// An interactive `/bin/sh` that reads no startup file.
    func startPlainShell(home: URL, in directory: URL? = nil) {
        startProcess(executable: "/bin/sh", args: ["-f", "-i"], environment: [
            "PATH=/usr/bin:/bin", "HOME=\(home.path)", "ENV=/dev/null", "TERM=xterm-256color", "PS1=$ "
        ], currentDirectory: (directory ?? home).path)
    }

    func send(_ text: String) { send(data: Array(text.utf8)[...]) }

    /// Returns once the process is reaped and its jobs are stopped.
    @MainActor
    func stop(session: TerminalActivity.Session? = nil) async {
        await withCheckedContinuation { continuation in
            TerminalProcessLifecycle.stop(self, session: session) { continuation.resume() }
        }
    }

    /// Whether the shell itself, and no job, reads the keyboard.
    var shellOwnsTerminal: Bool { tcgetpgrp(childfd) == shellPid }
}

extension LocalProcessTerminalView {
    /// Everything shown, scrollback included.
    var text: String { String(decoding: getTerminal().getBufferAsData(), as: UTF8.self) }
}

/// Whether a former child has been waited for, and is not left as a zombie.
func isReaped(_ pid: pid_t) -> Bool {
    var status: Int32 = 0
    return waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD
}

extension NSWindow {
    /// A window that shows `controller`, not ordered in. The size comes last
    /// because installing a controller shrinks the window to its fitting size.
    convenience init(showing controller: NSViewController, width: CGFloat, height: CGFloat) {
        self.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        contentViewController = controller
        setContentSize(NSSize(width: width, height: height))
    }
}

extension TerminalPreferences {
    /// The run's own preferences, back at their defaults. Panels and settings
    /// pages listen only to the store they were given.
    static func fresh() -> TerminalPreferences {
        let store = TerminalPreferences()
        store.reset()
        return store
    }
}

/// An application delegate with files, folder views and a workspace of its own,
/// to open windows whose terminals the suite fills. No window is ordered in.
@MainActor
final class TerminalApplication {
    let files: SmokeWorkspace
    let workspace = WorkspaceSessionStore(fileURL: nil)
    let delegate: AppDelegate

    init(_ suite: String) throws {
        files = try SmokeWorkspace(suite)
        delegate = AppDelegate(provider: SmokeFixtures.EmptyProvider(homeURL: files.root),
                               updater: AppUpdater(driver: nil, unavailableReason: "Smoke test"),
                               workspaceStore: workspace, viewPropertiesStore: files.viewProperties)
        delegate.beginWorkspaceSession(showWindows: false)
    }

    func remove() {
        for window in delegate.windowControllers {
            window.terminal.shutdown()
            window.close()
        }
        files.remove()
    }
}
