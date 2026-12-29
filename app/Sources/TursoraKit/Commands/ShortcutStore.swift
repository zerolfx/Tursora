import AppKit

extension Notification.Name {
    static let tursoraShortcutsChanged = Notification.Name("Tursora.shortcutsChanged")
}

/// One versioned map distinguishes an absent override (default) from a cleared
/// binding. Reads tolerate unknown future IDs and reject corrupt/conflicting
/// entries without executing unexpected commands or rewriting the user's data.
final class ShortcutStore {
    static let shared = ShortcutStore()
    static let defaultsKey = "keyboardShortcutOverrides.v1"
    /// The filter's key was saved here before the map existed, and still counts
    /// until the map has an entry for the filter.
    private static let legacyFilterKey = "filterShortcutKey", legacyFilterModifiers = "filterShortcutModifiers"

    private struct Binding: Codable {
        let key: String?
        let modifiers: UInt?
        var shortcut: Shortcut? {
            guard let key, let modifiers else { return nil }
            return Shortcut(keyEquivalent: key, modifierFlags: .init(rawValue: modifiers))
        }
        init(_ shortcut: Shortcut?) {
            key = shortcut?.keyEquivalent
            modifiers = shortcut?.modifierFlags.rawValue
        }
    }

    /// All that the bindings are worked out from.
    private struct Source: Equatable {
        let overrides: Data?
        let legacyFilter: Shortcut?
        let layout: ShortcutKeyboardLayout
    }

    struct Refusal: LocalizedError {
        let errorDescription: String?
    }

    private let defaults: UserDefaults
    let notificationCenter: NotificationCenter
    private var resolved: (source: Source, bindings: [String: Shortcut])?

