import Foundation
import UniformTypeIdentifiers
@testable import TursoraKit

/// What a row shows of an entry before it is extracted: the central
/// directory's dates and encryption flag, and the Kind asked of the system.
enum ArchiveMetadataSmokeTests: SmokeSuite {
    static let name = "Archive metadata"

    @MainActor static func run() async throws {
        let root = try SmokeFixtures.temporaryDirectory("archive-metadata")
        defer { try? FileManager.default.removeItem(at: root) }
        dates()
        encryptionFlag()
        try endRecords(in: root)
        try await datesMatchExtraction(in: root)
        kinds(in: root)
    }

    /// The central-directory reader's pieces, without any archive.
    private static func dates() {
        let utc = TimeZone(identifier: "UTC")!
        // 2020-01-01 12:00:06 → DOS date (40<<9)|(1<<5)|1, time (12<<11)|(0<<5)|3.
        let dos = ZIPCentralDirectory.dosDate(UInt16((40 << 9) | (1 << 5) | 1),
                                              time: UInt16((12 << 11) | 3), timeZone: utc)
        let expected = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: utc,
                                      year: 2020, month: 1, day: 1, hour: 12, minute: 0, second: 6).date
        check("archive dates: a DOS date and time decode, with two-second resolution", dos == expected,
              "\(String(describing: dos))")
        check("archive dates: an impossible DOS date is rejected rather than rolled over",
              ZIPCentralDirectory.dosDate(0, time: 0, timeZone: utc) == nil)

