import Foundation
@testable import TursoraKit

/// Staging, per-member attribution, one exclusive no-follow rename per member,
/// and coalescing (D95), over real archives and without a session.
enum ArchiveMaterializerSmokeTests: SmokeSuite {
    static let name = "Archive materializer"

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-materializer")
        defer { try? FileManager.default.removeItem(at: root) }
        // The archive tool never runs on the main thread (D102).
        try await Task.detached {
            try publication(in: root)
            try damagedMember(in: root)
            try await concurrentRequests(in: root)
            try hostileMembers(in: root)
            try exactNames(in: root)
            try foldedNames(in: root)
        }.value
    }

    private static func publication(in root: URL) throws {
        let plain = try SmokeFixtures.writeZip("plain.zip", in: root, [ZIPEntry("d/a.txt", "alpha"), ZIPEntry("d/b.txt", "beta")])
        let basic = try MountedArchive(plain, in: root)
        try basic.request("d/a.txt")
        check("materializer: one requested entry is published with exactly its bytes", basic.published("d/a.txt") == "alpha")
        check("materializer: an entry not asked for is not written", !FileManager.default.fileExists(atPath: basic.file("d/b.txt").path))
        check("materializer: no staging directory is left behind", basic.staging.isEmpty)

        let quarantined = try SmokeFixtures.writeZip("quarantined.zip", in: root, [ZIPEntry("q/app.txt", "q")])
        try ArchiveFixtures.markDownloaded(quarantined)
        let downloaded = try MountedArchive(quarantined, in: root)
        try downloaded.request("q/app.txt")
        check("materializer: a published entry carries its archive's download quarantine",
              ArchiveFixtures.isMarkedDownloaded(downloaded.file("q/app.txt")))
    }

    /// bsdtar writes a member that fails its checksum all the same, and says so
    /// on one stderr line. It must never be published.
    private static func damagedMember(in root: URL) throws {
        let archive = try SmokeFixtures.writeZip("crc.zip", in: root, [
            ZIPEntry("c/good.txt", "fine"), ZIPEntry("c/bad.txt", "corrupt me", damaged: true), ZIPEntry("c/good2.txt", "fine too"),
        ])
        let runner = GatedRunner()
        let crc = try MountedArchive(archive, in: root, runner: runner.run)
        try crc.prefetch("c")
        var reason = ""
        if case .failed(let failure) = crc.state(of: "c/bad.txt") { reason = failure }
        check("materializer: a CRC-corrupt member fails, with bsdtar's reason", reason.contains("CRC"), "\(crc.state(of: "c/bad.txt"))")
        check("materializer: a CRC-corrupt member leaves nothing at its path",
              !FileManager.default.fileExists(atPath: crc.file("c/bad.txt").path))
        check("materializer: its sound siblings in the same run are published",
              crc.published("c/good.txt") == "fine" && crc.published("c/good2.txt") == "fine too")
        let runsBefore = runner.count
        try crc.prefetch("c")
        check("materializer: a member that failed is not asked for again",
              runner.count == runsBefore, "runs \(runsBefore) -> \(runner.count)")
        crc.materializer.forgetFailures(under: "c")
        check("materializer: Reload forgets a failure so it can be tried again", crc.state(of: "c/bad.txt") == .absent)
    }

    private static func concurrentRequests(in root: URL) async throws {
        let single = try SmokeFixtures.writeZip("single.zip", in: root, [ZIPEntry("d/a.txt", "alpha"), ZIPEntry("d/b.txt", "beta")])
        let gated = GatedRunner(holdFirst: true)
        let many = try MountedArchive(single, in: root, runner: gated.run)
        for _ in 0..<8 { DispatchQueue.global().async { try? many.request("d/b.txt") } }
        await waitUntil("eight requests are in flight") { many.materializer.activeRequestCountForTesting == 8 }
        gated.release()
        await waitUntil("eight requests end") { many.materializer.activeRequestCountForTesting == 0 }
        check("materializer: eight concurrent requests for one entry cause one run", gated.count == 1, "\(gated.count) runs")
        check("materializer: and every caller sees it published", many.published("d/b.txt") == "beta")

        // Overlapping batches: the shared member is written once.
        let archive = try SmokeFixtures.writeZip("overlap.zip", in: root, [
            ZIPEntry("o/a", "A"), ZIPEntry("o/b", "B"), ZIPEntry("o/c", "C"), ZIPEntry("o/d", "D"),
        ])
        let held = GatedRunner(holdFirst: true)
        let overlap = try MountedArchive(archive, in: root, runner: held.run)
        DispatchQueue.global().async { try? overlap.request("o/a", "o/b", "o/c") }
        await waitUntil("the first batch is at the tool") { held.count == 1 }
        DispatchQueue.global().async { try? overlap.request("o/b", "o/d") }
        await waitUntil("the second batch asks for its own member") { held.count == 2 }
        held.release()
        await waitUntil("both batches end") { overlap.materializer.activeRequestCountForTesting == 0 }
        check("materializer: overlapping batches publish every member once",
              ["o/a", "o/b", "o/c", "o/d"].allSatisfy { overlap.state(of: $0) == .published } && held.count == 2, "runs \(held.count)")
    }

    /// Staging must never publish through a link into somewhere outside.
    private static func hostileMembers(in root: URL) throws {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let archive = try SmokeFixtures.writeZip("escape.zip", in: root, [
            ZIPEntry("link", outside.path, mode: 0o120777), ZIPEntry("link/outside.txt", "overwrite"),
        ])
        let escape = try MountedArchive(archive, in: root)
        check("materializer: a member under a link is never planned", escape.tree.batchPlan(for: ["link/outside.txt"]).isEmpty)
        // Force it anyway, past the plan: publication must still refuse it.
        var forced = ArchiveTree.BatchPlan()
        forced.leaves = [ArchiveMemberSpelling(path: "link/outside.txt", raw: "link/outside.txt", escaped: "link/outside.txt")]
        try? escape.materializer.materialize(forced)
        check("materializer: a member forced through a link is refused at publication",
              escape.state(of: "link/outside.txt") != .published && outside.childNames == [],
              "\(escape.state(of: "link/outside.txt")) outside=\(outside.childNames ?? ["?"])")
    }

    /// Names that mean something to the tool's pattern matching, or look like
    /// a prefix it strips, are asked for and excluded as themselves.
    private static func exactNames(in root: URL) throws {
        let anchors = try MountedArchive(SmokeFixtures.writeZip("anchors.zip", in: root, [
            ZIPEntry("^_^.txt", "caret"), ZIPEntry("_^.txt", "plain"), ZIPEntry("US$/a.txt", "a"), ZIPEntry("US$/b/c.txt", "c"),
        ]), in: root)
        try anchors.request("^_^.txt", "US$")
        let named = ["^_^.txt", "US$/a.txt", "US$/b/c.txt", "_^.txt"].map(anchors.published)
        check("materializer: names starting with ^ and folders ending in $ are extracted, and nothing else is",
              named == ["caret", "a", "c", nil], "\(named)")
        let link = try SmokeFixtures.writeZip("caret-link.zip", in: root, [ZIPEntry("a.txt", "a"), ZIPEntry("^link", "a.txt", mode: 0o120777)])
        var mountError = ""
        do { _ = try MountedArchive(link, in: root) } catch { mountError = error.localizedDescription }
        check("materializer: a ZIP with a link whose name starts with ^ mounts", mountError.isEmpty, mountError)

        let colons = try MountedArchive(SmokeFixtures.writeZip("colons.zip", in: root, [
            ZIPEntry("上:下册.txt", "book"), ZIPEntry("é:B.txt", "accent"), ZIPEntry("A:C.txt", "drive"),
        ]), in: root)
        try colons.prefetch("")
        check("materializer: a name whose colon follows another letter is listed and extracted whole",
              ["上:下册.txt", "é:B.txt", "C.txt"].map(colons.published) == ["book", "accent", "drive"],
              "\((colons.tree.children(of: "") ?? []).map { "\($0.path) \(colons.state(of: $0.path))" })")

        // An é written in one code point is not respelled as two: a copy of
        // the whole folder hands the name on as it is on disk.
        let accents = try MountedArchive(SmokeFixtures.writeZip("accents.zip", in: root, [
            ZIPEntry("d/\u{e9}.txt", "e", marksUTF8: false),
        ]), in: root)
        try accents.prefetch("d")
        let onDisk = accents.file("d").childNames ?? []
        check("materializer: an accented name is published in the archive's own spelling",
              onDisk.map { Array($0.utf8) } == [Array("\u{e9}.txt".utf8)], "\(onDisk.map { Array($0.utf8) })")

        // An exclude names one entry, not every entry whose path ends that way.
        let shadow = try MountedArchive(SmokeFixtures.writeZip("shadow.zip", in: root, [
            ZIPEntry("p/A.txt", "upper"), ZIPEntry("p/a.txt", "lower"), ZIPEntry("p/old/p/A.txt", "nested"),
        ]), in: root, caseInsensitive: true)
        try shadow.request("p")
        check("materializer: excluding a replaced spelling leaves a deeper entry of the same path ending alone",
              ["p/a.txt", "p/old/p/A.txt"].map(shadow.published) == ["lower", "nested"], "\(shadow.state(of: "p/old/p/A.txt"))")
        let secret = try MountedArchive(SmokeFixtures.writeZip("secret-member.zip", in: root, [
            ZIPEntry("first.txt", "first"), ZIPEntry("Demo.app/x", "sealed", flags: 1), ZIPEntry("Demo.app/ok", "ok"),
            ZIPEntry("y/Demo.app/ok", "ok"), ZIPEntry("y/Demo.app/x", "inner"),
        ]), in: root)
        try secret.request("Demo.app", "y")
        let members = ["Demo.app/ok", "Demo.app/x", "y/Demo.app/ok", "y/Demo.app/x"].map { secret.file($0).fileText }
        check("materializer: leaving out one package's encrypted member never takes another package's member with it",
              members == ["ok", nil, "ok", "inner"], "\(members)")
    }

    /// D97: two names the volume holds as one extract to one file, the later
    /// entry's. The tree agrees with that, and so do the bytes published.
    private static func foldedNames(in root: URL) throws {
        let volume = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        guard volume.volumeSupportsCaseSensitiveNames != true else {
            print("NOTE folding: the temporary volume is case-sensitive; case folding is not exercised")
            return
        }
        let fold = try MountedArchive(SmokeFixtures.writeZip("fold.zip", in: root, [
            ZIPEntry("c/A.txt", "upper"), ZIPEntry("c/a.txt", "lower"), ZIPEntry("D/one.txt", "1"), ZIPEntry("d/two.txt", "2"),
            ZIPEntry("Demo.app/Contents/Info.plist", "plist"), ZIPEntry("demo.app/Contents/extra", "extra"),
        ]), in: root, caseInsensitive: true)
        try fold.prefetch("c")
        check("folding: A.txt then a.txt publishes one file, with the later entry's bytes",
              fold.published("c/a.txt") == "lower" && fold.file("c").childNames == ["a.txt"], "\(fold.file("c").childNames ?? [])")
        try fold.prefetch("D")
        check("folding: a member spelled with a folder's other case is published into that folder",
              fold.published("D/one.txt") == "1" && fold.published("D/two.txt") == "2" && fold.root.childNames == ["D", "c"],
              "\(fold.state(of: "D/one.txt")) \(fold.state(of: "D/two.txt"))")
        try fold.request("Demo.app")
        let package = fold.materializer.publishedURL(for: "Demo.app")
        check("folding: a package arrives whole, members spelled with its other case included",
              package?.appendingPathComponent("Contents/extra").fileText == "extra"
              && package?.appendingPathComponent("Contents/Info.plist").fileText == "plist")
    }
}
