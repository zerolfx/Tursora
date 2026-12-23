import AppKit
@testable import TursoraKit

/// A folder that takes longer than a second to list keeps the application usable.
enum DelayedListingSmokeTests: SmokeSuite {
    static let name = "Delayed listing"

    static func run() async throws {
        let workspace = try SmokeWorkspace("delayed-listing")
        defer { workspace.remove() }
        let provider = SmokeFixtures.HeldProvider(root: workspace.root)
        let listing = provider.hold(workspace.root)
        let model = DirectoryModel(provider: provider)
        model.load(workspace.root)
        // The timer only fires while the main run loop turns, and only it lets the listing go.
        var secondPassed = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            check("slow listing is still pending after one second", model.generation == 0)
            secondPassed = true
            listing.release()
        }
        await waitUntil("initial directory listing completed") { model.generation > 0 }
        check("listing wait keeps the main run loop responsive", secondPassed)
        check("listing wait accepts an empty completed directory", model.generation == 1 && model.items.isEmpty)
    }
}
