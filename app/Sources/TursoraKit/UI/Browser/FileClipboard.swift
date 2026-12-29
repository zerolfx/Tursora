import AppKit

/// What the app puts on the clipboard, and the files a Paste would move. The
/// cut is app-wide: cut in one tab, paste in another. Every write goes through
/// here, so that copying anything ends it.
enum FileClipboard {
    static let cutDidChange = Notification.Name("tursora.cutStateChanged")

    private static var pasteboard: NSPasteboard { .general }
    private static var cut: (changeCount: Int, urls: [URL])? {
        didSet { NotificationCenter.default.post(name: cutDidChange, object: nil) }
    }

    /// The files cut and not yet pasted. Copying anything in another
    /// application ends a cut too.
    static var cutURLs: Set<URL> {
        guard let cut, cut.changeCount == pasteboard.changeCount else { return [] }
        return Set(cut.urls)
    }

    static func write(_ urls: [URL], cut isCut: Bool = false) {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        cut = isCut ? (pasteboard.changeCount, urls) : nil
    }

    static func write(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        cut = nil
    }

    /// Claims the clipboard for files still being prepared, so that the
    /// previous Copy cannot be pasted by mistake meanwhile. The closure makes
    /// and writes them, unless something else has been copied since (D98).
    static func claim() -> (_ files: () -> [URL]) -> Void {
        cut = nil
        let claimed = pasteboard.clearContents()
        return { files in
            guard pasteboard.changeCount == claimed else { return }
            pasteboard.writeObjects(files() as [NSURL])
        }
    }

    // MARK: - Pasting

    struct Contents {
        let urls: [URL]
        let isCut: Bool
        fileprivate let changeCount: Int
    }
    static var contents: Contents {
        Contents(urls: pasteboard.fileURLs, isCut: !cutURLs.isEmpty, changeCount: pasteboard.changeCount)
    }

    /// Files that were moved cannot be pasted again. A later Copy or Cut stays.
    static func clear(_ pasted: Contents) {
        if pasteboard.changeCount == pasted.changeCount { clear() }
    }
    static func clear() {
        cut = nil
        pasteboard.clearContents()
    }
}
