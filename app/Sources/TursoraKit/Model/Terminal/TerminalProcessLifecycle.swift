import Foundation
import Darwin
import SwiftTerm

/// SwiftTerm cancels its exit monitor in terminate(). Explicit shutdown owns
/// reaping; repeated callers share the same completion barrier.
enum TerminalProcessLifecycle {
    private final class Stop {
        var completions: [() -> Void] = []
        var finished = false
    }
    private static let stops = NSMapTable<LocalProcess, Stop>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static var pendingStops = 0
    private static var allStoppedCompletions: [() -> Void] = []

    static func whenAllStopped(completion: @escaping () -> Void) {
        if pendingStops == 0 { completion() }
        else { allStoppedCompletions.append(completion) }
    }

    static func stop(_ process: LocalProcess, session supplied: TerminalActivity.Session? = nil,
                     completion: (() -> Void)? = nil) {
        if let previous = stops.object(forKey: process) {
            if previous.finished { completion?() }
            else if let completion { previous.completions.append(completion) }
            return
        }
        let stop = Stop()
        if let completion { stop.completions.append(completion) }
        stops.setObject(stop, forKey: process)
        pendingStops += 1
        // Once SwiftTerm has ended, shellPid may already belong to someone
        // else. Only a birth identity captured while live can authorize it.
        let session = supplied ?? (process.running ? TerminalActivity.Session(process: process) : nil)
        let initial = session?.ownedProcesses() ?? []
        let pid = process.shellPid
        var status: Int32 = 0
        var childState: pid_t = -1
        if TerminalActivity.ownsShell(TerminalActivity.readProcess(pid), expected: session?.shell) {
            repeat { childState = waitpid(pid, &status, WNOHANG) } while childState < 0 && errno == EINTR
        }
        for record in initial where record.pid != pid && !record.isZombie {
            TerminalActivity.signal(record, SIGHUP)
            if record.isStopped { TerminalActivity.signal(record, SIGCONT) }
        }
        if childState == 0 {
            // No delayed call to terminate(): it signals shellPid without a
            // birth-time check. Here waitpid still proves direct ownership,
            // and the main-queue SwiftTerm monitor cannot race this call.
            process.terminate()
        }
        let needsReap = childState == 0
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (initial.isEmpty ? 0 : 0.15)) { [process] in
            let latest = session?.ownedProcesses() ?? []
            let targets = Dictionary((initial + latest).map { ($0.identity, $0) }, uniquingKeysWith: { _, latest in latest }).values
            for record in targets where record.pid != pid && !record.isZombie { TerminalActivity.signal(record, SIGKILL) }
            if needsReap {
                if let shell = TerminalActivity.readProcess(pid), TerminalActivity.ownsShell(shell, expected: session?.shell) {
                    TerminalActivity.signal(shell, SIGKILL)
                }
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
            _ = process
            DispatchQueue.main.async {
                stop.finished = true
                pendingStops -= 1
                let callbacks = stop.completions
                stop.completions.removeAll()
                callbacks.forEach { $0() }
                if pendingStops == 0 {
                    let barriers = allStoppedCompletions
                    allStoppedCompletions.removeAll()
                    barriers.forEach { $0() }
                }
            }
        }
    }
}
