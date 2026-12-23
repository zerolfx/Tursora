import Foundation

/// How one member is spelled in each place bsdtar mentions it. Attribution has
/// to recognise all of them: a success or a member error names the entry as the
/// archive spells it (less any leading `/` or drive letter), while "Not found"
/// repeats the **escaped** pattern it was given.
struct ArchiveMemberSpelling: Hashable {
    /// Where it lands under the root: the tree's path, and the verdict's key.
    let path: String
    /// The archive's own spelling.
    let raw: String
    /// As handed to bsdtar in a member list or on the command line.
    let escaped: String
}

/// One bsdtar run's raw result. Nothing is interpreted here: success is
/// decided per member from the log (`ArchiveToolVerdict`), never from the exit
/// status alone, which is archive-wide, and never from `fileExists`.
struct ArchiveToolRun {
    let status: Int32
    let log: String
}

/// Running bsdtar: the argument list, and the process itself. What the
/// arguments do was measured, not assumed — see
/// docs/research/lazy-zip-browsing.md.
enum ArchiveTool {
    /// Order is load-bearing and was measured: bsdtar stops reading options at
    /// the first positional pattern, so a pattern followed by `--exclude` makes
    /// `--exclude` itself a pattern — and the include then pulls the directory's
    /// **whole subtree**, packages and all. Options first, then every exclude,
    /// then the member list, then `--`, then the includes. `-v` is on: the log
    /// is how members are told apart (D95), and how Extract reports progress.
    /// Only where the log is read for complaints alone is it off.
    static func extractionArguments(source: URL, output: URL, noRecursion: Bool,
                                    memberList: URL? = nil, excludes: [String] = [],
                                    includes: [String] = [], verbose: Bool = true,
                                    passphrase: String = UUID().uuidString) -> [String] {
        var arguments = verbose ? ["-x", "-v"] : ["-x"]
        // `-n` for a leaf: without it `clash` also tries `clash/inside.txt`,
        // and reports an error for it.
        // Never for a directory or package — an unrecorded directory is then
        // "Not found in archive". Never `-q`: it stops at the first match.
        if noRecursion { arguments.append("-n") }
        arguments += ["-f", source.path, "-C", output.path,
                      "--no-same-owner", "--no-same-permissions", "--mac-metadata", "--no-acls", "--no-fflags",
                      // A passphrase disables the interactive prompt, so an
                      // encrypted member fails instead of opening /dev/tty.
                      "--passphrase", passphrase]
        // Anchored: without `^` a pattern matches after any `/` too, so
        // leaving out `p/A.txt` also lost `p/old/p/A.txt` (measured).
        for exclude in excludes { arguments += ["--exclude", "^" + exclude] }
        // A file, never argv: ARG_MAX is 1 MiB, and a folder can hold more
        // names than that.
        if let memberList { arguments += ["-T", memberList.path] }
        if !includes.isEmpty { arguments += ["--"] + includes }
        return arguments
    }

    static func writeMemberList(_ members: [String], to list: URL) throws {
        try Data((members.joined(separator: "\n") + "\n").utf8).write(to: list)
    }

    // MARK: - The process

    static let bsdtar = "/usr/bin/tar"
    /// How long Compress, Extract and a mount give a cancelled tool to stop by itself.
    static let terminationGrace: TimeInterval = 0.5

    /// One extraction from a mounted ZIP.
    typealias Runner = (_ arguments: [String], _ scratch: URL, _ cancellation: ArchiveCancellation) throws -> ArchiveToolRun

