import Foundation
@testable import TursoraKit

/// A browsing session around the materializer (D96): the refusals before a
/// byte is staged, a private clone, a replaced source, closing or quitting
/// while a child is still writing, and storage a crashed run left behind.
enum ArchiveSessionSmokeTests: SmokeSuite {
    static let name = "Archive session"

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-session")
        defer { try? FileManager.default.removeItem(at: root) }
        try preflight(in: root)
        spaceRefusals(in: root)
        try launchSweep(in: root)
        try await sources(in: root)
        try await closing(in: root)
        try await quitting(in: root)
    }

    /// `tar -tvf` exits 0 on an encrypted archive with a complete, correct
    /// listing, and `tar -x` then exits 1 while leaving a correctly-sized,
    /// entirely zero-filled file at the right path — which anything judging
    /// success by fileExists would serve. So the local-header flag refuses it.
    private static func preflight(in root: URL) throws {
        func refusal(_ name: String, _ entries: [ZIPEntry]) throws -> String? {
            let archive = try SmokeFixtures.writeZip(name, in: root, entries)
            do { try FileOperations.checkArchive(archive); return nil } catch { return error.localizedDescription }
        }
        let encrypted = try refusal("flagged.zip", [ZIPEntry("secret.txt", "not encrypted data", flags: 1)])
        check("archive: a password-protected ZIP is refused by name before anything is staged",
              encrypted?.contains("password-protected") == true, encrypted ?? "not refused")
        let plain = try refusal("plain.zip", [ZIPEntry("open.txt", "readable")])
        check("archive: an ordinary ZIP passes the browsing pre-flight", plain == nil, plain ?? "")
        let empty = try refusal("empty-central.zip", [])
        check("archive: an empty ZIP has no local header and is not mistaken for encrypted", empty == nil, empty ?? "")
    }

    private static func spaceRefusals(in root: URL) {
        check("archive: an archive of no content is never refused for space",
              ArchiveMaterializer.spaceRefusal(forExtracting: 0, into: root) == nil)
        let refusal = ArchiveMaterializer.spaceRefusal(forExtracting: Int64.max / 2, into: root)?.localizedDescription
        check("archive: an archive larger than the volume is refused before staging",
              refusal?.contains("temporary space") == true, refusal ?? "not refused")
        var refused = false
        if case .insufficientSpace(let needed, let available)? = ArchiveMaterializer.spaceRefusal(forExtracting: .max, into: root) {
            refused = needed == .max && available < needed
        }
        check("archive: the largest claim is refused for space", refused)
    }

    /// The launch sweep must remove an orphan and spare a directory another
    /// process still holds: $TMPDIR is shared between Tursora processes.
    private static func launchSweep(in root: URL) throws {
        let fm = FileManager.default
        let area = root.appendingPathComponent("sweep", isDirectory: true)
        let prefix = OwnedTemporaryDirectory.Purpose.archiveSession.rawValue
        let orphan = area.appendingPathComponent(prefix + "orphan")
        let stranger = area.appendingPathComponent("someone-elses-directory")
        for url in [orphan, stranger] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        // The orphan carries a marker nobody holds; the live one is locked.
        fm.createFile(atPath: orphan.appendingPathComponent(OwnedTemporaryDirectory.markerName).path, contents: nil)
        let live = try OwnedTemporaryDirectory(for: .archiveSession, in: area)
        let descriptor = open(live.url.appendingPathComponent(OwnedTemporaryDirectory.markerName).path, O_RDONLY)
        check("archive: a live session can take its storage lock", descriptor >= 0 && flock(descriptor, LOCK_EX | LOCK_NB) != 0)
        close(descriptor)
        OwnedTemporaryDirectory.sweepOrphans(in: area)
        check("archive: the launch sweep removes an unowned storage directory", !fm.fileExists(atPath: orphan.path))
        check("archive: the launch sweep spares storage another process still holds", live.exists)
        check("archive: the launch sweep touches nothing outside its own prefix", fm.fileExists(atPath: stranger.path))
        // A process that died left the same folder, with its lock let go.
        let released = area.appendingPathComponent(prefix + "released")
        try fm.copyItem(at: live.url, to: released)
        OwnedTemporaryDirectory.sweepOrphans(in: area)
        check("archive: once released, that storage is swept too", !fm.fileExists(atPath: released.path) && live.exists)
        live.discard()
        check("archive: a session removes its own storage", !fm.fileExists(atPath: live.url.path))

        // A package keeps the read-only folders its archive recorded.
        let locked = area.appendingPathComponent(prefix + "locked/Contents/In.app/c", isDirectory: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("y".utf8).write(to: locked.appendingPathComponent("y"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        OwnedTemporaryDirectory.sweepOrphans(in: area)
        let left = area.childNames ?? []
        SmokeFixtures.unlock(area)
        check("archive: the launch sweep removes an orphan holding a read-only folder", left == ["someone-elses-directory"], "\(left)")
    }

    /// What a session reads once the ZIP it was opened from has changed.
    @MainActor private static func sources(in root: URL) async throws {
        let fm = FileManager.default
        // A clone: renaming the ZIP after mount changes nothing.
        let original = try SmokeFixtures.writeZip("moved.zip", in: root, [ZIPEntry("m/a.txt", "still here")])
        let cloned = try await prepare(original)
        try fm.moveItem(at: original, to: root.appendingPathComponent("moved-away.zip"))
        try await SmokeFixtures.materialize(cloned, ["m/a.txt"])
        check("archive lifecycle: a ZIP renamed after it was opened still reads correctly", published(cloned, "m/a.txt") == "still here")
        cloned.close()

        // No clone (another volume): a replaced source is noticed, not read,
        // and the workspace that holds the session mounts the archive afresh.
        let replaced = try SmokeFixtures.writeZip("replaced.zip", in: root, [ZIPEntry("r/a.txt", "first")])
        let holder = ArchiveWorkspace()
        let clone = ArchiveBrowsingSession.cloneArchive
        ArchiveBrowsingSession.cloneArchive = { _, _ in false }
        let uncloned = try await holder.prepared(replaced)
        ArchiveBrowsingSession.cloneArchive = clone
        try fm.removeItem(at: replaced)
        try SmokeFixtures.writeZip("replaced.zip", in: root, [ZIPEntry("r/a.txt", "SECOND, and longer")])
        var changedError: Error?
        do { try await SmokeFixtures.materialize(uncloned, ["r/a.txt"]) } catch { changedError = error }
        var sawSourceChanged = false
        if let changedError, case ArchiveError.sourceChanged = changedError { sawSourceChanged = true }
        check("archive lifecycle: without a clone, a replaced ZIP is refused rather than read",
              sawSourceChanged && uncloned.materializer.sourceChanged, "\(String(describing: changedError))")
        check("archive lifecycle: a replaced source makes no member fail for good",
              uncloned.materializer.state(of: "r/a.txt") == .absent)
        let remounted = try await holder.prepared(replaced)
        try await SmokeFixtures.materialize(remounted, ["r/a.txt"])
        check("archive lifecycle: the workspace mounts a replaced archive afresh, and reads its new contents",
              remounted !== uncloned && published(remounted, "r/a.txt") == "SECOND, and longer")
        await expectEventually("archive lifecycle: the session over the replaced archive is closed") { uncloned.isClosed }
        holder.shutdownAll()
    }

    @MainActor private static func closing(in root: URL) async throws {
        let fm = FileManager.default
        // While a child is writing, storage outlives the close.
        let archive = try SmokeFixtures.writeZip("busy.zip", in: root, [ZIPEntry("b/a.txt", "a"), ZIPEntry("b/b.txt", "b")])
        let runner = GatedRunner(holdFirst: true)
        let busy = try await prepare(archive, runner: runner.run)
        DispatchQueue.global().async { try? busy.materializer.materialize(busy.tree.prefetchPlan(for: "b")) }
        await waitUntil("the busy session's child runs") { runner.count == 1 }
        var drained = 0
        busy.close(onDrained: { drained += 1 })
        check("archive lifecycle: a session closed mid-run keeps its storage until its child stops",
              fm.fileExists(atPath: busy.storageURL.path) && drained == 0)
        runner.release()
        await waitUntil("the closed session drains") { drained > 0 }
        check("archive lifecycle: once the child stops, storage is removed and the close completes once",
              !fm.fileExists(atPath: busy.storageURL.path) && drained == 1)

        // D103: closing leaves nothing, whatever the package it published holds.
        let inside = try SmokeFixtures.writeZip("inside.zip", in: root, [ZIPEntry("In.app/c/", mode: 0o40555), ZIPEntry("In.app/c/y", "y")])
        let session = try await prepare(inside)
        try await SmokeFixtures.materialize(session, ["In.app"])
        let isPublished = session.materializer.state(of: "In.app") == .published
        session.close()
        let gone = !fm.fileExists(atPath: session.storageURL.path)
        if !gone { SmokeFixtures.unlock(session.storageURL); try? fm.removeItem(at: session.storageURL) }
        check("archive lifecycle: closing removes storage that holds a read-only folder", isPublished && gone, "published=\(isPublished)")
    }

    @MainActor private static func quitting(in root: URL) async throws {
        let archive = try SmokeFixtures.writeZip("quit.zip", in: root, [ZIPEntry("q/a.txt", "a")])
        let runner = GatedRunner(holdFirst: true)
        let workspace = ArchiveWorkspace(runner: runner.run)
        let session = try await workspace.prepared(archive)
        DispatchQueue.global().async { try? session.materializer.materialize(session.tree.prefetchPlan(for: "q")) }
        await waitUntil("the quitting session's child runs") { runner.count == 1 }
        var quit = false
        workspace.shutdownAll { quit = true }
        try await Task.sleep(nanoseconds: 300_000_000)
        check("archive lifecycle: quitting waits while a child is still writing", !quit)
        runner.release()
        await waitUntil("quitting completes") { quit }
        check("archive lifecycle: and completes once it has stopped and its storage is gone",
              !FileManager.default.fileExists(atPath: session.storageURL.path))
    }

    /// A session no workspace holds.
    private static func prepare(_ archive: URL, runner: @escaping ArchiveTool.Runner = ArchiveTool.runner) async throws
        -> ArchiveBrowsingSession {
        try await withCheckedThrowingContinuation { continuation in
            ArchiveBrowsingSession.prepare(archive: archive, runner: runner) { continuation.resume(with: $0) }
        }
    }

    private static func published(_ session: ArchiveBrowsingSession, _ path: String) -> String? {
        session.materializer.publishedURL(for: path)?.fileText
    }
}
