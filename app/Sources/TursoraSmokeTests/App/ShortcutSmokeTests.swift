import AppKit
import SwiftTerm
@testable import TursoraKit

/// Tests the complete catalog, storage, recorder and real responder-chain paths.
enum ShortcutSmokeTests: SmokeSuite {
    static let name = "Shortcuts"
    static let checkPrefix = "shortcuts: "
    private static let returnKey = Shortcut(keyEquivalent: "\r", modifierFlags: [])
    private static let f8 = Shortcut(keyEquivalent: "\u{f70b}", modifierFlags: [])

    @MainActor static func run() async throws {
        try modelAndSettings()
        try await routing()
        try await openOnReturn()
    }

    /// "id" or "id key" with the modifiers as symbols, in catalog order, which decides ties.
    private static func identities(_ actions: [ShortcutAction]) -> [String] {
        actions.map { action in action.id + (action.defaultShortcut.map { " " + $0.displayString } ?? "") }
    }

    @MainActor private static func modelAndSettings() throws {
        let domain = "com.tursora.shortcut-smoke.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ShortcutStore(defaults: defaults, notificationCenter: NotificationCenter())
        try catalogAndReturn(store, defaults: defaults)
        keyIdentity(store)
        try storage(store, defaults: defaults)
        systemMenuConflicts(store)
        settingsPage(store)
    }

    @MainActor private static func catalogAndReturn(_ store: ShortcutStore, defaults: UserDefaults) throws {
        let actions = ShortcutCatalog.actions
        check("every catalog command has a unique persistent ID", Set(actions.map(\.id)).count == actions.count)
        check("every command keeps the ID and default its saved shortcut is stored under", identities(actions) == publishedCommands,
              "changed: \(Set(identities(actions)).symmetricDifference(publishedCommands).sorted()); a new command joins publishedCommands")
        check("catalog includes all menu commands, unbound actions and key-only aliases",
              actions.count == MainMenu.shortcutDefinitions().count + 16
              && actions.contains { $0.id == "menu.compressSelection" && $0.defaultShortcut == nil }
              && actions.contains { $0.id == KeyCommand.open.id && $0.defaultShortcut == nil && $0.context == .fileView }
              && actions.contains { $0.id == "menu.toggleFoldersPanel" }
              && actions.contains { $0.id == "window.selectTab.9" })
        check("defaults have no competing commands", store.bindings.values.allSatisfy { value in store.bindings.values.filter { $0.isEquivalent(to: value) }.count == 1 })
        check("reading defaults does not create a saved map", defaults.object(forKey: ShortcutStore.defaultsKey) == nil)
        // The exact rule that made "bind Return to Open" impossible: a bare
        // Return is legal for a File View command and refused for a menu one,
        // because a menu key equivalent is matched app-wide by
        // NSMenu.performKeyEquivalent, outside the dispatcher's focus gate.
        check("bare Return is syntactically legal for a File View command, and not for a menu command",
              returnKey.error(in: .fileView) == nil
              && returnKey.error(in: .application)?.contains("File View commands") == true,
              returnKey.error(in: .application) ?? "no error")
        check("bare Return is refused for the menu Open command — that is the rule that blocked this",
              store.validationError(returnKey, for: "menu.openSelection")?.contains("File View commands") == true,
              store.validationError(returnKey, for: "menu.openSelection") ?? "no error")
        check("Return cannot move to Open while Rename still owns it",
              store.validationError(returnKey, for: KeyCommand.open.id)?.contains("Rename") == true
              && store.shortcut(for: KeyCommand.rename.id) == returnKey
              && store.shortcut(for: KeyCommand.open.id) == nil,
              store.validationError(returnKey, for: KeyCommand.open.id) ?? "no error")
        try store.set(nil, for: KeyCommand.rename.id)
        check("with Rename cleared, Return becomes legal for Open",
              store.validationError(returnKey, for: KeyCommand.open.id) == nil,
              store.validationError(returnKey, for: KeyCommand.open.id) ?? "")
        try store.set(returnKey, for: KeyCommand.open.id)
        check("clearing Rename frees Return for Open",
              store.shortcut(for: KeyCommand.open.id) == returnKey && store.shortcut(for: KeyCommand.rename.id) == nil)
        check("Return cannot then go back to Rename while Open holds it",
              store.validationError(returnKey, for: KeyCommand.rename.id)?.contains("Open Selection") == true,
              store.validationError(returnKey, for: KeyCommand.rename.id) ?? "no error")
        store.resetAll()
        check("Reset All restores Finder's default: Return renames, Open is unbound",
              store.shortcut(for: KeyCommand.rename.id) == returnKey && store.shortcut(for: KeyCommand.open.id) == nil)
    }

