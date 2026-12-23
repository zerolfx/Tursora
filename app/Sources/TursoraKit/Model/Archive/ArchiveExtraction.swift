import Foundation

/// Lets the suite drive an extraction's progress without a multi-gigabyte
/// archive, and see what it reported.
struct ArchiveExtractionOptions {
    var listing: (URL) throws -> [ArchiveEntrySummary] = BSDTarArchiveListing.entries(of:)
    var pollInterval: TimeInterval = 0.05
    /// Called on the worker after each report into the task.
    var reported: ((_ completedBytes: Int64, _ totalBytes: Int64?, _ entry: String?) -> Void)?
}

extension FileOperations {
    static func canExtractArchive(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "zip"
    }

    /// The pre-flight for extracting and for browsing: a ZIP by extension, a
    /// real ZIP by signature, and not password-protected.
    ///
    /// Reads the first four bytes, plus the local header's general-purpose bit
    /// flag when there is one. Encryption has to be refused here rather than
    /// discovered during extraction, because the tool reports it in a way that
    /// is actively dangerous to trust: `tar -tvf` on an encrypted archive exits
    /// **0** with a complete, correct listing, and `tar -x` then exits 1 while
    /// leaving a correctly-sized, entirely zero-filled file at the right path.
    /// Anything that judged success by `fileExists` would serve those zeros to
    /// Quick Look, drag-out and Copy. Measured; see
    /// docs/research/lazy-zip-browsing.md.
    static func checkArchive(_ archive: URL) throws {
        guard canExtractArchive(archive) else { throw ArchiveError.unsupportedArchive }
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 8), header.count >= 4 else { throw ArchiveError.invalidArchive }
        let signature = header.prefix(4)
        let localFile = Data([0x50, 0x4b, 0x03, 0x04])
        let emptyArchive = Data([0x50, 0x4b, 0x05, 0x06])
        guard signature == localFile || signature == emptyArchive else { throw ArchiveError.invalidArchive }
        // Only a local file header carries the flag; an empty archive has none.
        guard signature == localFile, header.count >= 8 else { return }
        let bytes = [UInt8](header)
        let flags = UInt16(bytes[6]) | (UInt16(bytes[7]) << 8)
        if flags & 0x0001 != 0 { throw ArchiveError.encryptedArchive }
    }

    /// Extracts beside the archive's destination and publishes the result:
    /// the archive's one item, or a folder named after it. libarchive's default
    /// traversal protection stays enabled (never -P or -U), and no existing
    /// destination is used as an extraction root or replaced. Progress is
    /// determinate: the tool's own verbose stream drives it, so there is no
    /// second source of truth to disagree with what is being written (D90).
    static func extract(archive: URL, to directory: URL, task: TransferTask,
                        options: ArchiveExtractionOptions = ArchiveExtractionOptions(),
                        completion: @escaping (Result<URL, Error>) -> Void) {
        task.setPhase(.running, item: archive, detail: "Reading \(archive.lastPathComponent)…")
        performArchiveWork(task, on: archive, completion: completion) { cancellation in
            try checkArchive(archive)
            try cancellation.checkCancellation()
            // The listing is the tool's own, so it agrees by construction with
            // what the tool will write. A failure here is not fatal: extraction
            // still runs, it just cannot report a percentage.
            let entries = (try? options.listing(archive)) ?? []
            return try withStagingDirectory(in: directory) { staging in
                let output = staging.appendingPathComponent("contents", isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                var log = ExtractionLog(url: staging.appendingPathComponent("tool-errors.txt"), outputRoot: output, entries: entries)
                func report() {
                    let bytes = log.completedBytes, total = log.progress.totalBytes, entry = log.progress.currentEntry?.name
                    task.setTotal(total)
                    task.setCompleted(bytes)
                    task.setPhase(.running, item: archive, detail: entry.map { "Extracting \($0)" } ?? "Extracting…")
                    options.reported?(bytes, total, entry)
                }
                report()
                let status = try ArchiveTool.run(
                    ArchiveTool.bsdtar, ArchiveTool.extractionArguments(source: archive, output: output, noRecursion: false),
                    log: log.url, cancellation: cancellation, killAfter: ArchiveTool.terminationGrace,
                    pollInterval: options.pollInterval) { log.readNewLines(); report() }
                log.readToEnd()
                report()
                try cancellation.checkCancellation()
                guard status == 0 else { throw ArchiveError.commandFailed(log.complaint) }
                try settleExtractedItems(from: archive, in: output, cancellation: cancellation)
                let items = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                guard !items.isEmpty else { throw ArchiveError.emptyArchive }
                try cancellation.checkCancellation()
                if items.count == 1 { return try publishStagedItem(items[0], named: items[0].lastPathComponent, in: directory) }
                let name = archive.deletingPathExtension().lastPathComponent
                return try publishStagedItem(output, named: name.isEmpty ? "Archive" : name, in: directory)
            }
        }
    }

    /// Runs a Compress or an Extract on a worker as `task`: cancelling the task
    /// stops the tool, and the task has ended when `completion` runs on main.
    static func performArchiveWork(_ task: TransferTask, on source: URL, completion: @escaping (Result<URL, Error>) -> Void,
                                   work: @escaping (ArchiveCancellation) throws -> URL) {
        let cancellation = ArchiveCancellation()
        task.onCancel { cancellation.cancel() }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                do { return try work(cancellation) } catch TransferError.cancelled { throw ArchiveError.cancelled }
            }
            DispatchQueue.main.async {
                var outcome = TransferResult()
                switch result {
                case .success(let url): outcome.created = [url]
                case .failure(ArchiveError.cancelled): outcome.cancelled = true
                case .failure(let error): outcome.failures = [.init(url: source, error: error)]
                }
                task.finished(outcome)
                completion(result)
            }
        }
    }
}

