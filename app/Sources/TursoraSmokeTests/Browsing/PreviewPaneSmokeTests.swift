import AppKit
@testable import TursoraKit

/// The docked preview pane, driven through the real window controller so the
/// split item, the selection path and the session round trip are all exercised
/// rather than described.
enum PreviewPaneSmokeTests: SmokeSuite {
    static let name = "Preview pane"
    static let checkPrefix = "preview pane: "

    @MainActor static func run() async throws {
        textKitVersion()
        markdownDetection()
        try await inOwnWorkspaces("preview", paneLifecycle, reopenOnSeveralItems)
        sessionRoundTrip()
    }

    /// A Markdown table needs `NSTextTableBlock`, which TextKit 2 ignores in
    /// silence — the cells stack, no error is raised, and the text still reads
    /// correctly in a log, so nothing else in this suite would catch it.
    private static func textKitVersion() {
        let view = MarkdownTextView()
        check("the Markdown view is on TextKit 1, which tables require",
              view.textLayoutManager == nil)
        view.textStorage?.setAttributedString(
            MarkdownRenderer.render("| A | B |\n|---|---|\n| 1 | 2 |\n"))
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        let used = view.layoutManager?.usedRect(for: view.textContainer!) ?? .zero
        check("a table lays out wider than a single stacked column",
              used.width > 120, "\(used.width)")
    }

    private static func markdownDetection() {
        check("common Markdown extensions are recognised",
              ["a.md", "b.markdown", "c.mdown", "d.mkd", "e.mdwn"]
                  .allSatisfy { PreviewPanelController.isMarkdown(URL(fileURLWithPath: "/tmp/\($0)")) })
        check("other documents are not treated as Markdown",
              !["a.txt", "b.pdf", "c.png", "d"].contains {
                  PreviewPanelController.isMarkdown(URL(fileURLWithPath: "/tmp/\($0)")) })
        check("the extension match ignores case",
              PreviewPanelController.isMarkdown(URL(fileURLWithPath: "/tmp/README.MD")))
    }

    @MainActor private static func paneLifecycle(_ workspace: SmokeWorkspace) async throws {
        let note = try workspace.file("note.md", "# Heading\n\nbody text here\n")
        let plain = try workspace.file("plain.txt", "not markdown")
        let controller = workspace.openWindow(size: NSSize(width: 1200, height: 700), key: true)
        await expectEventually("fixture loaded") { controller.browser.model.generation > 0 }

        check("the pane starts hidden", !controller.preview.isVisible)
        controller.togglePreviewPane(nil)
        check("toggling shows the pane", controller.preview.isVisible && controller.preview.panel != nil)
        guard let panel = controller.preview.panel else { return }
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        check("the pane has a usable width", panel.view.bounds.width >= 220, "\(panel.view.bounds.width)")

        // The file view is empty of a selection, so the pane shows the folder.
        panel.show(note)
        check("a Markdown file renders as text, not through Quick Look",
              panel.isShowingMarkdown && panel.quickLook?.isHidden != false)
        check("the rendered text is the document, with separators",
              panel.textView.string.contains("Heading") && panel.textView.string.contains("\n"),
              panel.textView.string.debugDescription)
        check("the pane titles itself with the file name", panel.header.titleLabel.stringValue == "note.md", panel.header.titleLabel.stringValue)

        panel.show(plain)
        check("a non-Markdown file falls back to Quick Look", !panel.isShowingMarkdown)

        // Hiding and reopening on an UNCHANGED selection. `show` skips a
        // repeated URL, and hiding empties the Quick Look view, so a pane hidden
        // while showing a file could come back blank. Driven straight on the
        // panel: through the window controller, the selection would clear the
        // pane on the way.
        panel.paneHidden()
        panel.show(plain)
        check("reopening on the same file shows it again, not a blank pane",
              panel.quickLook?.isHidden == false && panel.emptyLabel.isHidden,
              "quickLook hidden=\(String(describing: panel.quickLook?.isHidden)), empty hidden=\(panel.emptyLabel.isHidden)")
        // Nothing to show any more, but the hidden pane still holds the
        // last document: nil matches the URL that hiding cleared.
        for file in [note, plain] {
            panel.show(file)
            panel.paneHidden()
            panel.show(nil)
            check("reopening with nothing to show does not bring \(file.lastPathComponent) back",
                  !panel.emptyLabel.isHidden && panel.header.titleLabel.stringValue == "Preview" && panel.state == .empty,
                  "title=\(panel.header.titleLabel.stringValue) empty hidden=\(panel.emptyLabel.isHidden)")
        }

        panel.show(nil)
        check("no selection shows the empty state", !panel.emptyLabel.isHidden)

        let width = panel.view.bounds.width
        controller.preview.hide()
        check("hiding removes the split item but keeps the controller",
              !controller.preview.isVisible && controller.preview.panel === panel)
        controller.togglePreviewPane(nil)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        check("reopening restores roughly the width it was closed at",
              controller.preview.panel === panel && abs(panel.view.bounds.width - width) < 40,
              "was \(width), now \(panel.view.bounds.width)")

        // The sidebar is addressed by index elsewhere, so the pane must be
        // appended rather than inserted or that lookup silently shifts.
        check("the pane is appended, leaving the sidebar first",
              (controller.contentViewController as? NSSplitViewController)?.splitViewItems.first?.viewController.children.first === controller.sidebar)
    }

