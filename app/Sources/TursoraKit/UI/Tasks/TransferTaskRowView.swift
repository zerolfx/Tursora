import AppKit

/// A single task's controls. No filesystem reads or mutations occur in this view.
final class TransferTaskRowView: AdaptiveLayerView {
    let task: TransferTask
    let titleLabel = NSTextField.heading("")
    let stateLabel = NSTextField(labelWithString: "")
    let sourceLabel = NSTextField(labelWithString: "")
    let destinationLabel = NSTextField(labelWithString: "")
    let currentItemLabel = NSTextField(labelWithString: "")
    let bytesLabel = NSTextField(labelWithString: "")
    let rateLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField.detail("", size: 11)
    let progressIndicator = NSProgressIndicator()
    private(set) lazy var pauseButton = NSButton.push("Pause", target: self, action: #selector(togglePause(_:)))
    private(set) lazy var cancelButton = NSButton.push("Cancel", target: self, action: #selector(cancel(_:)))
    let conflictLabel = NSTextField(wrappingLabelWithString: "")
    let conflictDetailLabel = NSTextField.detail("", size: 11)
    let applyToAllButton = NSButton(checkboxWithTitle: "Apply to all", target: nil, action: nil)
    let errorsLabel = NSTextField.detail("", size: 11)
    let errorsDisclosureButton = NSButton(title: "Show All Errors", target: nil, action: nil)
    private(set) var conflictButtons: [FileOperations.ConflictResolution: NSButton] = [:]
    private let conflictStack = NSStackView.column([], spacing: 8)
    private var conflictReply: ((FileOperations.ConflictDecision) -> Void)?
    private var conflictRemaining = 1
    private var showsAllErrors = false
    private let titleOverride: String?
    private let destinationDescription: String?

    init(task: TransferTask, title: String? = nil, destinationDescription: String? = nil) {
        self.task = task
        self.titleOverride = title
        self.destinationDescription = destinationDescription
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        semanticBorderColor = .separatorColor
        setAccessibilityIdentifier("transferTask-\(task.id.uuidString)")
        buildContent()
        update(task.snapshot)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var hasPendingConflict: Bool { conflictReply != nil }

    func update(_ snapshot: TransferTask.Snapshot) {
        stateLabel.stringValue = !snapshot.isTerminal && snapshot.isCancellationRequested ? "Cancelling…"
            : !snapshot.isTerminal && snapshot.isPauseRequested && snapshot.state != .paused ? "Pausing…" : Self.stateTitle(snapshot.state)
        stateLabel.textColor = snapshot.state == .failed ? .systemRed
            : snapshot.state == .partial ? .systemOrange : .secondaryLabelColor
        if snapshot.isTerminal {
            detailLabel.stringValue = "\(snapshot.successfulItems) completed · \(snapshot.skippedItems) skipped"
        } else { detailLabel.stringValue = snapshot.phaseDetail }
        let displayedFailures = showsAllErrors ? snapshot.failures : Array(snapshot.failures.prefix(3))
        errorsLabel.stringValue = displayedFailures.map {
            "\($0.url.path): \($0.error.localizedDescription)"
        }.joined(separator: "\n")
        errorsLabel.isHidden = snapshot.failures.isEmpty
        errorsDisclosureButton.isHidden = snapshot.failures.count <= 3
        errorsDisclosureButton.title = showsAllErrors ? "Show Fewer Errors" : "Show All \(snapshot.failures.count) Errors"
        let current = snapshot.isTerminal ? nil : snapshot.currentItem
        currentItemLabel.stringValue = current.map { "Current: \($0.lastPathComponent)" } ?? ""
        currentItemLabel.toolTip = current?.path
        let copied = ByteCountFormatter.string(fromByteCount: snapshot.completedBytes, countStyle: .file)
        progressIndicator.isHidden = snapshot.isTerminal || snapshot.totalBytes == 0
        if let total = snapshot.totalBytes {
            bytesLabel.stringValue = total == 0 ? "No file data to transfer"
                : "\(copied) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
            setIndeterminate(false)
            progressIndicator.maxValue = Double(max(total, 1))
            progressIndicator.doubleValue = Double(min(snapshot.completedBytes, max(total, 0)))
        } else {
            bytesLabel.stringValue = snapshot.completedBytes > 0 ? "\(copied) · total unknown" : "Total size unknown"
            setIndeterminate(!snapshot.isTerminal && snapshot.state != .paused)
        }
        if snapshot.state == .running, let rate = snapshot.bytesPerSecond, rate > 0, rate.isFinite {
            rateLabel.stringValue = "\(ByteCountFormatter.string(fromByteCount: Int64(min(rate, Double(Int64.max - 1024))), countStyle: .file))/s"
            if snapshot.totalBytes != nil, let eta = snapshot.estimatedTimeRemaining, eta.isFinite, eta >= 0 {
                rateLabel.stringValue += " · \(Self.remainingTime(eta)) remaining"
            }
        } else { rateLabel.stringValue = "" }
        pauseButton.title = snapshot.state == .paused ? "Resume" : "Pause"
        pauseButton.isEnabled = !snapshot.isCancellationRequested && (snapshot.state == .paused || (snapshot.canPause && !snapshot.isPauseRequested))
        // A worker with no pause checkpoint must not offer a button that does
        // nothing; Cancel stays available.
        pauseButton.isHidden = snapshot.isTerminal || !snapshot.supportsPause
        cancelButton.isEnabled = !snapshot.isTerminal && !snapshot.isCancellationRequested
        cancelButton.isHidden = snapshot.isTerminal
        if snapshot.isTerminal { dismissConflict() }
        conflictButtons.values.forEach { $0.isEnabled = !snapshot.isTerminal && snapshot.state != .paused && !snapshot.isCancellationRequested }
        applyToAllButton.isEnabled = !snapshot.isTerminal && snapshot.state != .paused && !snapshot.isCancellationRequested
    }

    func presentConflict(_ conflict: FileOperations.Conflict,
                         reply: @escaping (FileOperations.ConflictDecision) -> Void) {
        conflictReply = reply
        conflictRemaining = conflict.remaining
        conflictLabel.stringValue = "“\(conflict.destination.lastPathComponent)” already exists. Choose what this operation should do."
        conflictLabel.toolTip = "Incoming: \(conflict.source.path)\nExisting: \(conflict.destination.path)"
        let dates = DateFormatter()
        dates.dateStyle = .medium
        dates.timeStyle = .short
        func describe(_ prefix: String, url: URL, info: FileOperations.Conflict.Info) -> String {
            let size = info.isDirectory ? "folder" : ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file)
            let date = info.date.map { dates.string(from: $0) } ?? "unknown date"
            return "\(prefix): \(url.path)\n\(size), modified \(date)"
        }
        var descriptions = [describe("Incoming", url: conflict.source, info: conflict.sourceInfo),
                            describe("Existing", url: conflict.destination, info: conflict.destinationInfo)]
        if let incoming = conflict.sourceInfo.date, let existing = conflict.destinationInfo.date {
            if incoming > existing { descriptions.append("The incoming item is newer.") }
            else if incoming < existing { descriptions.append("The incoming item is older.") }
            else { descriptions.append("Both items were modified at the same time.") }
        }
        conflictDetailLabel.stringValue = descriptions.joined(separator: "\n")
        applyToAllButton.state = .off
        applyToAllButton.title = "Apply to all (\(conflict.remaining) items)"
        applyToAllButton.isHidden = conflict.remaining <= 1
        conflictStack.isHidden = false
        // The model supplies the cached folder check, so rendering does no I/O.
        conflictButtons[.merge]?.isHidden = !conflict.bothFolders
    }

    private func dismissConflict() {
        conflictReply = nil
        conflictStack.isHidden = true
    }

    @objc func togglePause(_ sender: Any?) {
        if task.snapshot.state == .paused { task.resume() } else { task.pause() }
        update(task.snapshot)
    }

    @objc func cancel(_ sender: Any?) {
        task.cancel()
        update(task.snapshot)
    }

    @objc private func toggleErrors(_ sender: Any?) {
        showsAllErrors.toggle()
        update(task.snapshot)
    }

    @objc private func chooseConflict(_ sender: NSButton) {
        guard let reply = conflictReply,
              let resolution = conflictButtons.first(where: { $0.value === sender })?.key else { return }
        let all = conflictRemaining > 1 && applyToAllButton.state == .on && resolution != .cancel
        dismissConflict()
        reply(.init(resolution: resolution, applyToAll: all))
        update(task.snapshot)
    }

    private func setIndeterminate(_ indeterminate: Bool) {
        if progressIndicator.isIndeterminate != indeterminate {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isIndeterminate = indeterminate
        }
        if indeterminate { progressIndicator.startAnimation(nil) }
    }

    private func buildContent() {
        titleLabel.stringValue = titleOverride ?? (task.sources.count == 1
            ? "\(task.kind.verb) “\(task.sources[0].lastPathComponent)”"
            : "\(task.kind.verb) \(task.sources.count) items")
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stateLabel.font = .systemFont(ofSize: 12, weight: .medium)
        stateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let sourceParents = Set(task.sources.map { $0.deletingLastPathComponent().path })
        sourceLabel.stringValue = sourceParents.count > 1 ? "From: \(sourceParents.count) folders"
            : task.sources.first.map { "From: \($0.deletingLastPathComponent().path)" } ?? ""
        sourceLabel.toolTip = task.sources.map(\.path).joined(separator: "\n")
        destinationLabel.stringValue = "To: \(destinationDescription ?? task.destination.path)"
        destinationLabel.toolTip = destinationDescription ?? task.destination.path
        for label in [sourceLabel, destinationLabel, currentItemLabel] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        bytesLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        bytesLabel.toolTip = "Byte counts cover file data; metadata is finalized separately."
        rateLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        rateLabel.textColor = .secondaryLabelColor
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        errorsLabel.textColor = .systemRed
        errorsLabel.isSelectable = true
        errorsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        errorsDisclosureButton.bezelStyle = .inline
        errorsDisclosureButton.controlSize = .small
        errorsDisclosureButton.target = self
        errorsDisclosureButton.action = #selector(toggleErrors(_:))
        progressIndicator.style = .bar
        progressIndicator.controlSize = .small
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 1
        pauseButton.setAccessibilityIdentifier("transferPause-\(task.id.uuidString)")
        cancelButton.setAccessibilityIdentifier("transferCancel-\(task.id.uuidString)")
        let titleRow = NSStackView.row([titleLabel, NSView(), stateLabel])
        let amountRow = NSStackView.row([bytesLabel, NSView(), rateLabel])
        let controlRow = NSStackView.row([detailLabel, NSView(), pauseButton, cancelButton])

        conflictLabel.font = .systemFont(ofSize: 12, weight: .medium)
        conflictLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        conflictDetailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let conflictActionRow = NSStackView.row([], spacing: 6)
        for (title, resolution) in [("Keep Both", FileOperations.ConflictResolution.keepBoth),
                                    ("Merge", .merge), ("Skip", .skip), ("Stop", .cancel), ("Replace", .replace)] {
            let button = NSButton.push(title, target: self, action: #selector(chooseConflict(_:)))
            button.controlSize = .small
            button.hasDestructiveAction = resolution == .replace
            button.setAccessibilityIdentifier("transferConflict-\(title)-\(task.id.uuidString)")
            conflictButtons[resolution] = button
            conflictActionRow.addArrangedSubview(button)
        }
        let separator = NSBox.separator()
        conflictStack.isHidden = true
        [separator, conflictLabel, conflictDetailLabel, applyToAllButton, conflictActionRow].forEach(conflictStack.addArrangedSubview)
        conflictStack.stretch([separator, conflictLabel, conflictDetailLabel])

        let stack = NSStackView.column([titleRow, sourceLabel, destinationLabel, currentItemLabel, progressIndicator, amountRow,
                                        controlRow, errorsLabel, errorsDisclosureButton, conflictStack], spacing: 7)
        pinToEdges(stack, insets: NSEdgeInsets(top: 13, left: 14, bottom: 13, right: 14))
        stack.stretch(stack.arrangedSubviews)
    }

    static func stateTitle(_ state: TransferTask.State) -> String {
        switch state {
        case .preparing: return "Preparing…"
        case .running: return "Transferring"
        case .paused: return "Paused"
        case .waitingForConflict: return "Needs a decision"
        case .finishing: return "Finishing…"
        case .completed: return "Completed"
        case .cancelled: return "Cancelled"
        case .partial: return "Partially completed"
        case .failed: return "Failed"
        }
    }

    static func remainingTime(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "less than a second" }
        if seconds < 60 { return "about \(Int(seconds.rounded(.up)))s" }
        if seconds < 3600 { return "about \(Int((seconds / 60).rounded(.up)))m" }
        return "about \(Int(min((seconds / 3600).rounded(.up), 9999)))h"
    }
}