/// The log of an extraction in flight, read as it grows. The tool's `-v` output
/// goes to stderr, which is a regular file — deliberately, so a full pipe can
/// never deadlock waitUntilExit(). Reading that file adds no pipe and keeps that
/// property.
private struct ExtractionLog {
    let url: URL
    /// Where the tool writes; the entry being extracted is measured under it.
    private let outputRoot: URL
    private(set) var progress: ArchiveExtractionProgress
    private let names: Set<String>
    private var offset: UInt64 = 0
    private var partial = Data()
    /// The lines that announce no entry. With `-v` the log's head can be
    /// nothing but progress, so they are collected as the stream is read.
    private var complaints = ""

    init(url: URL, outputRoot: URL, entries: [ArchiveEntrySummary]) {
        self.url = url
        self.outputRoot = outputRoot
        progress = ArchiveExtractionProgress(entries: entries)
        names = Set(entries.map(\.name))
    }

    /// Reads only the new tail each time, so a long extraction does not re-scan
    /// its own output.
    mutating func readNewLines() {
        guard let reader = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? reader.close() }
        try? reader.seek(toOffset: offset)
        guard let data = try? reader.readToEnd(), !data.isEmpty else { return }
        offset += UInt64(data.count)
        partial.append(data)
        // Keep the last fragment, as bytes: the tool may be mid-line, and
        // the read may end inside a character of a name.
        guard let end = partial.lastIndex(of: 0x0a) else { return }
        let lines = String(decoding: partial[..<end], as: UTF8.self).components(separatedBy: "\n")
        partial.removeSubrange(...end)
        for line in lines {
            let entry = progress.consume(verboseLine: line)
            if entry == nil, complaints.utf8.count < ArchiveTool.maximumComplaintBytes { complaints += line + "\n" }
        }
    }

    mutating func readToEnd() {
        readNewLines()
        complaints += String(decoding: partial, as: UTF8.self)
        partial.removeAll()
    }

    var completedBytes: Int64 {
        // Read-after-write of a file being appended to goes through
        // FileManager; URL.resourceValues caches for the run-loop pass and
        // the reported size would stop moving (AGENTS.md rule 5).
        let current = progress.currentEntryURL(in: outputRoot).flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? NSNumber
        }
        return progress.completedBytes(currentFileSize: current?.int64Value ?? 0)
    }

    /// Only whole known names are dropped from the complaints: a traversal
    /// refusal is reported as "x ../../outside.txt: Path contains '..'", which
    /// also starts "x ".
    var complaint: String? { ArchiveExtractionProgress.errorDetail(from: complaints, knownEntries: names) }
}

