import AppKit
import UniformTypeIdentifiers
@testable import TursoraKit

/// External exports must report missing members instead of silently handing
/// another application a partial folder. Listing names must also survive a
/// read boundary inside a UTF-8 character.
enum ArchiveExportSmokeTests: SmokeSuite {
    static let name = "Archive export"
    static let checkPrefix = "archive export: "

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-export")
        defer {
            try? FileManager.default.removeItem(at: root)
            ArchiveWorkspace.shared.runEvictionsForTesting()
        }
        try completenessChecks(root: root)
        try listingChecks(root: root)
        try await readOnlyPackageChecks(root: root)
        try await unconfirmedMemberChecks(root: root)
        try await promiseChecks(root: root)
        try await sharingChecks(root: root)
    }

    private static func completenessChecks(root: URL) throws {
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        let clean = ArchiveMaterializationResult(urls: [folder])
        try require("a complete single result keeps its URL", try ArchiveExport.completeURL(in: clean) == folder)
        let missing: [FileOperations.Failure] = ["one.txt", "two.txt"].map {
            .init(url: folder.appendingPathComponent($0), error: ArchiveError.unavailableItem)
        }
        do {
            _ = try ArchiveExport.completeURL(in: .init(urls: [folder], failures: missing))
            throw SmokeFailure("a partial result was accepted")
        } catch let error as ArchiveExport.IncompleteExportError {
            try require("a parent URL never hides failed descendants, and the error names them",
                        error.failures.count == 2 && error.localizedDescription.contains("2 archive members")
                        && error.localizedDescription.contains("one.txt") && error.localizedDescription.contains("two.txt"))
        }
        do {
            _ = try ArchiveExport.completeURL(in: .init())
            throw SmokeFailure("an empty result was accepted")
        } catch ArchiveError.unavailableItem {
            try require("an empty result cannot be exported", true)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("whole".utf8).write(to: folder.appendingPathComponent("member.txt"))
        let output = root.appendingPathComponent("Published", isDirectory: true)
        try FileOperations.copyArchiveExport(folder, to: output)
        try require("a complete folder is published with its member",
                    output.appendingPathComponent("member.txt").fileText == "whole")
        try Data("existing".utf8).write(to: output.appendingPathComponent("member.txt"))
        var refusal: Error?
        do { try FileOperations.copyArchiveExport(folder, to: output) } catch { refusal = error }
        try require("a failed destination publish preserves the existing folder and removes staging",
                    refusal != nil && output.appendingPathComponent("member.txt").fileText == "existing"
                    && root.childNames?.contains { $0.hasPrefix(".tursora-export-") } == false, "\(String(describing: refusal))")
    }

    private static func listingChecks(root: URL) throws {
        let filler = "-rw-r--r--  0 501    0          20 Sep 22 23:02 filler.txt\n"
        let prefix = "-rw-r--r--  0 501    0          20 Sep 22 23:02 "
        for (name, width) in [("中文.txt", 3), ("📦.txt", 4)] {
            for firstChunkBytes in 1..<width {
                let nameOffset = BSDTarArchiveListing.readChunkBytes - firstChunkBytes
                let count = (nameOffset - prefix.utf8.count) / filler.utf8.count
                let padding = nameOffset - prefix.utf8.count - count * filler.utf8.count
                // Extra spaces between mode and link count are ordinary
                // listing whitespace; every line is a valid record.
                let alignedPrefix = "-rw-r--r--" + String(repeating: " ", count: padding + 2)
                    + "0 501    0          20 Sep 22 23:02 "
                let bytes = Data((String(repeating: filler, count: count) + alignedPrefix + name
                                  + "\n" + prefix + "last.txt").utf8)
                let listing = root.appendingPathComponent("listing.txt")
                try bytes.write(to: listing)
                let entries = try BSDTarArchiveListing.parse(listing)
                try require("\(name) survives a chunk split after UTF-8 byte \(firstChunkBytes)",
                            entries.count == count + 2 && entries[count].name == name
                            && entries.last?.name == "last.txt", "\(entries.suffix(2).map(\.name))")
            }
        }
    }

    /// A package its archive stores read-only is exported with that mode, and
    /// neither a finished nor a refused export leaves its staging folder in
    /// the folder the user dropped on.
    @MainActor private static func readOnlyPackageChecks(root: URL) async throws {
        let fm = FileManager.default
        let area = root.appendingPathComponent("read-only", isDirectory: true)
        try fm.createDirectory(at: area, withIntermediateDirectories: false)
        defer { SmokeFixtures.unlock(area) }
        let archive = try SmokeFixtures.writeZip("locked.zip", in: area, [
            ZIPEntry("Ro.app/", mode: 0o40555), ZIPEntry("Ro.app/c/", mode: 0o40555), ZIPEntry("Ro.app/c/x", "whole"),
        ])
        let workspace = ArchiveWorkspace(prefetchesFolders: false)
        defer { workspace.shutdownAll() }
        _ = try await workspace.prepared(archive)
        // On disk already, so this covers the copy alone.
        let source = area.appendingPathComponent("Source.app", isDirectory: true)
        try fm.createDirectory(at: source.appendingPathComponent("c"), withIntermediateDirectories: true)
        try Data("whole".utf8).write(to: source.appendingPathComponent("c/x"))
        for folder in ["c", ""] { try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: source.appendingPathComponent(folder).path) }
        let copy = area.appendingPathComponent("Copy.app"), promised = area.appendingPathComponent("Promised.app")
        func leftovers() -> [String] { (area.childNames ?? ["?"]).filter { $0.hasPrefix(".tursora-export-") || $0 == "?" } }
        for (label, destination, work) in [
            ("a read-only folder", copy, { try FileOperations.copyArchiveExport(source, to: copy) }),
            ("a promised read-only package", promised,
             { try ArchiveExport.writePromise(from: archive.appendingPathComponent("Ro.app"), to: promised, workspace: workspace) }),
        ] as [(String, URL, () throws -> Void)] {
            let failure = await errorOffMain(work)
            try require("\(label) is exported whole, with its mode",
                        destination.appendingPathComponent("c/x").fileText == "whole"
                        && SmokeFixtures.mode(destination) == 0o555, "\(String(describing: failure))")
            let refused = await errorOffMain(work)
            try require("\(label) never replaces an existing item, and leaves no staging folder",
                        refused != nil && leftovers().isEmpty, "\(leftovers()) \(String(describing: refused))")
        }
    }

    /// What a file promise's own queue would get from this export.
    private static func errorOffMain(_ work: @escaping () throws -> Void) async -> Error? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { try work(); continuation.resume(returning: nil) } catch { continuation.resume(returning: error) }
            }
        }
    }

    /// The runner's log can omit a member, for example at its size limit.
    /// The extractor wrote the bytes, but the materializer must leave that
    /// member unpublished; the external export then has to fail as well.
    private static func dropAnnouncement(_ arguments: [String], scratch: URL, cancellation: ArchiveCancellation) throws -> ArchiveToolRun {
        let result = try ArchiveTool.runner(arguments, scratch, cancellation)
        let log = result.log.components(separatedBy: "\n").filter { $0 != "x Folder/bad.txt" }.joined(separator: "\n")
        return ArchiveToolRun(status: result.status, log: log)
    }

    @MainActor private static func unconfirmedMemberChecks(root: URL) async throws {
        let archive = try SmokeFixtures.writeZip("unconfirmed.zip", in: root, [
            ZIPEntry("Folder/good.txt", "good"), ZIPEntry("Folder/bad.txt", "unconfirmed"),
        ])
        let workspace = ArchiveWorkspace(prefetchesFolders: false, runner: dropAnnouncement)
        defer { workspace.shutdownAll() }
        let session = try await workspace.prepared(archive)
        let destination = root.appendingPathComponent("unconfirmed-export", isDirectory: true)
        let failure = await errorOffMain {
            try ArchiveExport.writePromise(from: archive.appendingPathComponent("Folder"), to: destination, workspace: workspace)
        }
        try require("an unconfirmed descendant is reported by name and no partial folder is published",
                    session.materializer.state(of: "Folder/good.txt") == .published
                    && session.materializer.state(of: "Folder/bad.txt") == .absent
                    && failure is ArchiveExport.IncompleteExportError
                    && failure?.localizedDescription.contains("bad.txt") == true
                    && !FileManager.default.fileExists(atPath: destination.path), "\(String(describing: failure))")
    }

    /// The item of a folder with one damaged member.
    @MainActor private static func folderWithDamage(in archive: URL) async throws -> FileItem {
        try SmokeFixtures.zip([ZIPEntry("Folder/good.txt", "good"), ZIPEntry("Folder/bad.txt", "corrupt me", damaged: true)]).write(to: archive)
        let session = try await ArchiveWorkspace.shared.prepared(archive)
        guard let entry = try session.entries(in: session.rootURL).first(where: { $0.name == "Folder" }) else {
            throw SmokeFailure("the export fixture has no folder")
        }
        return FileItem(archiveEntry: entry, logicalURL: archive.appendingPathComponent("Folder"), session: session)
    }

    @MainActor private static func promiseError(for item: FileItem, to destination: URL) async throws -> Error? {
        guard let promise = ArchiveDragExport.writer(for: item) as? ArchiveEntryPromiseProvider else {
            throw SmokeFailure("an incomplete folder did not use a file promise")
        }
        return await withCheckedContinuation { continuation in
            promise.operationQueue(for: promise).addOperation {
                promise.filePromiseProvider(promise, writePromiseTo: destination) {
                    continuation.resume(returning: $0)
                }
            }
        }
    }

    @MainActor private static func promiseChecks(root: URL) async throws {
        // ArchiveDragSmokeTests covers successful real file, folder and package callbacks.
        let archive = root.appendingPathComponent("promise-broken.zip")
        let item = try await folderWithDamage(in: archive)
        let destination = root.appendingPathComponent("promised-folder", isDirectory: true)
        for attempt in 1...2 {
            let error = try await promiseError(for: item, to: destination)
            try require("promise attempt \(attempt) reports the damaged member and publishes no destination",
                        error is ArchiveExport.IncompleteExportError
                        && error?.localizedDescription.contains("bad.txt") == true
                        && !FileManager.default.fileExists(atPath: destination.path), "\(String(describing: error))")
        }
        try require("settled failures cannot turn a repeated drag into a successful file URL",
                    item.publishedContentURL != nil && ArchiveExport.completeURL(for: item.url) == nil)
    }

    @MainActor private static func sharingChecks(root: URL) async throws {
        let archive = root.appendingPathComponent("share-broken.zip")
        let item = try await folderWithDamage(in: archive)
        for attempt in 1...2 {
            guard let provider = ArchiveDragExport.sharingItem(for: item) as? NSItemProvider else {
                throw SmokeFailure("an incomplete shared folder bypassed its item provider")
            }
            let loaded: (URL?, Error?) = await withCheckedContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.folder.identifier) { url, error in
                    continuation.resume(returning: (url, error))
                }
            }
            try require("Share attempt \(attempt) reports the damaged member without supplying a partial folder",
                        loaded.0 == nil && errorDescription(loaded.1).contains("bad.txt"), errorDescription(loaded.1))
        }
    }

    private static func errorDescription(_ error: Error?) -> String {
        guard let error else { return "no error" }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error
        return error.localizedDescription + (underlying.map { " " + errorDescription($0) } ?? "")
    }
}
