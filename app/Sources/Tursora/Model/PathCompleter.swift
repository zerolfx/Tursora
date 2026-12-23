import Foundation

/// Path resolution and completion for the address bar's edit mode.
/// Blocking filesystem helpers plus prefix matching. Interactive callers use
/// PathCompletionService so resolution, listing and matching happen off the
/// main queue.
enum PathCompleter {

    /// Expand `~`, resolve relative input against `cwd`, and require an
    /// existing directory. Returns nil when the text does not name one.
    /// White space around the text is dropped only when no folder's name has it.
    static func resolveDirectory(_ text: String, cwd: URL, home: URL, workspace: ArchiveWorkspace = .shared) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed != text,
           let exact = directory(at: candidateURL(text, cwd: cwd, home: home), workspace: workspace) { return exact }
        return directory(at: candidateURL(trimmed, cwd: cwd, home: home), workspace: workspace)
    }

    private static func directory(at url: URL, workspace: ArchiveWorkspace) -> URL? {
        if AppPreferences.experimentalZIPBrowsingEnabled || workspace.session(for: url) != nil,
           let archive = workspace.archiveURL(containing: url) {
            if workspace.session(for: url) == nil {
                return archive.path == url.path ? archive : nil
            }
            // From the table of contents alone: this runs on every keystroke
            // and on every drag update over the tab bar, so it must never
            // extract anything.
            guard workspace.isNavigableFolder(url) else { return nil }
            return workspace.logicalURL(for: url)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return url
    }

    /// Address submission may name an unprepared ZIP child. The browser must
    /// prepare the archive and validate that candidate before navigating.
    static func resolveNavigationLocation(_ text: String, cwd: URL, home: URL, workspace: ArchiveWorkspace = .shared) -> URL? {
        if let directory = resolveDirectory(text, cwd: cwd, home: home, workspace: workspace) { return directory }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AppPreferences.experimentalZIPBrowsingEnabled, !trimmed.isEmpty else { return nil }
        let candidate = candidateURL(trimmed, cwd: cwd, home: home)
        guard workspace.session(for: candidate) == nil,
              workspace.archiveURL(containing: candidate) != nil else { return nil }
        return candidate
    }

    private static func candidateURL(_ text: String, cwd: URL, home: URL) -> URL {
        let expanded: String
        if text == "~" {
            expanded = home.path
        } else if text.hasPrefix("~/") {
            expanded = home.path + text.dropFirst(1)
        } else if text.hasPrefix("/") {
            expanded = text
        } else if let fileURL = URL(string: text), fileURL.isFileURL {
            expanded = fileURL.path
        } else {
            expanded = cwd.appendingPathComponent(text).path
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    /// Directory-name completions for the last path component of `text`.
    /// Returned strings replace that component and end in "/" so the next
    /// completion round starts inside the chosen folder.
    /// A caller on the main thread passes `includeLinks: false`. That costs one
    /// read of the folder's own names, and never a look at what a link leads
    /// to, which could wait on a volume that no longer answers.
    static func completions(for text: String, cwd: URL, home: URL, includeHidden: Bool = false,
                            includeLinks: Bool = true, workspace: ArchiveWorkspace = .shared) -> [String] {
        let (dirText, partial) = splitLastComponent(text)
        let entries = directoryEntries(for: DirectoryQuery(directoryText: dirText, cwd: cwd, home: home), workspace: workspace)
        return completions(in: includeLinks ? entries : entries.filter { $0.link == nil }, partial: partial, includeHidden: includeHidden)
    }

    /// The directory, rather than the prefix being typed, is the cache key.
    /// Resolving it is deliberately deferred to the worker as mounted volumes
    /// and symlink targets can block even before enumeration starts.
    struct DirectoryQuery: Hashable {
        let directoryText: String
        let cwd: URL
        let home: URL
    }

    struct DirectoryEntry {
        let name: String
        let isHidden: Bool
        /// Set for a symbolic link: whether it leads to a folder is not known
        /// from the listing, and is asked only once its name is wanted.
        var link: URL?
    }

    static func directoryEntries(for query: DirectoryQuery, workspace: ArchiveWorkspace = .shared) -> [DirectoryEntry] {
        let dir: URL
        if query.directoryText.isEmpty {
            dir = query.cwd
        } else {
            guard let resolved = resolveDirectory(query.directoryText, cwd: query.cwd, home: query.home, workspace: workspace) else { return [] }
            dir = resolved
        }
        if workspace.session(for: dir) != nil {
            let provider = ArchiveFileProvider(base: LocalFileProvider(), workspace: workspace)
            guard let items = try? provider.listDirectory(dir) else { return [] }
            return items.filter(\.isNavigable).map { DirectoryEntry(name: $0.name, isHidden: $0.isHidden) }
        }
        // Foundation refuses a symbolic link as the folder to enumerate. Only
        // the names are used, so the link's own path stays in the address.
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey],
            options: []) else { return [] }
        return entries.compactMap { url -> DirectoryEntry? in
            guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey]) else { return nil }
            let isLink = v.isSymbolicLink == true
            guard isLink || (v.isDirectory == true && v.isPackage != true) else { return nil }
            return DirectoryEntry(name: url.lastPathComponent, isHidden: v.isHidden == true, link: isLink ? url : nil)
        }
    }

    /// Whether opening a link browses a folder. Waits for the target's volume.
    fileprivate static func leadsToFolder(_ link: URL) -> Bool {
        // Not `resolvingSymlinksInPath`, which gives back "/tmp", itself a link.
        guard let path = realpath(link.path, nil) else { return false }
        defer { free(path) }
        let values = try? URL(fileURLWithPath: String(cString: path)).resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return values?.isDirectory == true && values?.isPackage != true
    }

    /// The folder typed in full comes first, so that Return opens it rather
    /// than a longer-named sibling: names are sorted without the "/", which
    /// collates after a space, "-", "_" and ".", and a hidden folder is offered
    /// once its whole name is there.
    ///
    /// Only links whose names match are followed, because following one can wait
    /// on a volume that no longer answers. `isFolder` gives nil for such a link.
    /// It is then offered only when typed in full: opening it is what was asked,
    /// and a longer-named sibling is not.
    static func completions(in entries: [DirectoryEntry], partial: String, includeHidden: Bool = false,
                            isFolder: (URL) -> Bool? = LinkTargets.shared.leadsToFolder) -> [String] {
        let wantHidden = includeHidden || partial.hasPrefix(".")
        let prefix = partial.lowercased()
        return entries.filter {
            let name = $0.name.lowercased()
            return (wantHidden || !$0.isHidden || name == prefix)
                && (prefix.isEmpty || name.hasPrefix(prefix))
                && ($0.link.map { isFolder($0) ?? (name == prefix) } ?? true)
        }.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { $0 + "/" }
    }

    /// "~/Work/Do" → ("~/Work/", "Do");  "Do" → ("", "Do");  "/" → ("/", "")
    static func splitLastComponent(_ text: String) -> (dir: String, partial: String) {
        guard let slash = text.lastIndex(of: "/") else { return ("", text) }
        return (String(text[...slash]), String(text[text.index(after: slash)...]))
    }
}

