import AppKit
import SwiftTerm
@testable import TursoraKit

/// The preferences, their settings page and one real PTY. The configured shell is a
/// script of the suite's own that ignores the login arguments and runs /bin/sh
/// without startup files.
enum TerminalPreferencesSmokeTests: SmokeSuite {
    static let name = "Terminal preferences"
    static let checkPrefix = "terminal preferences: "

    static func run() async throws {
        let store = TerminalPreferences()
        try modelChecks(store)
        settingsChecks(store)
        try await realSessionChecks(store)
    }

    private static func modelChecks(_ store: TerminalPreferences) throws {
        let defaults = AppDefaults.shared
        check("defaults preserve existing terminal appearance without persisting", store.configuration == .init() && defaults.object(forKey: TerminalPreferences.storageKey) == nil)
        check("system mode resolves the supplied login shell", (try? store.configuration.resolvedShell(systemShell: "/selected/shell", isExecutable: { $0 == "/selected/shell" })) == "/selected/shell")
        for path in ["zsh", "~/bin/zsh", "", "/bin/zsh\0-c", "/bin/zsh\n-c", "/" + String(repeating: "a", count: 4096)] {
            check("reject invalid shell path \(path.debugDescription.prefix(70))", TerminalPreferences.shellValidationError(path, isExecutable: { _ in true }) != nil)
        }
        check("reject a directory even when it has executable permissions", TerminalPreferences.shellValidationError("/bin") != nil)
        check("reject a shell command with arguments", TerminalPreferences.shellValidationError("/bin/sh -c true") != nil)
        check("literal shell metacharacters are valid filename characters", TerminalPreferences.shellValidationError("/tmp/quoted ' shell; $HOME", isExecutable: { _ in true }) == nil)
        check("hex colors normalize without accepting alpha or short forms", TerminalPreferences.Configuration.normalizedHex("aAbBcC") == "#AABBCC" && TerminalPreferences.Configuration.color("#123") == nil && TerminalPreferences.Configuration.color("#12345678") == nil && TerminalPreferences.Configuration.color("#GGGGGG") == nil)

        // The size field shows its value the way the system locale writes it.
        for (text, locale, size) in [("12,5", "de_DE", 12.5), ("12.5", "de_DE", 12.5), ("12.5", "en_US", 12.5), (" 16 ", "en_US", 16),
                                     ("\u{661}\u{662}", "ar_EG", 12), ("\u{661}\u{662}\u{66B}\u{665}", "ar_EG", 12.5)] {
            let parsed = TerminalPreferences.parseFontSize(text, locale: Locale(identifier: locale))
            check("font size \(text.debugDescription) is read as \(size) in \(locale)", parsed == size, String(describing: parsed))
        }
        for text in ["", "x", "12 pt"] {
            check("font size \(text.debugDescription) is not a number", TerminalPreferences.parseFontSize(text, locale: Locale(identifier: "de_DE")) == nil)
        }

        var notifications = 0
        let observer = store.notificationCenter.addObserver(forName: .tursoraTerminalPreferencesChanged, object: store, queue: nil) { _ in notifications += 1 }
        defer { store.notificationCenter.removeObserver(observer) }
        var value = store.configuration
        value.fontSize = 18
        value.theme = .custom
        value.foreground = "abcdef"
        value.background = "#112233"
        try store.set(value)
        let restored = TerminalPreferences()
        check("stored appearance round-trips into a new store", restored.configuration.fontSize == 18 && restored.configuration.theme == .custom && restored.configuration.foreground == "#ABCDEF" && restored.configuration.background == "#112233")
        try store.set(value)
        check("unchanged normalized values do not notify again", notifications == 1)
        let valid = store.configuration
        for size in [0.0, 7.0, 37.0, Double.nan, Double.infinity] {
            value = valid; value.fontSize = size
            check("reject font size \(size) without changing stored state", rejects { try store.set(value) } && store.configuration == valid)
        }
        value = valid; value.fontName = "Tursora-Nonexistent-Smoke-Font"
        check("reject an unavailable font", rejects { try store.set(value) } && store.configuration == valid)
        value = valid; value.foreground = "oops"
        check("reject invalid colors atomically", rejects { try store.set(value) } && store.configuration == valid)
        value = valid; value.shellMode = .custom; value.customShell = "/no-such-tursora-shell"
        check("reject a missing custom shell without changing appearance or shell", rejects { try store.set(value) } && store.configuration == valid)
        value = valid; value.shellMode = .custom; value.customShell = "/bin/sh"
        try store.set(value)
        check("custom shell is persisted and chosen over system shell", restored.configuration.customShell == "/bin/sh" && (try? restored.configuration.resolvedShell(systemShell: "/bin/zsh")) == "/bin/sh")
        check("launch revalidates a shell that disappeared", rejects { _ = try restored.configuration.resolvedShell(isExecutable: { _ in false }) })

        let light = NSAppearance(named: .aqua)!, dark = NSAppearance(named: .darkAqua)!
        value = .init()
        let lightBackground = value.colors(for: light).background
        let darkBackground = value.colors(for: dark).background
        check("system colors resolve under each window appearance", !sameColor(lightBackground, darkBackground))
        value.theme = .dark
        check("fixed dark palette remains stable in light appearance", sameColor(value.colors(for: light).background, value.colors(for: dark).background))
        defaults.set(Data("not JSON".utf8), forKey: TerminalPreferences.storageKey)
        check("malformed persisted data uses safe defaults", store.configuration == .init())
        store.reset()
        check("reset removes the persisted configuration", defaults.object(forKey: TerminalPreferences.storageKey) == nil)
    }

