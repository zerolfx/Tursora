import AppKit
import Quartz

/// "Preview:" — Quick Look inline.
final class InfoPreviewPane: InfoPane {
    private var preview: QLPreviewView?

    init(url: URL, window: NSWindow?) {
        super.init(key: "preview", title: "Preview:", url: url, window: window)
    }

    override func makeContent() -> NSView {
        let preview: QLPreviewView = QLPreviewView(frame: NSRect(x: 0, y: 0, width: InfoWindowController.width - 32, height: 200),
                                                   style: .normal)
        preview.heightAnchor.constraint(equalToConstant: 200).isActive = true
        preview.shouldCloseWithWindow = false
        preview.autostarts = false
        preview.previewItem = url as NSURL
        self.preview = preview
        return preview
    }

    /// With `shouldCloseWithWindow` off, nothing else closes it.
    override func close() {
        preview?.close()
        preview = nil
    }
}
