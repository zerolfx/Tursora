import AppKit
@testable import TursoraKit

enum PathCompletionSmokeTests: SmokeSuite {
    static var checkPrefix: String { "path completion: " }

    static func run(completion: @escaping () -> Void) {
        Task { @MainActor in
            candidateOrder()
            await serviceBehaviour()
            do {
                try folderResolution()
                try await editorBehaviour()
                try await editsKeepTheText()
                try await exactNames()
                try await deadLink()
            }
            catch { fail("editor fixture", error.localizedDescription) }
            completion()
        }
    }

    private static func candidateOrder() {
        func candidates(_ names: [String], hidden: String? = nil, for partial: String) -> [String] {
            PathCompleter.completions(in: names.map { PathCompleter.DirectoryEntry(name: $0, isHidden: $0 == hidden) }, partial: partial)
        }
        let siblings = candidates(["Proj-site", "Proj 2", "Proj_old", "Proj.bak", "Proj (1)", "Proj"], for: "proj")
        check("a folder typed in full precedes its longer-named siblings",
              siblings.first == "Proj/" && siblings.count == 6, "\(siblings)")
        let full = candidates(["Lib", "Lib Backup"], hidden: "Lib", for: "lib")
        check("a hidden folder typed in full is offered first", full == ["Lib/", "Lib Backup/"], "\(full)")
        check("a hidden folder is not offered before that",
              candidates(["Lib", "Lib Backup"], hidden: "Lib", for: "Li") == ["Lib Backup/"])

        // Following a link can wait on another volume, so only a link that may
        // be offered is followed.
        var followed: [String] = []
        let links = ["Link", "Link to a file", "Other link", "Hidden link"].map {
            PathCompleter.DirectoryEntry(name: $0, isHidden: $0 == "Hidden link", link: URL(fileURLWithPath: "/fixture/" + $0))
        }
        func offered(for partial: String) -> [String] {
            followed = []
            return PathCompleter.completions(in: links + [PathCompleter.DirectoryEntry(name: "Link-old", isHidden: false)], partial: partial) {
                followed.append($0.lastPathComponent)
                return $0.lastPathComponent != "Link to a file"
            }
        }
        check("a link to a folder is offered under its own name, first when typed in full",
              offered(for: "link") == ["Link/", "Link-old/"] && followed == ["Link", "Link to a file"], "followed \(followed)")
        check("a link whose name does not match is not followed", offered(for: "Link-") == ["Link-old/"] && followed.isEmpty, "followed \(followed)")
        check("nor is a hidden one that is not offered", offered(for: "Hid").isEmpty && followed.isEmpty, "followed \(followed)")

        // A link on a dead volume gives no answer at all.
        func unanswered(for partial: String) -> [String] {
            PathCompleter.completions(in: links + [PathCompleter.DirectoryEntry(name: "Link-old", isHidden: false)], partial: partial) { _ in nil }
        }
        check("a link that gives no answer is left out", unanswered(for: "Lin") == ["Link-old/"], "\(unanswered(for: "Lin"))")
        check("but not when its whole name is typed", unanswered(for: "link") == ["Link/", "Link-old/"], "\(unanswered(for: "link"))")
    }

