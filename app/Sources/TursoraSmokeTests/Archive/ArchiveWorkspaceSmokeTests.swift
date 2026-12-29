import AppKit
@testable import TursoraKit

/// The registry of mounted ZIPs and the provider that lists them: how a
/// location inside a ZIP maps to its private copy and back, what each row
/// says, and what is refused.
enum ArchiveWorkspaceSmokeTests: SmokeSuite {
    static let name = "Archive workspace"

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-workspace").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try await SampleArchive(in: root)
        defer { sample.workspace.shutdownAll() }
        try unpreparedChecks(sample)
        let session = try await mountChecks(sample)
        try await listingChecks(sample, session)
        try mappingChecks(sample, session)
        let noteItem = try entryChecks(sample, session)
        try aliasChecks(sample, session)
        try await addressChecks(sample)
        try await editedSnapshotChecks(sample, session, noteItem)
        try await otherArchiveChecks(sample, session)
        try await encryptedMemberChecks(sample)
        try await refusedBatchChecks(sample)
        try await linkedArchiveChecks(in: root)
        try await rowChecks(in: root)
        try await systemAliasRecoveryChecks(sample)

        let fm = FileManager.default
        sample.workspace.shutdownAll()
        check("workspace shutdown closes snapshots without touching originals",
              session.isClosed && !fm.fileExists(atPath: session.storageURL.path)
              && fm.fileExists(atPath: sample.archive.path) && fm.fileExists(atPath: sample.note.path))
        check("closed workspace rejects subsequent reads", (try? sample.workspace.physicalURL(for: sample.logicalFolder)) == nil)
    }

    /// A ZIP of a folder with a nested file and three links — one that stays
    /// inside, one that leaves, one that leads nowhere — in a workspace of its
    /// own. The names need escaping in a URL.
    private struct SampleArchive {
        let root: URL, folder: URL, nested: URL, note: URL, outside: URL
        /// A folder that is only named like a ZIP.
        let plainDirectory: URL
        let archive: URL, data: Data
        let workspace: ArchiveWorkspace, provider: ArchiveFileProvider
        var logicalFolder: URL { archive.appendingPathComponent(folder.lastPathComponent) }
        var logicalNested: URL { logicalFolder.appendingPathComponent(nested.lastPathComponent) }
        var logicalNote: URL { logicalNested.appendingPathComponent(note.lastPathComponent) }

        @MainActor init(in root: URL) async throws {
            let fm = FileManager.default
            self.root = root
            folder = root.appendingPathComponent("Folder #50%", isDirectory: true)
            nested = folder.appendingPathComponent("深 度", isDirectory: true)
            note = nested.appendingPathComponent("report #100%.txt")
            outside = root.appendingPathComponent("outside.txt")
            plainDirectory = root.appendingPathComponent("ordinary.zip", isDirectory: true)
            archive = root.appendingPathComponent("Sample #100%.zip")
            workspace = ArchiveWorkspace()
            provider = ArchiveFileProvider(base: LocalFileProvider(), workspace: workspace)
            try fm.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("snapshot contents".utf8).write(to: note)
            try Data("outside original".utf8).write(to: outside)
            for (name, target) in [("escape", outside.path), ("missing", "missing-target"), ("safe-link", "深 度/report #100%.txt")] {
                try fm.createSymbolicLink(atPath: folder.appendingPathComponent(name).path, withDestinationPath: target)
            }
            try fm.createDirectory(at: plainDirectory, withIntermediateDirectories: false)
            try fm.moveItem(at: try await SmokeFixtures.compress([folder], to: root), to: archive)
            data = try Data(contentsOf: archive)
        }

        func resolveDirectory(_ text: String, cwd: URL? = nil) -> URL? {
            PathCompleter.resolveDirectory(text, cwd: cwd ?? root, home: root, workspace: workspace)
        }
        func resolveLocation(_ text: String, cwd: URL? = nil) -> URL? {
            PathCompleter.resolveNavigationLocation(text, cwd: cwd ?? root, home: root, workspace: workspace)
        }
    }

    @MainActor private static func unpreparedChecks(_ sample: SampleArchive) throws {
        let workspace = sample.workspace, archive = sample.archive
        check("archive workspace detects ZIP root and unprepared child",
              workspace.locate(archive).archiveURL == archive && workspace.locate(sample.logicalNote).archiveURL == archive)
        check("archive workspace leaves directories named zip ordinary",
              try workspace.locate(sample.plainDirectory).archiveURL == nil
              && sample.provider.listDirectory(sample.plainDirectory).isEmpty)
        check("unprepared ZIP file remains a readable ordinary file", try workspace.physicalURL(for: archive) == archive)
        check("unprepared logical child cannot be read as an ordinary path",
              (try? workspace.physicalURL(for: sample.logicalNote)) == nil)
        AppPreferences.shared.experimentalZIPBrowsingEnabled = false
        check("disabled experiment does not resolve a new ZIP directory", sample.resolveDirectory(archive.path) == nil)
        AppPreferences.shared.experimentalZIPBrowsingEnabled = true
        check("address accepts an unprepared ZIP root", sample.resolveDirectory(archive.path) == archive)
        check("address accepts a trailing slash on a ZIP root", sample.resolveDirectory(archive.path + "/") == archive)
        check("unprepared children are only navigation candidates",
              sample.resolveDirectory(sample.logicalNested.path) == nil
              && sample.resolveLocation(sample.logicalNested.path) == sample.logicalNested)
    }

    /// Mounting reads the table of contents and writes the shape, not the bytes.
    @MainActor private static func mountChecks(_ sample: SampleArchive) async throws -> ArchiveBrowsingSession {
        let fm = FileManager.default
        async let first = sample.workspace.prepared(sample.archive)
        async let second = sample.workspace.prepared(sample.archive)
        let (session, reused) = try await (first, second)
        check("concurrent preparation coalesces into one retained snapshot", session === reused)
        let staged = regularFiles(in: session)
        check("mounting a ZIP writes no file contents at all", staged.isEmpty, "\(staged)")
        let folder = session.rootURL.appendingPathComponent(sample.folder.lastPathComponent)
        check("mounting a ZIP does write the directory skeleton", fm.fileExists(atPath: folder.path))
        check("mounting a ZIP writes the symbolic links, so containment can be judged",
              (try? fm.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("escape").path)) != nil)
        return session
    }

    /// The archive paths of every regular file in the session's private copy.
    private static func regularFiles(in session: ArchiveBrowsingSession) -> [String] {
        let fm = FileManager.default
        guard let everything = fm.enumerator(at: session.rootURL, includingPropertiesForKeys: nil)?.allObjects as? [URL] else {
            return ["the private copy cannot be read"]
        }
        return everything.filter { (try? fm.attributesOfItem(atPath: $0.path))?[.type] as? FileAttributeType == .typeRegular }
            .map { session.archivePath(of: $0) ?? $0.path }
    }

    /// Listing never extracts (D102); a prefetch brings a folder's own files
    /// and nothing else.
    @MainActor private static func listingChecks(_ sample: SampleArchive, _ session: ArchiveBrowsingSession) async throws {
        let fm = FileManager.default
        let physicalNote = [sample.folder, sample.nested, sample.note]
            .reduce(session.rootURL) { $0.appendingPathComponent($1.lastPathComponent) }
        _ = try sample.provider.listDirectory(sample.logicalFolder)
        check("listing a directory leaves a deeper directory's files alone", !fm.fileExists(atPath: physicalNote.path))
        _ = try sample.provider.listDirectory(sample.logicalNested)
        check("listing a directory extracts nothing, not even its own files", !fm.fileExists(atPath: physicalNote.path))
        let started = await prefetch(sample.logicalNested, in: sample.workspace)
        check("a prefetch brings in that directory's own files", started && physicalNote.fileText == "snapshot contents")
    }

    /// Returns once the folder's files are in; false when nothing had to be read.
    @MainActor private static func prefetch(_ folder: URL, in workspace: ArchiveWorkspace) async -> Bool {
        var finished = false
        let request = workspace.prefetch(folder) { finished = true }
        await waitUntil("the prefetch of \(folder.lastPathComponent) finishes") { finished }
        return request != nil
    }

    @MainActor private static func mappingChecks(_ sample: SampleArchive, _ session: ArchiveBrowsingSession) throws {
        let workspace = sample.workspace, archive = sample.archive
        check("ZIP session preserves original logical archive identity", session.archiveURL == archive)
        check("root maps between original ZIP and private directory",
              try workspace.physicalURL(for: archive) == session.rootURL && workspace.logicalURL(for: session.rootURL) == archive)
        let physicalNote = try workspace.physicalURL(for: sample.logicalNote)
        check("special characters survive component-by-component mapping",
              workspace.logicalURL(for: physicalNote) == sample.logicalNote
              && physicalNote.lastPathComponent == sample.note.lastPathComponent && physicalNote.fileText == "snapshot contents")
        check("child and root parents remain logical file locations",
              sample.logicalNested.deletingLastPathComponent().path == sample.logicalFolder.path
              && workspace.logicalURL(for: session.rootURL).deletingLastPathComponent().path == sample.root.path)
        check("registry recognizes logical and physical descendants",
              workspace.session(for: sample.logicalNote) === session && workspace.session(for: physicalNote) === session
              && workspace.locate(sample.logicalFolder).isMounted)
        check("ordinary siblings never become archive locations",
              !workspace.locate(sample.outside).isMounted && workspace.logicalURL(for: sample.outside) == sample.outside)
    }

    /// Returns the item of the nested file.
    @MainActor private static func entryChecks(_ sample: SampleArchive, _ session: ArchiveBrowsingSession) throws -> FileItem {
        let workspace = sample.workspace, provider = sample.provider
        let roots = try provider.listDirectory(sample.archive)
        check("archive provider lists logical roots with readable snapshot content",
              roots.count == 1 && roots[0].url == sample.logicalFolder && roots[0].isArchiveEntry && roots[0].isNavigable
              && roots[0].contentURL != roots[0].url)
        let entries = try provider.listDirectory(sample.logicalFolder)
        guard let escaped = entries.first(where: { $0.name == "escape" }), let missing = entries.first(where: { $0.name == "missing" }),
              let safeLink = entries.first(where: { $0.name == "safe-link" }),
              let noteItem = try provider.listDirectory(sample.logicalNested).first else { fail("the sample's entries are listed") }
        check("escaped links remain inert visible entries",
              !escaped.canAccess && !escaped.isNavigable && escaped.publishedContentURL == nil && !ThumbnailProvider.canPreview(escaped))
        check("dangling links remain inert without breaking directory listing",
              !missing.canAccess && missing.publishedContentURL == nil && entries.contains { $0.name == sample.nested.lastPathComponent })
        check("contained symlinks remain readable", safeLink.canAccess && safeLink.publishedContentURL != nil)
        check("physicalURL rejects escaped links and private workspace parents",
              (try? workspace.physicalURL(for: escaped.url)) == nil
              && (try? workspace.physicalURL(for: session.rootURL.appendingPathComponent("../unpublished"))) == nil)
        check("content items expose logical identity and physical bytes separately",
              try noteItem.url == sample.logicalNote && noteItem.publishedContentURL == workspace.physicalURL(for: sample.logicalNote))
        guard let ordinaryZIP = FileItem(url: sample.archive) else { fail("the ZIP itself is an item") }
        check("ordinary ZIP item still reads original after session preparation",
              !ordinaryZIP.isArchiveEntry && ordinaryZIP.contentURL == sample.archive && ordinaryZIP.publishedContentURL == sample.archive)
        let ordinaryItems = try provider.listDirectory(sample.root)
        let zipItem = ordinaryItems.first { $0.name == sample.archive.lastPathComponent }
        check("provider delegates ordinary directory entries unchanged",
              zipItem?.publishedContentURL == zipItem?.url
              && ordinaryItems.first { $0.name == sample.plainDirectory.lastPathComponent }?.isNavigable == true
              && ordinaryItems.allSatisfy { !$0.isArchiveEntry })
        return noteItem
    }

    /// Other spellings of the private copy: links to it, and the system's
    /// /var for /private/var.
    @MainActor private static func aliasChecks(_ sample: SampleArchive, _ session: ArchiveBrowsingSession) throws {
        let fm = FileManager.default
        let workspace = sample.workspace, provider = sample.provider, archive = sample.archive, logicalFolder = sample.logicalFolder
        let physicalNote = try workspace.physicalURL(for: sample.logicalNote)
        func link(_ name: String, to target: URL) throws -> URL {
            let link = sample.root.appendingPathComponent(name)
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
            return link
        }
        func note(in folder: URL) -> URL {
            folder.appendingPathComponent(sample.nested.lastPathComponent).appendingPathComponent(sample.note.lastPathComponent)
        }

        let alias = try link("snapshot-alias", to: session.rootURL)
        let aliasFolder = alias.appendingPathComponent(sample.folder.lastPathComponent), aliasNote = note(in: aliasFolder)
        check("snapshot aliases retain archive ownership and logical navigation",
              workspace.session(for: aliasFolder) === session && workspace.locate(aliasFolder).isMounted
              && workspace.logicalURL(for: aliasFolder) == logicalFolder && workspace.logicalURL(for: alias) == archive)
        check("snapshot aliases read only their validated snapshot contents",
              try workspace.physicalURL(for: aliasNote) == physicalNote && physicalNote.fileText == "snapshot contents")
        let aliasedEntries = try provider.listDirectory(aliasFolder)
        check("aliased directory listing keeps read-only archive items",
              !aliasedEntries.isEmpty
              && aliasedEntries.allSatisfy { $0.isArchiveEntry && $0.url.path.hasPrefix(logicalFolder.path + "/") }
              && aliasedEntries.first { $0.name == "escape" }?.canAccess == false,
              "expected=\(logicalFolder.path), entries=\(aliasedEntries.map { "\($0.name): \($0.url.path), archive=\($0.isArchiveEntry), access=\($0.canAccess)" })")
        let aliasEscape = aliasFolder.appendingPathComponent("escape")
        check("alias escape links retain ownership before their targets resolve",
              workspace.session(for: aliasEscape) === session
              && workspace.logicalURL(for: aliasEscape) == logicalFolder.appendingPathComponent("escape")
              && (try? workspace.physicalURL(for: aliasEscape)) == nil)

        let storageAlias = try link("storage-alias", to: session.storageURL)
        check("private storage aliases cannot become ordinary writable locations",
              workspace.locate(storageAlias).isMounted && workspace.locate(storageAlias).archiveURL == archive
              && (try? workspace.physicalURL(for: storageAlias)) == nil && (try? provider.listDirectory(storageAlias)) == nil)
        let storageAliasNote = note(in: storageAlias.appendingPathComponent(session.rootURL.lastPathComponent)
            .appendingPathComponent(sample.folder.lastPathComponent))
        check("storage aliases remap enclosed items without leaking temp paths",
              workspace.logicalURL(for: storageAliasNote) == sample.logicalNote
              && (try? workspace.physicalURL(for: storageAliasNote)) == physicalNote)

        let ordinaryAlias = try link("ordinary-directory-alias", to: sample.plainDirectory)
        let archiveFileAlias = try link("original-zip-alias", to: archive)
        check("aliases to ordinary directories and original ZIP files stay ordinary",
              workspace.session(for: ordinaryAlias) == nil && workspace.logicalURL(for: ordinaryAlias) == ordinaryAlias
              && workspace.session(for: archiveFileAlias) == nil
              && FileItem(url: archiveFileAlias)?.publishedContentURL == archiveFileAlias)

        let path = session.rootURL.path
        let alternateRoot = URL(fileURLWithPath: path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : "/private" + path,
                                isDirectory: true)
        check("system temp aliases preserve the same snapshot identity",
              workspace.session(for: alternateRoot) === session && workspace.logicalURL(for: alternateRoot) == archive
              && (try? workspace.physicalURL(for: alternateRoot)) == session.rootURL)
    }

    /// The address bar, with ZIP browsing turned off after the ZIP was mounted.
    @MainActor private static func addressChecks(_ sample: SampleArchive) async throws {
        AppPreferences.shared.experimentalZIPBrowsingEnabled = false
        check("existing ZIP paths remain navigable after disabling experiment",
              sample.resolveDirectory(sample.logicalNested.path, cwd: sample.archive) == sample.logicalNested)
        check("address rejects files inside prepared archives", sample.resolveLocation(sample.logicalNote.path, cwd: sample.archive) == nil)
        check("address completions list only safe archive directories",
              PathCompleter.completions(for: "", cwd: sample.logicalFolder, home: sample.root, workspace: sample.workspace)
              == [sample.nested.lastPathComponent + "/"])
        let offMain = try await Task.detached { try sample.provider.listDirectory(sample.logicalNested).map(\.url) }.value
        check("archive provider safely lists off the main thread", offMain == [sample.logicalNote])
    }

    /// Another process changing the private copy reaches neither the source nor
    /// anything outside it.
    @MainActor private static func editedSnapshotChecks(_ sample: SampleArchive, _ session: ArchiveBrowsingSession,
                                                        _ noteItem: FileItem) async throws {
        let fm = FileManager.default, workspace = sample.workspace
        let physicalNote = try workspace.physicalURL(for: sample.logicalNote)
        try Data("edited temporary copy".utf8).write(to: physicalNote)
        check("snapshot edits never change source ZIP or originals",
              try Data(contentsOf: sample.archive) == sample.data && sample.note.fileText == "snapshot contents")
        try fm.removeItem(at: physicalNote)
        try fm.createSymbolicLink(atPath: physicalNote.path, withDestinationPath: sample.outside.path)
        check("cached entries revalidate targets before icon and preview reads",
              noteItem.publishedContentURL == nil && noteItem.icon(size: 16).size.width == 16)
        // Enabling a preview is pure (D100); the containment check is where
        // the bytes would be read, and it delivers nothing.
        var thumbnail: NSImage?? = .none
        let immediate = ThumbnailProvider.shared.thumbnail(for: noteItem, size: 77, scale: 1) { thumbnail = .some($0) }
        await waitUntil("a thumbnail through a replaced link is answered") { thumbnail != nil }
        check("a thumbnail through a link replaced since extraction delivers nothing", immediate == nil && thumbnail == .some(nil))
        check("replaced snapshot links cannot read outside contents",
              (try? workspace.physicalURL(for: sample.logicalNote)) == nil && sample.outside.fileText == "outside original")
        let aliasNote = [sample.folder, sample.nested, sample.note]
            .reduce(sample.root.appendingPathComponent("snapshot-alias")) { $0.appendingPathComponent($1.lastPathComponent) }
        check("alias ownership survives an externally replaced escaping member",
              workspace.session(for: aliasNote) === session && workspace.logicalURL(for: aliasNote) == sample.logicalNote
              && (try? workspace.physicalURL(for: aliasNote)) == nil)
    }

    @MainActor private static func otherArchiveChecks(_ sample: SampleArchive, _ session: ArchiveBrowsingSession) async throws {
        let workspace = sample.workspace, provider = sample.provider
        let multiple = try await SmokeFixtures.compress([sample.folder, sample.outside], to: sample.root)
        let multipleSession = try await workspace.prepared(multiple)
        check("archive workspace preserves multiple roots without an extra wrapper",
              try Set(provider.listDirectory(multiple).map(\.name)) == [sample.folder.lastPathComponent, sample.outside.lastPathComponent]
              && multipleSession.rootURL != session.rootURL)
        let empty = try SmokeFixtures.writeZip("empty.zip", in: sample.root, [])
        let emptySession = try await workspace.prepared(empty)
        check("archive workspace supports an empty ZIP root",
              try provider.listDirectory(empty).isEmpty && workspace.physicalURL(for: empty) == emptySession.rootURL)
        let corrupt = sample.root.appendingPathComponent("corrupt.zip")
        try Data("not a ZIP".utf8).write(to: corrupt)
        let opened = try? await workspace.prepared(corrupt)
        check("corrupt archive preparation never registers a partial snapshot",
              opened == nil && workspace.session(for: corrupt) == nil && corrupt.fileText == "not a ZIP")
    }

    /// An archive can start plain and hold an encrypted member later, which the
    /// pre-flight does not see. The tool writes such a member as zeros.
    @MainActor private static func encryptedMemberChecks(_ sample: SampleArchive) async throws {
        let fm = FileManager.default, workspace = sample.workspace, provider = sample.provider
        let mixed = try SmokeFixtures.infoZip([("d/a.txt", "plain one", nil), ("d/b.txt", "SECRET", "pw"), ("d/c.txt", "plain three", nil)],
                                              in: sample.root)
        let session = try await workspace.prepared(mixed)
        let folder = mixed.appendingPathComponent("d"), rows = try provider.listDirectory(folder)
        _ = await prefetch(folder, in: workspace)
        let encrypted = session.rootURL.appendingPathComponent("d/b.txt")
        check("an encrypted member inside an ordinary ZIP never lands on disk as zeros", !fm.fileExists(atPath: encrypted.path),
              (try? Data(contentsOf: encrypted)).map { "found \($0.count) bytes: \($0.map { String(format: "%02x", $0) }.joined())" } ?? "")
        check("an encrypted member is never offered as a readable row",
              !rows.contains { $0.name == "b.txt" && $0.publishedContentURL != nil },
              "\(rows.map { "\($0.name) readable=\($0.publishedContentURL != nil)" })")
        check("the plain members beside it still open with their real bytes",
              rows.first { $0.name == "a.txt" }?.publishedContentURL?.fileText == "plain one"
              && rows.first { $0.name == "c.txt" }?.publishedContentURL?.fileText == "plain three")

        // A package is extracted whole — less any member of it that is
        // encrypted, which would otherwise arrive as zeros inside it.
        let appZIP = try SmokeFixtures.infoZip([("Demo.app/Contents/Info.plist", "plist", nil), ("Demo.app/Contents/bin", "CODE", "pw")],
                                               in: sample.root)
        let appSession = try await workspace.prepared(appZIP)
        let package = appSession.rootURL.appendingPathComponent("Demo.app")
        check("a package is not on disk, not even as an empty shell, before it is asked for", !fm.fileExists(atPath: package.path))
        _ = try provider.listDirectory(appZIP)
        _ = workspace.prefetch(appZIP)
        try await Task.sleep(nanoseconds: 200_000_000)
        check("a prefetch never brings a package", !fm.fileExists(atPath: package.path))
        try await SmokeFixtures.materialize(appSession, ["Demo.app"])
        check("a package arrives whole when it is asked for", package.appendingPathComponent("Contents/Info.plist").fileText == "plist")
        check("an encrypted member inside a package is left out rather than written as zeros",
              !fm.fileExists(atPath: package.appendingPathComponent("Contents/bin").path))
    }

    /// A refused batch must not be remembered as done: asking again tries again
    /// rather than trusting an unfilled entry.
    @MainActor private static func refusedBatchChecks(_ sample: SampleArchive) async throws {
        let archive = try SmokeFixtures.infoZip([("r/one.txt", "first", nil)], in: sample.root)
        let session = try await sample.workspace.prepared(archive)
        let listed = try sample.provider.listDirectory(archive.appendingPathComponent("r"))
        check("listing a folder whose files would not fit still lists it", listed.map(\.name) == ["one.txt"])
        func request() async -> Result<ArchiveMaterializationResult, Error> {
            await withCheckedContinuation { continuation in
                sample.workspace.materialize([archive.appendingPathComponent("r/one.txt")]) { continuation.resume(returning: $0) }
            }
        }
        session.materializer.spaceCheck = { needed, _ in .insufficientSpace(needed: needed, available: 0) }
        var refusal = "extracted without error"
        if case .failure(let error) = await request() { refusal = error.localizedDescription }
        check("an entry that does not fit is refused for space", refusal.contains("temporary space"), refusal)
        session.materializer.spaceCheck = { _, _ in nil }
        let retry = await request()
        check("once there is room, the same entry is extracted when asked again",
              (try? retry.get())?.urls.first?.fileText == "first", "\(retry)")
    }

    /// A symbolic link to a ZIP opens the ZIP it leads to, from a private
    /// clone like any other (D96), and the location keeps the link's name.
    @MainActor private static func linkedArchiveChecks(in fixture: URL) async throws {
        let fm = FileManager.default
        let area = fixture.appendingPathComponent("linked", isDirectory: true)
        try fm.createDirectory(at: area, withIntermediateDirectories: false)
        let real = try SmokeFixtures.writeZip("real.zip", in: area, [ZIPEntry("d/a.txt", "through a link")])
        try fm.copyItem(at: real, to: area.appendingPathComponent("payload.data"))
        let workspace = ArchiveWorkspace()
        defer { workspace.shutdownAll() }
        for (name, target) in [("relative.zip", "real.zip"), ("absolute.zip", real.path), ("renamed.zip", "payload.data")] {
            let link = area.appendingPathComponent(name)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            var session: ArchiveBrowsingSession?, failure = "", text: String?
            do {
                let prepared = try await workspace.prepared(link)
                session = prepared
                try await SmokeFixtures.materialize(prepared, ["d/a.txt"])
                text = workspace.locate(link.appendingPathComponent("d/a.txt")).mounted?.publishedURL?.fileText
            } catch { failure = error.localizedDescription }
            let clone = session?.storageURL.appendingPathComponent("source.zip")
            let type = clone.flatMap { (try? fm.attributesOfItem(atPath: $0.path))?[.type] as? FileAttributeType }
            check("a ZIP opened through \(name) is read from a clone of the file the link leads to",
                  type == .typeRegular && text == "through a link", "\(failure) source.zip=\(type?.rawValue ?? "missing")")
            check("and its location keeps the link's name, \(name)",
                  session?.archiveURL.standardizedFileURL == link.standardizedFileURL, session?.archiveURL.path ?? "not opened")
        }
    }

    /// D97: rows come from the table of contents. With nothing extracted on
    /// listing, every folder still lists, and each row says what a full
    /// extraction of the same ZIP says about the same item.
    @MainActor private static func rowChecks(in fixture: URL) async throws {
        let fm = FileManager.default
        let area = fixture.appendingPathComponent("rows", isDirectory: true)
        let source = area.appendingPathComponent("Rows", isDirectory: true)
        func write(_ path: String, _ text: String, mode: Int = 0o644) throws {
            let url = source.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        try write("note.txt", "a note")
        try write("plain", "no extension")
        try write("tool", "#!/bin/sh\necho hi\n", mode: 0o755)
        try write(".hidden", "dot")
        try write("Demo.app/Contents/Info.plist", "<plist/>")
        try write("Demo.app/Contents/MacOS/Demo", "CODE", mode: 0o755)
        try write("Doc.rtfd/TXT.rtf", "{\\rtf1 hi}")
        try write("Kit.framework/Resources/x.txt", "kit")
        try write("Proj.xcodeproj/project.pbxproj", "// pbx")
        try write("sub/deep/inner.txt", "inner")
        for (name, target) in [("link-to-deep", "sub/deep"), ("link-to-inner", "sub/deep/inner.txt"),
                               ("dangling", "nowhere"), ("escaping", "/etc/hosts"), ("upward", "../../outside")] {
            try fm.createSymbolicLink(atPath: source.appendingPathComponent(name).path, withDestinationPath: target)
        }
        // Distinct whole-second dates, set last, so a date taken from anywhere
        // but the archive shows.
        let compared = ["note.txt", "plain", "tool", ".hidden", "Demo.app", "Doc.rtfd", "Kit.framework",
                        "Proj.xcodeproj", "sub"]
        for (index, name) in (compared + ["sub/deep/inner.txt"]).enumerated() {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000 + Double(index) * 86_400)],
                                 ofItemAtPath: source.appendingPathComponent(name).path)
        }
        let archive = try await SmokeFixtures.compress([source], to: area)
        let full = area.appendingPathComponent("full", isDirectory: true)
        try fm.createDirectory(at: full, withIntermediateDirectories: false)
        let extracted = try await ArchiveFixtures.extract(archive, to: full).get()
        let reference = extracted.lastPathComponent == "Rows" ? extracted : extracted.appendingPathComponent("Rows")

        let workspace = ArchiveWorkspace(prefetchesFolders: false)
        defer { workspace.shutdownAll() }
        let session = try await workspace.prepared(archive)
        let provider = ArchiveFileProvider(base: LocalFileProvider(), workspace: workspace)
        let logicalRows = archive.appendingPathComponent("Rows")
        let rows = try provider.listDirectory(logicalRows)
        let references = try LocalFileProvider().listDirectory(reference)
        func describe(_ item: FileItem?) -> String {
            guard let item else { return "missing" }
            return "dir=\(item.isDirectory) pkg=\(item.isPackage) nav=\(item.isNavigable) hidden=\(item.isHidden) "
                + "type=\(item.contentType?.identifier ?? "nil") kind=\(item.kindDescription) "
                + "modified=\(item.modificationDate?.timeIntervalSince1970 ?? -1) created=\(item.creationDate?.timeIntervalSince1970 ?? -1)"
        }
        for name in compared {
            let row = rows.first { $0.name == name }, full = references.first { $0.name == name }
            check("rows: \(name) shows what its extracted copy shows, before a byte is extracted",
                  row != nil && describe(row) == describe(full), "row: \(describe(row)) | extracted: \(describe(full))")
        }
        for name in ["note.txt", "plain", "tool", ".hidden"] {
            let row = rows.first { $0.name == name }, full = references.first { $0.name == name }
            check("rows: \(name) has its extracted size", row != nil && row?.size == full?.size,
                  "\(String(describing: row?.size)) vs \(String(describing: full?.size))")
        }
        let demo = rows.first { $0.name == "Demo.app" }
        check("rows: a package's size is everything it holds", demo?.size == Int64("<plist/>".utf8.count + "CODE".utf8.count),
              "\(String(describing: demo?.size))")
        check("rows: dates come from the archive and Date Added and Date Last Opened are empty",
              rows.allSatisfy { $0.addedDate == nil && $0.accessDate == nil })

        let linkToDeep = rows.first { $0.name == "link-to-deep" }
        let linkToInner = rows.first { $0.name == "link-to-inner" }
        check("rows: a link into a folder not yet entered is accessible, and navigable",
              linkToDeep?.canAccess == true && linkToDeep?.isNavigable == true && linkToInner?.canAccess == true
              && linkToInner?.size == Int64("inner".utf8.count)
              && linkToInner?.kindDescription == references.first { $0.name == "link-to-inner" }?.kindDescription,
              "\(describe(linkToDeep)) / \(describe(linkToInner))")
        check("rows: dangling, absolute and upward links are inert",
              ["dangling", "escaping", "upward"].allSatisfy { name in rows.first { $0.name == name }?.canAccess == false })
        check("rows: a folder counts its items from the tree, a linked folder where it leads",
              rows.first { $0.name == "sub" }?.archiveChildCount == 1 && linkToDeep?.archiveChildCount == 1)
        let throughLink = try provider.listDirectory(logicalRows.appendingPathComponent("link-to-deep"))
        check("rows: a folder reached through a link lists what the link leads to, under the link's own path",
              throughLink.map(\.name) == ["inner.txt"]
              && throughLink.first?.url == logicalRows.appendingPathComponent("link-to-deep/inner.txt"),
              "\(throughLink.map(\.url.path))")
        for folder in ["sub", "sub/deep", "Kit.framework", "Kit.framework/Resources"] {
            _ = try provider.listDirectory(logicalRows.appendingPathComponent(folder))
        }
        let written = regularFiles(in: session)
        check("rows: listing every folder writes no file when nothing is extracted on listing", written.isEmpty, "\(written)")
        check("rows: the Kind probes are gone once read",
              !fm.fileExists(atPath: session.storageURL.appendingPathComponent(".tursora-kind-probes").path))

        // Bytes arrive only when asked for, and the row learns it from state.
        let inner = throughLink.first
        let sub = rows.first { $0.name == "sub" }
        check("rows: a file not yet extracted has no readable URL, and nor does its folder",
              inner?.publishedContentURL == nil && linkToInner?.publishedContentURL == nil && sub?.publishedContentURL == nil)
        try await SmokeFixtures.materialize(session, ["Rows/sub/deep/inner.txt"])
        check("rows: once extracted, the same row reads its bytes, through the link as well",
              inner?.publishedContentURL?.fileText == "inner" && linkToInner?.publishedContentURL?.fileText == "inner")
        check("rows: a folder is readable once everything below it is here",
              sub?.publishedContentURL != nil && rows.first { $0.name == "Kit.framework" }?.publishedContentURL == nil)

        // M48: grouping by Application asks by type, not by a path that does
        // not exist.
        let note = rows.first { $0.name == "note.txt" }, fullNote = references.first { $0.name == "note.txt" }
        let bucket = note.map(Grouping.applicationBucket)
        check("rows: grouping by Application puts an archive file under its default application",
              bucket != nil && bucket?.title != "No Application"
              && bucket?.title == fullNote.map(Grouping.applicationBucket)?.title,
              "\(String(describing: bucket?.title))")
    }

    @MainActor private static func systemAliasRecoveryChecks(_ sample: SampleArchive) async throws {
        let fm = FileManager.default
        let folder = sample.folder.lastPathComponent, nested = sample.nested.lastPathComponent, note = sample.note.lastPathComponent
        // Preserve this spelling: existing disk paths can standardize to /tmp,
        // but the virtual ZIP descendants still have /private/tmp components.
        let fixture = URL(fileURLWithPath: "/private/tmp/tursora-archive-system-alias-" + UUID().uuidString,
                          isDirectory: true)
        let workspace = ArchiveWorkspace()
        defer { workspace.shutdownAll(); try? fm.removeItem(at: fixture) }
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        let archive = fixture.appendingPathComponent("Broken.zip")
        let logicalNested = archive.appendingPathComponent(folder).appendingPathComponent(nested)
        check("system alias retry fixture preserves the restored private path", logicalNested.path.hasPrefix("/private/tmp/"))
        try Data("not a ZIP".utf8).write(to: archive)
        let opened = try? await workspace.prepared(archive)
        check("a broken ZIP under the system alias leaves its member target retryable",
              opened == nil && workspace.session(for: logicalNested) == nil && !workspace.hasPendingPreparation(for: archive))
        try sample.data.write(to: archive)
        let session = try await workspace.prepared(archive)
        let provider = ArchiveFileProvider(base: LocalFileProvider(), workspace: workspace)
        let entries = try provider.listDirectory(logicalNested)
        _ = await prefetch(logicalNested, in: workspace)
        let physicalNested = try workspace.physicalURL(for: logicalNested)
        let expected = session.archiveURL.appendingPathComponent(folder).appendingPathComponent(nested)
        check("repairing a ZIP restores members requested through the system parent alias",
              workspace.session(for: logicalNested) === session && entries.map(\.name) == [note]
              && (try? workspace.physicalURL(for: logicalNested.appendingPathComponent(note)))?.fileText == "snapshot contents")
        check("system alias member mapping round-trips without losing ZIP path components",
              workspace.logicalURL(for: logicalNested).path == expected.path
              && workspace.logicalURL(for: physicalNested).path == expected.path)
        let fileAlias = fixture.appendingPathComponent("File Alias.zip")
        try fm.createSymbolicLink(at: fileAlias, withDestinationURL: archive)
        check("system parent aliases do not turn symlinks to original ZIP files into snapshot roots",
              workspace.session(for: fileAlias) == nil && workspace.logicalURL(for: fileAlias) == fileAlias)
    }
}
