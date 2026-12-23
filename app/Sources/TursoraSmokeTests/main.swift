import AppKit
@testable import TursoraKit

// Headless first: preferences, stores and windows read it when they are created.
RunMode.enterHeadless()
PreferencesIsolationSmokeTests.captureProductionPreferences()
TursoraApp.run {
    AppDelegate { delegate in
        let window = delegate.newWindow(delegate)
        // Once launching has finished.
        DispatchQueue.main.async { Task { await SmokeRunner.run(window) } }
    }
}
