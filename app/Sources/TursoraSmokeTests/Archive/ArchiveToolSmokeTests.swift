import Foundation
@testable import TursoraKit

/// What Tursora tells bsdtar and what it reads back: arguments, the listing,
/// the progress lines and the verdict on each member. Pure, against lines
/// copied from real runs, except where a check names a file.
enum ArchiveToolSmokeTests: SmokeSuite {
    static let name = "Archive tool"

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-tool")
        defer { try? FileManager.default.removeItem(at: root) }
        arguments()
        verdicts()
        listingLines()
        try listingFiles(in: root)
        claimedSizes()
        progressAccounting()
    }

    private static func arguments() {
        let source = URL(fileURLWithPath: "/src.zip"), out = URL(fileURLWithPath: "/out")
        let args = ArchiveTool.extractionArguments(source: source, output: out, noRecursion: false,
                                                   excludes: ["big/*/*", "big/secret.txt"], includes: ["big"],
                                                   passphrase: "P")
        // Measured: a pattern before `--exclude` turns `--exclude` into a
        // pattern and extracts the whole subtree, package included.
        let firstExclude = args.firstIndex(of: "--exclude") ?? .max
        let separator = args.firstIndex(of: "--") ?? .max
        check("archive tool: every exclude comes before the include, behind a --",
              firstExclude < separator && args.last == "big" && args[separator + 1] == "big", "\(args)")
        // Unanchored, an exclude matches after any `/` as well (measured).
        check("archive tool: every exclude is anchored at the archive's root",
              zip(args, args.dropFirst()).filter { $0.0 == "--exclude" }.map(\.1) == ["^big/*/*", "^big/secret.txt"], "\(args)")
        check("archive tool: verbose is always on, and -n only when asked",
              args.contains("-v") && !args.contains("-n")
              && ArchiveTool.extractionArguments(source: source, output: out, noRecursion: true).contains("-n"))
        check("archive tool: fast-read is never used",
              !args.contains("-q") && !args.contains("--fast-read"))
        // A member named like an option must still be a member.
        let dashed = ArchiveTool.extractionArguments(source: source, output: out, noRecursion: false, includes: ["-n"])
        check("archive tool: a member named -n is read as a member, after --",
              Array(dashed.suffix(2)) == ["--", "-n"], "\(dashed.suffix(3))")
        check("archive tool: the archive root is selected with no include at all",
              ArchiveTree.DirectorySelection(directory: "").include == nil && ArchiveTree.DirectorySelection(directory: "").excludes == ["*/*"])
        let folder = ArchiveTree.DirectorySelection(directory: "big", exceptions: ["big/secret.txt"])
        check("archive tool: a folder's direct files are selected by excluding two levels down",
              folder.include == "big" && folder.excludes == ["big/*/*", "big/secret.txt"])
    }

    /// Each member's fate, attributed from the log.
    private static func verdicts() {
        func spelling(_ path: String, raw: String? = nil) -> ArchiveMemberSpelling {
            let raw = raw ?? path
            return ArchiveMemberSpelling(path: path, raw: raw, escaped: ArchiveMemberName.escape(raw))
        }
        // Verbatim from a real run: a CRC failure, a clean pair, a missing member.
        let crcLog = """
        x d/a.txt
        x d/bad.txt: ZIP bad CRC: 0xbde39420 should be 0x5ca44334: Unknown error: -1
        x d/c.txt
        tar: d/nope\\*.txt: Not found in archive
        tar: Error exit delayed from previous errors.
        """
        let crc = ArchiveToolVerdict.attribute(log: crcLog, members: [spelling("d/a.txt"), spelling("d/bad.txt"),
                                                                     spelling("d/c.txt"), spelling("d/nope*.txt")])
        check("archive tool: a clean announcement is a success",
              crc.extracted == ["d/a.txt", "d/c.txt"], "\(crc.extracted.sorted())")
        check("archive tool: a CRC failure is pinned to its member, with bsdtar's reason",
              crc.failed["d/bad.txt"]?.hasPrefix("ZIP bad CRC") == true, "\(crc.failed)")
        check("archive tool: Not found is matched through the escaped spelling it repeats",
              crc.notFound == ["d/nope*.txt"], "\(crc.notFound)")
        check("archive tool: the run's trailer is not mistaken for a member",
              crc.isTrustworthy, "\(crc.unrecognized)")

        let encrypted = ArchiveToolVerdict.attribute(
            log: "x d/a.txt\nx d/b.txt: Incorrect passphrase: Unknown error: -1\ntar: Error exit delayed from previous errors.",
            members: [spelling("d/a.txt"), spelling("d/b.txt")])
        check("archive tool: an encrypted member fails and its sibling does not",
              encrypted.extracted == ["d/a.txt"] && encrypted.failed["d/b.txt"]?.contains("passphrase") == true)

        let source404 = ArchiveToolVerdict.attribute(
            log: "tar: Error opening archive: Failed to open '/nonexistent.zip'", members: [spelling("d/a.txt")])
        check("archive tool: an unreadable archive is a source failure, not a member one",
              source404.sourceFailure != nil && source404.failed.isEmpty && !source404.isTrustworthy)

        // bsdtar reports a rewritten member under its rewritten name.
        let rewritten = ArchiveToolVerdict.attribute(
            log: "tar: Removing leading '/' from member names\nx etc/evil.txt",
            members: [spelling("etc/evil.txt", raw: "/etc/evil.txt")])
        check("archive tool: a leading slash bsdtar removed does not hide the member",
              rewritten.extracted == ["etc/evil.txt"] && rewritten.isTrustworthy, "\(rewritten)")

        // A package succeeds or fails as a unit.
        let package = ArchiveToolVerdict.attribute(
            log: "x Demo.app/\nx Demo.app/Contents/Info.plist\nx Demo.app/Contents/bin: ZIP bad CRC: x: Unknown error: -1",
            members: [spelling("Demo.app")], packages: ["Demo.app"])
        check("archive tool: a failure anywhere inside a package fails the package",
              package.failed["Demo.app"] != nil && !package.extracted.contains("Demo.app"), "\(package)")
        // The same, with every descendant's spelling supplied as the real
        // caller does, including one whose name itself contains ": ".
        let appTree = ArchiveTree(entries: ["Demo.app/Contents/Info.plist", "Demo.app/Contents/a: b"].map {
            ArchiveEntrySummary(name: $0, uncompressedSize: 1, kind: .file)
        })
        let clean = ArchiveToolVerdict.attribute(
            log: "x Demo.app/Contents/Info.plist\nx Demo.app/Contents/a: b",
            members: appTree.packageSpellings("Demo.app"), packages: ["Demo.app"])
        check("archive tool: with its descendants named, a sound package is a success even with \": \" in a name",
              clean.extracted == ["Demo.app"] && clean.failed.isEmpty, "\(clean)")

        let colon = ArchiveToolVerdict.attribute(log: "x d/a: b.txt", members: [spelling("d/a: b.txt"), spelling("d/a")])
        check("archive tool: a name containing \": \" is a success, not a failure of a shorter name",
              colon.extracted == ["d/a: b.txt"] && colon.failed.isEmpty, "\(colon)")

        let stray = ArchiveToolVerdict.attribute(log: "x d/a.txt\nsomething bsdtar never said", members: [spelling("d/a.txt")])
        check("archive tool: an unrecognised line makes the whole verdict untrustworthy",
              !stray.isTrustworthy && stray.unrecognized == ["something bsdtar never said"])
    }

    /// `tar -tvf`'s long listing. The shapes that matter are a symbolic link's
    /// ` -> target` suffix, a name with spaces, and a name that legitimately
    /// contains an arrow.
    private static func listingLines() {
        let file = BSDTarListingParser.entry(from: "-rw-r--r--  0 501    0      307200 Sep 22 19:42 big.bin")
        check("archive: a file line yields its name, size and kind",
              file == ArchiveEntrySummary(name: "big.bin", uncompressedSize: 307_200, kind: .file), "\(String(describing: file))")
        let spaced = BSDTarListingParser.entry(from: "-rw-r--r--  0 501    0           1 Sep 22 19:42 sub/with space.txt")
        check("archive: a name containing spaces survives the split",
              spaced?.name == "sub/with space.txt", spaced?.name ?? "nil")
        let unicode = BSDTarListingParser.entry(from: "-rw-r--r--  0 501    0           5 Sep 22 19:42 sub/中文文件.txt")
        check("archive: a non-ASCII name is not mangled", unicode?.name == "sub/中文文件.txt", unicode?.name ?? "nil")
        let link = BSDTarListingParser.entry(from: "lrwxr-xr-x  0 0      0           0 Sep 22 19:42 link.bin -> a.bin")
        check("archive: a symlink line drops the arrow and is not counted in bytes",
              link == ArchiveEntrySummary(name: "link.bin", uncompressedSize: 0, kind: .symbolicLink) && link?.countsTowardBytes == false,
              "\(String(describing: link))")
        // Keyed on the mode character, never on a " -> " substring: dropping the
        // suffix here would stop the name ever matching the extraction stream.
        let arrowNamed = BSDTarListingParser.entry(from: "-rw-r--r--  0 501    0           3 Sep 22 19:42 a -> b.txt")
        check("archive: a regular file named with an arrow keeps its whole name",
              arrowNamed?.name == "a -> b.txt" && arrowNamed?.kind == .file, arrowNamed?.name ?? "nil")
        let directory = BSDTarListingParser.entry(from: "drwxr-xr-x  0 501    0           0 Sep 22 19:42 sub/")
        check("archive: a directory line is not counted in bytes",
              directory?.kind == .directory && directory?.countsTowardBytes == false)
        check("archive: a line that is not a listing entry is ignored",
              BSDTarListingParser.entry(from: "tar: Error exit delayed from previous errors.") == nil
              && BSDTarListingParser.entry(from: "") == nil)
        // The owner's execute bit decides "Unix Executable File" (D97).
        func executable(_ mode: String) -> Bool? {
            BSDTarListingParser.entry(from: "\(mode)  0 501    0          10 Sep 22 19:42 tool")?.isExecutable
        }
        check("archive: the owner's execute bit is read from the mode, setuid included",
              executable("-rwxr-xr-x") == true && executable("-rwsr-xr-x") == true
              && executable("-rw-r--r--") == false && executable("-rwSr--r--") == false
              && executable("-rw-r-xr-x") == false)
        check("archive: a directory is never an executable file",
              BSDTarListingParser.entry(from: "drwxr-xr-x  0 501    0           0 Sep 22 19:42 sub/")?.isExecutable == false)
    }

    private static func listingFiles(in root: URL) throws {
        // A damaged archive must say what the tool said, not return an empty
        // listing that reads as "this ZIP has no files in it".
        let damaged = root.appendingPathComponent("damaged.zip")
        try Data("PK\u{3}\u{4}corrupt payload".utf8).write(to: damaged)
        var listingFailure: Error?
        do { _ = try BSDTarArchiveListing.entries(of: damaged) } catch { listingFailure = error }
        var reportedDamaged = false
        if let failure = listingFailure, case ArchiveError.damaged = failure { reportedDamaged = true }
        check("archive: a damaged archive throws rather than listing as empty", reportedDamaged,
              listingFailure.map { "\($0)" } ?? "no error")
        check("archive: the damaged-archive message carries the tool's own words",
              listingFailure?.localizedDescription.isEmpty == false, listingFailure?.localizedDescription ?? "")

        // The chunked parser: a final line with no newline must not become a
        // half-built entry.
        let partial = root.appendingPathComponent("partial-listing.txt")
        try Data("-rw-r--r--  0 501    0           4 Sep 22 19:42 a.bin\n-rw-r--r--  0 501".utf8).write(to: partial)
        let parsed = try BSDTarArchiveListing.parse(partial)
        check("archive: a truncated final listing line yields no half-parsed entry",
              parsed.map(\.name) == ["a.bin"], "\(parsed.map(\.name))")
    }

    /// A ZIP64 record can claim any size, and the listing repeats the claim.
    private static func claimedSizes() {
        let entries = BSDTarListingParser.entries(from: ["d/a.bin", "d/b.bin", "d/My.app/c"]
            .map { "-rw-r--r--  0 501    0 9223372036854775807 Sep 22 19:42 \($0)" }.joined(separator: "\n"))
        let tree = ArchiveTree(entries: entries)
        let sums = [tree.prefetchPlan(for: "d").bytes, tree.subtreePlan(for: "").bytes, tree.batchPlan(for: ["d", "d/a.bin"]).bytes,
                    tree.packageBytes("d/My.app"), ArchiveExtractionProgress(entries: entries).totalBytes ?? 0]
        check("archive: claimed sizes near the integer limit add up without overflowing",
              entries.count == 3 && sums.allSatisfy { $0 > Int64.max / 1_000_000 }, "\(sums)")
    }

    private static func progressAccounting() {
        let entries = [
            ArchiveEntrySummary(name: "a.bin", uncompressedSize: 100, kind: .file),
            ArchiveEntrySummary(name: "link", uncompressedSize: 0, kind: .symbolicLink),
            ArchiveEntrySummary(name: "dir/", uncompressedSize: 0, kind: .directory),
            ArchiveEntrySummary(name: "dir/b.bin", uncompressedSize: 400, kind: .file),
        ]
        var progress = ArchiveExtractionProgress(entries: entries)
        check("archive: the total counts files only, not links or directories", progress.totalBytes == 500, "\(String(describing: progress.totalBytes))")
        check("archive: nothing announced means nothing completed", progress.completedBytes() == 0)
        progress.consume(verboseLine: "x a.bin")
        // An entry is announced when it is OPENED, so it is in progress, not done.
        check("archive: the announced entry counts as in progress, not finished",
              progress.completedBytes() == 0 && progress.completedBytes(currentFileSize: 40) == 40)
        check("archive: a file measured larger than listed never passes its own size",
              progress.completedBytes(currentFileSize: 10_000) == 100)
        progress.consume(verboseLine: "x link")
        progress.consume(verboseLine: "x dir/")
        check("archive: the previous entry settles in full once the next is announced",
              progress.completedBytes() == 100, "\(progress.completedBytes())")
        progress.consume(verboseLine: "x dir/b.bin")
        check("archive: progress never exceeds the total",
              progress.completedBytes(currentFileSize: 999_999) == 500)

        var unknown = ArchiveExtractionProgress(entries: entries)
        unknown.consume(verboseLine: "x surprise.bin")
        check("archive: an entry the listing never mentioned makes the total unknown", unknown.totalBytes == nil)

        let empty = ArchiveExtractionProgress(entries: [])
        check("archive: an unusable listing gives no total, rather than a total of zero", empty.totalBytes == nil)

        // The trap: a traversal refusal is also reported on a line starting "x ".
        let log = """
        x safe.txt
        x ../../outside.txt: Path contains '..': Unknown error: -1
        tar: Error exit delayed from previous errors.
        """
        let detail = ArchiveExtractionProgress.errorDetail(from: log, knownEntries: ["safe.txt"])
        check("archive: filtering progress lines keeps the traversal error",
              detail == "x ../../outside.txt: Path contains '..': Unknown error: -1\ntar: Error exit delayed from previous errors.",
              detail ?? "nil")
        check("archive: a log of nothing but progress lines yields no error detail",
              ArchiveExtractionProgress.errorDetail(from: "x safe.txt\n", knownEntries: ["safe.txt"]) == nil)
    }
}