/// Turns bsdtar's verbose extraction stream into determinate progress.
///
/// Two facts shape this, both measured rather than assumed (see
/// docs/research/archive-extraction-progress.md):
///
/// 1. `tar -x -v` announces an entry when it **opens** it, not when it finishes
///    it. So the bytes credited are every announced entry except the last, plus
///    however much of the last one is on disk right now.
/// 2. An error line also begins with `x ` —
///    `x ../../outside.txt: Path contains '..': Unknown error: -1` — so the
///    progress lines can only be filtered out by matching a whole known name.
struct ArchiveExtractionProgress {
    private let entries: [ArchiveEntrySummary]
    private let sizes: [String: Int64]
    private var cursor = 0
    private(set) var totalBytes: Int64?
    private(set) var currentEntry: ArchiveEntrySummary?
    /// Bytes of entries already announced and therefore finished.
    private var settledBytes: Int64 = 0

    init(entries: [ArchiveEntrySummary]) {
        self.entries = entries
        var sizes: [String: Int64] = [:]
        for entry in entries where entry.countsTowardBytes { sizes[entry.name] = entry.uncompressedSize }
        self.sizes = sizes
        // An empty or unparsable listing means no total, never a total of zero:
        // a zero total would show a bar sitting at 100% from the first moment.
        let total = entries.filter(\.countsTowardBytes).reduce(Int64(0)) { $0 + $1.uncompressedSize }
        totalBytes = entries.isEmpty ? nil : total
    }

    /// A whole line of the tool's stderr. Returns the entry it announced, or
    /// nil if the line is not a progress line at all.
    @discardableResult
    mutating func consume(verboseLine line: String) -> ArchiveEntrySummary? {
        guard line.hasPrefix("x ") else { return nil }
        let name = String(line.dropFirst(2))
        guard let entry = take(named: name) else {
            // Something is being written that the listing never mentioned, so
            // the total cannot be trusted. Fall back to indeterminate rather
            // than report a percentage that will overshoot.
            totalBytes = nil
            currentEntry = nil
            return nil
        }
        if let previous = currentEntry, previous.countsTowardBytes {
            settledBytes += previous.uncompressedSize
        }
        currentEntry = entry
        return entry
    }

    /// Duplicate names inside one archive are legal, so entries are consumed in
    /// listing order — which is the order bsdtar writes them — and only fall
    /// back to a search when the stream and the listing disagree.
    private mutating func take(named name: String) -> ArchiveEntrySummary? {
        if cursor < entries.count, entries[cursor].name == name {
            defer { cursor += 1 }
            return entries[cursor]
        }
        if let ahead = entries[cursor...].firstIndex(where: { $0.name == name }) {
            cursor = ahead + 1
            return entries[ahead]
        }
        guard sizes[name] != nil || entries.contains(where: { $0.name == name }) else { return nil }
        return entries.first { $0.name == name }
    }

    /// `currentFileSize` is what the entry being written measures on disk now.
    /// The result is clamped and monotonic: a growing file must never push the
    /// bar past the entry's own size, nor past the total.
    func completedBytes(currentFileSize: Int64 = 0) -> Int64 {
        var bytes = settledBytes
        if let current = currentEntry, current.countsTowardBytes {
            bytes += min(max(currentFileSize, 0), current.uncompressedSize)
        }
        guard let totalBytes else { return max(bytes, 0) }
        return min(max(bytes, 0), totalBytes)
    }

    /// The path the entry being written occupies, relative to the output root.
    func currentEntryURL(in root: URL) -> URL? {
        currentEntry.map { root.appendingPathComponent($0.name) }
    }

    /// What the tool actually complained about, with its progress lines removed.
    /// Only lines that are exactly `"x " + a known name` are dropped, because a
    /// traversal refusal is reported on a line that also starts with `x `.
    static func errorDetail(from log: String, knownEntries: Set<String>) -> String? {
        let kept = log.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let text = String(line)
            guard text.hasPrefix("x ") else { return !text.trimmingCharacters(in: .whitespaces).isEmpty }
            return !knownEntries.contains(String(text.dropFirst(2)))
        }
        let detail = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? nil : detail
    }
}