    /// Folders the address bar has to reach by the name they really have.
    @MainActor private static func folderResolution() throws {
        let fm = FileManager.default
        let root = try SmokeFixtures.temporaryDirectory("path-resolution").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        for name in ["Real/Child", "Reports", "Reports ", "Solo "] {
            try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let link = root.appendingPathComponent("Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("Real"))

        let inside = PathCompleter.completions(for: link.path + "/", cwd: root, home: root)
        check("a folder reached through a symlink completes its subfolders", inside == ["Child/"], "\(inside)")
        check("a relative lookup inside a symlinked folder does too",
              PathCompleter.completions(for: "Ch", cwd: link, home: root) == ["Child/"])
        // A link says nothing about what it leads to: that takes a look at the
        // target. "/tmp" is a link itself.
        for (name, target) in [("Aside", "/tmp"), ("Note", "Real/note.txt"), ("Gone", "nowhere"), ("Tool", "Real/Pack.app")] {
            try fm.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: target)
        }
        try Data().write(to: root.appendingPathComponent("Real/note.txt"))
        try fm.createDirectory(at: root.appendingPathComponent("Real/Pack.app"), withIntermediateDirectories: false)
        let offered = PathCompleter.completions(for: "", cwd: root, home: root)
        check("links to folders are completed like folders, other links are not",
              offered == ["Aside/", "Link/", "Real/", "Reports/", "Reports /", "Solo /"], "\(offered)")
        let siblings = BreadcrumbBar(frame: .zero).subfolderMenu(of: root, current: nil).items.map(\.title)
        check("the subfolder menu, built on the main thread, leaves links out",
              siblings == ["Real", "Reports", "Reports ", "Solo "], "\(siblings)")
        try fm.removeItem(at: root.appendingPathComponent("Real/Pack.app"))
        let menu = BreadcrumbBar(frame: .zero).subfolderMenu(of: link, current: nil)
        check("the subfolder menu of a symlinked folder keeps the link's own path",
              menu.items.map(\.title) == ["Child"]
                  && (menu.items.first?.representedObject as? URL)?.path == link.path + "/Child",
              "\(menu.items.map { "\($0.title): \(String(describing: $0.representedObject))" })")

        func resolved(_ text: String) -> String? {
            PathCompleter.resolveDirectory(text, cwd: root, home: root)?.lastPathComponent
        }
        check("a folder name ending in a space resolves to itself, not its trimmed sibling",
              resolved(root.path + "/Reports ") == "Reports " && resolved("Reports ") == "Reports ",
              "\(String(describing: resolved(root.path + "/Reports ")))")
        check("and without such a sibling", resolved(root.path + "/Solo ") == "Solo ")
        check("stray white space around a path is still ignored",
              resolved(root.path + "/Reports  ") == "Reports" && resolved("  " + root.path + "/Real \n") == "Real"
                  && resolved("~ ") == root.lastPathComponent)
        check("blank text names no folder", resolved(" ") == nil && resolved("") == nil)
    }

    private final class Probe {
        private let lock = NSLock()
        private var queries: [String] = []
        private var allBackground = true
        private var transformations = 0
        var paths: [String] { lock.lock(); defer { lock.unlock() }; return queries }
        var ranOffMain: Bool { lock.lock(); defer { lock.unlock() }; return allBackground }
        var matchCount: Int { lock.lock(); defer { lock.unlock() }; return transformations }
        func load(_ query: PathCompleter.DirectoryQuery) -> [PathCompleter.DirectoryEntry] {
            lock.lock()
            queries.append(query.directoryText)
            allBackground = allBackground && !Thread.isMainThread
            lock.unlock()
            return ["Alpha", "Alternative", "Beta", ".Hidden"].map {
                PathCompleter.DirectoryEntry(name: $0, isHidden: $0.hasPrefix("."))
            }
        }
        func match(_ entries: [PathCompleter.DirectoryEntry], partial: String) -> [String] {
            lock.lock()
            transformations += 1
            allBackground = allBackground && !Thread.isMainThread
            lock.unlock()
            return PathCompleter.completions(in: entries, partial: partial)
        }
    }

    @MainActor private static func serviceBehaviour() async {
        let root = URL(fileURLWithPath: "/completion-fixture", isDirectory: true)
        let probe = Probe()
        var clock: TimeInterval = 0
        let service = PathCompletionService(debounce: 0.03, cacheLifetime: 1, cacheLimit: 2,
                                            now: { clock }, loader: probe.load, matcher: probe.match)
        var results: [[String]] = []
        service.request(for: "old/A", cwd: root, home: root) { _ in fail("superseded debounce delivered") }
        service.request(for: "new/Al", cwd: root, home: root) { results.append($0) }
        await waitUntil("debounced request finishes") { results.count == 1 }
        check("typing supersedes queued enumeration", probe.paths == ["new/"])
        check("resolution, filtering and localized sorting run off main", probe.ranOffMain && probe.matchCount == 1)
        check("matching retains case-insensitive sorted directory names", results[0] == ["Alpha/", "Alternative/"])
        service.request(for: "new/Be", cwd: root, home: root) { results.append($0) }
        check("even a cache hit does not call back reentrantly", results.count == 1)
        await waitUntil("cached prefix finishes") { results.count == 2 }
        check("another prefix reuses its directory snapshot", probe.paths == ["new/"] && results[1] == ["Beta/"])
        check("cached candidates also filter and sort off main", probe.ranOffMain && probe.matchCount == 2)
        service.request(for: "new/.", cwd: root, home: root) { results.append($0) }
        await waitUntil("hidden prefix finishes") { results.count == 3 }
        check("a dot prefix reveals hidden folders from the same snapshot", results[2] == [".Hidden/"] && probe.paths.count == 1)
        clock = 2
        service.request(for: "new/A", cwd: root, home: root) { results.append($0) }
        await waitUntil("expired snapshot refreshes") { results.count == 4 }
        check("expired cache entries are listed again", probe.paths.count == 2)
        for directory in ["second/", "third/", "new/"] {
            let expected = results.count + 1
            service.request(for: directory + "A", cwd: root, home: root) { results.append($0) }
            await waitUntil("bounded cache request") { results.count == expected }
        }
        check("least-recent directory falls out of the bounded cache",
              probe.paths == ["new/", "new/", "second/", "third/", "new/"])

        let gate = WorkerGate()
        let cancelledProbe = Probe()
        let concurrent = PathCompletionService(debounce: 0, loader: { query in
            if query.directoryText == "slow/" { gate.arriveAndWait() }
            return cancelledProbe.load(query)
        })
        defer { gate.release(); concurrent.cancel(); service.cancel() }
        var staleDelivered = false
        var current: [String]?
        concurrent.request(for: "slow/A", cwd: root, home: root) { _ in staleDelivered = true }
        await waitUntil("slow worker starts") { gate.arrived }
        concurrent.request(for: "fast/B", cwd: root, home: root) { current = $0 }
        await waitUntil("new directory completes while old worker is blocked") { current != nil }
        check("a blocked directory does not prevent a newer result", current == ["Beta/"])
        gate.release()
        await waitUntil("old worker exits") { cancelledProbe.paths.contains("slow/") }
        await drainMainQueue()
        check("in-flight stale enumeration never delivers", !staleDelivered)
    }

    /// Intentionally delivers even cancelled callbacks: both the service and
    /// the editor must reject stale work, including a reused field editor.
    private final class ControlledProvider: PathCompletionProviding {
        private(set) var callbacks: [([String]) -> Void] = []
        func request(for text: String, cwd: URL, home: URL, completion: @escaping ([String]) -> Void) {
            callbacks.append(completion)
        }
        func cancel() {}
        func deliver(_ index: Int, _ candidates: [String]) { callbacks[index](candidates) }
    }

    @MainActor private static func type(_ text: String, in bar: BreadcrumbBar) {
        guard let editor = bar.textField.currentEditor() as? NSTextView else { fail("has a native field editor") }
        editor.string = text
        editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        bar.textChanged()
    }

    @MainActor private static func editorBehaviour() async throws {
        let root = try SmokeFixtures.temporaryDirectory("path-completion")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Alpha", "Alternative", "Beta"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let bar = BreadcrumbBar(frame: NSRect(x: 0, y: 60, width: 640, height: BreadcrumbBar.height))
        let controlled = ControlledProvider()
        bar.completionProvider = controlled
        bar.homeURL = root
        bar.url = root
        window.contentView?.addSubview(bar)
        window.makeKeyAndOrderFront(nil)
        bar.beginEditing()
        type("Al", in: bar)
        type("Bet", in: bar)
        controlled.deliver(0, ["Alpha/"])
        check("a stale prefix cannot overwrite newer typing", bar.textField.stringValue == "Bet" && !bar.completion.isVisible)
        controlled.deliver(1, ["Beta/"])
        check("current result fills only the selected suffix",
              bar.textField.stringValue == "Beta/" && bar.typedText == "Bet" && bar.inlineCompletion == "a/")
        type("B", in: bar)
        controlled.deliver(2, ["Beta/"])
        check("deleting does not refill inline", bar.textField.stringValue == "B" && bar.inlineCompletion == nil)
        type("Al", in: bar)
        let editor = bar.textField.currentEditor() as! NSTextView
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        controlled.deliver(3, ["Alpha/"])
        check("moving the caret rejects an otherwise current result", editor.string == "Al" && !bar.completion.isVisible)

        type("Al", in: bar)
        bar.endEditing(returnFocus: false)
        bar.beginEditing()
        type("Al", in: bar)
        controlled.deliver(4, ["Alternative/"])
        check("reopening an identical draft rejects the old edit session", bar.textField.stringValue == "Al" && !bar.completion.isVisible)
        controlled.deliver(5, ["Alpha/", "Alternative/"])
        check("the reopened editor receives its own result", bar.inlineCompletion == "pha/")

        type("Bet", in: bar)
        check("Tab is consumed while its lookup is pending", bar.acceptCompletion())
        controlled.deliver(6, ["Beta/"])
        check("pending Tab accepts the folder without leaving focus",
              bar.textField.stringValue == "Beta/" && bar.inlineCompletion == nil && bar.isEditing)
        controlled.deliver(7, [])
        check("accepted folder requests its children", !bar.isCompletingPath && !bar.completion.isVisible)

        type("Al", in: bar)
        _ = bar.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        controlled.deliver(8, ["Alpha/"])
        check("Escape withdraws a pending popup", bar.isEditing && !bar.completion.isVisible && bar.textField.stringValue == "Al")
        type("Al", in: bar)
        bar.url = root.appendingPathComponent("Beta")
        controlled.deliver(9, ["Alpha/"])
        check("a changed browsing context invalidates completion", !bar.completion.isVisible && bar.textField.stringValue == "Al")
        bar.url = root

        var navigated: URL?
        bar.onNavigate = { navigated = $0 }
        type("A", in: bar)
        controlled.deliver(10, ["Alpha/", "Alternative/"])
        _ = bar.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))
        check("Down selects the first candidate", bar.completion.selectedCandidate == "Alpha/")
        _ = bar.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        check("Return accepts the selected directory and navigates",
              navigated?.lastPathComponent == "Alpha" && !bar.isEditing && !bar.completion.isVisible)
        controlled.deliver(11, ["Late/"])
        check("navigation rejects the pending child popup", !bar.completion.isVisible && !bar.isEditing)