    private static func settingsChecks(_ store: TerminalPreferences) {
        let page = TerminalSettingsViewController(preferences: store)
        let second = TerminalSettingsViewController(preferences: store)
        let window = NSWindow(showing: page, width: 540, height: 660)
        defer { window.close() }
        _ = second.view
        check("system shell disables custom path controls", !page.shellPath.isEnabled && !page.applyShellButton.isEnabled && page.shellMode.indexOfSelectedItem == 0)
        page.shellMode.selectItem(at: 1)
        dispatch(page.shellMode)
        check("choosing custom shell waits for explicit Apply", page.shellPath.isEnabled && store.configuration.shellMode == .system)
        page.shellPath.stringValue = "/missing-shell"
        dispatch(page.applyShellButton)
        check("invalid shell shows an inline error and keeps saved system shell", !page.message.stringValue.isEmpty && store.configuration.shellMode == .system)
        page.shellPath.stringValue = "/bin/sh"
        dispatch(page.applyShellButton)
        check("Apply Shell saves a valid executable and updates another settings page", page.message.stringValue.isEmpty && store.configuration.shellMode == .custom && second.shellPath.stringValue == "/bin/sh" && second.shellMode.indexOfSelectedItem == 1)
        page.fontSize.stringValue = "99"
        dispatch(page.fontSize)
        check("invalid size stays editable with inline feedback", page.fontSize.stringValue == "99" && !page.message.stringValue.isEmpty && store.configuration.fontSize == 12)
        page.fontSize.stringValue = "16"
        dispatch(page.fontSize)
        check("font size action updates storage and preview", store.configuration.fontSize == 16 && page.preview.font?.pointSize == 16 && second.fontSize.doubleValue == 16)
        page.fontSize.stringValue = " 15 "
        dispatch(page.fontSize)
        check("the size field reads its text the way it is written, not as Swift source", store.configuration.fontSize == 15 && page.message.stringValue.isEmpty, page.message.stringValue)
        page.sizeStepper.doubleValue = 17
        dispatch(page.sizeStepper)
        check("font size stepper updates both settings pages", page.fontSize.doubleValue == 17 && second.fontSize.doubleValue == 17)
        if let menlo = page.fontPicker.itemTitles.firstIndex(of: "Menlo-Regular") {
            page.fontPicker.selectItem(at: menlo)
            dispatch(page.fontPicker)
            check("font menu changes the actual preview face", store.configuration.fontName == "Menlo-Regular" && page.preview.font?.fontName == "Menlo-Regular")
        }
        page.themePicker.selectItem(at: 3)
        dispatch(page.themePicker)
        check("Custom theme enables color controls", page.foregroundField.isEnabled && page.backgroundField.isEnabled && page.applyColorsButton.isEnabled)
        page.foregroundField.stringValue = "#012345"
        page.backgroundField.stringValue = "bad color"
        dispatch(page.applyColorsButton)
        check("invalid color does not partially save the valid field", store.configuration.foreground == "#E6E6E6" && !page.message.stringValue.isEmpty)
        page.backgroundField.stringValue = "#FAFBFC"
        dispatch(page.applyColorsButton)
        check("Apply Colors updates preview and second page", store.configuration.foreground == "#012345" && second.backgroundField.stringValue == "#FAFBFC" && sameColor(page.preview.backgroundColor!, TerminalPreferences.Configuration.color("#FAFBFC")!))
        page.shellPath.stringValue = "/bin/zsh"
        page.foregroundField.stringValue = "#A0B0C0"
        page.backgroundField.stringValue = "#D0E0F0"
        window.makeKeyAndOrderFront(nil)
        page.fontSize.nextKeyView = page.foregroundField
        window.makeFirstResponder(page.fontSize)
        guard let editor = window.firstResponder as? NSTextView, editor === page.fontSize.currentEditor() else {
            fail("font size acquires its actual field editor", String(describing: window.firstResponder))
        }
        editor.selectAll(nil)
        editor.insertText("14", replacementRange: NSRange(location: NSNotFound, length: 0))
        let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, characters: "\t",
                                  charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
        editor.keyDown(with: tab)
        check("typing a size then Tab commits through the actual field editor", store.configuration.fontSize == 14 && page.sizeStepper.doubleValue == 14 && page.preview.font?.pointSize == 14 && second.fontSize.doubleValue == 14 && page.fontSize.currentEditor() == nil)
        check("font commit preserves unapplied shell and custom-color drafts", page.shellPath.stringValue == "/bin/zsh" && page.foregroundField.stringValue == "#A0B0C0" && page.backgroundField.stringValue == "#D0E0F0" && store.configuration.customShell == "/bin/sh" && store.configuration.foreground == "#012345")
        window.makeFirstResponder(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        for control: NSView in [page.shellPath, page.applyShellButton, page.fontPicker, page.fontSize,
                               page.themePicker, page.foregroundField, page.backgroundField, page.applyColorsButton,
                               page.preview, page.message, page.resetButton] {
            let frame = page.view.convert(control.bounds, from: control)
            check("settings control fits 540-point page: \(type(of: control))", frame.width > 0 && frame.height > 0 && page.view.bounds.contains(frame), "bounds=\(page.view.bounds), control=\(frame)")
        }
        dispatch(page.resetButton)
        check("Restore Defaults resets other settings pages and disables custom controls", store.configuration == .init() && second.shellMode.indexOfSelectedItem == 0 && !page.foregroundField.isEnabled && !page.shellPath.isEnabled)

        // Switching the panel off in General leaves this page readable but inert.
        page.themePicker.selectItem(at: 3)
        dispatch(page.themePicker)
        page.isAvailable = false
        let gated: [NSControl] = [page.shellMode, page.shellPath, page.applyShellButton,
                                  page.terminalFollowsBrowserBox, page.browserFollowsShellBox,
                                  page.fontPicker, page.fontSize, page.sizeStepper, page.themePicker,
                                  page.foregroundField, page.backgroundField, page.applyColorsButton,
                                  page.resetButton]
        check("turning the panel off makes every Terminal control inert and says why",
              gated.allSatisfy { !$0.isEnabled } && !page.unavailableNote.isHidden,
              gated.filter(\.isEnabled).map { String(describing: type(of: $0)) }.description)
        let storedWhileOff = store.configuration
        page.resetButton.performClick(nil)
        check("a click on the inert page changes nothing", store.configuration == storedWhileOff && page.themePicker.indexOfSelectedItem == 3)
        // Even an action forced past the disabled control cannot reopen the path.
        page.shellMode.selectItem(at: 1)
        dispatch(page.shellMode)
        check("a forced action while off still cannot enable the shell path", !page.shellPath.isEnabled && !page.applyShellButton.isEnabled)
        page.isAvailable = true
        check("turning it back on restores each control's own rule and the pending draft",
              page.shellMode.isEnabled && page.resetButton.isEnabled && page.fontPicker.isEnabled
              && page.foregroundField.isEnabled && page.applyColorsButton.isEnabled
              && page.shellPath.isEnabled && page.unavailableNote.isHidden)
        check("the second page was never gated", second.shellMode.isEnabled && second.resetButton.isEnabled)
        page.resetButton.performClick(nil)
        check("Restore Defaults works again once the panel is back on",
              store.configuration == .init() && page.themePicker.indexOfSelectedItem == 0 && !page.shellPath.isEnabled)
    }

    @MainActor
    private static func realSessionChecks(_ store: TerminalPreferences) async throws {
        let files = try SmokeWorkspace("terminal-preferences")
        defer { files.remove() }
        let directory = try files.folder("quoted ' directory; $HOME")
        let shell = try files.file("controlled ' shell; $SHELL", "#!/bin/sh\nexec /bin/sh -f -i\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        var value = store.configuration
        value.shellMode = .custom
        value.customShell = shell.path
        try store.set(value)

        let controller = TerminalPanelController(initialDirectory: directory, preferences: store)
        let other = TerminalPanelController(initialDirectory: files.root, preferences: store)
        let window = NSWindow(showing: controller, width: 720, height: 300)
        let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 240))
        controller.installTerminal(terminal, in: directory)
        let otherTerminal = LocalProcessTerminalView(frame: terminal.frame)
        other.installTerminal(otherTerminal, in: files.root)
        defer {
            controller.shutdown()
            other.shutdown()
            window.close()
        }
        let configuration = try controller.launchConfiguration(in: directory, environment: [
            "PATH": "/usr/bin:/bin", "HOME": files.root.path, "ENV": "/dev/null", "PS1": "$ ",
            "TURSORA_EXPECTED_CWD": directory.resolvingSymlinksInPath().path,
        ])
        try require("configured custom executable stays a literal argv value", configuration.arguments[4] == shell.path && !configuration.arguments[1].contains(shell.path))
        terminal.startProcess(executable: configuration.executable, args: configuration.arguments,
                              environment: configuration.environment, currentDirectory: directory.path)
        try require("saved custom shell starts a real owned PTY", controller.isRunning && isatty(terminal.process.childfd) == 1)
        let pid = terminal.process.shellPid
        func received(_ marker: String) async throws {
            try await requireEventually("real PTY receives \(marker)", detail: { terminal.text }) { terminal.text.contains(marker) }
        }
        terminal.process.send("stty -echo; test -t 0 && test \"$PWD\" = \"$TURSORA_EXPECTED_CWD\" && printf '\\n__PREFERENCES_%s__\\n' READY\n")
        try await received("__PREFERENCES_READY__")

        terminal.process.send("printf '\\n__PRESERVED_%s__\\n' INPUT")
        value.fontSize = 18
        value.theme = .custom
        value.foreground = "#AABBCC"
        value.background = "#102030"
        try store.set(value)
        try require("live appearance reaches both terminals without replacing the running PTY", controller.terminalView === terminal && terminal.process.shellPid == pid && controller.isRunning && terminal.font.pointSize == 18 && otherTerminal.font.pointSize == 18 && sameColor(terminal.nativeBackgroundColor, TerminalPreferences.Configuration.color("#102030")!))
        terminal.process.send("\n")
        try await received("__PRESERVED_INPUT__")

        value.shellMode = .system
        try store.set(value)
        try require("shell preference change preserves the existing session", terminal.process.shellPid == pid && controller.isRunning && (try? controller.launchConfiguration(in: files.root).shell) == TerminalLaunchConfiguration.userShell)
        value.shellMode = .custom
        try store.set(value)
        try FileManager.default.removeItem(at: shell)
        try require("a disappeared saved shell blocks the next launch without killing the current one", rejects { _ = try controller.launchConfiguration(in: files.root) } && controller.isRunning && terminal.process.shellPid == pid)
        controller.processTerminated(source: terminal, exitCode: 0)
        let ended = controller.header.titleLabel.toolTip
        value.fontSize = 14
        try store.set(value)
        try require("appearance changes preserve the ended output and header", controller.header.titleLabel.toolTip == ended && ended?.contains("Session ended") == true && controller.state == .ended && controller.terminalView === terminal && terminal.text.contains("__PRESERVED_INPUT__"))
        await terminal.process.stop()
        try require("configured shell is reaped after explicit shutdown", isReaped(pid))
    }

    /// Names the action, since most of these controls are fields and pop-ups
    /// that the shared helper could only name by their class.
    private static func dispatch(_ control: NSControl) {
        guard let action = control.action else { fail("control action", "Missing action") }
        check("settings dispatch \(NSStringFromSelector(action))", NSApp.sendAction(action, to: control.target, from: control))
    }
    private static func sameColor(_ first: NSColor, _ second: NSColor) -> Bool {
        guard let a = first.usingColorSpace(.sRGB), let b = second.usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) < 0.002 && abs(a.greenComponent - b.greenComponent) < 0.002 && abs(a.blueComponent - b.blueComponent) < 0.002
    }
    private static func rejects(_ operation: () throws -> Void) -> Bool { do { try operation(); return false } catch { return true } }
}