    /// How a key press, a layout and a saved character name the same key.
    @MainActor private static func keyIdentity(_ store: ShortcutStore) {
        check("function keys and Command arrows have readable labels", f8.displayString == "F8" && Shortcut(keyEquivalent: "\u{f700}", modifierFlags: .command).displayString == "⌘↑")
        check("F6 hardware key records even with empty event characters", Shortcut.from(event("", .function, 97)).displayString == "F6")
        check("layout-independent navigation keys ignore empty translations", Shortcut.from(event("", .command, 126)).displayString == "⌘↑")
        let forwardDelete = Shortcut.from(event("\u{f728}", .command, 117))
        let backspace = Shortcut.from(event("\u{7f}", .command, 51))
        check("Forward Delete uses the menu character and remains distinct from Backspace", forwardDelete.keyEquivalent == "\u{7f}" && forwardDelete.displayString == "⌘⌦"
              && backspace.keyEquivalent == "\u{8}" && backspace.displayString == "⌘⌫" && !forwardDelete.isEquivalent(to: backspace))
        check("reported Forward Delete normalization never adds Shift", Shortcut(keyEquivalent: "\u{f728}", modifierFlags: .command) == forwardDelete)
        check("Fn Delete records forward deletion even with Backspace hardware code", Shortcut.from(event("\u{f728}", [.command, .function], 51)) == forwardDelete)
        let rawDelete = event("\u{f728}", [.command, .function], 117)
        let menuDelete = Shortcut.eventForMenu(rawDelete)
        check("menu deletion normalization preserves the original editing event and modifiers", rawDelete.characters == "\u{f728}"
              && menuDelete.characters == "\u{7f}" && menuDelete.modifierFlags == rawDelete.modifierFlags && menuDelete.keyCode == rawDelete.keyCode)
        check("empty layout translation falls back to the reported character", Shortcut.keyEquivalent(keyCode: 0, translated: "", reported: "é", characters: "é") == "é")
        let plus = Shortcut(keyEquivalent: "+", modifierFlags: .command)
        let shiftedEquals = Shortcut(keyEquivalent: "=", modifierFlags: [.command, .shift])
        let usLayout = ShortcutKeyboardLayout(shiftedCharacters: ["=": "+", "a": "A"])
        let germanLayout = ShortcutKeyboardLayout(shiftedCharacters: ["+": "*", "=": "=", "a": "A"])
        check("literal plus is never rewritten to a US physical key", plus.keyEquivalent == "+" && plus.modifierFlags == .command && plus.displayString == "⌘+")
        check("US layout identifies Shift Equals as the same shortcut", plus != shiftedEquals && plus.isEquivalent(to: shiftedEquals, layout: usLayout))
        check("non-US layout keeps unshifted plus separate from Shift Equals", !plus.isEquivalent(to: shiftedEquals, layout: germanLayout))
        check("non-US shifted punctuation follows its own layout", Shortcut(keyEquivalent: "+", modifierFlags: [.command, .shift]).isEquivalent(to: .init(keyEquivalent: "*", modifierFlags: .command), layout: germanLayout))
        check("Shift letter identity stays distinct from unshifted typing", !Shortcut(keyEquivalent: "a", modifierFlags: [.command, .shift]).isEquivalent(to: .init(keyEquivalent: "a", modifierFlags: .command), layout: usLayout))
        let frenchLayout = ShortcutKeyboardLayout(shiftedCharacters: ["é": "2"])
        check("layouts with shifted digit keys can reach tab-number equivalents", Shortcut(keyEquivalent: "é", modifierFlags: [.command, .shift]).isEquivalent(to: .init(keyEquivalent: "2", modifierFlags: .command), layout: frenchLayout))
        if shiftedEquals.isEquivalent(to: plus) {
            check("current layout conflicts with its actual Plus owner", store.validationError(shiftedEquals, for: ShortcutCatalog.filterID) != nil)
        }
    }

