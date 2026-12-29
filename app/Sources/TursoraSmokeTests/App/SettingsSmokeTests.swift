import AppKit
import UniformTypeIdentifiers
@testable import TursoraKit

enum SettingsSmokeTests: SmokeSuite {
    static let name = "Settings"

    @MainActor static func run() async throws {
        try preferences()
        try defaultFileManager()
        defaultFileManagerRefusal()
    }

    @MainActor private static func preferences() throws {
        let domain = "com.tursora.settings-smoke.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let center = NotificationCenter()
        let store = AppPreferences(defaults: defaults, notificationCenter: center)
        let keys = ShortcutStore(defaults: defaults, notificationCenter: center)
        let commandF = Shortcut(keyEquivalent: "f", modifierFlags: .command)
        func filterShortcut(_ store: ShortcutStore) -> Shortcut? { store.shortcut(for: ShortcutCatalog.filterID) }
        func refusal(_ shortcut: Shortcut, menu: NSMenu? = nil) -> String? {
            keys.validationError(shortcut, for: ShortcutCatalog.filterID, menu: menu)
        }
        check("settings: new installs show extensions with terminal and ZIP browsing enabled",
              store.showFileExtensions && store.experimentalTerminalEnabled && store.experimentalZIPBrowsingEnabled)
        check("settings: filter defaults to Command F", filterShortcut(keys) == commandF)
        check("settings: workspace restoration defaults on", store.restoreWorkspaceOnLaunch)
        let freshController = SettingsWindowController(preferences: store, workspaceStore: WorkspaceSessionStore(fileURL: nil))
        let fresh = freshController.generalController
        check("settings UI: fresh controls enable both features without saving a choice",
              fresh.terminalCheckbox.state == .on && fresh.zipCheckbox.state == .on
              && defaults.object(forKey: "experimentalTerminalEnabled") == nil
              && defaults.object(forKey: "experimentalZIPBrowsingEnabled") == nil)
        freshController.close()
        let changes = NotificationCounter(.tursoraPreferencesChanged, from: store, in: center)
        check("settings: reading defaults does not write feature choices",
              defaults.object(forKey: "experimentalTerminalEnabled") == nil
              && defaults.object(forKey: "experimentalZIPBrowsingEnabled") == nil)
        store.experimentalTerminalEnabled = true
        store.experimentalZIPBrowsingEnabled = true
        check("settings: explicit default choices are saved without unnecessary notifications",
              defaults.object(forKey: "experimentalTerminalEnabled") as? Bool == true
              && defaults.object(forKey: "experimentalZIPBrowsingEnabled") as? Bool == true
              && changes.count == 0)
        store.showFileExtensions = false
        store.experimentalTerminalEnabled = false
        store.experimentalZIPBrowsingEnabled = false
        let restored = AppPreferences(defaults: defaults, notificationCenter: center)
        check("settings: all toggles persist across preference instances",
              !restored.showFileExtensions && !restored.experimentalTerminalEnabled && !restored.experimentalZIPBrowsingEnabled)
        check("settings: changes publish one notification each", changes.count == 3)
        store.experimentalTerminalEnabled = false
        check("settings: unchanged values do not cause redundant refreshes", changes.count == 3)

        let controlI = Shortcut(keyEquivalent: "i", modifierFlags: .control)
        let modifiedF = Shortcut(keyEquivalent: "f", modifierFlags: [.command, .option, .shift])
        check("settings: Control and additional Option/Shift shortcut combinations validate",
              refusal(controlI) == nil && refusal(modifiedF) == nil)
        check("settings: typing and Option-only combinations are rejected",
              refusal(Shortcut(keyEquivalent: "f", modifierFlags: [])) != nil
              && refusal(Shortcut(keyEquivalent: "f", modifierFlags: .shift)) != nil
              && refusal(Shortcut(keyEquivalent: "f", modifierFlags: .option)) != nil)
        check("settings: function keys can be assigned while terminal and system shortcuts conflict",
              refusal(Shortcut(keyEquivalent: "\u{f70b}", modifierFlags: [])) == nil
              && refusal(Shortcut(keyEquivalent: "\u{f707}", modifierFlags: [])) != nil
              && refusal(Shortcut(keyEquivalent: " ", modifierFlags: .command)) != nil)
        check("settings: existing app and system shortcuts are reserved",
              [("q", NSEvent.ModifierFlags.command), (",", .command), ("k", .command), ("1", .command),
               ("s", [.control, .command]), ("z", [.shift, .command]), ("`", .command)].allSatisfy {
                  refusal(Shortcut(keyEquivalent: $0.0, modifierFlags: $0.1)) != nil
              })
        check("settings: uppercase menu equivalents include Shift",
              Shortcut(keyEquivalent: "Z", modifierFlags: .command)
              == Shortcut(keyEquivalent: "z", modifierFlags: [.command, .shift]))
        check("settings: shortcut display uses standard modifier order", modifiedF.displayString == "⌥⇧⌘F")
        let shortcutChanges = NotificationCounter(.tursoraShortcutsChanged, from: keys, in: center)
        try keys.set(controlI, for: ShortcutCatalog.filterID)
        check("settings: custom shortcut persists and publishes changes",
              filterShortcut(ShortcutStore(defaults: defaults)) == controlI && shortcutChanges.count == 1)
        try? keys.set(Shortcut(keyEquivalent: "q", modifierFlags: .command), for: ShortcutCatalog.filterID)
        check("settings: rejected conflict leaves the previous shortcut intact", filterShortcut(keys) == controlI && shortcutChanges.count == 1)
        let menu = NSMenu()
        let extraCommand = NSMenuItem(title: "Additional Command", action: Selector(("extraCommand:")), keyEquivalent: "i")
        extraCommand.keyEquivalentModifierMask = .control
        menu.addItem(extraCommand)
        check("settings: new menu bindings are also checked dynamically",
              refusal(controlI, menu: menu)?.contains("Additional Command") == true)
        extraCommand.action = Selector(("focusFilter:"))
        check("settings: the filter does not conflict with its own menu binding", refusal(controlI, menu: menu) == nil)

        let controller = SettingsWindowController(preferences: store, shortcuts: keys, workspaceStore: WorkspaceSessionStore(fileURL: nil))
        let general = controller.generalController, shortcuts = controller.shortcutsController
        check("settings UI: controls reflect persisted preferences",
              general.extensionsCheckbox.state == .off && general.terminalCheckbox.state == .off
              && general.zipCheckbox.state == .off && shortcuts.recorder.shortcut == controlI)
        for checkbox in [general.extensionsCheckbox, general.terminalCheckbox, general.zipCheckbox] { checkbox.performClick(nil) }
        check("settings UI: controls apply all three settings immediately",
              store.showFileExtensions && store.experimentalTerminalEnabled && store.experimentalZIPBrowsingEnabled)
        check("settings UI: startup option initially reflects the stored preference", general.restoreWorkspaceCheckbox.state == .on)
        general.restoreWorkspaceCheckbox.performClick(nil)
        check("settings UI: startup action persists and refreshes its control", !restored.restoreWorkspaceOnLaunch && general.restoreWorkspaceCheckbox.state == .off)
        store.restoreWorkspaceOnLaunch = true
        check("settings UI: externally enabling restoration refreshes Startup", general.restoreWorkspaceCheckbox.state == .on)
        check("settings UI: recorder applies a valid shortcut",
              shortcuts.recorder.record(keyEquivalent: "f", modifierFlags: [.command, .option, .shift])
              && filterShortcut(keys) == modifiedF)
        check("settings UI: recorder rejects conflicts with inline explanation",
              !shortcuts.recorder.record(keyEquivalent: "q", modifierFlags: .command)
              && !shortcuts.message.stringValue.isEmpty && filterShortcut(keys) == modifiedF)
        shortcuts.resetSelected(nil)
        check("settings UI: Reset restores Command F and clears the error",
              filterShortcut(keys) == commandF && shortcuts.recorder.shortcut == commandF
              && shortcuts.message.stringValue.isEmpty)
        store.experimentalTerminalEnabled = false
        check("settings UI: external preference changes refresh controls", general.terminalCheckbox.state == .off)
        let terminalPage = controller.terminalController
        check("settings UI: switching the panel off makes the Terminal page inert",
              !terminalPage.isAvailable && !terminalPage.shellMode.isEnabled && !terminalPage.fontPicker.isEnabled
              && !terminalPage.resetButton.isEnabled && !terminalPage.unavailableNote.isHidden)
        store.experimentalTerminalEnabled = true
        check("settings UI: switching the panel on hands the Terminal page back",
              terminalPage.isAvailable && terminalPage.shellMode.isEnabled && terminalPage.fontPicker.isEnabled
              && terminalPage.resetButton.isEnabled && terminalPage.unavailableNote.isHidden)
        func press(_ key: String, _ modifiers: NSEvent.ModifierFlags, keyCode: UInt16) {
            shortcuts.recorder.keyDown(with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode)!)
        }
        shortcuts.recorder.startRecording(nil)
        press("i", .control, keyCode: 34)
        check("settings UI: a recorded keyboard event persists the combination and stops capture",
              filterShortcut(keys) == controlI && !shortcuts.recorder.isRecording)
        shortcuts.recorder.startRecording(nil)
        press("\u{1b}", [], keyCode: 53)
        check("settings UI: Escape cancels recording without changing the shortcut",
              filterShortcut(keys) == controlI && !shortcuts.recorder.isRecording)
        shortcuts.resetSelected(nil)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let controls = [general.restoreWorkspaceCheckbox, general.extensionsCheckbox, general.terminalCheckbox, general.zipCheckbox]
        check("settings UI: every General section is reachable within the scroll viewport",
              controls.allSatisfy { control in
                  guard let content = controller.window?.contentView, let clip = control.enclosingScrollView?.contentView else { return false }
                  control.scrollToVisible(control.bounds)
                  content.layoutSubtreeIfNeeded()
                  let rect = control.convert(control.bounds, to: content)
                  return content.bounds.contains(rect) && clip.bounds.contains(control.convert(control.bounds, to: clip))
                      && rect.width > 300 && rect.height >= 14
              })
        defaults.set("q", forKey: "filterShortcutKey")
        defaults.set(NSEvent.ModifierFlags.command.rawValue, forKey: "filterShortcutModifiers")
        check("settings: invalid persisted shortcut safely falls back", filterShortcut(keys) == commandF)
        controller.close()
    }

    /// The default-folder-handler setting. The parts that can be checked
    /// without changing the user's system are the wording, the enabled state
    /// and the identity rule; actually claiming the role opens a system
    /// confirmation and is never driven from a test.
    @MainActor private static func defaultFileManager() throws {
        print("== default folder handler ==")
        check("handler: the status names the application that opens folders",
              DefaultFileManager.statusText(isCurrent: false, currentName: "Finder") == "Folders open in Finder.")
        check("handler: it says so plainly once Tursora holds the role",
              DefaultFileManager.statusText(isCurrent: true, currentName: "Tursora") == "Tursora opens folders.")
        check("handler: an unknown handler still produces a sentence, not an empty line",
              DefaultFileManager.statusText(isCurrent: false, currentName: nil) == "Folders open in another application."
                  && DefaultFileManager.statusText(isCurrent: false, currentName: "") == "Folders open in another application.")
        check("handler: folders are the type macOS opens with a file manager",
              DefaultFileManager.folderType.identifier == "public.folder")
        check("handler: the system reports some handler for a folder today",
              DefaultFileManager.currentHandlerURL() != nil)

        // Identity is compared by bundle identifier, not by path: the same
        // application has a different URL from a build folder, a disk image and
        // /Applications, and a path comparison would call it "not the default".
        // Asserting that against the live system proves nothing — the handler
        // is Finder and this binary has no bundle identifier either way — so
        // the rule is driven with two stub bundles that differ only in path.
        let stubs = try SmokeFixtures.temporaryDirectory("handler")
        defer { try? FileManager.default.removeItem(at: stubs) }
        func stub(_ name: String, identifier: String) throws -> Bundle {
            let url = stubs.appendingPathComponent("\(name).app")
            let contents = url.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL",
                                        "CFBundleName": name, "CFBundleExecutable": name]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            guard let bundle = Bundle(url: url) else { throw SmokeFailure("handler: \(name).app is a bundle") }
            return bundle
        }
        final class FixedWorkspace: NSWorkspace {
            var handler: URL?
            override func urlForApplication(toOpen contentType: UTType) -> URL? { handler }
        }
        let installed = try stub("Installed", identifier: "com.tursora.Tursora")
        let sameAppOtherPath = try stub("BuildFolderCopy", identifier: "com.tursora.Tursora")
        let otherApp = try stub("SomethingElse", identifier: "com.example.Other")
        let space = FixedWorkspace()
        space.handler = installed.bundleURL
        check("handler: the same application at a different path is still recognised as the default",
              DefaultFileManager.isCurrent(workspace: space, bundle: sameAppOtherPath),
              "\(sameAppOtherPath.bundleURL.lastPathComponent) vs \(installed.bundleURL.lastPathComponent)")
        space.handler = otherApp.bundleURL
        check("handler: a different application holding the role is not mistaken for us",
              !DefaultFileManager.isCurrent(workspace: space, bundle: sameAppOtherPath))
        space.handler = nil
        check("handler: no handler at all is not us either",
              !DefaultFileManager.isCurrent(workspace: space, bundle: sameAppOtherPath))
        space.handler = installed.bundleURL
        check("handler: the name shown is the handler's, read from the filesystem",
              DefaultFileManager.currentHandlerName(workspace: space)?.hasPrefix("Installed") == true,
              DefaultFileManager.currentHandlerName(workspace: space) ?? "nil")

        // The section is not synced by the test: it must arrive already
        // correct, or nothing here observes whether it syncs at all.
        let settings = SettingsWindowController()
        let section = settings.generalController.defaultFileManager
        let line = section.status.stringValue
        let title = section.claimButton.title
        // Either a status sentence, or — when the application is somewhere
        // LaunchServices will not register — the reason, so the user is not
        // left with the system's "The file couldn't be opened."
        let statusSentence = ["Tursora opens folders.", "Folders open in another application."].contains(line)
            || (line.hasPrefix("Folders open in ") && line.hasSuffix("."))
        let problemShown = DefaultFileManager.locationProblem().map { line == $0.explanation } ?? false
        check("handler: the settings line is a status sentence, or says why it cannot be set",
              statusSentence || problemShown, line)
        check("handler: a bare executable is reported as not an application",
              DefaultFileManager.locationProblem(bundle: .main) == .notAnApplication,
              "\(String(describing: DefaultFileManager.locationProblem(bundle: .main)))")
        // The stubs live under the temporary directory, which is also where
        // App Translocation puts a quarantined copy of a downloaded app.
        check("handler: an application in a temporary location is refused with a reason",
              DefaultFileManager.locationProblem(bundle: sameAppOtherPath) == .temporary,
              "\(String(describing: DefaultFileManager.locationProblem(bundle: sameAppOtherPath)))")
        check("handler: that reason tells the user what to do about it",
              DefaultFileManager.LocationProblem.temporary.explanation.contains("Applications folder"))
        var failures = 0
        DefaultFileManager.makeCurrent(bundle: sameAppOtherPath) { result in
            if case .failure = result { failures += 1 }
        }
        check("handler: such a request fails without ever reaching LaunchServices", failures == 1, "\(failures)")
        // Button and line are two separate outputs of the same state; checking
        // them against each other catches a drift that re-deriving isCurrent()
        // in the assertion cannot, because that only compares code with itself.
        let claimsTheRole = line == "Tursora opens folders."
        check("handler: the button agrees with the line it sits under",
              title == (claimsTheRole ? "Tursora Is the Default" : "Set Tursora as Default")
                  && section.claimButton.isEnabled == (!claimsTheRole && !problemShown),
              "line=\(line) title=\(title) enabled=\(section.claimButton.isEnabled)")
        check("handler: a headless run keeps the file viewer in memory, never in the user's defaults",
              section.fileViewerSetting.read() == nil
                  && !DefaultFileManager.isFileViewer(section.fileViewerIdentifier(), setting: section.fileViewerSetting))
        check("handler: Use Finder Again is offered only while Tursora holds a role",
              section.handBackButton.isHidden == !claimsTheRole)
        // A push button stretched to the pane's width reads as a banner, with
        // its title stranded in the middle of an empty bar.
        settings.window?.contentView?.layoutSubtreeIfNeeded()
        let paneWidth = section.status.frame.width
        let buttonWidth = section.claimButton.frame.width
        check("handler: the button is button-sized, not a full-width banner",
              paneWidth > 0 && buttonWidth > 0 && buttonWidth < paneWidth * 0.75,
              "button=\(Int(buttonWidth)) pane=\(Int(paneWidth))")
        // The row holding the buttons must not take the window's spare height,
        // or the button floats far below the line it acts on.
        let rowHeight = section.buttons.frame.height
        let buttonHeight = section.claimButton.frame.height
        let status = section.status.frame, row = section.buttons.frame
        let gap = max(row.minY - status.maxY, status.minY - row.maxY)   // whichever way the stack is flipped
        check("handler: the buttons sit directly under the line, not in the window's spare height",
              buttonHeight > 0 && rowHeight <= buttonHeight + 2 && abs(gap) < 30,
              "row=\(Int(rowHeight)) button=\(Int(buttonHeight)) gap=\(Int(gap))")

        // A pending system confirmation must not be re-armed by a refresh.
        section.claim(nil)
        check("handler: the button stays disabled while a request is outstanding",
              !section.claimButton.isEnabled || !section.isClaimingFolderRole)
        settings.close()
    }

    /// Issue #38: macOS 26 refuses the folder role for every application, even
    /// Finder. The refusal is built here rather than provoked — provoking it
    /// means asking LaunchServices to change the machine's folder handler.
    @MainActor private static func defaultFileManagerRefusal() {
        print("== default folder handler: system refusal ==")
        // The shape measured on macOS 26.7.2 (research/default-folder-handler-macos-26.md).
        let refusal = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(paramErr))])
        let bare = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)
        let otherUnderlying = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -10814)])
        check("refusal: the measured error is recognised as macOS refusing the role",
              DefaultFileManager.isSystemRefusal(refusal))
        check("refusal: the same message without paramErr underneath is not",
              !DefaultFileManager.isSystemRefusal(bare) && !DefaultFileManager.isSystemRefusal(otherUnderlying))
        check("refusal: a bare paramErr is not either",
              !DefaultFileManager.isSystemRefusal(NSError(domain: NSOSStatusErrorDomain, code: Int(paramErr))))

        let mapped = DefaultFileManager.failure(from: refusal)
        let isRefusal: Bool = {
            if case .refusedBySystem? = mapped as? DefaultFileManager.Failure { return true }
            return false
        }()
        check("refusal: it reaches the caller as a failure of its own", isRefusal, "\(mapped)")
        let message = mapped.localizedDescription
        check("refusal: the user no longer reads only “The file couldn’t be opened.”",
              !message.contains("couldn’t be opened") && !message.contains("couldn't be opened"), message)
        check("refusal: it says what still opens a folder in Tursora",
              message.contains("Dock icon") && message.contains("open -a Tursora"), message)
        check("refusal: an unrecognised failure passes through with the system's own words",
              (DefaultFileManager.failure(from: bare) as NSError) === bare)

        // The line, every combination that matters, as a pure function.
        typealias Line = DefaultFileManager.SettingsLine
        func line(holds: Bool = false, viewer: Bool = false, problem: DefaultFileManager.LocationProblem? = nil,
                  refused: Bool = false, claiming: Bool = false) -> Line {
            DefaultFileManager.settingsLine(holdsFolderRole: holds, isFileViewer: viewer,
                                            currentName: holds ? "Tursora" : "Finder",
                                            problem: problem, refused: refused, isClaiming: claiming)
        }
        let set = "Set Tursora as Default", offer = "Use Tursora for Show in Finder"
        let refusedLine = "Folders open in Finder. macOS does not let any application change that."
        let offered = Line(status: "Folders open in Finder.", buttonEnabled: true, buttonTitle: set, handBackVisible: false)
        check("line: before any refusal the button is offered", line() == offered, "\(line())")
        check("line: and withheld while a request is outstanding",
              line(claiming: true) == Line(status: offered.status, buttonEnabled: false, buttonTitle: set, handBackVisible: false))
        check("line: after a refusal it names the handler, says why and what still works, and offers the file viewer",
              line(refused: true) == Line(status: refusedLine + " " + DefaultFileManager.refusalWorkaround,
                                          buttonEnabled: true, buttonTitle: offer, handBackVisible: false),
              line(refused: true).status)
        check("line: once Tursora shows files too there is nothing left to press, only to undo",
              line(viewer: true, refused: true) == Line(status: refusedLine + " " + DefaultFileManager.fileViewerSentence,
                                                        buttonEnabled: false, buttonTitle: offer, handBackVisible: true))
        check("line: after a relaunch the file viewer is still reported, and the folder role can be asked for again",
              line(viewer: true) == Line(status: "Folders open in Finder. " + DefaultFileManager.fileViewerSentence,
                                         buttonEnabled: true, buttonTitle: set, handBackVisible: true))
        let both = Line(status: "Tursora opens folders and shows files for other applications.",
                        buttonEnabled: false, buttonTitle: "Tursora Is the Default", handBackVisible: true)
        check("line: holding both roles is the default", line(holds: true, viewer: true) == both)
        check("line: holding both outranks an earlier refusal", line(holds: true, viewer: true, refused: true) == both)
        check("line: the folder role alone still offers the file viewer",
              line(holds: true) == Line(status: "Tursora opens folders.", buttonEnabled: true, buttonTitle: set,
                                        handBackVisible: true))
        check("line: a location problem is still the reason given",
              line(problem: .temporary, refused: true)
                  == Line(status: DefaultFileManager.LocationProblem.temporary.explanation,
                          buttonEnabled: false, buttonTitle: offer, handBackVisible: false))

        // The file viewer: one key in the user's global defaults, never
        // written by the suite. The real one is only read.
        check("file viewer: the system setting reads the domain every application's AppKit reads",
              DefaultFileManager.FileViewerSetting.system.read() == UserDefaults.standard.string(forKey: "NSFileViewer"),
              DefaultFileManager.FileViewerSetting.system.read() ?? "nil")
        let tursora = "com.tursora.Tursora", other = "com.example.Other"
        let viewer = DefaultFileManager.FileViewerSetting.inMemory()
        check("file viewer: nobody holds it to begin with", !DefaultFileManager.isFileViewer(tursora, setting: viewer)
                  && !DefaultFileManager.isFileViewer(nil, setting: viewer))
        check("file viewer: claiming it is read back", DefaultFileManager.makeFileViewer(tursora, setting: viewer)
                  && viewer.read() == tursora)
        check("file viewer: bundle identifiers compare as LaunchServices does, ignoring case",
              DefaultFileManager.isFileViewer("COM.TURSORA.TURSORA", setting: viewer))
        check("file viewer: handing it back removes the key",
              DefaultFileManager.handBackFileViewer(tursora, setting: viewer) && viewer.read() == nil)
        _ = viewer.write(other)
        check("file viewer: another file manager's claim is left alone",
              DefaultFileManager.handBackFileViewer(tursora, setting: viewer) && viewer.read() == other)
        let unsaved = DefaultFileManager.FileViewerSetting(read: { nil }, write: { _ in false })
        check("file viewer: a write that does not stick is reported as such",
              !DefaultFileManager.makeFileViewer(tursora, setting: unsaved))
        check("file viewer: what it offers, and what it does not, is said before it is taken",
              DefaultFileManager.fileViewerOffer.contains("Show in Finder")
                  && DefaultFileManager.fileViewerOffer.contains("keep opening in Finder"))

        // The UI path. The bare executable always has a location problem, which
        // would mask every other state, so the seams stand in for an installed
        // copy that does not hold the folder role.
        let settings = SettingsWindowController()
        let section = settings.generalController.defaultFileManager
        var questions = 0
        var answer = false
        section.folderRoleLocationProblem = { nil }
        section.holdsFolderRole = { false }
        section.fileViewerIdentifier = { tursora }
        section.fileViewerSetting = .inMemory()
        section.confirmFileViewer = { reply in questions += 1; reply(answer) }
        section.sync()
        let before = section.status.stringValue
        check("refusal: an installed copy that is not the default is offered the button",
              section.claimButton.isEnabled && before.hasPrefix("Folders open in ")
                  && section.handBackButton.isHidden, before)
        section.finishClaimingFolderRole(.failure(otherUnderlying))
        check("refusal: an unrecognised failure leaves the button offered and asks nothing",
              !section.folderRoleRefused && section.claimButton.isEnabled
                  && section.status.stringValue == before && questions == 0)
        section.finishClaimingFolderRole(.failure(mapped))
        check("refusal: a refusal asks before Tursora becomes the file viewer",
              section.folderRoleRefused && questions == 1)
        check("refusal: declining changes nothing, and the button now offers the file viewer",
              section.fileViewerSetting.read() == nil && section.claimButton.isEnabled
                  && section.claimButton.title == offer && section.handBackButton.isHidden
                  && section.status.stringValue.hasPrefix(before + " macOS does not let any application change that."),
              section.status.stringValue)
        answer = true
        section.claim(nil)
        check("refusal: pressing again asks again, without asking macOS a second time",
              questions == 2 && !section.isClaimingFolderRole)
        check("refusal: accepting makes Tursora the file viewer",
              DefaultFileManager.isFileViewer(tursora, setting: section.fileViewerSetting))
        section.sync()   // what bringing the window forward again does
        let after = section.status.stringValue
        check("refusal: the line says so, the button rests and Use Finder Again appears",
              after.hasSuffix(DefaultFileManager.fileViewerSentence) && !section.claimButton.isEnabled
                  && !section.handBackButton.isHidden, after)
        section.claim(nil)
        check("refusal: with nothing left to claim, a stray press only explains", questions == 2
                  && DefaultFileManager.isFileViewer(tursora, setting: section.fileViewerSetting))
        section.handBack(nil)
        check("hand back: Use Finder Again removes the file viewer and hides itself",
              section.fileViewerSetting.read() == nil && section.handBackButton.isHidden
                  && section.claimButton.isEnabled && section.claimButton.title == offer)
        _ = section.fileViewerSetting.write(other)
        section.sync()
        check("hand back: another file manager holding the viewer is not reported as Tursora",
              section.handBackButton.isHidden
                  && !section.status.stringValue.contains(DefaultFileManager.fileViewerSentence))
        section.handBack(nil)
        check("hand back: and is not removed by Tursora", section.fileViewerSetting.read() == other)
        settings.close()

        // A request macOS accepted. The completion reports that the request
        // was handled, not that the user agreed, so the role is read back.
        let later = SettingsWindowController()
        let accepted = later.generalController.defaultFileManager
        accepted.folderRoleLocationProblem = { nil }
        accepted.fileViewerIdentifier = { tursora }
        accepted.fileViewerSetting = .inMemory()
        accepted.confirmFileViewer = { reply in questions += 1; reply(true) }
        accepted.holdsFolderRole = { false }
        accepted.finishClaimingFolderRole(.success(()))
        check("accepted: a declined system confirmation leaves the file viewer alone",
              accepted.fileViewerSetting.read() == nil && questions == 2)
        accepted.holdsFolderRole = { true }
        accepted.finishClaimingFolderRole(.success(()))
        check("accepted: holding the folder role brings the file viewer with it, without asking twice",
              accepted.fileViewerSetting.read() == tursora && questions == 2
                  && accepted.status.stringValue == both.status
                  && !accepted.claimButton.isEnabled && !accepted.handBackButton.isHidden,
              accepted.status.stringValue)
        accepted.holdsFolderRole = { false }   // never ask the real LaunchServices to hand the role back
        later.close()

        let fresh = SettingsWindowController()
        check("refusal: it is not remembered beyond the controller that saw it", !fresh.generalController.defaultFileManager.folderRoleRefused)
        fresh.close()
    }
}
