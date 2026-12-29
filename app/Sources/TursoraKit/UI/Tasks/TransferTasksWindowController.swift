import AppKit

/// The nonmodal File Operations window: a row for each task of the center, which
/// keeps the work going whether this window is open or not.
final class TransferTasksWindowController: NSWindowController {
    static let shared = TransferTasksWindowController(center: .shared)

    private let center: TransferTaskCenter
    private var presentedFailures = Set<UUID>()
    private let rowsStack = NSStackView.column([], spacing: 12)
    private let summaryLabel = NSTextField.heading("No file operations")
    private(set) lazy var clearFinishedButton = NSButton.push("Clear Finished", target: self, action: #selector(clearFinished(_:)))
    private let emptyLabel = NSTextField.detail("Copies, moves, duplicates and ZIP extractions appear here. Each operation has its own controls.", size: 13)
    private let scrollView = NSScrollView.vertical(FlippedView(), fillsViewport: false)

    private var rows: [TransferTaskRowView] { rowsStack.arrangedSubviews.compactMap { $0 as? TransferTaskRowView } }
    var displayedTaskIDs: [UUID] { rows.map(\.task.id) }
    private(set) var taskPresentationCount = 0
    private(set) var lastPresentedTaskID: UUID?

    init(center: TransferTaskCenter) {
        self.center = center
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 690, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "File Operations"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 600, height: 330)
        super.init(window: window)
        window.center()
        buildContent()
        center.onRefresh = { [weak self] in self?.showTasks() }
        showTasks()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Called on main with the task's original window, before starting its worker.
    func track(_ task: TransferTask, ownerWindow: NSWindow? = nil,
               title: String? = nil, destinationDescription: String? = nil) {
        precondition(Thread.isMainThread)
        guard row(for: task.id) == nil else { return }
        let row = TransferTaskRowView(task: task, title: title, destinationDescription: destinationDescription)
        rowsStack.insertArrangedSubview(row, at: 0)
        rowsStack.stretch([row])
        center.track(task, owner: ownerWindow)
        // Fast operations should not steal focus. A conflict always opens the
        // inspector immediately, while longer transfers become visible shortly.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, weak task] in
            guard let self, let task, !task.snapshot.isTerminal else { return }
            self.show(activate: false, revealing: task.id)
        }
    }

    func row(for taskID: UUID) -> TransferTaskRowView? { rows.first { $0.task.id == taskID } }

    /// The reply is deliberately asynchronous: one task's conflict must never
    /// block another task's Pause, Resume, Cancel, or conflict controls.
    func resolveConflict(for task: TransferTask, conflict: FileOperations.Conflict,
                         reply: @escaping (FileOperations.ConflictDecision) -> Void) {
        precondition(Thread.isMainThread)
        guard !task.snapshot.isTerminal else {
            reply(.init(resolution: .cancel))
            return
        }
        if row(for: task.id) == nil { track(task) }
        row(for: task.id)?.presentConflict(conflict, reply: reply)
        show(activate: true, revealing: task.id)
    }

    func show() { show(activate: true) }

    /// `failed` is for a task a refresh has just found failed: the window comes
    /// in front of the others, and nothing is refreshed again.
    private func show(activate: Bool, revealing taskID: UUID? = nil, failed: Bool = false) {
        precondition(Thread.isMainThread)
        if !failed { center.refresh() }
        if let taskID {
            taskPresentationCount += 1
            lastPresentedTaskID = taskID
        }
        if !RunMode.isHeadless {
            if activate {
                showWindow(nil)
                window?.makeKeyAndOrderFront(nil)
            } else if failed || window?.isVisible != true {
                window?.orderFront(nil)
            }
        }
        if let taskID, let row = row(for: taskID) {
            window?.contentView?.layoutSubtreeIfNeeded()
            scrollView.documentView?.layoutSubtreeIfNeeded()
            row.scrollToVisible(row.bounds)
        }
    }

    private func showTasks() {
        let tasks = center.tasks
        var active = 0
        var failedTaskToPresent: UUID?
        for row in rows {
            guard tasks.contains(where: { $0 === row.task }) else {
                row.removeFromSuperview()
                presentedFailures.remove(row.task.id)
                continue
            }
            let snapshot = row.task.snapshot
            row.update(snapshot)
            if !snapshot.isTerminal { active += 1 }
            else if !snapshot.failures.isEmpty, presentedFailures.insert(row.task.id).inserted, failedTaskToPresent == nil {
                // One window reveals the newest failure when several tasks
                // finish together; every failure remains in its own row.
                failedTaskToPresent = row.task.id
            }
        }
        let finished = tasks.count - active
        summaryLabel.stringValue = active > 0
            ? "\(active) active operation\(active == 1 ? "" : "s")"
            : (finished > 0 ? "\(finished) finished operation\(finished == 1 ? "" : "s")" : "No file operations")
        clearFinishedButton.isEnabled = finished > 0
        emptyLabel.isHidden = !tasks.isEmpty
        if let taskID = failedTaskToPresent {
            show(activate: false, revealing: taskID, failed: true)
        }
    }

    @objc func clearFinished(_ sender: Any?) { center.clearFinished() }

    private func buildContent() {
        guard let content = window?.contentView else { return }
        summaryLabel.setAccessibilityIdentifier("transferSummary")
        let header = NSStackView.row([summaryLabel, NSView(), clearFinishedButton], spacing: 10)
        let footer = NSTextField.detail("Operations keep running when this window closes. Reopen File Operations from the Window menu.", size: 11)
        emptyLabel.alignment = .center
        scrollView.documentView?.pinToEdges(rowsStack, insets: NSEdgeInsets(top: 4, left: 1, bottom: 8, right: 1))

        for view in [header, scrollView, footer, emptyLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            footer.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 10),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor, constant: 30),
            emptyLabel.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -30),
        ])
    }
}