    @MainActor private static func storage(_ store: ShortcutStore, defaults: UserDefaults) throws {
        let clearChecks = SmokeCheckGroup(name: "can clear every catalog command", prefix: checkPrefix)
        let rebindChecks = SmokeCheckGroup(name: "can rebind every catalog command", prefix: checkPrefix)
        let resetChecks = SmokeCheckGroup(name: "can reset every catalog command", prefix: checkPrefix)
        for action in ShortcutCatalog.actions {
            var operation = "clear"
            do {
                try store.set(nil, for: action.id)
                clearChecks.check(store.shortcut(for: action.id) == nil, "action=\(action.id)")
                operation = "rebind"
                try store.set(f8, for: action.id)
                rebindChecks.check(store.shortcut(for: action.id) == f8, "action=\(action.id)")
                operation = "reset"
                try store.reset(action.id)
                resetChecks.check(store.shortcut(for: action.id) == action.defaultShortcut, "action=\(action.id)")
            } catch { fail("catalog command \(operation) failed", "action=\(action.id): \(error.localizedDescription)") }
        }
        clearChecks.finish()
        rebindChecks.finish()
        resetChecks.finish()
        try store.set(f8, for: "menu.toggleTerminal")
        let restored = ShortcutStore(defaults: defaults)
        check("bindings persist across service instances", restored.shortcut(for: "menu.toggleTerminal") == f8)
        check("conflicts name the current owner",
              store.validationError(f8, for: "menu.toggleFoldersPanel")?.contains("Show Terminal") == true)
        try store.set(nil, for: "menu.toggleTerminal")
        check("cleared binding remains cleared after recreation", restored.shortcut(for: "menu.toggleTerminal") == nil)
        try store.set(.init(keyEquivalent: "\u{f707}", modifierFlags: []), for: "menu.toggleFoldersPanel")
        check("clearing a command frees its old key", restored.shortcut(for: "menu.toggleFoldersPanel")?.displayString == "F4")
        check("single reset rejects a newly occupied default",
              store.validationError(ShortcutCatalog.action("menu.toggleTerminal")?.defaultShortcut, for: "menu.toggleTerminal") != nil)
        store.resetAll()
        defaults.set("i", forKey: "filterShortcutKey")
        defaults.set(NSEvent.ModifierFlags.control.rawValue, forKey: "filterShortcutModifiers")
        check("legacy filter configuration is migrated lazily", store.shortcut(for: ShortcutCatalog.filterID)?.displayString == "⌃I")
        try store.set(.init(keyEquivalent: "j", modifierFlags: [.command, .control]), for: ShortcutCatalog.filterID)
        check("new map takes precedence over legacy values", store.shortcut(for: ShortcutCatalog.filterID)?.displayString == "⌃⌘J")
        store.resetAll()
        defaults.set(Data("{invalid json".utf8), forKey: ShortcutStore.defaultsKey)
        check("corrupt map falls back without rewriting its bytes", store.shortcut(for: ShortcutCatalog.filterID) == ShortcutCatalog.action(ShortcutCatalog.filterID)?.defaultShortcut && defaults.data(forKey: ShortcutStore.defaultsKey) == Data("{invalid json".utf8))
        defaults.set(Data("{\"menu.focusFilter\":{\"key\":\"q\",\"modifiers\":1048576},\"unknown.futureCommand\":{}}".utf8), forKey: ShortcutStore.defaultsKey)
        check("conflicting imported overrides cannot hijack Quit", store.shortcut(for: ShortcutCatalog.filterID) == ShortcutCatalog.action(ShortcutCatalog.filterID)?.defaultShortcut && store.shortcut(for: "menu.terminate")?.displayString == "⌘Q")
        store.resetAll()
    }

    /// Window ▸ Move & Resize ships fn⌃F for Fill; a recorded shortcut has no fn.
    @MainActor private static func systemMenuConflicts(_ store: ShortcutStore) {
        let systemMenu = NSMenu()
        let systemItem = SystemMenuItem(title: "Fill", action: Selector(("fixtureSystemCommand:")), keyEquivalent: "f")
        systemItem.keyEquivalentModifierMask = [.function, .control]
        systemMenu.addItem(systemItem)
        let controlF = Shortcut(keyEquivalent: "f", modifierFlags: .control)
        check("a system menu item's Globe-key equivalent is not a conflict",
              store.validationError(controlF, for: ShortcutCatalog.filterID, menu: systemMenu) == nil,
              store.validationError(controlF, for: ShortcutCatalog.filterID, menu: systemMenu) ?? "")
        systemItem.keyEquivalentModifierMask = .control
        check("the same key without Globe still is", store.validationError(controlF, for: ShortcutCatalog.filterID, menu: systemMenu)?.contains("Fill") == true)
        systemItem.keyEquivalent = "\u{f70b}"
        systemItem.keyEquivalentModifierMask = [.function, .control]
        check("a function key's own fn flag does not hide its conflict",
              store.validationError(.init(keyEquivalent: "\u{f70b}", modifierFlags: .control), for: ShortcutCatalog.filterID, menu: systemMenu)?.contains("Fill") == true)
    }

