import Foundation

/// Whether anybody is there to answer. The smoke-test executable declares its
/// process headless before it creates anything of the application's; the
/// application itself never does. Headless means: preferences and stores are
/// private to the run, no dialog opens (see `Alerts`), and nothing outside the
/// run's own fixtures is touched.
enum RunMode {
    private(set) static var isHeadless = false

    /// Call before the first shared store, preference or window: those read
    /// `isHeadless` once, when they are created.
    static func enterHeadless() { isHeadless = true }

    /// Says in the log of a headless run what a person would have been shown.
    static func log(_ message: @autoclosure () -> String) {
        if isHeadless { print(message()) }
    }
}
