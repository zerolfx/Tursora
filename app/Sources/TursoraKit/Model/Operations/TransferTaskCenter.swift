import Foundation

/// The app's running and finished file tasks. A pane or window may go away while
/// its task is running: the center keeps the task and its owner alive until the
/// worker reaches a terminal state. Main thread only.
final class TransferTaskCenter {
    static let shared = TransferTaskCenter()

    private struct Entry {
        let task: TransferTask
        /// The window the task was started from, until it ends.
        var owner: AnyObject?
        var isActive: Bool { !task.snapshot.isTerminal }
    }

    private struct Waiter {
        let ids: Set<UUID>
        let completion: () -> Void
    }

    private var entries: [Entry] = []
    private var waiters: [Waiter] = []
    private var timer: Timer?
    /// Called each time the tasks have been looked at, so their display can follow.
    var onRefresh: (() -> Void)?

    /// The newest first.
    var tasks: [TransferTask] { entries.map(\.task) }
    var hasActiveTasks: Bool { entries.contains(where: \.isActive) }
    func hasActiveTasks(ownedBy owner: AnyObject) -> Bool { entries.contains { $0.owner === owner && $0.isActive } }

    deinit { timer?.invalidate() }

    /// Called with the task's original window, before starting its worker.
    func track(_ task: TransferTask, owner: AnyObject? = nil) {
        precondition(Thread.isMainThread)
        guard !entries.contains(where: { $0.task === task }) else { return }
        entries.insert(Entry(task: task, owner: owner), at: 0)
        refresh()
        startTimer()
    }

    /// Completion means every selected worker has stopped writing, including
    /// cleanup after cancellation. App termination can safely wait on this.
    func cancelAll(completion: @escaping () -> Void) {
        cancel(entries.filter(\.isActive), completion: completion)
    }

    func cancelTasks(ownedBy owner: AnyObject, completion: @escaping () -> Void) {
        cancel(entries.filter { $0.owner === owner && $0.isActive }, completion: completion)
    }

    private func cancel(_ selected: [Entry], completion: @escaping () -> Void) {
        precondition(Thread.isMainThread)
        guard !selected.isEmpty else { DispatchQueue.main.async(execute: completion); return }
        waiters.append(Waiter(ids: Set(selected.map(\.task.id)), completion: completion))
        selected.forEach { $0.task.cancel() }
        startTimer()
        refresh()
    }

    func clearFinished() {
        // Deliver callbacks before removing their terminal task IDs.
        refresh()
        entries.removeAll { !$0.isActive }
        refresh()
    }

    /// Also for checks, which do not wait for the timer.
    func refresh() {
        precondition(Thread.isMainThread)
        var activeIDs = Set<UUID>()
        for index in entries.indices {
            if entries[index].isActive { activeIDs.insert(entries[index].task.id) } else { entries[index].owner = nil }
        }
        if activeIDs.isEmpty {
            timer?.invalidate()
            timer = nil
        }
        // Clear Finished may remove one completed member while another selected
        // task is still stopping. Missing IDs have already stopped; waiting on
        // terminal IDs that remain in the history would never finish that group.
        let ready = waiters.filter { $0.ids.isDisjoint(with: activeIDs) }
        waiters.removeAll { $0.ids.isDisjoint(with: activeIDs) }
        // Remove before calling out: termination and window-close callbacks may
        // synchronously reenter this registry.
        // AppKit must receive a termination reply after applicationShouldTerminate
        // has returned .terminateLater, even when a worker finishes in this poll.
        ready.forEach { waiter in DispatchQueue.main.async(execute: waiter.completion) }
        onRefresh?()
    }

    private func startTimer() {
        guard timer == nil, hasActiveTasks else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.refresh() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}
