import AppKit
import Carbon

/// A key and the modifiers held with it, spelled as a menu's key equivalent.
struct Shortcut: Equatable {
    let keyEquivalent: String
    let modifierFlags: NSEvent.ModifierFlags
    static let supportedModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    init(keyEquivalent: String, modifierFlags: NSEvent.ModifierFlags) {
        var modifiers = modifierFlags.intersection(Self.supportedModifiers)
        let key = keyEquivalent == "\u{f728}" ? "\u{7f}" : keyEquivalent.lowercased()
        if keyEquivalent.lowercased() != keyEquivalent { modifiers.insert(.shift) }
        self.keyEquivalent = key
        self.modifierFlags = modifiers
    }

    var displayString: String {
        var result = ""
        for (flag, symbol): (NSEvent.ModifierFlags, String) in [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")] {
            if modifierFlags.contains(flag) { result += symbol }
        }
        let names = ["\r": "↩", "\t": "⇥", " ": "Space", "\u{1b}": "Esc", "\u{8}": "⌫", "\u{7f}": "⌦",
                     "\u{f700}": "↑", "\u{f701}": "↓", "\u{f702}": "←", "\u{f703}": "→",
                     "\u{f729}": "Home", "\u{f72b}": "End", "\u{f72c}": "Page Up", "\u{f72d}": "Page Down", "\u{f746}": "Help"]
        if let scalar = keyEquivalent.unicodeScalars.first, (0xf704...0xf726).contains(scalar.value) {
            return result + "F" + String(scalar.value - 0xf703)
        }
        return result + (names[keyEquivalent] ?? keyEquivalent.uppercased())
    }

    /// Why no command in `context` can have this shortcut, whatever the others have.
    func error(in context: ShortcutContext) -> String? {
        guard keyEquivalent.count == 1, let scalar = keyEquivalent.unicodeScalars.first,
              scalar.value >= 32 || [8, 9, 13, 27].contains(scalar.value), scalar.value != 0xfffd else {
            return "Press one key with optional Command, Control, Option or Shift modifiers."
        }
        let function = (UInt32(NSF1FunctionKey)...UInt32(NSF35FunctionKey)).contains(scalar.value)
        let contextualKey = ["\r", "\t", " ", "\u{1b}"].contains(keyEquivalent)
        if !modifierFlags.contains(.command) && !modifierFlags.contains(.control) && !function {
            guard context == .fileView && contextualKey || keyEquivalent == "\t" && modifierFlags == .option else {
                return "Include Command or Control, or use a function key. Bare Return, Space and Escape are limited to File View commands."
            }
        }
        let reserved: [(String, NSEvent.ModifierFlags)] = [
            ("`", .command), ("`", [.command, .shift]), ("/", [.command, .shift]),
            ("q", [.command, .control]), (" ", .command), (" ", .control),
        ]
        return reserved.contains { Shortcut(keyEquivalent: $0.0, modifierFlags: $0.1).isEquivalent(to: self) }
            ? "\(displayString) is reserved by macOS. Choose another shortcut." : nil
    }
}

// MARK: - Key presses

extension Shortcut {
    static func from(_ event: NSEvent) -> Self {
        let key = keyEquivalent(keyCode: event.keyCode,
            translated: event.characters(byApplyingModifiers: []),
            reported: event.charactersIgnoringModifiers, characters: event.characters)
        return Self(keyEquivalent: key, modifierFlags: event.modifierFlags)
    }

    static func keyEquivalent(keyCode: UInt16, translated: String?, reported: String?, characters: String?) -> String {
        // Fn-Delete can retain the Backspace hardware code while reporting the
        // forward-delete function character. Its reported meaning takes priority.
        if reported == "\u{f728}" || characters == "\u{f728}" { return "\u{7f}" }
        if let key = specialKeyEquivalents[Int(keyCode)] { return key }
        // Function-key text may be absent, or translation may return an empty
        // string rather than nil. A reported AppKit special character wins over
        // printable-layout retranslation; it is not an ordinary layout letter.
        if let reported, reported.unicodeScalars.count == 1,
           let scalar = reported.unicodeScalars.first, (0xf700...0xf8ff).contains(scalar.value) { return reported }
        return [translated, reported, characters].compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }

    static func eventForMenu(_ event: NSEvent) -> NSEvent {
        guard event.type == .keyDown || event.type == .keyUp else { return event }
        let key = keyEquivalent(keyCode: event.keyCode, translated: nil,
            reported: event.charactersIgnoringModifiers, characters: event.characters)
        guard key == "\u{8}" || key == "\u{7f}",
              event.characters != key || event.charactersIgnoringModifiers != key else { return event }
        return NSEvent.keyEvent(with: event.type, location: event.locationInWindow,
            modifierFlags: event.modifierFlags, timestamp: event.timestamp, windowNumber: event.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
    }

    /// HIToolbox Events.h explicitly identifies these virtual keys as layout
    /// independent. Only printable keys use the current input source's mapping.
    private static let specialKeyEquivalents: [Int: String] = {
        var keys: [Int: String] = [kVK_Return: "\r", kVK_ANSI_KeypadEnter: "\r", kVK_Tab: "\t",
            kVK_Space: " ", kVK_Delete: "\u{8}", kVK_ForwardDelete: "\u{7f}", kVK_Escape: "\u{1b}"]
        let functions = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                         kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        for (index, keyCode) in functions.enumerated() { keys[keyCode] = String(UnicodeScalar(NSF1FunctionKey + index)!) }
        for (keyCode, character) in [(kVK_LeftArrow, NSLeftArrowFunctionKey), (kVK_RightArrow, NSRightArrowFunctionKey),
            (kVK_UpArrow, NSUpArrowFunctionKey), (kVK_DownArrow, NSDownArrowFunctionKey),
            (kVK_Home, NSHomeFunctionKey), (kVK_End, NSEndFunctionKey),
            (kVK_PageUp, NSPageUpFunctionKey), (kVK_PageDown, NSPageDownFunctionKey), (kVK_Help, NSHelpFunctionKey)] {
            keys[keyCode] = String(UnicodeScalar(character)!)
        }
        return keys
    }()
}
