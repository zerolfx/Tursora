import AppKit

/// The address bar's editor: a text field that completes folder names inline
/// and in a list below it, and goes to what was typed.
final class PathField: NSTextField, NSTextFieldDelegate {
    /// The folder a relative path starts from, and the one an edit begins with.
    var url: URL? { didSet { if url != oldValue { cancelCompletion() } } }
    var homeURL = FileManager.default.homeDirectoryForCurrentUser { didSet { if homeURL != oldValue { cancelCompletion() } } }
    var onCommit: ((URL) -> Void)?
    /// The edit is over, for any reason; true when focus should go back to the list.
    var onEnd: ((_ returnFocus: Bool) -> Void)?

    private(set) var isEditing = false
    private var isBeginningEditing = false
    let completion = CompletionPopup()
    var completionProvider: PathCompletionProviding = PathCompletionService() {
        willSet { cancelCompletion() }
    }

    /// The candidates being listed. A key pressed meanwhile waits for them if
    /// they are going to complete the text.
    private struct Listing {
        enum Action { case accept(backward: Bool), navigate }
        let willFillInline: Bool
        var then: Action?
    }
    private var listing: Listing?
    /// A listing counts only until the edit, its text or its folder changes.
    private var completionGeneration = 0
    /// The text as the last edit left it, before any inline fill the user has
    /// not kept.
    private var lastText = ""
    /// The whole text after an inline fill and the tail left selected, until
    /// the user edits or keeps it.
    private var offeredFill: (text: String, tail: NSRange)?
    private var isFilling = false
    private var observers: [NotificationToken] = []