    init(defaults: UserDefaults = AppDefaults.shared, notificationCenter: NotificationCenter = .default) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
    }

    // MARK: - Reading

    func shortcut(for id: String) -> Shortcut? { bindings[id] }

    /// `title` with the command's shortcut after it, for a tooltip.
    func hint(_ title: String, for action: Selector) -> String {
        shortcut(for: ShortcutCatalog.id(for: action)).map { "\(title) (\($0.displayString))" } ?? title
    }

    /// Asked for on every key press. What is saved is compared rather than
    /// watched, because another store can write to the same defaults.
    var bindings: [String: Shortcut] {
        var legacyFilter: Shortcut?
        if let key = defaults.string(forKey: Self.legacyFilterKey),
           let modifiers = defaults.object(forKey: Self.legacyFilterModifiers) as? NSNumber {
            legacyFilter = Shortcut(keyEquivalent: key, modifierFlags: .init(rawValue: modifiers.uintValue))
        }
        let source = Source(overrides: defaults.data(forKey: Self.defaultsKey), legacyFilter: legacyFilter, layout: .current)
        if let resolved, resolved.source == source { return resolved.bindings }
        let bindings = Self.resolve(source)
        resolved = (source, bindings)
        return bindings
    }

    private static func decode(_ data: Data?) -> [String: Binding] {
        data.flatMap { try? JSONDecoder().decode([String: Binding].self, from: $0) } ?? [:]
    }

    private static func resolve(_ source: Source) -> [String: Shortcut] {
        let entries = decode(source.overrides)
        var result: [String: Shortcut] = [:]
        var chosen = Set<String>()
        for action in ShortcutCatalog.actions {
            result[action.id] = action.defaultShortcut
            guard let entry = entries[action.id] else { continue }
            if let shortcut = entry.shortcut {
                guard shortcut.error(in: action.context) == nil else { continue }
                result[action.id] = shortcut
                chosen.insert(action.id)
            } else if entry.key == nil, entry.modifiers == nil {
                result[action.id] = nil
            }
        }
        let filterID = ShortcutCatalog.filterID
        if entries[filterID] == nil, let filter = source.legacyFilter, filter.error(in: .application) == nil,
           !ShortcutCatalog.actions.contains(where: { $0.id != filterID && $0.defaultShortcut?.isEquivalent(to: filter) == true }) {
            result[filterID] = filter
            chosen.insert(filterID)
        }
        // A malformed imported map must not create ambiguous dispatch. Revert
        // conflicting overrides together, then recheck collisions with defaults.
        while true {
            let conflicts = chosen.filter { id in
                guard let value = result[id] else { return false }
                return result.contains { $0.key != id && $0.value.isEquivalent(to: value) }
            }
            if conflicts.isEmpty { return result }
            for id in conflicts {
                result[id] = ShortcutCatalog.action(id)?.defaultShortcut
                chosen.remove(id)
            }
        }
    }

    // MARK: - Changing

    /// Why the command cannot have `shortcut`; clearing it is always allowed.
    /// `menu` adds the items that are not in the catalog, AppKit's own.
    func validationError(_ shortcut: Shortcut?, for id: String, menu: NSMenu? = nil) -> String? {
        guard let action = ShortcutCatalog.action(id) else { return "This command is unavailable." }
        guard let shortcut else { return nil }
        if let error = shortcut.error(in: action.context) { return error }
        if let conflict = bindings.first(where: { $0.key != id && $0.value.isEquivalent(to: shortcut) }),
           let other = ShortcutCatalog.action(conflict.key) {
            return "\(shortcut.displayString) is already used for \(other.category) → \(other.title). Clear or change that shortcut first."
        }
        return menu.flatMap { Self.owner(of: shortcut, besides: action, in: $0) }.map {
            "\(shortcut.displayString) is already used for \($0.title). Choose another shortcut."
        }
    }

    private static func owner(of shortcut: Shortcut, besides action: ShortcutAction, in menu: NSMenu) -> NSMenuItem? {
        // The system's own items, such as Window ▸ Fill on fn⌃F, can need the
        // Globe key, which a recorded shortcut never has. Arrows and function
        // keys carry the same flag by nature.
        func needsGlobe(_ item: NSMenuItem) -> Bool {
            item.keyEquivalentModifierMask.contains(.function)
                && item.keyEquivalent.unicodeScalars.allSatisfy { !(0xf700...0xf8ff).contains($0.value) }
        }
        for item in menu.items {
            if let submenu = item.submenu, let owner = owner(of: shortcut, besides: action, in: submenu) { return owner }
            guard let selector = item.action, selector != action.selector, !item.keyEquivalent.isEmpty, !needsGlobe(item),
                  item.identifier.flatMap({ ShortcutCatalog.action($0.rawValue) }) == nil else { continue }
            if Shortcut(keyEquivalent: item.keyEquivalent, modifierFlags: item.keyEquivalentModifierMask).isEquivalent(to: shortcut) { return item }
        }
        return nil
    }

    func set(_ shortcut: Shortcut?, for id: String, menu: NSMenu? = nil) throws {
        if let error = validationError(shortcut, for: id, menu: menu) { throw Refusal(errorDescription: error) }
        guard self.shortcut(for: id) != shortcut else { return }
        try save { $0[id] = Binding(shortcut) }
    }

    func reset(_ id: String) throws {
        guard let action = ShortcutCatalog.action(id) else { return }
        if let error = validationError(action.defaultShortcut, for: id) { throw Refusal(errorDescription: error) }
        if id == ShortcutCatalog.filterID { removeLegacyFilter() }
        try save { $0[id] = nil }
    }

    func resetAll() {
        defaults.removeObject(forKey: Self.defaultsKey)
        removeLegacyFilter()
        postChange()
    }

    private func save(_ change: (inout [String: Binding]) -> Void) throws {
        var entries = Self.decode(defaults.data(forKey: Self.defaultsKey))
        change(&entries)
        defaults.set(try JSONEncoder().encode(entries), forKey: Self.defaultsKey)
        postChange()
    }

    private func removeLegacyFilter() {
        defaults.removeObject(forKey: Self.legacyFilterKey)
        defaults.removeObject(forKey: Self.legacyFilterModifiers)
    }

    /// Also when the keyboard layout changes, which decides what is the same key.
    func postChange() { notificationCenter.post(name: .tursoraShortcutsChanged, object: self) }
}
