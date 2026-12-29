import AppKit

/// The application, for the executables that run it: `Tursora` itself and the
/// smoke tests. Everything else in this module is internal.
public enum TursoraApp {
    public static func run() { run { AppDelegate() } }

    /// Never returns: quitting ends the process.
    static func run(_ makeDelegate: () -> AppDelegate) {
        let app = NSApplication.shared
        // NSApplication does not retain its delegate.
        let delegate = makeDelegate()
        app.delegate = delegate
        // Explicit so the app behaves the same whether launched from the .app
        // bundle or straight from `swift run` during development.
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