    private var editor: NSTextView? { currentEditor() as? NSTextView }
    var isCompletingPath: Bool { listing != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        delegate = self
        isHidden = true
        font = .systemFont(ofSize: NSFont.systemFontSize)
        cell?.sendsActionOnEndEditing = false
        refreshShortcutHint()
        observers = [
            NotificationCenter.default.observe(.tursoraShortcutsChanged, object: ShortcutStore.shared, queue: .main) { [weak self] _ in
                self?.refreshShortcutHint()
            },
            NotificationCenter.default.observe(NSTextView.didChangeSelectionNotification) { [weak self] in self?.selectionDidChange($0) },
        ]
        // The popup never takes focus. Asking for it here would end the edit:
        // the window's shared field editor reports the old session's end first.
        completion.onChoose = { [weak self] name in self?.accept(candidate: name) }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func refreshShortcutHint() {
        let key = ShortcutStore.shared.shortcut(for: ShortcutCatalog.id(for: #selector(MainWindowController.editLocation(_:))))?.displayString
        placeholderString = "Type a folder path" + (key.map { " — " + $0 } ?? "")
    }

    // MARK: - The edit

    func beginEditing() {
        // The window reuses one field editor. Acquiring it again can deliver
        // the previous session's didEndEditing synchronously to this same
        // field; that notification must not tear down the new edit session.
        isBeginningEditing = true
        defer { isBeginningEditing = false }
        let wasEditing = isEditing
        if !wasEditing {
            cancelCompletion()
            isEditing = true
            stringValue = (url?.path as NSString?)?.abbreviatingWithTildeInPath ?? ""
            isHidden = false
            lastText = stringValue
            offeredFill = nil
            superview?.needsLayout = true
            superview?.layoutSubtreeIfNeeded()
        }
        window?.makeFirstResponder(self)
        if !wasEditing { currentEditor()?.selectAll(nil) }
    }

    func endEditing(returnFocus: Bool = true) {
        guard isEditing else { return }
        cancelCompletion()
        isEditing = false
        if window?.firstResponder === currentEditor() { window?.makeFirstResponder(nil) }
        isHidden = true
        onEnd?(returnFocus)
    }

    /// Resolve the typed text and navigate. Returns false (and beeps) if it is not a folder.
    @discardableResult
    func commit(_ text: String) -> Bool {
        guard let url, let target = PathCompleter.resolveNavigationLocation(text, cwd: url, home: homeURL) else {
            NSSound.beep()
            return false
        }
        endEditing()
        onCommit?(target)
        return true
    }

    // MARK: - Completion

    /// The text the user actually typed: everything before the caret. After an
    /// inline fill the completed tail is selected, so it is excluded here.
    var typedText: String {
        guard let editor else { return stringValue }
        let range = editor.selectedRange
        return (editor.string as NSString).substring(to: min(range.location, (editor.string as NSString).length))
    }

    /// The inline-completed tail, if one is currently selected.
    var inlineCompletion: String? {
        guard let editor else { return nil }
        let range = editor.selectedRange
        let s = editor.string as NSString
        guard range.length > 0, range.location + range.length == s.length else { return nil }
        return s.substring(with: range)
    }

    /// Recompute candidates for what has been typed; fill inline when typing
    /// forward (never while deleting), and keep the list in step. A fill
    /// replaces everything after the component, so an edit inside the path
    /// only gets the list.
    func textChanged() {
        cancelCompletion()
        guard isEditing, let editor, !editor.hasMarkedText() else { return }
        // Deleting at the end leaves the beginning of what was there.
        let growing = !lastText.hasPrefix(editor.string)
        lastText = editor.string
        offeredFill = nil
        let atEnd = editor.selectedRange.location == (editor.string as NSString).length
        requestCandidates(for: typedText, fillInline: growing && atEnd)
    }

    /// Any key or click that moves the selection off a filled tail keeps the
    /// fill, so a deletion that follows is measured from there. The selection
    /// also changes while typing; the text differs then, except when an input
    /// method composes the very same one.
    private func selectionDidChange(_ note: Notification) {
        guard isEditing, !isFilling, let fill = offeredFill, let editor, note.object as? NSTextView === editor,
              !editor.hasMarkedText(), editor.string == fill.text, editor.selectedRange != fill.tail else { return }
        lastText = fill.text
        if editor.selectedRange.location == (fill.text as NSString).length { keepText(in: editor) }
    }

    /// Take the text as it stands, the caret after it, and list what is inside.
    private func keepText(in editor: NSTextView) {
        cancelCompletion()
        offeredFill = nil
        lastText = editor.string
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        requestCandidates(for: editor.string, fillInline: false)
    }

    private func cancelCompletion() {
        completionGeneration += 1
        completionProvider.cancel()
        listing = nil
        completion.hide()
    }

    private func requestCandidates(for typed: String, fillInline: Bool) {
        guard let editor, isEditing else { return }
        let generation = completionGeneration
        let original = editor.string
        let caret = editor.selectedRange
        listing = Listing(willFillInline: fillInline && !PathCompleter.splitLastComponent(typed).partial.isEmpty)
        completionProvider.request(for: typed, cwd: url ?? homeURL, home: homeURL) { [weak self, weak editor] candidates in
            guard let self, self.completionGeneration == generation else { return }
            let action = self.listing?.then
            self.listing = nil
            // A field editor is shared by a window. Matching text alone is
            // insufficient after moving the caret while a network directory is
            // still listing.
            guard let editor, self.editor === editor,
                  editor.string == original, editor.selectedRange == caret,
                  !editor.hasMarkedText(), !self.isHiddenOrHasHiddenAncestor else { return }
            self.receiveCandidates(candidates, typed: typed, fillInline: fillInline, editor: editor)
            guard let action else { return }
            let accepted = self.acceptCompletion()
            switch action {
            case .navigate: self.commit(self.stringValue)
            case .accept(let backward) where !accepted:
                // These are source-view operations, not window menu
                // actions. The action variants silently do nothing when
                // this window is not key; an asynchronous reply must keep
                // the editor and direction it was requested from.
                if backward { self.window?.selectKeyView(preceding: self) } else { self.window?.selectKeyView(following: self) }
            case .accept: break
            }
        }
    }

    private func receiveCandidates(_ candidates: [String], typed: String, fillInline: Bool, editor: NSTextView) {
        let (_, partial) = PathCompleter.splitLastComponent(typed)
        if fillInline, !partial.isEmpty, let first = candidates.first {
            fill(inline: first, replacing: partial, in: editor)
        }
        showCandidates(candidates)
    }

    private func fill(inline candidate: String, replacing partial: String, in editor: NSTextView) {
        let full = editor.string as NSString
        let caret = editor.selectedRange.location
        let start = caret - (partial as NSString).length
        guard start >= 0 else { return }
        isFilling = true
        defer { isFilling = false }
        // Replace the partial component with the candidate (real case), keep
        // the caret where it was, and select the added tail.
        let range = NSRange(location: start, length: full.length - start)
        if editor.shouldChangeText(in: range, replacementString: candidate) {
            editor.replaceCharacters(in: range, with: candidate)
            editor.didChangeText()
        }
        // A name from disk may spell the typed letters with more code units
        // (é as e and an accent), so the head is measured in the candidate.
        let head = (String(candidate.prefix(partial.count)) as NSString).length
        let tail = NSRange(location: start + head, length: (candidate as NSString).length - head)
        editor.setSelectedRange(tail)
        offeredFill = (editor.string, tail)
    }

    private func showCandidates(_ candidates: [String]) {
        guard let window, isEditing, !candidates.isEmpty else { completion.hide(); return }
        completion.show(candidates, below: window.convertToScreen(convert(bounds, to: nil)), in: window)
    }

    /// Replace the component being typed with `candidate` and move on, so the
    /// next round of candidates is that folder's children.
    private func accept(candidate: String) {
        guard let editor else { return }
        let (dir, _) = PathCompleter.splitLastComponent(typedText)
        isFilling = true
        editor.string = dir + candidate
        isFilling = false
        keepText(in: editor)
    }

    /// Accept whatever completion is on offer: the list's selection, else the inline tail.
    @discardableResult
    func acceptCompletion(backward: Bool = false) -> Bool {
        if listing != nil { return waitForListing(.accept(backward: backward)) }
        if completion.isVisible, let chosen = completion.selectedCandidate {
            accept(candidate: chosen); return true
        }
        if inlineCompletion != nil, let editor {
            keepText(in: editor)
            return true
        }
        return false
    }

    /// Leaves `action` to the listing under way, if that one is going to
    /// complete the text.
    private func waitForListing(_ action: Listing.Action) -> Bool {
        guard listing?.willFillInline == true else { return false }
        listing?.then = action
        return true
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard !isFilling else { return }
        textChanged()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            if waitForListing(.navigate) { return true }
            // Return takes the offered completion first, then navigates.
            if completion.selectedCandidate != nil || inlineCompletion != nil { acceptCompletion() }
            commit(stringValue)
            return true
        case #selector(NSResponder.insertTab(_:)):
            return acceptCompletion()
        case #selector(NSResponder.insertBacktab(_:)):
            return acceptCompletion(backward: true)
        case #selector(NSResponder.moveRight(_:)):
            return inlineCompletion != nil ? acceptCompletion() : false
        case #selector(NSResponder.moveDown(_:)):
            guard completion.isVisible else { return false }
            completion.moveSelection(by: 1); return true
        case #selector(NSResponder.moveUp(_:)):
            guard completion.isVisible else { return false }
            completion.moveSelection(by: -1); return true
        case #selector(NSResponder.cancelOperation(_:)):
            if completion.isVisible || isCompletingPath { cancelCompletion() } else { endEditing() }
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Focus left the field (clicked elsewhere): fall back to breadcrumb.
        guard !isBeginningEditing else { return }
        endEditing(returnFocus: false)
    }
}