        bar.beginEditing()
        type("Beta/", in: bar)
        _ = bar.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        check("Return on a complete directory does not wait for or enter its first child",
              navigated?.lastPathComponent == "Beta" && !bar.isEditing)
        controlled.deliver(12, ["Child/"])
        check("the completed path rejects its cancelled child lookup", !bar.completion.isVisible)

        // Native key-loop direction must survive waiting for a lookup that
        // ultimately offers no completion. Text fields are focusable even
        // when the user's Full Keyboard Access preference excludes buttons.
        let before = NSTextField(frame: NSRect(x: 10, y: 15, width: 200, height: 22))
        let after = NSTextField(frame: NSRect(x: 320, y: 15, width: 200, height: 22))
        window.contentView?.addSubview(before)
        window.contentView?.addSubview(after)
        before.nextKeyView = bar.textField
        bar.textField.nextKeyView = after
        after.nextKeyView = before
        for backward in [false, true] {
            bar.beginEditing()
            let callback = controlled.callbacks.count
            type("Missing", in: bar)
            let command = backward ? #selector(NSResponder.insertBacktab(_:)) : #selector(NSResponder.insertTab(_:))
            check("pending \(backward ? "Backtab" : "Tab") waits for its candidate lookup",
                  bar.control(bar.textField, textView: editor, doCommandBy: command))
            controlled.deliver(callback, [])
            let expected = backward ? before : after
            let focused = !bar.isEditing && expected.currentEditor() != nil && window.firstResponder === expected.currentEditor()
            check("empty \(backward ? "Backtab" : "Tab") result preserves native focus direction",
                  focused, focused ? "" : "editing=\(bar.isEditing), key=\(window.isKeyWindow), responder=\(String(describing: window.firstResponder)), addressEditor=\(bar.textField.currentEditor() != nil), beforeEditor=\(before.currentEditor() != nil), afterEditor=\(after.currentEditor() != nil)")
        }
    }

    @MainActor private static func editingBar(at url: URL, provider: PathCompletionProviding) -> (NSWindow, BreadcrumbBar) {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let bar = BreadcrumbBar(frame: NSRect(x: 0, y: 60, width: 640, height: BreadcrumbBar.height))
        bar.completionProvider = provider
        bar.url = url
        window.contentView?.addSubview(bar)
        window.makeKeyAndOrderFront(nil)
        bar.beginEditing()
        return (window, bar)
    }

    /// Nothing the user typed, kept or just deleted may be changed by a lookup.
    @MainActor private static func editsKeepTheText() async throws {
        let root = try SmokeFixtures.temporaryDirectory("path-editing").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Beta", "Reports", "Reports "] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let controlled = ControlledProvider()
        let (window, bar) = editingBar(at: root, provider: controlled)
        defer { window.close() }
        guard let editor = bar.textField.currentEditor() as? NSTextView else { fail("editing has a native field editor") }
        func deliver(_ candidates: [String]) { controlled.deliver(controlled.callbacks.count - 1, candidates) }
        func end() -> NSRange { NSRange(location: (editor.string as NSString).length, length: 0) }

        // A real click on the popup's second row, through its own window.
        type("Al", in: bar)
        deliver(["Alpha/", "Alternative/"])
        guard let popup = window.childWindows?.first else { fail("the candidate list is a child window") }
        let row = bar.completion.geometryForTesting.firstRow
        let before = controlled.callbacks.count
        if let click = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: row.midX, y: row.midY - row.height),
                                          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: popup.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
            popup.sendEvent(click)
        }
        check("clicking a candidate fills it in and keeps editing",
              bar.isEditing && !bar.textField.isHidden && bar.textField.stringValue == "Alternative/"
                  && editor.selectedRange == end() && window.firstResponder === editor,
              "editing=\(bar.isEditing), text=\(editor.string), selection=\(editor.selectedRange)")
        check("and lists the chosen folder's children", bar.isCompletingPath && controlled.callbacks.count == before + 1)

        // Names come back from the disk decomposed; typing is precomposed.
        bar.beginEditing()
        for (typed, name, next, rest) in [("\u{e9}", "\u{e9}t\u{e9}", "t", "\u{e9}/"), ("\u{d55c}", "\u{d55c}\u{ae00}", "\u{ae00}", "/")] {
            type(typed, in: bar)
            let candidate = name.decomposedStringWithCanonicalMapping + "/"
            deliver([candidate])
            check("completing \(name) leaves the typed letter before the caret",
                  bar.typedText == typed && bar.inlineCompletion == String((name + "/").dropFirst()),
                  "typed=\(bar.typedText.debugDescription), tail=\(String(describing: bar.inlineCompletion))")
            editor.insertText(next, replacementRange: NSRange(location: NSNotFound, length: 0))
            check("typing on into \(name) keeps every letter", editor.string == typed + next, editor.string.debugDescription)
            deliver([candidate])
            check("and completes the rest of \(name)", bar.inlineCompletion == rest, String(describing: bar.inlineCompletion))
        }

        bar.endEditing(returnFocus: false)

        // An edit inside the path: there is text after the caret to keep. The
        // sibling folders that match the edited name are only listed.
        bar.url = root.appendingPathComponent("Beta/Child")
        let head = root.path as NSString, tail = "/Beta/Child", name = root.lastPathComponent
        let edited = NSRange(location: head.length - 4, length: 4)
        for replacement in ["", head.substring(with: NSRange(location: edited.location, length: 1))] {
            bar.beginEditing()
            check("editing starts from the current path", editor.string == head as String + tail, editor.string)
            editor.setSelectedRange(edited)
            if replacement.isEmpty { editor.deleteBackward(nil) }
            else { editor.insertText(replacement, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            let expected = head.substring(to: edited.location) + replacement + tail
            check("nothing waits for a completion that will not be filled in",
                  bar.isCompletingPath && !bar.acceptCompletion() && editor.string == expected, editor.string)
            deliver([name + "/"])
            check("\(replacement.isEmpty ? "deleting" : "typing over") a selection inside the path keeps the rest of it",
                  editor.string == expected && bar.inlineCompletion == nil && bar.completion.isVisible, editor.string)
            editor.setSelectedRange(end())
            editor.deleteBackward(nil)
            deliver(["Child/"])
            check("and a later Backspace at the end stays deleted",
                  editor.string == String(expected.dropLast()) && bar.inlineCompletion == nil, editor.string)
            bar.endEditing(returnFocus: false)
        }

        // The first edit of a session can be a deletion.
        bar.url = root.appendingPathComponent("Beta")
        bar.beginEditing()
        editor.setSelectedRange(end())
        editor.deleteBackward(nil)
        deliver(["Beta/"])
        check("the first Backspace is not undone by a completion",
              editor.string.hasSuffix("/Bet") && bar.inlineCompletion == nil, editor.string)
        editor.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
        deliver(["Beta/"])
        check("typing forward again completes", editor.string.hasSuffix("/Beta/") && bar.inlineCompletion == "/", editor.string)
        editor.selectAll(nil)
        editor.insertText("B", replacementRange: NSRange(location: NSNotFound, length: 0))
        deliver(["Beta/"])
        check("typing over the whole path completes at once", editor.string == "Beta/" && bar.inlineCompletion == "eta/", editor.string)

        // Whatever moves the caret past a fill keeps it, as the right arrow
        // does: the deletion that follows is the user's and stays. The commands
        // are the ones StandardKeyBinding.dict gives these keys, and
        // moveToEndOfLine: is what End is usually bound to by hand.
        func press(at character: Int, _ edge: KeyPath<NSRect, CGFloat>, offset: CGFloat) {
            guard let layout = editor.layoutManager, let container = editor.textContainer else { return }
            let glyph = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(location: character, length: 1),
                                                                             actualCharacterRange: nil), in: container)
            let point = editor.convert(NSPoint(x: editor.textContainerOrigin.x + glyph[keyPath: edge] + offset, y: editor.bounds.midY), to: nil)
            let events = [NSEvent.EventType.leftMouseDown, .leftMouseUp].compactMap {
                NSEvent.mouseEvent(with: $0, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            guard events.count == 2 else { return }
            NSApp.postEvent(events[1], atStart: false)          // ends the press the text view tracks
            editor.mouseDown(with: events[0])
        }
        func command(_ name: String) -> () -> Void { { editor.doCommand(by: NSSelectorFromString(name)) } }
        func offer(_ name: String) {
            type("", in: bar)
            type("Al", in: bar)
            deliver(["Alpha/", "Alphabet/"])
            check("a fill is offered before \(name)", editor.string == "Alpha/" && bar.inlineCompletion == "pha/", editor.string)
        }
        for (name, move) in [
            ("\u{2192}", command("moveRight:")), ("\u{2318}\u{2192}", command("moveToRightEndOfLine:")),
            ("\u{2325}\u{2192}", command("moveWordRight:")), ("\u{2303}E", command("moveToEndOfParagraph:")),
            ("moveToEndOfDocument:", command("moveToEndOfDocument:")), ("a rebound End", command("moveToEndOfLine:")),
            ("a click past the text", { press(at: 5, \.maxX, offset: 20) }),
        ] {
            offer(name)
            let lookups = controlled.callbacks.count
            move()
            check("\(name) keeps the fill and asks for the folder's children once",
                  editor.selectedRange == end() && editor.string == "Alpha/" && !bar.completion.isVisible
                      && controlled.callbacks.count == lookups + 1,
                  "\(editor.string) \(editor.selectedRange), \(controlled.callbacks.count - lookups) lookups")
            editor.deleteBackward(nil)
            deliver(["Alpha/", "Alphabet/"])
            check("Backspace after \(name) is not undone by the next lookup",
                  editor.string == "Alpha" && bar.inlineCompletion == nil, editor.string)
        }

        // Through the middle of the fill first, and with the stock End, which
        // scrolls and leaves the tail selected.
        offer("a click inside it")
        press(at: 4, \.minX, offset: 1)
        check("a click inside a fill puts the caret there", editor.selectedRange == NSRange(location: 4, length: 0), "\(editor.selectedRange)")
        editor.setSelectedRange(end())
        editor.deleteBackward(nil)
        deliver(["Alpha/", "Alphabet/"])
        check("and a deletion at the end stays too", editor.string == "Alpha" && bar.inlineCompletion == nil, editor.string)
        offer("selecting part of it")
        editor.setSelectedRange(NSRange(location: 4, length: 2))
        editor.deleteBackward(nil)
        deliver(["Alpha/", "Alphabet/"])
        check("deleting the end of a fill keeps its beginning", editor.string == "Alph" && bar.inlineCompletion == nil, editor.string)
        offer("End")
        command("scrollToEndOfDocument:")()
        check("End leaves the fill on offer", bar.inlineCompletion == "pha/" && bar.completion.isVisible, "\(editor.selectedRange)")
        editor.deleteBackward(nil)
        deliver(["Alpha/", "Alphabet/"])
        check("so Backspace removes the fill", editor.string == "Al" && bar.inlineCompletion == nil, editor.string)

        // An input method composing over the tail moves the caret as well, and
        // can spell the very text that was filled in.
        offer("composing")
        let lookups = controlled.callbacks.count
        editor.setMarkedText("pha/", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        check("composing the filled text accepts nothing",
              editor.string == "Alpha/" && editor.markedRange() == NSRange(location: 2, length: 4) && controlled.callbacks.count == lookups,
              "\(editor.string) \(editor.markedRange()), \(controlled.callbacks.count - lookups) lookups")
        editor.insertText("pha", replacementRange: NSRange(location: NSNotFound, length: 0))
        deliver(["Alpha/", "Alphabet/"])
        check("the composed text is completed like typed text", !editor.hasMarkedText() && editor.string == "Alpha/" && bar.inlineCompletion == "/",
              "\(editor.string) \(String(describing: bar.inlineCompletion))")
        editor.insertText("/", replacementRange: NSRange(location: NSNotFound, length: 0))
        deliver(["Child/"])
        check("typing the last letter of a fill leaves the caret after it and lists the folder",
              editor.string == "Alpha/" && editor.selectedRange == end() && bar.completion.candidates == ["Child/"],
              "\(editor.string) \(editor.selectedRange) \(bar.completion.candidates)")
        bar.endEditing(returnFocus: false)

        var navigated: URL?
        bar.onNavigate = { navigated = $0 }
        bar.url = root.appendingPathComponent("Reports ")
        bar.beginEditing()
        _ = bar.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        check("Return on an unedited path ending in a space stays in that folder",
              navigated?.lastPathComponent == "Reports ", String(describing: navigated))
    }

    /// One link whose volume never answers must not take the address bar with
    /// it: lookups go on, and Return opens another folder typed in full.
    @MainActor private static func deadLink() async throws {
        let root = try SmokeFixtures.temporaryDirectory("path-dead-link").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["notes", "notes-old"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in ["nas", "near"] {
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: "notes")
        }
        let volume = DispatchSemaphore(value: 0), lock = NSLock()
        var asked: [String] = [], isDead = true
        func questions(about name: String) -> Int { lock.withLock { asked.filter { $0 == name }.count } }
        let targets = LinkTargets(patience: 0.05) { link in
            let name = link.lastPathComponent
            let waits = lock.withLock { asked.append(name); return isDead && name == "nas" }
            if waits { volume.wait() }
            return true
        }
        defer { volume.signal() }
        let (window, bar) = editingBar(at: root, provider: PathCompletionService(debounce: 0, cacheLifetime: 0, matcher: {
            PathCompleter.completions(in: $0, partial: $1, isFolder: targets.leadsToFolder)
        }))
        defer { window.close() }
        var navigated: URL?
        bar.onNavigate = { navigated = $0 }
        bar.beginEditing()
        // More lookups than there are workers.
        for text in ["", "n", "ne", "n"] {
            type(text, in: bar)
            await waitUntil("a lookup for '\(text)' ends beside a dead link", timeout: 5) { !bar.isCompletingPath }
        }
        check("a dead link is asked about once and a healthy one is offered",
              questions(about: "nas") == 1 && bar.completion.candidates == ["near/", "notes/", "notes-old/"],
              "\(questions(about: "nas")) questions, \(bar.completion.candidates)")
        type("notes", in: bar)
        guard let editor = bar.textField.currentEditor() as? NSTextView else { fail("the dead link case has a native field editor") }
        _ = bar.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        await waitUntil("Return navigates beside a dead link", timeout: 5) { navigated != nil }
        check("Return beside a dead link opens the folder typed", navigated?.lastPathComponent == "notes", String(describing: navigated))

        lock.withLock { isDead = false }
        volume.signal()
        await waitUntil("a volume that answers again has its link offered again", timeout: 5) {
            targets.leadsToFolder(root.appendingPathComponent("nas")) == true
        }

        // Two lookups at once: neither takes the other's question for silence.
        let link = root.appendingPathComponent("near"), slow = LinkTargets(patience: 5) { _ in usleep(50_000); return true }
        var answers: [Bool?] = []
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            let answer = slow.leadsToFolder(link)
            lock.withLock { answers.append(answer) }
        }
        check("lookups that ask about one link together all get its answer", answers == [true, true, true, true], "\(answers)")
    }

    /// Return opens the folder that was typed, however soon it is pressed.
    @MainActor private static func exactNames() async throws {
        let root = try SmokeFixtures.temporaryDirectory("path-exact").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Proj", "Proj-site", "Link-old"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("Link").path, withDestinationPath: "Proj")
        let (window, bar) = editingBar(at: root, provider: PathCompletionService(debounce: 0))
        defer { window.close() }
        var navigated: URL?
        bar.onNavigate = { navigated = $0 }
        for (name, early) in [("Proj", false), ("Proj", true), ("Link", false), ("Link", true)] {
            navigated = nil
            bar.beginEditing()
            type(name, in: bar)
            if !early { await waitUntil("the lookup for a complete name finishes") { !bar.isCompletingPath } }
            check("the lookup for \(name) is \(early ? "still running" : "done")", bar.isCompletingPath == early)
            guard let editor = bar.textField.currentEditor() as? NSTextView else { fail("exact names have a native field editor") }
            _ = bar.control(bar.textField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            await waitUntil("Return navigates") { navigated != nil }
            check("Return \(early ? "during" : "after") the lookup opens \(name), the folder typed in full",
                  navigated?.lastPathComponent == name, String(describing: navigated))
        }
    }
}
