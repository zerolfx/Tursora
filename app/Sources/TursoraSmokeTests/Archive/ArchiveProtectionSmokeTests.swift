import Foundation
@testable import TursoraKit

/// Items a ZIP stores with modes, or access control lists, that get in the way
/// of the work done on them: read-only items, folders without owner access, and
/// items that deny deletion. Every route has to publish them — Extract, a
/// browsed entry and an export — quarantined when the ZIP was downloaded, and
/// with the mode the archive records.
enum ArchiveProtectionSmokeTests: SmokeSuite {
    static let name = "Archive item protection"

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-protection")
        defer {
            SmokeFixtures.unlock(root)
            try? FileManager.default.removeItem(at: root)
        }
        // None of these is main-actor code: they mount archives (D102).
        try await readOnlyItems(in: root)
        try await closedFolders(in: root)
        try interruptedStamp(in: root)
        try await protectedItems(in: root)
    }

    /// Quarantining a read-only item needs write permission on the item, and
    /// moving a folder, or anything out of it, needs it on the folder.
    private static func readOnlyItems(in root: URL) async throws {
        let area = root.appendingPathComponent("read-only", isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: false)
        let downloaded = try SmokeFixtures.writeZip("downloaded.zip", in: area, [
            ZIPEntry("top/ro.txt", "locked", mode: 0o100444), ZIPEntry("top/sub/", mode: 0o40555), ZIPEntry("top/sub/a.txt", "a"),
            ZIPEntry("top/App.app/c/", mode: 0o40555), ZIPEntry("top/App.app/c/ro", "app", mode: 0o100444),
        ])
        try ArchiveFixtures.markDownloaded(downloaded)
        let lockedRoot = try SmokeFixtures.writeZip("locked-root.zip", in: area, [
            ZIPEntry("Locked/", mode: 0o40555), ZIPEntry("Locked/a.txt", "a"),
        ])

        let out = area.appendingPathComponent("Extract", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let stamped = await ArchiveFixtures.extract(downloaded, to: out)
        let top = out.appendingPathComponent("top")
        let modes = ["ro.txt", "sub", "App.app/c", "App.app/c/ro"].map { SmokeFixtures.mode(top.appendingPathComponent($0)) }
        check("archive: Extract quarantines read-only items and keeps their modes",
              top.appendingPathComponent("ro.txt").fileText == "locked" && modes == [0o444, 0o555, 0o555, 0o444]
              && ["ro.txt", "sub", "sub/a.txt", "App.app/c", "App.app/c/ro"]
                .allSatisfy { ArchiveFixtures.isMarkedDownloaded(top.appendingPathComponent($0)) },
              "\(stamped) \(modes)")
        let moved = await ArchiveFixtures.extract(lockedRoot, to: out)
        let folder = out.appendingPathComponent("Locked")
        check("archive: Extract publishes a read-only top folder with its mode",
              folder.appendingPathComponent("a.txt").fileText == "a" && SmokeFixtures.mode(folder) == 0o555,
              "\(moved) \(String(describing: SmokeFixtures.mode(folder)))")
        check("archive: Extract of read-only items leaves no working folder",
              out.childNames?.contains { $0.hasPrefix(".tursora-archive-") } == false)

        let browsed = try MountedArchive(downloaded, in: area)
        try browsed.request("top/ro.txt", "top/App.app")
        let files = ["top/ro.txt", "top/App.app/c", "top/App.app/c/ro"].map(browsed.file)
        check("materializer: read-only items of a downloaded archive are quarantined and published with their modes",
              browsed.published("top/ro.txt") == "locked" && browsed.state(of: "top/App.app") == .published
              && files.allSatisfy(ArchiveFixtures.isMarkedDownloaded) && files.map(SmokeFixtures.mode) == [0o444, 0o555, 0o444],
              "\(browsed.state(of: "top/ro.txt")) \(browsed.state(of: "top/App.app"))")

        let folders = try MountedArchive(SmokeFixtures.writeZip("folders.zip", in: area, [
            ZIPEntry("Ro.app/", mode: 0o40555), ZIPEntry("Ro.app/x", "x"), ZIPEntry("r/", mode: 0o40755),
            ZIPEntry("r/d/", mode: 0o40555), ZIPEntry("r/d/a.txt", "a"), ZIPEntry("r/d/e/", mode: 0o40555), ZIPEntry("r/d/e/b.txt", "b"),
            ZIPEntry("Bad.app/c/", mode: 0o40555), ZIPEntry("Bad.app/c/y", "y"), ZIPEntry("Bad.app/z", "z", damaged: true),
        ]), in: area)
        try folders.request("Ro.app")
        check("materializer: a read-only package is published whole, with its mode",
              folders.state(of: "Ro.app") == .published && folders.file("Ro.app/x").fileText == "x"
              && SmokeFixtures.mode(folders.file("Ro.app")) == 0o555, "\(folders.state(of: "Ro.app"))")
        try folders.request("r")
        check("materializer: files in read-only folders are published with the rest of a copied folder",
              folders.published("r/d/a.txt") == "a" && folders.published("r/d/e/b.txt") == "b",
              "\(folders.state(of: "r/d/a.txt")) \(folders.state(of: "r/d/e/b.txt"))")
        try folders.request("Bad.app")
        check("materializer: staging holding a read-only folder is still removed",
              folders.staging.isEmpty && folders.state(of: "Bad.app") != .published, "\(folders.staging) \(folders.state(of: "Bad.app"))")
    }

    /// Reads a folder's mode, then opens it for the reads that follow.
    private static func opened(_ url: URL) -> Int? {
        let recorded = SmokeFixtures.mode(url)
        chmod(url.path, 0o755)
        return recorded
    }

    /// Folders a ZIP records without owner read or search permission. The
    /// download quarantine has to reach what is inside them.
    private static func closedFolders(in root: URL) async throws {
        let fm = FileManager.default
        let area = root.appendingPathComponent("closed", isDirectory: true)
        try fm.createDirectory(at: area, withIntermediateDirectories: false)
        let modes: [UInt32] = [0o644, 0o600, 0o111, 0]
        var wrong: [String] = []
        for recorded in modes {
            let archive = try SmokeFixtures.writeZip("closed.zip", in: area, [
                ZIPEntry("top/", mode: 0o40000 | recorded), ZIPEntry("top/f.txt", "f"),
                ZIPEntry("top/in/", mode: 0o40000 | recorded), ZIPEntry("top/in/g.txt", "g", mode: 0o100444),
            ])
            try ArchiveFixtures.markDownloaded(archive)
            let out = area.appendingPathComponent("out", isDirectory: true)
            try fm.createDirectory(at: out, withIntermediateDirectories: false)
            let result = await ArchiveFixtures.extract(archive, to: out)
            let top = out.appendingPathComponent("top"), inner = top.appendingPathComponent("in")
            let first = top.appendingPathComponent("f.txt"), second = inner.appendingPathComponent("g.txt")
            let found = [opened(top), opened(inner), SmokeFixtures.mode(second)]
            let whole = first.fileText == "f" && second.fileText == "g"
            let marked = [top, first, inner, second].allSatisfy(ArchiveFixtures.isMarkedDownloaded)
            if found != [Int(recorded), Int(recorded), 0o444] || !whole || !marked || out.childNames != ["top"] {
                wrong.append("\(String(recorded, radix: 8)): \(result) modes=\(found) whole=\(whole) marked=\(marked)")
            }
            try fm.removeItem(at: out)
        }
        check("archive: Extract quarantines what is inside folders stored without owner access, and keeps their modes", wrong.isEmpty,
              wrong.joined(separator: "; "))

        let package = try SmokeFixtures.writeZip("package.zip", in: area, [
            ZIPEntry("Odd.app/", mode: 0o40644), ZIPEntry("Odd.app/c/", mode: 0o40111), ZIPEntry("Odd.app/c/y", "y"),
        ])
        try ArchiveFixtures.markDownloaded(package)
        let browsed = try MountedArchive(package, in: area)
        try browsed.request("Odd.app")
        let items = ["Odd.app", "Odd.app/c", "Odd.app/c/y"].map(browsed.file)
        let found = [opened(items[0]), opened(items[1])]
        check("materializer: a package holding folders stored without owner access is quarantined throughout and keeps their modes",
              browsed.state(of: "Odd.app") == .published && found == [0o644, 0o111] && items[2].fileText == "y"
              && items.allSatisfy(ArchiveFixtures.isMarkedDownloaded),
              "\(browsed.state(of: "Odd.app")) \(found) \(items.map(ArchiveFixtures.isMarkedDownloaded))")
    }

    /// Nothing after the item that refuses the stamp is reached, and the
    /// folders around it were opened by then.
    private static func interruptedStamp(in root: URL) throws {
        let archive = try SmokeFixtures.writeZip("interrupted.zip", in: root, [ZIPEntry("a.txt", "a")])
        try ArchiveFixtures.markDownloaded(archive)
        let tree = root.appendingPathComponent("interrupted", isDirectory: true)
        let outer = tree.appendingPathComponent("outer"), inner = outer.appendingPathComponent("inner")
        let stuck = inner.appendingPathComponent("stuck.txt")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("stuck".utf8).write(to: stuck)
        chmod(stuck.path, 0o400)
        chflags(stuck.path, UInt32(UF_IMMUTABLE))
        chmod(inner.path, 0o444)
        chmod(outer.path, 0o111)
        var failure: Error?
        do { try FileOperations.settleExtractedItems(from: archive, in: tree) } catch { failure = error }
        let restored = [opened(outer), opened(inner), SmokeFixtures.mode(stuck)]
        chflags(stuck.path, 0)
        check("archive: a refused quarantine stamp is reported, and puts back every mode opened for it",
              failure != nil && restored == [0o111, 0o444, 0o400], "\(String(describing: failure)) \(restored)")
    }

    /// The item's access control list as text, a link's own rather than its target's.
    private static func accessList(_ url: URL) -> String? {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return nil }
        defer { acl_free(text) }
        return String(cString: text)
    }

    /// A check's name, outcome and detail, printed once no item denies deletion
    /// any more: a check that fails ends the process and leaves them behind.
    private typealias Outcome = (name: String, passed: Bool, detail: String)

    /// Archives of a folder, a file, both, and a link, all of which deny
    /// deletion, and what the link inside the folder leads to.
    private struct ProtectedZIPs {
        let folder: URL, file: URL, both: URL, link: URL
        let outside: URL
        /// Paths in the folder: its files, and every item with the folder itself.
        static let files = ["note.txt", "Sub/inner.txt", "Tool.app/c/x"]
        static let entries = ["", "Sub", "Tool.app", "Tool.app/c", "link", "gone"] + files
    }

    /// `--mac-metadata` brings back the access control list kept in an item's
    /// AppleDouble data, whatever `--no-acls` says. macOS puts "everyone deny
    /// delete" on Documents and the other home folders, and an item carrying
    /// that cannot leave staging.
    private static func protectedItems(in root: URL) async throws {
        let fm = FileManager.default
        let area = root.appendingPathComponent("protected", isDirectory: true)
        let source = area.appendingPathComponent("source"), outside = area.appendingPathComponent("outside")
        let documents = source.appendingPathComponent("Documents")
        let one = source.appendingPathComponent("one.txt"), alias = source.appendingPathComponent("alias")
        func unprotect() {
            chmod(outside.path, 0o755)
            SmokeFixtures.unprotect(area)
        }
        defer { unprotect() }
        var results: [Outcome] = []
        let sub = documents.appendingPathComponent("Sub"), files = ProtectedZIPs.files, entries = ProtectedZIPs.entries
        for folder in [documents.appendingPathComponent("Tool.app/c"), sub, outside] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for file in files { try Data(file.utf8).write(to: documents.appendingPathComponent(file)) }
        try Data("one".utf8).write(to: one)
        try fm.createSymbolicLink(at: documents.appendingPathComponent("link"), withDestinationURL: outside)
        // Only the list of a link that leads nowhere is kept when it is staged.
        for link in [documents.appendingPathComponent("gone"), alias] {
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        }
        for entry in ["", "note.txt", "Tool.app", "Tool.app/c/x", "link", "gone"] {
            try SmokeFixtures.protect(documents.appendingPathComponent(entry))
        }
        try SmokeFixtures.protect(sub, "group:everyone deny delete,delete_child")
        for item in [one, alias, outside] { try SmokeFixtures.protect(item) }
        chmod(outside.path, 0o500)
        let outsideList = accessList(outside), sourceList = accessList(documents)

        let zips = area.appendingPathComponent("zips")
        try fm.createDirectory(at: zips, withIntermediateDirectories: false)
        let folderZIP = try await ArchiveFixtures.compress([documents], to: zips).get()
        let fileZIP = try await ArchiveFixtures.compress([one], to: zips).get()
        let bothZIP = try await ArchiveFixtures.compress([documents, one], to: zips).get()
        let linkResult = await ArchiveFixtures.compress([alias], to: zips)
        let archives = zips.childNames ?? []
        results.append(("archive: protected items, a link among them, are compressed without leaving a working folder",
                        archives == ["Archive.zip", "Documents.zip", "alias.zip", "one.txt.zip"], "\(linkResult) \(archives)"))
        try ArchiveFixtures.markDownloaded(folderZIP)
        let protected = ProtectedZIPs(folder: folderZIP, file: fileZIP, both: bothZIP, link: zips.appendingPathComponent("alias.zip"),
                                      outside: outside)
        for shared in [false, true] {
            let out = area.appendingPathComponent("Extract" + (shared ? " shared" : ""), isDirectory: true)
            results += try await extractionOutcomes(protected, into: out, shared: shared)
        }

        let picked = try MountedArchive(folderZIP, in: area)
        try picked.request("Documents/note.txt", "Documents/Tool.app")
        let whole = try MountedArchive(folderZIP, in: area)
        try whole.request("Documents")
        for (label, mounted, paths) in [("picked", picked, ["note.txt", "Tool.app"]),
                                        ("read with their folder", whole, ["note.txt", "Tool.app", "Sub/inner.txt"])] {
            let states = paths.map { mounted.state(of: "Documents/" + $0) }
            let left = (paths + ["Tool.app/c/x"]).filter { accessList(mounted.file("Documents/" + $0)) != nil }
            results.append(("materializer: items that denied deletion are published without their list when \(label)",
                            states.allSatisfy { $0 == .published } && left.isEmpty, "\(states) \(left)"))
        }

        let exported = area.appendingPathComponent("Exported")
        var refusal: Error?
        do { try FileOperations.copyArchiveExport(documents, to: exported) } catch { refusal = error }
        let kept = entries.filter { accessList(exported.appendingPathComponent($0)) != nil }
        results.append(("archive: an export of a folder that denies deletion arrives without its list",
                        files.allSatisfy { exported.appendingPathComponent($0).fileText == $0 } && kept.isEmpty,
                        "\(String(describing: refusal)) \(kept)"))
        results.append(("archive: the originals, and what an archived link leads to, keep their list and mode",
                        sourceList != nil && accessList(documents) == sourceList && outsideList != nil && accessList(outside) == outsideList
                        && SmokeFixtures.mode(outside) == 0o500 && !ArchiveFixtures.isMarkedDownloaded(outside),
                        "\(accessList(outside) ?? "nil") \(String(describing: SmokeFixtures.mode(outside)))"))
        unprotect()
        for result in results { check(result.name, result.passed, result.detail) }
    }

    /// What Extract does with each archive, in a folder whose own list says
    /// what a new item gets.
    private static func extractionOutcomes(_ zips: ProtectedZIPs, into out: URL, shared: Bool) async throws -> [Outcome] {
        let fm = FileManager.default
        try fm.createDirectory(at: out, withIntermediateDirectories: false)
        if shared { try SmokeFixtures.protect(out, "group:everyone allow list,add_file,search,delete,file_inherit,directory_inherit") }
        let newFolder = out.appendingPathComponent("new"), newFile = out.appendingPathComponent("new.txt")
        let newLink = out.appendingPathComponent("new link")
        try fm.createDirectory(at: newFolder, withIntermediateDirectories: false)
        try Data().write(to: newFile)
        try fm.createSymbolicLink(at: newLink, withDestinationURL: zips.outside)
        /// The items whose list is not the one a new item of their type got.
        func problems(_ items: [URL]) -> [String] {
            items.filter { item in
                guard let type = (try? fm.attributesOfItem(atPath: item.path)[.type]) as? FileAttributeType else { return true }
                return accessList(item) != accessList(type == .typeDirectory ? newFolder : type == .typeSymbolicLink ? newLink : newFile)
            }.map { "\($0.lastPathComponent): \(accessList($0) ?? "missing or bare")" }
        }
        let what = "archive: Extract into \(shared ? "a folder that hands its own list down" : "an ordinary folder")"
        var results: [Outcome] = []

        let folderResult = await ArchiveFixtures.extract(zips.folder, to: out)
        let top = out.appendingPathComponent("Documents")
        let wrong = problems(ProtectedZIPs.entries.map { top.appendingPathComponent($0) })
        let arrived = ProtectedZIPs.files.allSatisfy { path in
            let file = top.appendingPathComponent(path)
            return file.fileText == path && ArchiveFixtures.isMarkedDownloaded(file)
        }
        results.append(("\(what) publishes a folder that denied deletion, with the list a new item gets there",
                        arrived && wrong.isEmpty, "\(folderResult) \(wrong)"))
        let fileResult = await ArchiveFixtures.extract(zips.file, to: out)
        let file = out.appendingPathComponent("one.txt")
        results.append(("\(what) publishes a file that denied deletion, with the list a new item gets there",
                        file.fileText == "one" && problems([file]).isEmpty, "\(fileResult) \(problems([file]))"))
        let bothResult = await ArchiveFixtures.extract(zips.both, to: out)
        let holder = out.appendingPathComponent("Archive")
        let inside = problems([holder] + ["Documents", "Documents/note.txt", "one.txt"].map { holder.appendingPathComponent($0) })
        results.append(("\(what) drops the archived lists of several top-level items",
                        holder.appendingPathComponent("one.txt").fileText == "one" && inside.isEmpty, "\(bothResult) \(inside)"))
        let linkResult = await ArchiveFixtures.extract(zips.link, to: out)
        let link = out.appendingPathComponent("alias")
        results.append(("\(what) publishes a link that denied deletion as a link, without its list",
                        (try? fm.destinationOfSymbolicLink(atPath: link.path)) == "nowhere" && problems([link]).isEmpty,
                        "\(linkResult) \(problems([link]))"))
        let left = (out.childNames ?? ["?"]).filter { $0.hasPrefix(".tursora-") || $0 == "?" }
        results.append(("archive: Extract of protected items leaves no working folder", left.isEmpty, "\(left)"))
        return results
    }
}
