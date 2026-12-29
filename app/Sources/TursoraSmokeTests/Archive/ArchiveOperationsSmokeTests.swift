import Foundation
@testable import TursoraKit

/// Compress and Extract through `FileOperations`: names, what is refused,
/// progress, and folders left clean.
enum ArchiveOperationsSmokeTests: SmokeSuite {
    static let name = "Archive operations"
    static let checkPrefix = "archive: "

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-operations")
        defer { try? FileManager.default.removeItem(at: root) }
        try await fileRoundTrips(in: root)
        let folderZIP = try await folderRoundTrip(in: root)
        try await refusals(in: root)
        try await concurrentCompression(in: root)
        try await progress(extracting: folderZIP, in: root)
        try await longErrorLogs(in: root)
        try await selectedLinks(in: root)
        check("successful operations clean their workspaces", workingFolders(in: root).isEmpty, "\(workingFolders(in: root))")
    }

    private static func isFailure(_ result: Result<URL, Error>) -> Bool {
        if case .failure = result { return true } else { return false }
    }

    /// Operations stage in a folder of their own, beside the result.
    private static func workingFolders(in directory: URL) -> [String] {
        (directory.childNames ?? ["?"]).filter { $0.hasPrefix(".tursora-archive-") || $0 == "?" }
    }

    private static func fileRoundTrips(in root: URL) async throws {
        let first = root.appendingPathComponent("-報告 copy.txt"), second = root.appendingPathComponent("second file.txt")
        try Data("first contents\n".utf8).write(to: first)
        try Data("second contents\n".utf8).write(to: second)
        check("single name retains its extension", FileOperations.archiveName(for: [first]) == "-報告 copy.txt.zip")
        check("multiple items use Archive.zip", FileOperations.archiveName(for: [first, second]) == "Archive.zip")
        check("ZIP detection is case insensitive",
              FileOperations.canExtractArchive(root.appendingPathComponent("sample.ZIP")) && !FileOperations.canExtractArchive(second))

        let existingZIP = root.appendingPathComponent("-報告 copy.txt.zip")
        try Data("do not replace".utf8).write(to: existingZIP)
        let single = try await ArchiveFixtures.compress([first], to: root).get()
        check("compression avoids an existing ZIP",
              single.lastPathComponent == "-報告 copy.txt 2.zip" && existingZIP.fileText == "do not replace")
        let extracted = try await ArchiveFixtures.extract(single, to: root).get()
        check("extraction avoids an existing source",
              extracted.lastPathComponent == "-報告 copy 2.txt" && first.fileText == "first contents\n")
        check("Unicode, spaces and leading dashes round trip", extracted.fileText == "first contents\n")
        check("extraction preserves the archive", FileManager.default.fileExists(atPath: single.path))

        let multi = try await ArchiveFixtures.compress([first, second], to: root).get()
        check("multiple selected items compress together", multi.lastPathComponent == "Archive.zip")
        let folder = try await ArchiveFixtures.extract(multi, to: root).get()
        check("multiple roots are contained in an archive-named folder",
              folder.lastPathComponent == "Archive" && folder.appendingPathComponent(first.lastPathComponent).fileText == "first contents\n"
              && folder.appendingPathComponent(second.lastPathComponent).fileText == "second contents\n")
        let next = try await ArchiveFixtures.extract(multi, to: root).get()
        check("extraction never merges into an existing folder",
              next.lastPathComponent == "Archive 2" && folder.appendingPathComponent(second.lastPathComponent).fileText == "second contents\n")
    }

    /// A downloaded folder with a mode, a link and a resource fork to keep.
    /// Returns its archive.
    private static func folderRoundTrip(in root: URL) async throws -> URL {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Project.v1", isDirectory: true), file = folder.appendingPathComponent("nested.txt")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("nested".utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("shortcut").path, withDestinationPath: "nested.txt")
        let fork = "com.apple.ResourceFork", resource = Data("resource-fork".utf8)
        guard resource.withUnsafeBytes({ setxattr(file.path, fork, $0.baseAddress, resource.count, 0, 0) }) == 0 else { throw POSIXError(.EIO) }
        let archive = try await ArchiveFixtures.compress([folder], to: root).get()
        try ArchiveFixtures.markDownloaded(archive)

        let output = try await ArchiveFixtures.extract(archive, to: root).get(), nested = output.appendingPathComponent("nested.txt")
        check("a single root folder is not double wrapped", nested.fileText == "nested")
        check("ordinary relative symlinks survive",
              (try? fm.destinationOfSymbolicLink(atPath: output.appendingPathComponent("shortcut").path)) == "nested.txt")
        check("executable permission survives extraction", SmokeFixtures.mode(nested).map { $0 & 0o111 == 0o111 } == true)
        var restored = Data(count: resource.count)
        let read = restored.withUnsafeMutableBytes { getxattr(nested.path, fork, $0.baseAddress, resource.count, 0, 0) }
        check("macOS resource forks survive extraction", read == resource.count && restored == resource)
        check("downloaded archive quarantine reaches extracted contents", ArchiveFixtures.isMarkedDownloaded(nested))
        return archive
    }

    private static func refusals(in root: URL) async throws {
        let fm = FileManager.default
        let dangling = root.appendingPathComponent("standalone.txt")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "does-not-exist")
        let valid = try SmokeFixtures.writeZip("standalone.zip", in: root, [ZIPEntry("standalone.txt", "new")])
        let output = try await ArchiveFixtures.extract(valid, to: root).get()
        check("a dangling destination symlink is not overwritten",
              output.lastPathComponent == "standalone 2.txt" && (try? fm.destinationOfSymbolicLink(atPath: dangling.path)) == "does-not-exist")

        let sentinel = root.appendingPathComponent("outside.txt")
        try Data("protected".utf8).write(to: sentinel)
        let destination = root.appendingPathComponent("rejected", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let invalid: [(String, Data)] = [
            ("parent traversal", SmokeFixtures.zip([ZIPEntry("safe.txt", "partial"), ZIPEntry("../../outside.txt", "overwrite")])),
            ("symlink traversal", SmokeFixtures.zip([ZIPEntry("link", root.path, mode: 0o120777), ZIPEntry("link/outside.txt", "overwrite")])),
            ("corrupt archive", Data("PK\u{3}\u{4}corrupt".utf8)),
            ("encrypted archive", SmokeFixtures.zip([ZIPEntry("secret.txt", "not encrypted data", flags: 1)])),
            ("empty archive", SmokeFixtures.zip([])),
        ]
        for (label, data) in invalid {
            let fixture = root.appendingPathComponent(label + ".zip")
            try data.write(to: fixture)
            let result = await ArchiveFixtures.extract(fixture, to: destination)
            check("rejects \(label)", isFailure(result))
            check("\(label) leaves no partial output or changed originals",
                  destination.childNames == [] && sentinel.fileText == "protected" && (try? Data(contentsOf: fixture)) == data)
        }

        for (name, sources) in [
            ("an empty selection fails without output", []),
            ("cannot stage inside a selected folder", [root]),
            ("missing source cleanup leaves no temporary files", [root.appendingPathComponent("missing")]),
        ] {
            let result = await ArchiveFixtures.compress(sources, to: destination)
            check(name, isFailure(result) && destination.childNames == [], "\(result)")
        }
    }

    /// Concurrent publication must neither overwrite nor lose either result.
    private static func concurrentCompression(in root: URL) async throws {
        let source = root.appendingPathComponent("second file.txt"), destination = root.appendingPathComponent("concurrent", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        async let one = ArchiveFixtures.compress([source], to: destination)
        async let two = ArchiveFixtures.compress([source], to: destination)
        let published = try await [one.get().lastPathComponent, two.get().lastPathComponent].sorted()
        check("concurrent compression publishes two distinct results",
              published == ["second file.txt 2.zip", "second file.txt.zip"] && destination.childNames == published, "\(published)")
    }

    /// The archive has a symlink in it, which is what breaks a parser that
    /// splits the name off by field count alone.
    @MainActor private static func progress(extracting archive: URL, in root: URL) async throws {
        let entries = try BSDTarArchiveListing.entries(of: archive)
        check("the real listing reports the archive's entries", !entries.isEmpty, "\(entries.count)")
        check("the real listing marks the symbolic link as one",
              entries.contains { $0.name.hasSuffix("shortcut") && $0.kind == .symbolicLink },
              "\(entries.map { "\($0.name)[\($0.kind)]" })")

        var samples: [(bytes: Int64, total: Int64?)] = []
        var lastEntry: String?
        func extract(to name: String, isCancelled: Bool) async throws -> (Result<URL, Error>, URL) {
            let destination = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let task = TransferTask(sources: [archive], destination: destination, kind: .extract)
            if isCancelled { task.cancel() }
            var options = ArchiveExtractionOptions()
            options.pollInterval = 0.01
            options.reported = { bytes, total, entry in
                samples.append((bytes, total))
                if let entry { lastEntry = entry }
            }
            let result = await withCheckedContinuation { continuation in
                FileOperations.extract(archive: archive, to: destination, task: task, options: options) { continuation.resume(returning: $0) }
            }
            return (result, destination)
        }
        let (result, _) = try await extract(to: "progress-out", isCancelled: false)
        check("extraction with progress succeeds",
              (try? result.get()).map { FileManager.default.fileExists(atPath: $0.path) } == true, "\(result)")
        check("the total stays determinate through an archive containing a symlink",
              samples.allSatisfy { $0.total != nil }, "\(samples.map(\.total))")
        check("progress never goes backwards", zip(samples, samples.dropFirst()).allSatisfy { $0.bytes <= $1.bytes }, "\(samples.map(\.bytes))")
        check("progress never exceeds the total", samples.allSatisfy { sample in sample.total.map { sample.bytes <= $0 } ?? true })
        check("the reporter names the entry being written", lastEntry != nil, lastEntry ?? "nil")

        // Cancelled before it starts: nothing published, no staging left behind.
        let (cancelled, destination) = try await extract(to: "cancel-out", isCancelled: true)
        var wasCancelled = false
        if case .failure(let error) = cancelled, case ArchiveError.cancelled = error { wasCancelled = true }
        check("a cancelled extraction reports cancellation, not a tool failure", wasCancelled, "\(cancelled)")
        check("a cancelled extraction publishes nothing and leaves no staging directory", destination.childNames == [])
    }

    /// The tool's complaint has to be found behind more than 64 KB of progress
    /// lines, and read when that limit falls inside a character.
    private static func longErrorLogs(in root: URL) async throws {
        let out = root.appendingPathComponent("long-logs", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        func message(_ result: Result<URL, Error>) -> String {
            if case .failure(let error) = result { return error.localizedDescription } else { return "succeeded" }
        }
        let many = try SmokeFixtures.writeZip("many.zip", in: root, (1...3000).map { ZIPEntry("some folder/文件 name number \($0).txt", "x") }
                                              + [ZIPEntry("some folder/zz-damaged.txt", "x", damaged: true)])
        let late = message(await ArchiveFixtures.extract(many, to: out))
        check("a damaged member at the end of a large archive is named, with the tool's reason",
              late.contains("zz-damaged.txt") && late.contains("bad CRC") && !late.contains("name number"), String(late.prefix(200)))
        let wide = try SmokeFixtures.writeZip("wide.zip", in: root,
                                              (1...300).map { ZIPEntry(String(repeating: "長", count: 80) + "\($0).txt", "x", damaged: true) })
        let cut = message(await ArchiveFixtures.extract(wide, to: out))
        check("an error log cut inside a character is still reported", cut.contains("bad CRC"), String(cut.prefix(200)))
        check("failed extractions of large archives leave nothing", out.childNames == [])
    }

    /// A selected link is stored as itself, so where it leads does not matter.
    private static func selectedLinks(in root: URL) async throws {
        let fm = FileManager.default
        let area = root.appendingPathComponent("selected-links", isDirectory: true)
        let project = area.appendingPathComponent("proj", isDirectory: true), sub = project.appendingPathComponent("sub", isDirectory: true)
        let out = area.appendingPathComponent("out", isDirectory: true)
        for folder in [sub, out] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let up = project.appendingPathComponent("up"), current = project.appendingPathComponent("cur")
        try fm.createSymbolicLink(atPath: up.path, withDestinationPath: "..")
        try fm.createSymbolicLink(atPath: current.path, withDestinationPath: ".")
        let note = project.appendingPathComponent("z.txt")
        try Data("z".utf8).write(to: note)
        let single = await ArchiveFixtures.compress([up], to: project)
        var stored: String?
        if case .success(let archive) = single, case .success(let link) = await ArchiveFixtures.extract(archive, to: out) {
            stored = try? fm.destinationOfSymbolicLink(atPath: link.path)
        }
        check("a link to the folder above is compressed beside itself, as a link", stored == "..", "\(single)")
        let mixed = await ArchiveFixtures.compress([current, note], to: project)
        check("a link to its own folder is compressed with its neighbours", !isFailure(mixed), "\(mixed)")
        let alias = area.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        let inside = await ArchiveFixtures.compress([project], to: sub)
        let aliased = await ArchiveFixtures.compress([alias.appendingPathComponent("sub")], to: sub)
        check("a folder is still never compressed into itself, however its path is spelled",
              isFailure(inside) && isFailure(aliased) && sub.childNames == [], "\(inside) \(aliased)")
    }
}
