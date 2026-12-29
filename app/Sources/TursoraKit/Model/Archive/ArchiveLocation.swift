import Foundation

/// What a location is to the ZIPs that can be browsed. `ArchiveWorkspace.locate`
/// decides it.
enum ArchiveLocation {
    case outside
    /// A ZIP nobody has opened, or a location below one.
    case unmounted(archive: URL)
    case mounted(Mounted)

    /// A mounted ZIP, or something in it.
    struct Mounted {
        let archive: URL
        let session: ArchiveBrowsingSession
        /// The lexical path inside this snapshot, before following member links.
        let physical: URL

        /// The location under the ZIP's own path. Nil for what the session
        /// keeps beside the archive's tree.
        var logicalURL: URL? {
            guard ArchiveBrowsingSession.containsPath(root: session.rootURL, candidate: physical) else { return nil }
            // Logical archive folders do not exist on disk. Drop the directory hint
            // so Up, aliases and typed paths share history and selection identity.
            return URL(fileURLWithPath: remap(physical, from: session.rootURL, to: archive).path, isDirectory: false)
        }

        /// The entry it stands for, every link along it followed; empty for the
        /// ZIP itself. Nil when it leads nowhere.
        var entryPath: String? { (try? session.validatedURL(physical)).flatMap(session.resolvedArchivePath(of:)) }

        /// Whether it is a folder that can be entered, from the table of
        /// contents alone. It never extracts, so the address bar and the tab bar
        /// can ask on every keystroke and every drag update.
        var isNavigableFolder: Bool {
            guard let path = entryPath else { return false }
            guard let node = session.tree.node(at: path) else { return path.isEmpty }
            return node.isDirectory && !node.isPackage && node.isExtractable
        }

        /// Where its bytes are when all of them are on disk already, and nil
        /// otherwise. Never extracts.
        var publishedURL: URL? {
            guard let path = entryPath, session.isPublished(path) else { return nil }
            return physical.standardizedFileURL
        }
    }

    var isMounted: Bool { mounted != nil }
    var mounted: Mounted? {
        if case .mounted(let mounted) = self { return mounted }
        return nil
    }
    var archiveURL: URL? {
        switch self {
        case .outside: return nil
        case .unmounted(let archive): return archive
        case .mounted(let mounted): return mounted.archive
        }
    }

    /// The ZIP file a location is or lies below, by name. A directory called
    /// something.zip remains an ordinary directory.
    static func archiveFile(above location: URL) -> URL? {
        guard location.isFileURL else { return nil }
        var candidate = location.standardizedFileURL
        while candidate.path != "/" {
            if candidate.pathExtension.lowercased() == "zip" {
                var directory: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &directory), !directory.boolValue {
                    // Walking up a URL marks each parent as a directory. ZIP
                    // roots are files: discard that trailing-slash hint before
                    // returning their identity or using them as registry keys.
                    return URL(fileURLWithPath: candidate.path, isDirectory: false)
                }
            }
            candidate.deleteLastPathComponent()
        }
        return nil
    }
}

extension ArchiveLocation.Mounted {
    /// Which of these sessions a location belongs to, by its logical path, by
    /// its place in a session's storage, or by an alias of either.
    init?(_ location: URL, in sessions: [URL: ArchiveBrowsingSession]) {
        guard location.isFileURL, !sessions.isEmpty else { return nil }
        // The longest path first, so a ZIP inside another one owns its entries.
        let retained = sessions.sorted { $0.key.pathComponents.count > $1.key.pathComponents.count }
        let location = location.standardizedFileURL
        // Lexical ownership wins over a member link's eventual target. A link
        // from snapshot A into snapshot B must still pass A's containment check.
        for (archive, session) in retained {
            if ArchiveBrowsingSession.containsPath(root: archive, candidate: location) {
                self.init(archive: archive, session: session, physical: remap(location, from: archive, to: session.rootURL))
                return
            }
            if ArchiveBrowsingSession.containsPath(root: session.rootURL, candidate: location) {
                self.init(archive: archive, session: session, physical: location)
                return
            }
            if ArchiveBrowsingSession.containsPath(root: session.storageURL, candidate: location) {
                self.init(archive: archive, session: session,
                          physical: remap(location, from: session.storageURL, to: session.storageURL.resolvingSymlinksInPath()))
                return
            }
        }
        // Resolve ancestors from the outside inward. Resolving only the final
        // URL loses ownership when alias/escape points outside the snapshot.
        // Once an ancestor enters private storage, preserve all remaining path
        // components and let validatedURL reject any subsequent escaping link.
        let archiveParents = retained.map { archive, session in
            (archive: archive, session: session,
             parent: archive.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL)
        }
        var ancestor = URL(fileURLWithPath: "/", isDirectory: true)
        for component in location.pathComponents.dropFirst() {
            ancestor.appendPathComponent(component)
            let resolved = ancestor.resolvingSymlinksInPath().standardizedFileURL
            for (archive, session) in retained {
                let storage = session.storageURL.resolvingSymlinksInPath().standardizedFileURL
                if ArchiveBrowsingSession.containsPath(root: session.rootURL, candidate: resolved)
                    || ArchiveBrowsingSession.containsPath(root: storage, candidate: resolved) {
                    self.init(archive: archive, session: session, physical: remap(location, from: ancestor, to: resolved))
                    return
                }
            }
            // An existing ZIP can standardize /private/tmp to /tmp while its
            // virtual child cannot. Match aliases of its containing directory,
            // then keep the ZIP name and member components lexical. Resolving
            // the ZIP itself would wrongly claim ordinary symlinks to the file.
            let suffix = location.pathComponents.dropFirst(ancestor.pathComponents.count)
            for (archive, session, parent) in archiveParents where resolved.path == parent.path
                && suffix.first == archive.lastPathComponent {
                self.init(archive: archive, session: session,
                          physical: suffix.dropFirst().reduce(session.rootURL) { $0.appendingPathComponent($1) }.standardizedFileURL)
                return
            }
        }
        return nil
    }
}

private func remap(_ url: URL, from root: URL, to destination: URL) -> URL {
    // The matched ancestor and candidate use the same lexical spelling.
    // Standardizing them independently is unsafe: Foundation can shorten
    // /private/var for an existing ancestor but not for a dangling member,
    // changing the prefix component count and leaking its temporary path.
    url.pathComponents.dropFirst(root.pathComponents.count)
        .reduce(destination) { $0.appendingPathComponent($1) }.standardizedFileURL
}