    @MainActor private static func settingsPage(_ store: ShortcutStore) {
        let settings = SettingsWindowController(shortcuts: store, workspaceStore: WorkspaceSessionStore(fileURL: nil))
        defer { settings.close() }
        settings.settingsTabs.selectTabViewItem(withIdentifier: "shortcuts")
        let page = settings.shortcutsController
        let selectedRect = page.tableView.rect(ofRow: page.tableView.selectedRow)
        check("initial Filter selection is visible when Shortcuts opens", page.selectedID == ShortcutCatalog.filterID
              && selectedRect.height > 0 && page.tableView.visibleRect.minY <= selectedRect.minY && page.tableView.visibleRect.maxY >= selectedRect.maxY)
        page.recorder.startRecording(nil)
        page.recorder.keyDown(with: event("", .function, 97))
        check("real F6 keyCode passes recorder validation and persists", store.shortcut(for: ShortcutCatalog.filterID)?.displayString == "F6" && !page.recorder.isRecording)
        page.resetButton.performClick(nil)
        select("menu.toggleTerminal", in: page)
        check("settings exposes all commands in a dedicated tab", page.visibleActions.count == ShortcutCatalog.actions.count && settings.settingsTabs.selectedTabViewItem?.label == "Shortcuts")
        check("programmatic command selection survives table reload notifications", page.selectedID == "menu.toggleTerminal"
              && page.visibleActions.indices.contains(page.tableView.selectedRow) && page.visibleActions[page.tableView.selectedRow].id == "menu.toggleTerminal")
        let recorded = page.recorder.record(keyEquivalent: "\u{f70b}", modifierFlags: [])
        check("recorder changes the selected command", recorded && store.shortcut(for: "menu.toggleTerminal") == f8,
              "selected=\(page.selectedID), accepted=\(recorded), message=\(page.message.stringValue), "
                  + "stored=\(store.shortcut(for: "menu.toggleTerminal")?.displayString ?? "none")")
        select("menu.toggleFoldersPanel", in: page)
        check("recorder keeps a conflict inline", !page.recorder.record(keyEquivalent: "\u{f70b}", modifierFlags: []) && page.message.stringValue.contains("Show Terminal"))
        select("menu.toggleTerminal", in: page)
        page.clearButton.performClick(nil)
        check("Clear removes the selected binding", store.shortcut(for: "menu.toggleTerminal") == nil && page.recorder.title == "Record Shortcut…")
        page.resetButton.performClick(nil)
        check("Reset restores the selected default", store.shortcut(for: "menu.toggleTerminal")?.displayString == "F4")
        page.filterCommands("folder view settings")
        // Folder View Settings: the two policies, the two defaults commands
        // and "Calculate all sizes".
        check("search includes command categories", page.visibleActions.count == 5)
        page.filterCommands("a command that does not exist")
        check("empty search disables recording", page.visibleActions.isEmpty && !page.recorder.isEnabled)
        select("menu.toggleTerminal", in: page)
        page.recorder.startRecording(nil)
        page.recorder.keyDown(with: event("\u{1b}", [], 53))
        check("Escape stops recording without changing the binding", !page.recorder.isRecording && store.shortcut(for: "menu.toggleTerminal")?.displayString == "F4")
        select("menu.compressSelection", in: page)
        page.recorder.startRecording(nil)
        page.recorder.keyDown(with: event("\u{1b}", [], 53))
        check("Escape restores the recorder's prompt for an unbound command", page.recorder.title == "Record Shortcut…", page.recorder.title.debugDescription)
        page.recorder.startRecording(nil)
        _ = page.recorder.resignFirstResponder()
        check("losing focus restores the recorder's prompt for an unbound command", page.recorder.title == "Record Shortcut…", page.recorder.title.debugDescription)
        select("menu.toggleTerminal", in: page)
        page.recorder.startRecording(nil)
        settings.settingsTabs.selectTabViewItem(withIdentifier: "terminal")
        check("switching Settings pages always stops recording", !page.recorder.isRecording)
        settings.settingsTabs.selectTabViewItem(withIdentifier: "shortcuts")
        settings.window?.contentView?.layoutSubtreeIfNeeded()
        guard let content = settings.window?.contentView else { fail("the Settings window has content") }
        check("shortcut controls fit inside Settings", [page.searchField, page.recorder, page.clearButton, page.resetAllButton].allSatisfy {
            content.bounds.contains($0.convert($0.bounds, to: content)) && $0.bounds.width > 30 && $0.bounds.height >= 14
        })
    }

    @MainActor private static func routing() async throws {
        try hints()
        let workspace = try SmokeWorkspace("shortcuts")
        defer { workspace.remove() }
        let provider = SmokeFixtures.EmptyProvider()
        let controller = workspace.openWindow(at: provider.homeURL, provider: provider, key: true)
        await listed(controller.browser, at: provider.homeURL)
        try await tabAliases(controller)
        try await nativeMenu(controller)
        try await fileViewKeys(controller, renaming: workspace.file("note.txt"))
        try await textInput(controller)
        readOnlyText(controller)
    }

    @MainActor private static func hints() throws {
        let store = ShortcutStore.shared
        let pathBar = BreadcrumbBar(frame: .zero)
        let tabBar = TabBarView(frame: .zero)
        try store.set(.init(keyEquivalent: "l", modifierFlags: [.command, .control]), for: "menu.editLocation")
        try store.set(.init(keyEquivalent: "t", modifierFlags: [.command, .control]), for: "menu.newTab")
        check("open path and tab hints follow custom shortcuts", pathBar.textField.placeholderString == "Type a folder path — ⌃⌘L" && tabBar.addButton.toolTip == "New Tab (⌃⌘T)")
        try store.set(nil, for: "menu.editLocation")
        try store.set(nil, for: "menu.newTab")
        check("cleared shortcuts disappear from path and tab hints", pathBar.textField.placeholderString == "Type a folder path" && tabBar.addButton.toolTip == "New Tab")
        store.resetAll()
    }

    /// Leaves the second of two tabs selected.
    @MainActor private static func tabAliases(_ controller: MainWindowController) async throws {
        let store = ShortcutStore.shared
        let home = controller.browser.currentURL!
        controller.tabs.newTab(at: home)
        await listed(controller.browser, at: home)
        controller.tabs.selectTab(at: 0)
        controller.window?.makeFirstResponder(controller.browser.focusView)
        try store.set(.init(keyEquivalent: "j", modifierFlags: [.command, .control]), for: KeyCommand.nextTab.id)
        check("old Control Tab alias stops dispatching after rebind", !ShortcutDispatcher.handle(event("\t", .control, 48, controller.window), in: controller) && controller.tabs.currentIndex == 0)
        check("custom alias changes the selected real tab", ShortcutDispatcher.handle(event("j", [.command, .control], 38, controller.window), in: controller) && controller.tabs.currentIndex == 1)
        try store.set(nil, for: "window.selectTab.1")
        check("cleared tab-number shortcut no longer selects a tab", !ShortcutDispatcher.handle(event("1", .command, 18, controller.window), in: controller) && controller.tabs.currentIndex == 1)
        check("a key whose command cannot run now is swallowed", ShortcutDispatcher.handle(event("5", .command, 23, controller.window), in: controller)
              && controller.tabs.currentIndex == 1)
        check("Escape stays with the file view while no archive is opening",
              !ShortcutDispatcher.handle(event("\u{1b}", [], 53, controller.window), in: controller))
    }

