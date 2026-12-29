import AppKit
@testable import TursoraKit

/// Exercises our update policy and actual controls without constructing Sparkle.
enum UpdateSmokeTests: SmokeSuite {
    static let name = "Updates"

    @MainActor static func run() async throws {
        let domain = "com.tursora.updates-smoke.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(false, forKey: MockDriver.checksKey)
        defaults.set(true, forKey: MockDriver.downloadsKey)
        let driver = MockDriver(defaults: defaults)
        let center = NotificationCenter()
        let updater = AppUpdater(driver: driver, notificationCenter: center)
        let changes = NotificationCounter(AppUpdater.didChange, from: updater, in: center)

        check("updates: construction does not start a driver or overwrite saved preferences",
              driver.startCount == 0 && driver.preferenceWriteCount == 0
              && !updater.automaticallyChecksForUpdates && defaults.bool(forKey: MockDriver.downloadsKey))
        check("updates: actions remain unavailable until startup succeeds",
              !updater.isAvailable && !updater.canCheckForUpdates && !updater.allowsAutomaticUpdates
              && updater.statusText == "Updates have not started.")
        updater.automaticallyChecksForUpdates = true
        updater.automaticallyDownloadsUpdates = false
        updater.checkForUpdates(nil)
        check("updates: pre-start actions cannot write preferences or launch checks",
              driver.preferenceWriteCount == 0 && driver.checkCount == 0)
        updater.start()
        updater.start()
        check("updates: repeated startup starts once and preserves both saved choices",
              driver.startCount == 1 && driver.preferenceWriteCount == 0 && updater.isAvailable
              && !updater.automaticallyChecksForUpdates && defaults.bool(forKey: MockDriver.downloadsKey))
        check("updates: disabling automatic checks preserves manual checking",
              updater.canCheckForUpdates && !updater.allowsAutomaticUpdates
              && updater.statusText == "No update checks yet.")
        updater.automaticallyDownloadsUpdates = false
        check("updates: disabled automatic-download control cannot change its saved choice",
              driver.preferenceWriteCount == 0 && defaults.bool(forKey: MockDriver.downloadsKey)
              && !updater.automaticallyDownloadsUpdates)
        let unchangedCount = changes.count
        updater.automaticallyChecksForUpdates = false
        check("updates: assigning an unchanged setting neither writes nor refreshes",
              driver.preferenceWriteCount == 0 && changes.count == unchangedCount)
        updater.automaticallyChecksForUpdates = true
        updater.automaticallyDownloadsUpdates = false
        let restoredDriver = MockDriver(defaults: defaults)
        let restored = AppUpdater(driver: restoredDriver, notificationCenter: NotificationCenter())
        restored.start()
        check("updates: settings pass through to driver persistence across service instances",
              restored.automaticallyChecksForUpdates && !restored.automaticallyDownloadsUpdates
              && restoredDriver.preferenceWriteCount == 0)
        driver.permitsAutomaticUpdates = false
        driver.onChange?()
        updater.automaticallyDownloadsUpdates = true
        check("updates: host policy can prohibit automatic downloads while manual checks remain usable",
              !updater.allowsAutomaticUpdates && !updater.automaticallyDownloadsUpdates && updater.canCheckForUpdates)
        driver.permitsAutomaticUpdates = true
        driver.onChange?()

        let preferences = AppPreferences(defaults: defaults, notificationCenter: NotificationCenter())
        let workspace = try SmokeWorkspace("updates")
        defer { workspace.remove() }
        let views = workspace.viewProperties
        let first = SettingsWindowController(preferences: preferences, viewPropertiesStore: views, updater: updater)
        let second = SettingsWindowController(preferences: preferences, viewPropertiesStore: views, updater: updater)
        defer { first.close(); second.close() }
        let page = first.updatesController, otherPage = second.updatesController
        check("updates UI: both windows initially reflect driver state and available actions",
              [page, otherPage].allSatisfy {
                  $0.automaticChecksCheckbox.state == .on && $0.automaticChecksCheckbox.isEnabled
                  && $0.automaticDownloadsCheckbox.state == .off && $0.automaticDownloadsCheckbox.isEnabled
                  && $0.checkButton.isEnabled && $0.status.stringValue == updater.statusText
              })
        check("updates UI: General stays the initial tab and Updates is independently selectable",
              first.settingsTabs.tabViewItems.map(\.label) == ["General", "Shortcuts", "Terminal", "Updates"]
              && first.settingsTabs.selectedTabViewItem?.identifier as? String == "general")
        first.settingsTabs.selectTabViewItem(withIdentifier: "updates")
        first.window?.contentView?.layoutSubtreeIfNeeded()
        checkUpdateLayout(first)
        page.automaticDownloadsCheckbox.performClick(nil)
        check("updates UI: clicking automatic installation saves and refreshes both windows",
              updater.automaticallyDownloadsUpdates
              && page.automaticDownloadsCheckbox.state == .on
              && otherPage.automaticDownloadsCheckbox.state == .on)
        page.automaticChecksCheckbox.performClick(nil)
        check("updates UI: disabling checks disables installation while preserving its saved preference",
              !updater.automaticallyChecksForUpdates && !updater.automaticallyDownloadsUpdates
              && defaults.bool(forKey: MockDriver.downloadsKey)
              && [page, otherPage].allSatisfy {
                  $0.automaticChecksCheckbox.state == .off
                  && $0.automaticDownloadsCheckbox.state == .off
                  && !$0.automaticDownloadsCheckbox.isEnabled && $0.checkButton.isEnabled
              })
        check("updates UI: manual button has a real updater target and unambiguous selector",
              page.checkButton.target === updater
              && page.checkButton.action == #selector(AppUpdater.checkForUpdates(_:)))
        page.checkButton.performClick(nil)
        updater.checkForUpdates(nil)
        check("updates UI: manual checking runs with scheduling off and rejects a busy repeat",
              driver.checkCount == 1 && !page.checkButton.isEnabled
              && !otherPage.checkButton.isEnabled && !updater.canCheckForUpdates)
        let date = Date(timeIntervalSince1970: 1_789_200_000)
        driver.lastUpdateCheckDate = date
        driver.canCheckForUpdates = true
        driver.onChange?()
        let expectedStatus = "Last checked: " + DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
        check("updates UI: completion refreshes the last-check date and re-enables both buttons",
              page.checkButton.isEnabled && otherPage.checkButton.isEnabled
              && page.status.stringValue == expectedStatus && otherPage.status.stringValue == expectedStatus)
        otherPage.automaticChecksCheckbox.performClick(nil)
        check("updates UI: re-enabling checks restores saved automatic installation in both windows",
              updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates
              && page.automaticDownloadsCheckbox.isEnabled && otherPage.automaticDownloadsCheckbox.isEnabled)
        driver.permitsAutomaticUpdates = false
        driver.onChange?()
        check("updates UI: a driver policy change refreshes automatic-installation enablement",
              !page.automaticDownloadsCheckbox.isEnabled && !otherPage.automaticDownloadsCheckbox.isEnabled
              && page.checkButton.isEnabled)

        failureChecks(defaults: defaults, preferences: preferences, views: views)
        headlessAndMenuChecks()
        injectedMenuChecks(updater: updater, driver: driver)
    }

    private static func failureChecks(defaults: UserDefaults, preferences: AppPreferences,
                                      views: DirectoryViewPropertiesStore) {
        let driver = MockDriver(defaults: defaults)
        driver.startError = NSError(domain: "Tursora.UpdateSmokeTests", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "The update test configuration is unavailable."])
        let updater = AppUpdater(driver: driver, notificationCenter: NotificationCenter())
        let settings = SettingsWindowController(preferences: preferences, viewPropertiesStore: views, updater: updater)
        defer { settings.close() }
        let page = settings.updatesController
        updater.start()
        updater.checkForUpdates(nil)
        check("updates: a startup error disables actions and leaves the driver unstarted",
              !updater.isStarted && !updater.isAvailable && !updater.canCheckForUpdates && driver.checkCount == 0)
        check("updates UI: startup failure appears inline without a modal or sheet",
              page.status.stringValue.contains("The update test configuration is unavailable.")
              && !page.automaticChecksCheckbox.isEnabled
              && !page.automaticDownloadsCheckbox.isEnabled && !page.checkButton.isEnabled
              && settings.window?.attachedSheet == nil && NSApp.modalWindow == nil)
        driver.startError = nil
        updater.start()
        check("updates: retry after a startup error clears the failure and refreshes settings",
              driver.startCount == 2 && updater.isAvailable && updater.unavailableReason == nil
              && page.checkButton.isEnabled
              && page.status.stringValue == "No update checks yet.")
        updater.start()
        check("updates: a successful retry is also idempotent", driver.startCount == 2)
    }