    /// What a session mounted from now on extracts with. A variable so that the
    /// suite can count runs — "eight concurrent requests cause one run" is a
    /// claim about this seam — and hold one mid-flight; production never
    /// changes it.
    static var runner: Runner = { arguments, scratch, cancellation in
        let log = scratch.appendingPathComponent("tool-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        // A closing session's drain kills a tool that ignores the cancellation (D96).
        let status = try run(bsdtar, arguments, log: log, cancellation: cancellation)
        return ArchiveToolRun(status: status, log: try text(of: log, upTo: maximumLogBytes))
    }

    /// A log larger than this is truncated: a batch over a very large folder
    /// names every entry once, and the verdict needs every line it can get.
    private static let maximumLogBytes = 16 * 1024 * 1024
    /// How much of a tool's error output is kept for the user.
    static let maximumComplaintBytes = 64 * 1024

    /// Runs a tool to its end, whichever way that comes, and returns its exit
    /// status, or -1 when a signal ended it. Its standard output goes to
    /// `output`, or nowhere, and its standard error to `log`. A cancelled tool
    /// is killed `killAfter` seconds later if it is still there. `whileRunning`
    /// is called every `pollInterval`, on this thread.
    static func run(_ tool: String, _ arguments: [String], output: URL? = nil, log: URL,
                    cancellation: ArchiveCancellation = ArchiveCancellation(), killAfter: TimeInterval? = nil,
                    pollInterval: TimeInterval = 0.02, whileRunning: (() -> Void)? = nil) throws -> Int32 {
        // Regular files, never pipes: a full pipe would deadlock waitUntilExit().
        func handle(_ url: URL) throws -> FileHandle {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return try FileHandle(forWritingTo: url)
        }
        let errors = try handle(log)
        defer { try? errors.close() }
        let written = try output.map(handle)
        defer { try? written?.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = written ?? FileHandle.nullDevice
        process.standardError = errors
        // Ignore inherited tool-specific switches such as TAR_READER_OPTIONS.
        // LANG also fixes the date column count the listing's parser depends on.
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        try cancellation.runProcess(process)
        defer { cancellation.finishProcess(process) }
        if killAfter != nil || whileRunning != nil {
            var cancelledAt: Date?
            while process.isRunning {
                if let killAfter, cancellation.isCancelled {
                    let start = cancelledAt ?? Date()
                    cancelledAt = start
                    if Date().timeIntervalSince(start) >= killAfter { cancellation.kill() }
                }
                whileRunning?()
                Thread.sleep(forTimeInterval: pollInterval)
            }
        }
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : -1
    }

    /// The same for a tool whose failure is a failure of the whole operation,
    /// reported in the tool's own words. `scratch` holds its log, and goes
    /// with it.
    static func runOrFail(_ tool: String, _ arguments: [String], scratch: URL, cancellation: ArchiveCancellation) throws {
        let log = scratch.appendingPathComponent("tool-errors.txt")
        let status = try run(tool, arguments, log: log, cancellation: cancellation, killAfter: terminationGrace)
        try cancellation.checkCancellation()
        guard status == 0 else { throw ArchiveError.commandFailed(complaint(in: log, upTo: maximumComplaintBytes)) }
    }

    /// What a tool wrote to its log, or nil when it said nothing.
    static func complaint(in log: URL, upTo limit: Int) -> String? {
        let text = (try? text(of: log, upTo: limit))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    private static func text(of log: URL, upTo limit: Int) throws -> String {
        let reader = try FileHandle(forReadingFrom: log)
        defer { try? reader.close() }
        // The limit can fall inside a character, so not a strict decode.
        return String(decoding: (try? reader.read(upToCount: limit)) ?? Data(), as: UTF8.self)
    }
}

/// What one run's log says about each member it could have written.
struct ArchiveToolVerdict: Equatable {
    /// Announced, with no error on the same line.
    var extracted: Set<String> = []
    /// A member error, with bsdtar's own reason.
    var failed: [String: String] = [:]
    /// Asked for by name and absent from the archive.
    var notFound: Set<String> = []
    /// Lines that could not be tied to any member. One of these means the
    /// verdict cannot be trusted for the batch as a whole.
    var unrecognized: [String] = []
    /// The archive itself could not be read: no member verdict means anything.
    var sourceFailure: String?

    var isTrustworthy: Bool { unrecognized.isEmpty && sourceFailure == nil }

    /// Lines bsdtar writes that are about the run, not a member.
    private static let benign: [String] = [
        "tar: Removing leading '/' from member names",
        "tar: Removing leading drive letter from member names",
        "tar: Error exit delayed from previous errors.",
    ]

    /// `members` is every entry this run may write. `packages` are the paths
    /// extracted whole: a line about anything inside one is about the package,
    /// which succeeds or fails as a unit.
    static func attribute(log: String, members: [ArchiveMemberSpelling],
                          packages: [String] = []) -> ArchiveToolVerdict {
        var verdict = ArchiveToolVerdict()
        // Every spelling that can appear in an `x` line, mapped to the path.
        var announced: [String: String] = [:]
        var escapedToPath: [String: String] = [:]
        for member in members {
            for spelling in [member.raw, member.path, strippedPrefix(member.raw)] where !spelling.isEmpty {
                announced[trimSlash(spelling)] = member.path
            }
            escapedToPath[member.escaped] = member.path
            escapedToPath[member.raw] = member.path
        }
        // Longest first, so a name containing ": " is not cut at a shorter key.
        let keys = announced.keys.sorted { $0.count > $1.count }
        let packageSet = Set(packages)

        func exactOwner(_ name: String) -> String? { announced[trimSlash(name)] }
        func packageOwner(_ name: String) -> String? { packageSet.first(where: name.isPath(atOrInside:)) }

        for rawLine in log.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if benign.contains(line) { continue }
            if line.hasPrefix("tar: Error opening archive") { verdict.sourceFailure = line; continue }
            if line.hasPrefix("tar: "), line.hasSuffix(": Not found in archive") {
                let name = String(line.dropFirst(5).dropLast(": Not found in archive".count))
                if let path = escapedToPath[name] ?? exactOwner(name) { verdict.notFound.insert(path) }
                else { verdict.unrecognized.append(line) }
                continue
            }
            // `tar: <member>: <reason>` — an error reported on its own line
            // rather than after the announcement. Placed only for a known name,
            // longest first; anything else about the run is unrecognised.
            if line.hasPrefix("tar: ") {
                let body = String(line.dropFirst(5))
                if let key = keys.first(where: { body.hasPrefix($0 + ": ") }) {
                    let path = announced[key]!
                    verdict.failed[path] = String(body.dropFirst(key.count + 2))
                    verdict.extracted.remove(path)
                } else {
                    verdict.unrecognized.append(line)
                }
                continue
            }
            guard line.hasPrefix("x ") else { verdict.unrecognized.append(line); continue }
            let rest = String(line.dropFirst(2))
            // 1. Exactly a known name: a clean announcement.
            if let path = exactOwner(rest) {
                if verdict.failed[path] == nil { verdict.extracted.insert(path) }
                continue
            }
            // 2. A known name followed by ": reason" — the longest name wins, so
            //    a name that itself contains ": " is not cut short.
            if let key = keys.first(where: { rest.hasPrefix($0 + ": ") || rest.hasPrefix($0 + "/: ") }) {
                let path = announced[key]!
                verdict.failed[path] = String(rest.dropFirst(key.count).drop { $0 == "/" || $0 == ":" || $0 == " " })
                verdict.extracted.remove(path)
                continue
            }
            // 3. Inside a package but not a name the caller supplied. Only a
            //    bare name is a success; anything after it is taken as a
            //    failure, because publishing a corrupt app is worse than not
            //    publishing a sound one. Callers pass every descendant's
            //    spelling so that this conservative path is rarely reached.
            if let package = packageOwner(rest) {
                if let separator = rest.range(of: ": ", range: rest.index(rest.startIndex, offsetBy: package.count)..<rest.endIndex) {
                    verdict.failed[package] = String(rest[separator.upperBound...])
                    verdict.extracted.remove(package)
                } else if verdict.failed[package] == nil {
                    verdict.extracted.insert(package)
                }
                continue
            }
            verdict.unrecognized.append(line)
        }
        // A package with a failed descendant is failed even if the package's
        // own directory record was announced cleanly.
        for (path, _) in verdict.failed { verdict.extracted.remove(path) }
        return verdict
    }

    private static func trimSlash(_ name: String) -> String {
        name.hasSuffix("/") ? String(name.dropLast()) : name
    }

    /// bsdtar removes a leading `/` and a drive letter before it reports.
    private static func strippedPrefix(_ raw: String) -> String {
        var text = raw
        if ArchiveMemberName.hasDrivePrefix(text) { text = String(text.dropFirst(2)) }
        while text.hasPrefix("/") { text.removeFirst() }
        return text
    }
}
