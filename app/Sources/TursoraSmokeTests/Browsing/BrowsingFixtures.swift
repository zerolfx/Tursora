import AppKit
@testable import TursoraKit

extension SmokeFixtures {
    /// Real listings, recorded by folder. The next listing of one folder can be
    /// held after the folder was read, so what it delivers is out of date.
    final class RecordingProvider: FileProvider {
        let homeURL: URL
        private let base = LocalFileProvider()
        private let lock = NSLock()
        private var started: [String] = []
        private var finished: [String] = []
        private var gates: [String: WorkerGate] = [:]
        init(home: URL) { homeURL = home }

        /// Physical paths of the folders asked for, in order.
        var requests: [String] { lock.withLock { started } }
        func count(at url: URL) -> Int { requests.filter { $0 == physicalPath(url) }.count }
        /// How many of them have run to their end, held ones included.
        func completedCount(at url: URL) -> Int { lock.withLock { finished }.filter { $0 == physicalPath(url) }.count }
        func holdNext(_ url: URL) -> WorkerGate {
            let gate = WorkerGate(), path = physicalPath(url)
            lock.withLock { gates[path] = gate }
            return gate
        }

        func displayName(for url: URL) -> String { url.lastPathComponent }
        func listDirectory(_ url: URL) throws -> [FileItem] {
            let path = physicalPath(url)
            let gate = lock.withLock {
                started.append(path)
                return gates.removeValue(forKey: path)
            }
            let items = Result { try base.listDirectory(url) }
            gate?.arriveAndWait()
            lock.withLock { finished.append(path) }
            return try items.get()
        }
    }

    /// The path libc and FSEvents report: /private/var/…, which Foundation
    /// shortens to /var/…. An item that is gone is placed by its folder.
    static func physicalPath(_ url: URL) -> String {
        if let real = url.path.realPath { return real }
        let parent = url.deletingLastPathComponent()
        guard parent.path != url.path else { return url.path }
        return (physicalPath(parent) as NSString).appendingPathComponent(url.lastPathComponent)
    }
}

@MainActor
extension SmokeChecks {
    /// Runs each section in a workspace of its own, so none meets the files or
    /// the remembered views of another.
    static func inOwnWorkspaces(_ suite: String,
                                _ sections: @MainActor (SmokeWorkspace) async throws -> Void...) async throws {
        for section in sections {
            let workspace = try SmokeWorkspace(suite)
            defer { workspace.remove() }
            try await section(workspace)
        }
    }

    static func fieldEditor(of bar: BreadcrumbBar) -> NSTextView {
        guard let editor = bar.textField.currentEditor() as? NSTextView else {
            fail("address field editor exists",
                 "editing=\(bar.isEditing), fieldHidden=\(bar.textField.isHidden), ancestorHidden=\(bar.isHiddenOrHasHiddenAncestor), "
                     + "windowVisible=\(bar.window?.isVisible ?? false), windowKey=\(bar.window?.isKeyWindow ?? false), "
                     + "fieldFrame=\(bar.textField.frame), firstResponder=\(String(describing: bar.window?.firstResponder))")
        }
        return editor
    }

    /// Replaces the text of the address being edited, as typing over it does.
    static func typeText(_ text: String, in bar: BreadcrumbBar) {
        bar.layoutSubtreeIfNeeded()
        let editor = fieldEditor(of: bar)
        editor.string = text
        editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        bar.textField.textChanged()
    }
}
