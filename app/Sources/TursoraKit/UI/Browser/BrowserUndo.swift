import AppKit

/// How every file operation of the pane ends, and how it is taken back: on the
/// window's undo manager, so that Edit ▸ Undo just works.
extension BrowserViewController {
    /// Makes what succeeded undoable, tells the other panes, lists again and only
    /// then reports what failed. `manager` is the undo manager of the window an
    /// operation that took a while was started in.
    func finish(_ outcome: FileOutcome, actionName: String, undo manager: UndoManager? = nil) {
        if let change = outcome.change { registerUndo(of: change, actionName: actionName, on: manager) }
        // A listing has to know the new names, so this comes before it.
        DirectoryChanges.post(outcome.directories, renames: outcome.change?.renames ?? [])
        if let selection = outcome.selection { reloadSelectingURLs(selection) } else { reload() }
        Alerts.report(outcome.failures)
    }

    /// Registers taking back `change`, one operation, on `manager` (default: the
    /// window's undo manager).
    ///
    /// Every file operation becomes its own undo group. Registrations arrive
    /// from async completions, and NSUndoManager's automatic per-event group
    /// can still be open from an earlier operation — observed in testing: a
    /// Copy and a later Move landed in one group and were undone together,
    /// which trashed the file the Move had just restored. So: close any stale
    /// automatic group (undo() itself does the same), then group explicitly.
    ///
    /// NSUndoManager does not retain its target, and the window's Undo outlives
    /// a closed pane or tab, so the action itself holds the pane. The entries
    /// go when the window closes. The inverse is registered on the manager the
    /// action ran on: a closed pane has no window to find it by.
    private func registerUndo(of change: FileChange, actionName: String, on manager: UndoManager?) {
        guard let undo = manager ?? view.window?.undoManager else { return }
        if !undo.isUndoing, !undo.isRedoing {
            while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        }
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: self) { [self, weak undo] _ in
            guard let undo else { return }
            do { finish(try FileOperations.undo(change), actionName: actionName, undo: undo) }
            catch {
                if let undoErrorReporter { undoErrorReporter(error) }
                else { Alerts.report(error, context: "undo \(actionName.lowercased())") }
                reload()
            }
        }
        undo.setActionName(actionName)
        undo.endUndoGrouping()
        // With groupsByEvent on, NSUndoManager wraps a top-level group of ours
        // in an event group that stays open until the run loop turns. Close it
        // now so the operation is complete and self-contained immediately.
        if !undo.isUndoing, !undo.isRedoing {
            while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        }
    }
}