    private static func headlessAndMenuChecks() {
        let updater = AppUpdater.shared
        updater.start()
        updater.checkForUpdates(nil)
        updater.automaticallyChecksForUpdates = true
        updater.automaticallyDownloadsUpdates = true
        check("updates: smoke shared service never starts or enables network-capable actions",
              RunMode.isHeadless && !updater.isStarted && !updater.isAvailable
              && !updater.canCheckForUpdates && !updater.automaticallyChecksForUpdates
              && !updater.automaticallyDownloadsUpdates
              && updater.statusText == "Updates are disabled during automated tests.")
        guard let delegate = NSApp.delegate as? AppDelegate,
              let menu = NSApp.mainMenu?.items.first?.submenu,
              let item = menu.items.first(where: { $0.title == "Check for Updates…" }) else {
            fail("updates menu: application menu contains the update command")
        }
        check("updates menu: command routes to the application delegate without reserving a shortcut",
              item.action == #selector(AppDelegate.checkForUpdates(_:)) && item.target == nil
              && item.keyEquivalent.isEmpty && delegate.responds(to: item.action))
        menu.update()
        check("updates menu: actual menu validation disables checking during smoke runs",
              !delegate.validateMenuItem(item) && !item.isEnabled)
        let sent = NSApp.sendAction(item.action!, to: delegate, from: item)
        check("updates menu: real selector dispatch safely obeys headless unavailability",
              sent && !updater.isStarted && NSApp.modalWindow == nil)
        let unrelated = NSMenuItem(title: "Settings…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",")
        check("updates menu: updater availability does not disable other application commands",
              delegate.validateMenuItem(unrelated))
    }

    private static func checkUpdateLayout(_ settings: SettingsWindowController) {
        guard let content = settings.window?.contentView,
              let tab = settings.settingsTabs.selectedTabViewItem?.view else { fail("updates UI: selected tab has content") }
        let page = settings.updatesController
        let controls: [NSView] = [page.automaticChecksCheckbox, page.automaticDownloadsCheckbox,
                                 page.checkButton, page.status]
        check("updates UI: every update control has a usable frame inside its tab and window",
              controls.allSatisfy { view in
                  let frame = view.convert(view.bounds, to: tab)
                  return frame.width > 100 && frame.height >= 14 && tab.bounds.contains(frame)
                      && content.bounds.contains(view.convert(view.bounds, to: content))
              })
        let frames = controls.map { $0.convert($0.bounds, to: tab) }
        check("updates UI: checkboxes, manual action and status never overlap",
              frames.enumerated().allSatisfy { index, frame in
                  frames.dropFirst(index + 1).allSatisfy { !frame.intersects($0) }
              })
        check("updates UI: the automatic-installation checkbox title fits without truncation",
              page.automaticDownloadsCheckbox.frame.width + 1
              >= page.automaticDownloadsCheckbox.intrinsicContentSize.width)
    }

    private static func injectedMenuChecks(updater: AppUpdater, driver: MockDriver) {
        let delegate = AppDelegate(updater: updater)
        guard let menu = MainMenu.build().items.first?.submenu,
              let item = menu.items.first(where: { $0.action == #selector(AppDelegate.checkForUpdates(_:)) }) else {
            fail("updates menu: injectable delegate uses the production command")
        }
        // A detached menu has no application responder chain. Give its actual
        // production item the injected delegate while preserving its selector.
        item.target = delegate
        menu.update()
        check("updates menu: a ready driver enables the actual menu item",
              delegate.validateMenuItem(item) && item.isEnabled)
        let oldCount = driver.checkCount
        let sent = NSApp.sendAction(item.action!, to: item.target, from: item)
        menu.update()
        check("updates menu: real dispatch starts one check and disables a busy menu item",
              sent && driver.checkCount == oldCount + 1 && !item.isEnabled && !delegate.validateMenuItem(item))
        _ = NSApp.sendAction(item.action!, to: item.target, from: item)
        check("updates menu: repeated dispatch while busy cannot create a second check",
              driver.checkCount == oldCount + 1)
        driver.canCheckForUpdates = true
        driver.onChange?()
        menu.update()
        check("updates menu: completing the check re-enables the command", item.isEnabled)
        updater.automaticallyChecksForUpdates = false
        menu.update()
        check("updates menu: opting out of scheduling leaves the manual menu command enabled", item.isEnabled)
    }

    private final class MockDriver: AppUpdateDriver {
        static let checksKey = "updateSmokeAutomaticallyChecks"
        static let downloadsKey = "updateSmokeAutomaticallyDownloads"
        private let defaults: UserDefaults
        var onChange: (() -> Void)?
        var permitsAutomaticUpdates = true
        var allowsAutomaticUpdates: Bool { permitsAutomaticUpdates && automaticallyChecksForUpdates }
        var canCheckForUpdates = true
        var lastUpdateCheckDate: Date?
        var startError: Error?
        private(set) var startCount = 0
        private(set) var checkCount = 0
        private(set) var preferenceWriteCount = 0

        init(defaults: UserDefaults) { self.defaults = defaults }

        var automaticallyChecksForUpdates: Bool {
            get { defaults.bool(forKey: Self.checksKey) }
            set { defaults.set(newValue, forKey: Self.checksKey); preferenceWriteCount += 1; onChange?() }
        }
        var automaticallyDownloadsUpdates: Bool {
            // Sparkle's effective value is false while automatic updates are
            // unavailable; its stored choice survives disabling checks.
            get { allowsAutomaticUpdates && defaults.bool(forKey: Self.downloadsKey) }
            set { defaults.set(newValue, forKey: Self.downloadsKey); preferenceWriteCount += 1; onChange?() }
        }
        func start() throws {
            startCount += 1
            if let startError { throw startError }
        }
        func checkForUpdates() {
            checkCount += 1
            canCheckForUpdates = false
            onChange?()
        }
    }
}