    @MainActor private static func nativeMenu(_ controller: MainWindowController) async throws {
        let store = ShortcutStore.shared
        let menu = NSApp.mainMenu!
        func item(_ id: String) -> NSMenuItem? { CommandPaletteRunner.menuItem(id: id, in: menu) }
        try store.set(.init(keyEquivalent: "4", modifierFlags: [.command, .option]), for: "menu.viewAsIcons")
        let icons = item("menu.viewAsIcons")
        check("real menu updates the assigned equivalent immediately", icons?.keyEquivalent == "4" && icons?.keyEquivalentModifierMask == [.command, .option])
        // Native menu actions use NSApp's responder chain, not the windowNumber
        // on a synthetic event. Reacquire it after asynchronous fixture loading.
        controller.browser.setViewMode(.details)
        await focusNativeMenuWindow(controller, responder: controller.browser.focusView)
        icons?.menu?.update()
        // Another application activating mid-run clears this app's key and
        // main window, and NSApp.target(forAction:) then has no responder
        // chain to walk. A one-shot read races window-server focus churn, so
        // re-assert the fixture window and poll both resolution and dispatch.
        func refocusNativeMenuWindow() {
            controller.window?.makeKeyAndOrderFront(nil)
            controller.window?.makeMain()
            controller.window?.makeFirstResponder(controller.browser.focusView)
        }
        func resolvedIconTarget() -> AnyObject? {
            icons.flatMap { item in item.action.flatMap { NSApp.target(forAction: $0, to: item.target, from: item) } } as AnyObject?
        }
        await expectEventually("native menu resolves the owned active pane",
                               detail: { menuDiagnosis(icons, controller: controller) }) {
            if resolvedIconTarget() !== controller.browser { refocusNativeMenuWindow() }
            return resolvedIconTarget() === controller.browser
        }
        var handledIcons = false
        await expectEventually("native menu dispatch changes the active pane",
                               detail: { "handled=\(handledIcons), " + menuDiagnosis(icons, controller: controller) }) {
            if controller.browser.viewMode != .icons {
                refocusNativeMenuWindow()
                handledIcons = menu.performKeyEquivalent(with: event("4", [.command, .option], 21, controller.window))
            }
            return handledIcons && controller.browser.viewMode == .icons
        }
        check("old menu equivalent stops dispatching", !menu.performKeyEquivalent(with: event("1", [.command, .option], 18, controller.window)))
        guard let plusEvent = plusEvent(in: controller.window) else { fail("current layout can generate the Plus shortcut") }
        let zoom = controller.browser.zoomIndex
        check("native Plus menu dispatch follows the current layout", menu.performKeyEquivalent(with: plusEvent) && controller.browser.zoomIndex == zoom + 1)
        try store.set(.init(keyEquivalent: "\u{7f}", modifierFlags: .command), for: "menu.togglePreviews")
        let previousPreviews = controller.browser.showsPreviews
        check("physical Forward Delete dispatches a remapped native menu command", menu.performKeyEquivalent(with: event("\u{f728}", .command, 117, controller.window))
              && controller.browser.showsPreviews != previousPreviews)
        check("Fn Delete dispatches the same native menu command", menu.performKeyEquivalent(with: event("\u{f728}", [.command, .function], 51, controller.window))
              && controller.browser.showsPreviews == previousPreviews)
        try store.set(nil, for: "menu.moveToTrash")
        check("physical Backspace cannot dispatch the Forward Delete binding", !menu.performKeyEquivalent(with: event("\u{7f}", .command, 51, controller.window))
              && controller.browser.showsPreviews == previousPreviews)
        try store.reset("menu.moveToTrash")
        guard let previews = item("menu.togglePreviews"), let submenu = previews.menu else {
            fail("Forward Delete command has a native menu item")
        }
        let autoenables = submenu.autoenablesItems
        submenu.autoenablesItems = false
        previews.isEnabled = false
        _ = menu.performKeyEquivalent(with: event("\u{f728}", .command, 117, controller.window))
        check("Forward Delete normalization respects disabled native menu items", !previews.isEnabled
              && controller.browser.showsPreviews == previousPreviews)
        previews.isEnabled = true
        submenu.autoenablesItems = autoenables
        try store.reset("menu.togglePreviews")
        try store.set(.init(keyEquivalent: "\u{f70b}", modifierFlags: []), for: "menu.showInspector")
        check("custom Inspector binding becomes a visible standalone menu row", item("menu.showInspector")?.isAlternate == false)
        check("Summary also becomes standalone when Inspector breaks its alternate group", item("menu.getSummaryInfo")?.isAlternate == false)
        try store.set(nil, for: "menu.showInspector")
        check("cleared Inspector cannot hide Summary behind an unrelated base row", item("menu.getSummaryInfo")?.isAlternate == false)
        try store.reset("menu.showInspector")
        check("reset restores the contiguous Info alternate group", item("menu.showInspector")?.isAlternate == true && item("menu.getSummaryInfo")?.isAlternate == true)
        try store.set(nil, for: "menu.paste")
        check("a cleared Paste leaves Move Items Here a row of its own, and Deselect All an alternate",
              item("menu.moveItemsHere")?.isAlternate == false && item("menu.deselectAllFiles")?.isAlternate == true)
        try store.reset("menu.paste")
        check("a reset Paste takes Move Items Here back", item("menu.moveItemsHere")?.isAlternate == true)
    }