    /// The same through the window: the selection changes while the pane is
    /// hidden, and several items have no preview.
    @MainActor private static func reopenOnSeveralItems(_ workspace: SmokeWorkspace) async throws {
        let files = try ["one.md", "two.md"].map { try workspace.file($0, "# Title\n") }
        let controller = workspace.openWindow(size: NSSize(width: 1200, height: 700), key: true)
        let browser = controller.browser
        await listed(browser, at: workspace.root, names: ["one.md", "two.md"])
        browser.fileView.select(urls: [files[0]])
        controller.togglePreviewPane(nil)
        check("the pane opens on the selected file", controller.preview.panel?.header.titleLabel.stringValue == "one.md",
              controller.preview.panel?.header.titleLabel.stringValue ?? "nil")
        controller.togglePreviewPane(nil)
        browser.fileView.select(urls: files)
        check("two files are selected while the pane is hidden", browser.infoTargets.count == 2 && !controller.preview.isVisible)
        controller.togglePreviewPane(nil)
        check("the pane reopens empty for several items, not on the earlier file",
              controller.preview.panel?.emptyLabel.isHidden == false && controller.preview.panel?.header.titleLabel.stringValue == "Preview",
              controller.preview.panel?.header.titleLabel.stringValue ?? "nil")
    }

    /// A pane that does not survive a quit is not a pane that "stays open".
    private static func sessionRoundTrip() {
        let state = WorkspaceWindowState(tabs: [WorkspaceTabState(panes: [
            WorkspacePaneState(url: URL(fileURLWithPath: NSHomeDirectory()))])],
            previewVisible: true, previewWidth: 412)
        guard let data = try? JSONEncoder().encode(state),
              let back = try? JSONDecoder().decode(WorkspaceWindowState.self, from: data) else {
            fail("window state round-trips")
        }
        check("the pane's visibility survives a session round trip", back.previewVisible)
        check("the pane's width survives a session round trip", back.previewWidth == 412, "\(back.previewWidth)")

        // An older session file has neither key; it must decode, not fail.
        let legacy = Data("""
        {"tabs":[{"panes":[{"url":"file:///tmp/"}]}],"selectedTabIndex":0}
        """.utf8)
        let old = try? JSONDecoder().decode(WorkspaceWindowState.self, from: legacy)
        check("a session saved before the pane existed still decodes", old != nil)
        check("and defaults to hidden", old?.previewVisible == false)

        let absurd = WorkspaceWindowState(tabs: state.tabs, previewVisible: true, previewWidth: 99_999)
        check("an absurd stored width is clamped",
              (absurd.sanitized()?.previewWidth ?? 0) <= 720, "\(absurd.sanitized()?.previewWidth ?? -1)")
    }
}
