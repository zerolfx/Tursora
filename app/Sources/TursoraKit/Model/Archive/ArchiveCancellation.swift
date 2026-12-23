import Foundation

/// Cancels one piece of archive work: a mount, a batch, a Compress or an
/// Extract. The worker still waits for its child to exit before removing any
/// directory the child could write to.
final class ArchiveCancellation: @unchecked Sendable {
    /// Where a mount can be stopped, so the suite can stop it exactly there.
    enum Checkpoint { case storageCreated(URL), beforeExtraction, beforePublication }
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?
    private let checkpointHandler: (@Sendable (Checkpoint) -> Void)?

    init(checkpoint: (@Sendable (Checkpoint) -> Void)? = nil) { checkpointHandler = checkpoint }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let running = lock.withLock { cancelled = true; return process }
        // terminate sends a signal; it never waits for process completion.
        if let running, running.isRunning { running.terminate() }
    }

    func checkCancellation() throws {
        if isCancelled { throw ArchiveError.cancelled }
    }

    /// SIGKILL, for a child that ignored the SIGTERM `cancel` sent. Only ever a
    /// last resort before storage it may be writing into is removed.
    func kill() {
        let running = lock.withLock { process }
        if let running, running.isRunning { Darwin.kill(running.processIdentifier, SIGKILL) }
    }

    func checkpoint(_ point: Checkpoint) throws {
        try checkCancellation()
        checkpointHandler?(point)
        try checkCancellation()
    }

    func runProcess(_ child: Process) throws {
        try checkCancellation()
        try child.run()
        let shouldStop = lock.withLock { process = child; return cancelled }
        // Cancellation may arrive while Process.run is starting the child.
        if shouldStop, child.isRunning { child.terminate() }
    }

    func finishProcess(_ child: Process) {
        lock.withLock { if process === child { process = nil } }
    }
}