    @MainActor private static func fileViewKeys(_ controller: MainWindowController, renaming file: URL) async throws {
        let store = ShortcutStore.shared
        let home = controller.browser.currentURL!
        controller.toggleSplit(nil)
        await listed(controller.browser, at: home)
        let inactive = controller.tabs.currentPage.inactive!
        // The window's provider lists nothing; a result row can be renamed.
        controller.browser.model.beginSearchResults()
        controller.browser.model.replaceSearchResults([FileItem(url: file)!])
        for mode: ViewMode in [.details, .icons] {
            controller.browser.setViewMode(mode)
            let view = controller.browser.fileView
            controller.window?.makeFirstResponder(view.focusView)
            view.select(urls: [file])
            var renames = 0, previews = 0
            let quickLook = view.onQuickLook
            defer { view.onQuickLook = quickLook }
            view.onQuickLook = { previews += 1 }
            func press(_ keys: String, _ code: UInt16) {
                view.forwardKey(event(keys, [], code, controller.window))
                if view.isRenaming { renames += 1 }
                view.endRename(commit: false)
            }
            try store.set(.init(keyEquivalent: "\u{f705}", modifierFlags: []), for: KeyCommand.rename.id)
            try store.set(.init(keyEquivalent: "\u{f706}", modifierFlags: []), for: KeyCommand.quickLook.id)
            press("\u{f705}", 120)
            press("\u{f706}", 99)
            check("\(mode) receives remapped Rename and Quick Look keys", renames == 1 && previews == 1, "\(renames) renames, \(previews) previews")
            press("\r", 36)
            press(" ", 49)
            check("\(mode) no longer invokes old Return and Space callbacks", renames == 1 && previews == 1)
            check("\(mode) retains the other pane and tab context", controller.tabs.currentIndex == 1 && controller.tabs.currentPage.inactive === inactive)
        }
    }