        func modified(_ field: [UInt8]) -> Int64? { ZIPCentralDirectory.unixModificationTime(field, from: 0, length: field.count) }
        func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 24)] }
        // 0x5855 — what ditto, and so Finder's Compress, writes: atime, then mtime.
        let ux: [UInt8] = [0x55, 0x58, 8, 0] + le32(111) + le32(1_577_880_000)
        check("archive dates: the Info-ZIP Unix field supplies the mtime, not the atime", modified(ux) == 1_577_880_000)
        // 0x5455 — a flags byte, then mtime when bit 0 is set.
        let ut: [UInt8] = [0x55, 0x54, 5, 0, 0x01] + le32(1_600_000_000)
        check("archive dates: the extended-timestamp field supplies the mtime", modified(ut) == 1_600_000_000)
        let utNoMtime: [UInt8] = [0x55, 0x54, 5, 0, 0x02] + le32(1_600_000_000)
        check("archive dates: an extended timestamp without its mtime bit is ignored", modified(utNoMtime) == nil)
        // libarchive processes fields in order, a later one overriding.
        check("archive dates: a later Unix field overrides an earlier one, as libarchive does", modified(ux + ut) == 1_600_000_000)
        // NTFS 0x000a is not read, because libarchive does not read it either.
        let ntfs: [UInt8] = [0x0a, 0x00, 4, 0, 1, 2, 3, 4]
        check("archive dates: the NTFS field is not read, matching the extractor", modified(ntfs) == nil)
        let truncated: [UInt8] = [0x55, 0x58, 8, 0, 1, 2]
        check("archive dates: a truncated extra field is ignored rather than overread", modified(truncated) == nil)
        check("archive dates: an empty central directory yields no dates",
              ZIPCentralDirectory.parseRecords(Data()).isEmpty)
    }

    /// D94: general-purpose bit 0 at record +8. A record's flags are not the
    /// first local header's, which is all the pre-flight reads.
    private static func encryptionFlag() {
        func record(_ name: String, flags: UInt16) -> [UInt8] {
            var bytes: [UInt8] = [0x50, 0x4b, 0x01, 0x02, 20, 3, 20, 0,
                                  UInt8(flags & 0xff), UInt8(flags >> 8), 0, 0,
                                  0, 0x60, 0x21, 0x50]                     // time, date
            bytes += [UInt8](repeating: 0, count: 12)                       // crc, sizes
            bytes += [UInt8(name.utf8.count), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
            return bytes + Array(name.utf8)
        }
        let flagged = ZIPCentralDirectory.parseRecords(Data(record("plain.txt", flags: 0) + record("locked.txt", flags: 0x0009)))
        check("archive dates: a record with the encryption bit set reads as encrypted",
              flagged["locked.txt"]?.isEncrypted == true && flagged["plain.txt"]?.isEncrypted == false,
              "\(flagged.mapValues(\.isEncrypted))")
    }

    /// An end record a valid archive can carry, exactly 65,535 entries
    /// without ZIP64, and one only a damaged or hostile archive does.
    private static func endRecords(in root: URL) throws {
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let whole = SmokeFixtures.zip([ZIPEntry("a.txt", "hello")])
        var full = whole
        full.replaceSubrange((full.count - 14)..<(full.count - 10), with: Data(repeating: 0xff, count: 4))
        let brimming = root.appendingPathComponent("full-count.zip")
        try full.write(to: brimming)
        check("archive dates: an entry count of 65,535 without a ZIP64 record is read as it stands",
              ZIPCentralDirectory.records(of: brimming).keys.sorted() == ["a.txt"], "\(ZIPCentralDirectory.records(of: brimming).keys.sorted())")

        let entries = Data(whole.dropLast(22))
        var overflowing = entries
        // A ZIP64 end record on "disk 1" whose offset plus size passes 2^64;
        // its locator; and an end record that defers to them.
        for field in [le(UInt32(0x06064b50)), le(UInt64(44)), le(UInt16(45)), le(UInt16(45)), le(UInt32(1)), le(UInt32(0)),
                      le(UInt64(1)), le(UInt64(1)), le(UInt64(46 + 5)), le(UInt64.max),
                      le(UInt32(0x07064b50)), le(UInt32(0)), le(UInt64(entries.count)), le(UInt32(1)),
                      le(UInt32(0x06054b50)), le(UInt32(0)), Data(repeating: 0xff, count: 12), le(UInt16(0))] { overflowing.append(field) }
        let hostile = root.appendingPathComponent("zip64-overflow.zip")
        try overflowing.write(to: hostile)
        let listed = try? BSDTarArchiveListing.entries(of: hostile)
        check("archive dates: an end record whose offset overflows yields no records for an archive the tool still lists",
              listed?.map(\.name) == ["a.txt"] && ZIPCentralDirectory.records(of: hostile).isEmpty, "\(String(describing: listed))")
    }

    /// The date shown for an entry before it is materialized is the date
    /// extraction then writes to disk. If these disagreed, a row's date would
    /// change the moment it was opened.
    private static func datesMatchExtraction(in root: URL) async throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("Dated", isDirectory: true)
        let nested = source.appendingPathComponent("Nested", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: source.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: nested.appendingPathComponent("b.txt"))
        let old = Date(timeIntervalSince1970: 1_577_880_000)     // 2020-01-01T12:00:00Z
        let older = Date(timeIntervalSince1970: 1_262_347_200)   // 2010-01-01T12:00:00Z
        for (url, date) in [(source.appendingPathComponent("a.txt"), old), (nested.appendingPathComponent("b.txt"), older),
                            (nested, older), (source, old)] {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let archive = try await SmokeFixtures.compress([source], to: root)
        let dates = ZIPCentralDirectory.records(of: archive).compactMapValues(\.modificationDate)
        check("archive dates: every entry of a Finder-made archive has a date",
              ["Dated", "Dated/a.txt", "Dated/Nested", "Dated/Nested/b.txt"].allSatisfy { dates[$0] != nil },
              "\(dates.keys.sorted())")
        check("archive dates: a recorded directory carries its own date, not its contents'",
              dates["Dated"] == old && dates["Dated/Nested"] == older,
              "Dated=\(String(describing: dates["Dated"])) Nested=\(String(describing: dates["Dated/Nested"]))")

        let out = root.appendingPathComponent("dated-out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: false)
        let extracted = try await ArchiveFixtures.extract(archive, to: out).get()
        var disagreements: [String] = []
        for (relative, expected) in dates {
            let onDisk = extracted.deletingLastPathComponent().appendingPathComponent(relative)
            guard let written = try? fm.attributesOfItem(atPath: onDisk.path)[.modificationDate] as? Date else { continue }
            if abs(written.timeIntervalSince(expected)) >= 1 { disagreements.append("\(relative): cd=\(expected) disk=\(written)") }
        }
        check("archive dates: the central directory's dates are exactly what extraction writes",
              disagreements.isEmpty, disagreements.joined(separator: "; "))
    }

    /// D97: Kind strings come from empty probes, asked of the system, and fall
    /// back to `UTType` past the probe limit.
    private static func kinds(in root: URL) {
        let fm = FileManager.default
        func entry(_ name: String, _ kind: ArchiveEntrySummary.Kind = .file, executable: Bool = false) -> ArchiveEntrySummary {
            ArchiveEntrySummary(name: name, uncompressedSize: 1, kind: kind, isExecutable: executable)
        }
        let tree = ArchiveTree(entries: [entry("a.txt"), entry("b.txt"), entry("tool", executable: true), entry("plain"),
                                         entry("Demo.app/Contents/Info.plist"), entry("link", .symbolicLink),
                                         entry("folder/", .directory), entry(".hidden"), entry("rare.zzqqx")])
        let probes = root.appendingPathComponent("kind-probes-\(UUID().uuidString)")
        let catalog = ArchiveTypeCatalog.probing(tree, in: probes)
        func describe(_ path: String) -> ArchiveTypeCatalog.Description? { tree.node(at: path).map(catalog.describe) }
        check("type catalog: an executable without an extension is a Unix executable, as extracted",
              describe("tool")?.contentType == .unixExecutable && describe("plain")?.contentType == .data,
              "\(String(describing: describe("tool"))) \(String(describing: describe("plain")))")
        check("type catalog: a package is typed as its bundle, a link as a link, a folder as a folder",
              describe("Demo.app")?.contentType == .applicationBundle && describe("link")?.contentType == .symbolicLink
              && describe("folder")?.contentType == .folder)
        check("type catalog: a dotfile is typed as the extracted file is",
              describe(".hidden")?.contentType == .data)
        check("type catalog: probes are deleted once read", !fm.fileExists(atPath: probes.path))
        check("type catalog: Kind strings are the system's own, not the type's description",
              describe("a.txt")?.kind != nil && describe("a.txt")?.kind != UTType.plainText.localizedDescription
              && describe("tool")?.kind != UTType.unixExecutable.localizedDescription,
              "\(describe("a.txt")?.kind ?? "nil") / \(describe("tool")?.kind ?? "nil")")
        let limited = ArchiveTypeCatalog.probing(tree, in: probes, limit: 2)
        check("type catalog: the most common shapes are probed first, up to the limit",
              limited.probedCount == 2 && limited.describe(tree.node(at: "a.txt")!).kind == describe("a.txt")?.kind)
        check("type catalog: past the limit a shape falls back to UTType",
              tree.node(at: "rare.zzqqx").map(limited.describe)?.contentType?.conforms(to: .data) == true
              && tree.node(at: "tool").map(limited.describe)?.contentType == .unixExecutable)
        let wide = ArchiveTree(entries: (0..<300).map { entry("f.x\($0)") })
        let full = ArchiveTypeCatalog.probing(wide, in: probes)
        check("type catalog: at most 256 shapes are probed",
              full.probedCount == ArchiveTypeCatalog.maximumProbes && !fm.fileExists(atPath: probes.path),
              "\(full.probedCount)")
    }
}
