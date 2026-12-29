import Foundation

/// One entry of an archive, as the tool that will extract it reports it.
struct ArchiveEntrySummary: Equatable {
    enum Kind { case file, directory, symbolicLink }
    /// The tool's own spelling of the path. This is the match key for the
    /// verbose stream during extraction, so it must not be normalized.
    let name: String
    let uncompressedSize: Int64
    let kind: Kind
    /// The owner's execute bit, from the listing's mode. Extraction keeps it
    /// (the umask only touches group and other), and it is what makes an
    /// extensionless file a "Unix Executable File" rather than a "Document".
    var isExecutable: Bool = false
    /// Directories and symbolic links occupy no extracted bytes worth counting;
    /// a symlink is listed as size 0 regardless.
    var countsTowardBytes: Bool { kind == .file }
}

/// Parses `tar -tvf`'s long listing. Pure, so the shapes that matter — a
/// symbolic link's ` -> target` suffix, a name containing spaces, a name
/// containing non-ASCII — are all covered without running a process.
enum BSDTarListingParser {
    /// `-rw-r--r--  0 501    0      307200 Sep 22 19:42 sub/with space.txt`
    ///
    /// Nine fields: mode, link count, uid, gid, size, month, day, time-or-year,
    /// then the name — which may itself contain spaces, so the split stops at
    /// eight. `LANG` is pinned to `en_US.UTF-8` by the caller, which is what
    /// keeps the date three fields wide.
    static func entry(from line: String) -> ArchiveEntrySummary? {
        let parts = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
        guard parts.count == 9, let mode = parts[0].first, let size = Int64(parts[4]) else { return nil }
        var name = String(parts[8])
        let kind: ArchiveEntrySummary.Kind
        switch mode {
        case "d": kind = .directory
        case "l":
            kind = .symbolicLink
            // The arrow belongs to the listing, not to the name. Keyed on the
            // mode character, never on a " -> " substring: a regular file may
            // legitimately be called "a -> b.txt", and dropping its suffix
            // would make its name never match the extraction stream.
            if let arrow = name.range(of: " -> ", options: .backwards) { name = String(name[..<arrow.lowerBound]) }
        default: kind = .file
        }
        guard !name.isEmpty else { return nil }
        // `-rwxr-xr-x`: the owner's execute slot is the fourth character, and
        // `s` there is setuid over an execute bit (`S` is setuid without one).
        let modeCharacters = Array(parts[0])
        let executable = kind == .file && modeCharacters.count > 3 && "xs".contains(modeCharacters[3])
        return ArchiveEntrySummary(name: name, uncompressedSize: min(max(0, size), maximumEntryBytes), kind: kind, isExecutable: executable)
    }

    /// A ZIP64 record can claim any size up to `Int64.max`. Held to about
    /// 18 TB each, the sizes of every entry a listing may hold still add up.
    static let maximumEntryBytes = Int64.max / Int64(BSDTarArchiveListing.maximumEntries)

    static func entries(from listing: String) -> [ArchiveEntrySummary] {
        listing.split(separator: "\n", omittingEmptySubsequences: true).compactMap { entry(from: String($0)) }
    }
}

/// Reads an archive's table of contents without extracting it: `tar -tvf`, run
/// with the same hardening as the extraction itself, and with a passphrase so
/// an encrypted archive fails instead of opening /dev/tty.
///
/// Deliberately not a ZIP parser. Extraction progress is only meaningful if the
/// listing agrees with what the extractor will actually write, and the only
/// source guaranteed to agree with bsdtar is bsdtar's own listing — including
/// its `__MACOSX` AppleDouble folding, which `unzip -Z1` reports differently
/// (D90).
enum BSDTarArchiveListing {
    /// A listing only has to bound memory, not the archive. Measured at 75.6
    /// bytes per entry, so this is the honest limit rather than a byte count
    /// the caller cannot reason about. Matches `FolderSizes`' own entry limit.
    static let maximumEntries = 500_000
    /// Read in chunks and parse complete lines, so a very large listing is
    /// never one String and a half-written last line is never half-parsed.
    static let readChunkBytes = 1 << 20

    static func entries(of archive: URL) throws -> [ArchiveEntrySummary] {
        try FileOperations.withStagingDirectory(in: FileManager.default.temporaryDirectory, named: "tursora-listing-") { scratch in
            let listing = scratch.appendingPathComponent("listing.txt"), log = scratch.appendingPathComponent("tool-errors.txt")
            // --mac-metadata is rejected in -t mode; --passphrase is accepted.
            let status = try ArchiveTool.run(ArchiveTool.bsdtar, ["-tvf", archive.path, "--passphrase", UUID().uuidString],
                                             output: listing, log: log)
            // The tool's own complaint is the only useful message for a damaged archive.
            guard status == 0 else { throw ArchiveError.damaged(ArchiveTool.complaint(in: log, upTo: 4096)) }
            return try parse(listing)
        }
    }

    /// Parse complete lines out of the listing file a chunk at a time. Holding
    /// only the unterminated tail means a truncated final line can never be
    /// parsed into a half-built entry.
    static func parse(_ output: URL) throws -> [ArchiveEntrySummary] {
        let reader = try FileHandle(forReadingFrom: output)
        defer { try? reader.close() }
        var entries: [ArchiveEntrySummary] = []
        // Keep the unfinished line as bytes: a read boundary can split a
        // multibyte filename, and decoding each chunk would replace each half
        // with U+FFFD before the next chunk could complete it.
        var pending = Data()
        func take(_ line: String) throws {
            guard let entry = BSDTarListingParser.entry(from: line) else { return }
            guard entries.count < maximumEntries else { throw ArchiveError.tooManyEntries(limit: maximumEntries) }
            entries.append(entry)
        }
        while let chunk = try reader.read(upToCount: readChunkBytes), !chunk.isEmpty {
            pending.append(chunk)
            var start = pending.startIndex
            for newline in pending.indices where pending[newline] == 0x0a {
                try take(String(decoding: pending[start..<newline], as: UTF8.self))
                start = pending.index(after: newline)
            }
            pending.removeSubrange(..<start)
        }
        if !pending.isEmpty { try take(String(decoding: pending, as: UTF8.self)) }
        return entries
    }
}