    @MainActor private static func textInput(_ controller: MainWindowController) async throws {
        let store = ShortcutStore.shared
        try store.set(.init(keyEquivalent: "i", modifierFlags: .control), for: ShortcutCatalog.filterID)
        let text = KeySink(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        controller.window?.contentView?.addSubview(text)
        controller.window?.makeFirstResponder(text)
        check("Control-only application binding reaches text input unchanged", ShortcutDispatcher.handle(event("i", .control, 34, controller.window), in: controller) && text.received == 1 && controller.window?.firstResponder === text)
        try store.set(.init(keyEquivalent: "\u{7f}", modifierFlags: .control), for: "menu.reload")
        check("Control Forward Delete keeps the original text-input event", ShortcutDispatcher.protectInput(event("\u{f728}", .control, 117, controller.window))
              && text.received == 2 && controller.window?.firstResponder === text)
        try store.reset("menu.reload")
        let editorWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        editorWindow.isReleasedWhenClosed = false
        let otherEditor = KeySink(frame: NSRect(x: 0, y: 0, width: 250, height: 60))
        editorWindow.contentView?.addSubview(otherEditor)
        editorWindow.makeFirstResponder(otherEditor)
        check("input protection also covers non-browser windows", ShortcutDispatcher.protectInput(event("i", .control, 34, editorWindow)) && otherEditor.received == 1)
        editorWindow.close()
        let terminal = TerminalView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        controller.window?.contentView?.addSubview(terminal)
        controller.window?.makeFirstResponder(terminal)
        check("real SwiftTerm receives Control input while retaining focus", ShortcutDispatcher.protectInput(event("i", .control, 34, controller.window)) && controller.window?.firstResponder === terminal)
        check("terminal toggle remains available while the shell has focus", !ShortcutDispatcher.protectInput(event("\u{f707}", [], 118, controller.window)))
        check("Command editing shortcuts retain normal responder-chain dispatch", !ShortcutDispatcher.protectInput(event("c", .command, 8, controller.window)))
        terminal.removeFromSuperview()
        await focusNativeMenuWindow(controller, responder: text)
        try store.set(.init(keyEquivalent: "j", modifierFlags: [.command, .option]), for: ShortcutCatalog.filterID)
        check("Command shortcut dispatch from text fields still reaches the app", NSApp.mainMenu!.performKeyEquivalent(with: event("j", [.command, .option], 38, controller.window)) && controller.window?.firstResponder !== text,
              menuDiagnosis(CommandPaletteRunner.menuItem(id: ShortcutCatalog.filterID, in: NSApp.mainMenu!), controller: controller))
        text.removeFromSuperview()
        store.resetAll()
    }

    /// Nobody types into the preview's text, so it does not hold the keys back.
    @MainActor private static func readOnlyText(_ controller: MainWindowController) {
        let preview = MarkdownTextView()
        preview.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        controller.window?.contentView?.addSubview(preview)
        controller.window?.makeFirstResponder(preview)
        let controlTab = event("\t", .control, 48, controller.window)
        check("read-only text does not keep application shortcuts", controller.window?.firstResponder === preview && !ShortcutDispatcher.protectInput(controlTab))
        let tab = controller.tabs.currentIndex
        check("Control-Tab changes tabs while read-only text has focus",
              ShortcutDispatcher.handle(controlTab, in: controller) && controller.tabs.currentIndex != tab, "\(tab) → \(controller.tabs.currentIndex)")
        preview.isEditable = true
        controller.window?.makeFirstResponder(preview)
        check("the same view keeps them once it can be typed into", ShortcutDispatcher.protectInput(controlTab))
        preview.removeFromSuperview()
    }

    /// Return rebound from Rename to Open. `routing()` cannot host these: its
    /// fixture is `EmptyProvider`, whose every directory lists nothing, so
    /// `canOpenSelection` is false there and nothing can be opened at all.
    @MainActor private static func openOnReturn() async throws {
        let workspace = try SmokeWorkspace("shortcut-open")
        defer { workspace.remove() }
        let root = workspace.root
        let folder = try workspace.folder("target")
        let file = try workspace.file("file.txt", "x")
        let store = ShortcutStore.shared
        let controller = workspace.openWindow(key: true)
        await listed(controller.browser, at: root)
        let browser = controller.browser
        // Never hand a fixture file to NSWorkspace on a headless run.
        var launched: [URL] = []
        browser.fileOpener = { launched.append($0); return true }
        browser.archiveReader.opener = { launched.append($0); return true }

        func returnEvent(_ code: UInt16 = 36) -> NSEvent { event("\r", [], code, controller.window) }

        for mode in ViewMode.allCases {
            browser.setViewMode(mode)
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            controller.window?.makeFirstResponder(browser.focusView)
            browser.fileView.select(urls: [folder])
            await expectEventually("\(mode.rawValue): the fixture folder is selected") {
                browser.fileView.selectedItems.first?.url.standardizedFileURL == folder.standardizedFileURL
            }

            // Default: Return renames, and the pane does not move.
            store.resetAll()
            check("\(mode.rawValue): by default Return starts a rename and does not navigate",
                  ShortcutDispatcher.handle(returnEvent(), in: controller)
                  && browser.currentURL?.standardizedFileURL == root.standardizedFileURL)
            browser.fileView.endRename(commit: false)
            controller.window?.makeFirstResponder(browser.focusView)

            // Rebound: clear Rename, give Return to Open.
            try store.set(nil, for: KeyCommand.rename.id)
            try store.set(returnKey, for: KeyCommand.open.id)
            browser.fileView.select(urls: [folder])
            check("\(mode.rawValue): rebound Return is handled", ShortcutDispatcher.handle(returnEvent(), in: controller))
            await expectEventually("\(mode.rawValue): rebound Return enters the folder") {
                browser.currentURL?.standardizedFileURL == folder.standardizedFileURL
            }
            check("\(mode.rawValue): rebound Return started no rename", !browser.fileView.isRenaming)

            browser.navigate(to: root)
            await listed(browser, at: root)
            browser.fileView.select(urls: [folder])
            check("\(mode.rawValue): keypad Enter opens as well as Return",
                  ShortcutDispatcher.handle(returnEvent(76), in: controller))
            await expectEventually("\(mode.rawValue): keypad Enter entered the folder") {
                browser.currentURL?.standardizedFileURL == folder.standardizedFileURL
            }
            browser.navigate(to: root)
            await listed(browser, at: root)
            store.resetAll()
        }

        // Back in list mode for the remaining, mode-independent rules.
        browser.setViewMode(.details)
        controller.window?.makeFirstResponder(browser.focusView)
        try store.set(nil, for: KeyCommand.rename.id)
        try store.set(returnKey, for: KeyCommand.open.id)

        launched = []
        browser.fileView.select(urls: [file])
        _ = ShortcutDispatcher.handle(returnEvent(), in: controller)
        check("a rebound Return opens a file with its default application, exactly once",
              launched.map(\.lastPathComponent) == ["file.txt"], "\(launched)")

        // A multi-item selection opens every item, exactly as ⌘↓ and a
        // double-click already do. One keypress, N launches: a recorded
        // contract, not an accident.
        launched = []
        browser.fileView.select(urls: [])
        browser.fileView.select(urls: [file, folder])
        _ = ShortcutDispatcher.handle(returnEvent(), in: controller)
        check("a rebound Return on several items opens all of them, as ⌘↓ does",
              launched.map(\.lastPathComponent) == ["file.txt"], "\(launched)")
        await expectEventually("the folder in that multi-selection was entered too") {
            browser.currentURL?.standardizedFileURL == folder.standardizedFileURL
        }
        browser.navigate(to: root)
        await listed(browser, at: root)

        browser.fileView.select(urls: [])
        check("with nothing selected a rebound Return falls through to the responder",
              !ShortcutDispatcher.handle(returnEvent(), in: controller))

        // Text input keeps Return while Open holds it.
        let sink = KeySink(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        controller.window?.contentView?.addSubview(sink)
        controller.window?.makeFirstResponder(sink)
        check("a text field keeps Return while Open is bound to it",
              ShortcutDispatcher.handle(returnEvent(), in: controller)
              && sink.received == 1 && controller.window?.firstResponder === sink)
        sink.removeFromSuperview()
        controller.window?.makeFirstResponder(browser.focusView)

        // Rename stays reachable from the menu once Return has moved away.
        browser.fileView.select(urls: [folder])
        check("Rename is still reachable from the menu with Return unbound",
              controller.validateMenuItem(NSMenuItem(title: "", action: #selector(BrowserViewController.renameSelection(_:)), keyEquivalent: "")))

        // The command palette lists and runs the new row.
        check("the palette enables Open Selection with something selected",
              KeyCommand.open.isEnabled(controller))
        browser.fileView.select(urls: [])
        check("the palette disables Open Selection with nothing selected",
              !KeyCommand.open.isEnabled(controller))
        browser.fileView.select(urls: [folder])
        check("the palette runs Open Selection", KeyCommand.open.run(in: controller))
        await expectEventually("the palette's Open Selection entered the folder") {
            browser.currentURL?.standardizedFileURL == folder.standardizedFileURL
        }

        // Catalogue order is the tie-break if an override map holds both.
        store.resetAll()
        browser.navigate(to: root)
        await listed(browser, at: root)
        browser.fileView.select(urls: [folder])
        check("with defaults restored Rename wins Return again",
              ShortcutDispatcher.handle(returnEvent(), in: controller)
              && browser.currentURL?.standardizedFileURL == root.standardizedFileURL)
        browser.fileView.endRename(commit: false)
        controller.window?.makeFirstResponder(browser.focusView)
    }

    /// Returns with the window key, so that menu actions sent before the next suspension find it:
    /// while another application is active this one has no key window.
    @MainActor private static func focusNativeMenuWindow(_ controller: MainWindowController, responder: NSResponder) async {
        await waitUntil("the native menu fixture is the key window") {
            controller.window?.makeKeyAndOrderFront(nil)
            controller.window?.makeMain()
            return NSApp.keyWindow === controller.window
        }
        check("native menu fixture owns its requested first responder", controller.window?.makeFirstResponder(responder) == true
            && controller.window?.firstResponder === responder)
    }

    @MainActor private static func menuDiagnosis(_ item: NSMenuItem?, controller: MainWindowController) -> String {
        let target = item.flatMap { item in item.action.flatMap { NSApp.target(forAction: $0, to: item.target, from: item) } }
        return "active=\(NSApp.isActive), key=\(NSApp.keyWindow?.windowNumber ?? -1), main=\(NSApp.mainWindow?.windowNumber ?? -1), "
            + "expected=\(controller.window?.windowNumber ?? -1), "
            + "fileFocus=\(controller.window?.firstResponder === controller.browser.focusView), "
            + "target=\(String(describing: target.map { type(of: $0) })), enabled=\(item?.isEnabled == true), mode=\(controller.browser.viewMode)"
    }

    private static func event(_ key: String, _ modifiers: NSEvent.ModifierFlags, _ code: UInt16, _ window: NSWindow? = nil) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                        windowNumber: window?.windowNumber ?? 0, context: nil, characters: key,
                        charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
    }

    /// Selects a command among all of them, as a click on its row does.
    private static func select(_ id: String, in page: ShortcutsSettingsViewController) {
        page.filterCommands("")
        guard let row = page.visibleActions.firstIndex(where: { $0.id == id }) else { fail("\(id) is listed") }
        page.tableView.selectRowIndexes([row], byExtendingSelection: false)
    }

    private static func plusEvent(in window: NSWindow?) -> NSEvent? {
        let plus = Shortcut(keyEquivalent: "+", modifierFlags: .command)
        for code in UInt16(0)...127 {
            for modifiers: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
                let probe = event("x", modifiers, code, window)
                guard Shortcut.from(probe).isEquivalent(to: plus),
                      let character = probe.characters(byApplyingModifiers: modifiers.subtracting(.command)) else { continue }
                return event(character, modifiers, code, window)
            }
        }
        return nil
    }

    /// AppKit drops the fn flag from an item that is not its own.
    private final class SystemMenuItem: NSMenuItem {
        private var mask: NSEvent.ModifierFlags = []
        override var keyEquivalentModifierMask: NSEvent.ModifierFlags {
            get { mask }
            set { mask = newValue }
        }
    }

    private final class KeySink: NSTextView {
        var received = 0
        override func keyDown(with event: NSEvent) { received += 1 }
    }
}