/// What links lead to, asked without letting one volume that no longer answers
/// hold up everything else: completion has two workers per pane, and Return
/// waits for them. A link that does not answer in time is not asked again until
/// it has, so it costs the wait once, and keeps one thread rather than one per
/// keystroke.
final class LinkTargets {
    static let shared = LinkTargets()

    private let patience: TimeInterval
    private let limit: Int
    private let probe: (URL) -> Bool
    private let queue = DispatchQueue(label: "com.tursora.link-targets", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var unanswered: Set<String> = []

    /// `limit` bounds the threads that dead links can hold. Beyond it no link
    /// is asked about until one of them has answered.
    init(patience: TimeInterval = 0.3, limit: Int = 8, probe: @escaping (URL) -> Bool = PathCompleter.leadsToFolder) {
        self.patience = patience
        self.limit = limit
        self.probe = probe
    }

    /// nil when the link's volume has not answered. Blocks for `patience` at
    /// most; not for the main thread all the same.
    func leadsToFolder(_ link: URL) -> Bool? {
        let path = link.path
        guard lock.withLock({ unanswered.count < limit && !unanswered.contains(path) }) else { return nil }
        final class Answer { var value: Bool?, isLate = false }
        let answer = Answer(), done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            let value = probe(link)
            lock.withLock {
                answer.value = value
                if answer.isLate { unanswered.remove(path) }
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + patience)
        return lock.withLock {
            // Only now: another lookup may be asking about the same link, and
            // must not take a quick answer that is on its way for none.
            if answer.value == nil { answer.isLate = true; unanswered.insert(path) }
            return answer.value
        }
    }
}
