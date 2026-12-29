import Foundation

/// Application-owned storage: browsing read-only folders never creates sidecars
/// or xattrs in them. All state and disk writes share one serial queue, so a
/// delayed older snapshot cannot overwrite a newer navigation's settings.
final class DirectoryViewPropertiesStore {
    enum Policy: String, Codable { case perDirectory, unified }

    static let didChange = Notification.Name("Tursora.directoryViewPropertiesChanged")

    /// What `didChange` reports. `writeStatus` is `lastWriteError`, not a setting.
    enum Change { case defaults, policy, reset(key: String), writeStatus }

    static func change(in note: Notification) -> Change? { note.userInfo?["change"] as? Change }

    static let shared = DirectoryViewPropertiesStore(fileURL: AppStorageLocation.file(
        "DirectoryViewProperties.json", overriddenBy: "TURSORA_UI_TEST_VIEW_PROPERTIES_FILE"))

    let fileURL: URL
    private let queue = DispatchQueue(label: "com.tursora.directory-view-properties", qos: .utility)
    private var storedDefaults: DirectoryViewProperties
    private var storedPolicy: Policy = .perDirectory
    private var directories: [String: DirectoryViewProperties] = [:]
    private var dirty = false
    private var writeGeneration: UInt64 = 0
    private var writeError: Error?

    var defaultProperties: DirectoryViewProperties { queue.sync { storedDefaults } }
    var policy: Policy { queue.sync { storedPolicy } }
    var lastWriteError: Error? { queue.sync { writeError } }

    init(fileURL: URL, initialDefaults: DirectoryViewProperties = .init()) {
        self.fileURL = fileURL
        storedDefaults = initialDefaults.normalized
        // A read is never a mutation. In particular, retain unreadable, corrupt,
        // old and future-format files until an explicit effective user change.
        guard let data = try? Data(contentsOf: fileURL),
              let document = try? JSONDecoder().decode(Document.self, from: data),
              document.version == 1 else { return }
        storedDefaults = document.defaultProperties ?? storedDefaults
        storedPolicy = document.policy
        directories = document.directories
    }

    /// Callers must mark ZIP/search logical pages virtual. Never pass their
    /// backing extraction or indexing directory as an ordinary location.
    /// Symlinks share the resolved path's settings; Finder aliases share them
    /// only after navigation resolves their target. Renames/moves do not follow
    /// inode identity, and a replacement mount at the same path reuses records.
    static func directoryKey(for url: URL, isVirtual: Bool = false) -> String? {
        guard !isVirtual, url.isFileURL,
              url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
              url.path.hasPrefix("/"), !url.path.contains("\0") else { return nil }
        // Rebuild from the decoded path to strip query, fragment and directory
        // URL hints. Root stays '/', while other keys have no trailing slash.
        return URL(fileURLWithPath: url.path).standardizedFileURL
            .resolvingSymlinksInPath().itemPath
    }

    func properties(forKey key: String?) -> DirectoryViewProperties {
        queue.sync {
            guard storedPolicy == .perDirectory, let key else { return storedDefaults }
            return directories[key] ?? storedDefaults
        }
    }

    /// Ordinary directory edits intentionally do not notify other panes. The
    /// last edit wins for the next entry; already-open panes stay independent.
    func save(_ properties: DirectoryViewProperties, forKey key: String) {
        let notifyDefault: Bool = queue.sync {
            let value = properties.normalized
            if storedPolicy == .unified {
                guard value != storedDefaults else { return false }
                storedDefaults = value
                scheduleWrite()
                return true
            }
            guard directories[key] != value else { return false }
            directories[key] = value
            scheduleWrite()
            return false
        }
        if notifyDefault { notify(.defaults) }
    }

    func setDefault(_ properties: DirectoryViewProperties) {
        let changed = queue.sync {
            let value = properties.normalized
            guard value != storedDefaults else { return false }
            storedDefaults = value
            scheduleWrite()
            return true
        }
        if changed { notify(.defaults) }
    }

    func reset(key: String) {
        let changed = queue.sync {
            guard directories.removeValue(forKey: key) != nil else { return false }
            scheduleWrite()
            return true
        }
        if changed { notify(.reset(key: key)) }
    }

    func setPolicy(_ policy: Policy) {
        let changed = queue.sync {
            guard policy != storedPolicy else { return false }
            storedPolicy = policy
            scheduleWrite()
            return true
        }
        if changed { notify(.policy) }
    }

    /// Reports a stored record even while unified policy temporarily ignores it.
    func hasOverride(forKey key: String) -> Bool { queue.sync { directories[key] != nil } }

    /// A persistence barrier for application termination and restart tests.
    /// Failed writes keep dirty state, so a later flush can retry safely.
    func flush() throws {
        try queue.sync {
            writeGeneration &+= 1
            try writeIfNeeded()
        }
    }

    private func scheduleWrite() {
        dirty = true
        writeGeneration &+= 1
        let generation = writeGeneration
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            guard generation == writeGeneration else { return }
            try? writeIfNeeded()
        }
    }

    private func writeIfNeeded() throws {
        guard dirty else { return }
        do {
            let document = Document(defaultProperties: storedDefaults, policy: storedPolicy, directories: directories)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(document)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            dirty = false
            let recovered = writeError != nil
            writeError = nil
            if recovered { DispatchQueue.main.async { self.notify(.writeStatus) } }
        } catch {
            writeError = error
            DispatchQueue.main.async { self.notify(.writeStatus) }
            throw error
        }
    }

    private func notify(_ change: Change) {
        // Post outside the state queue; observers are free to query the store
        // or restore panes without recursive queue.sync or write-back loops.
        NotificationCenter.default.post(name: Self.didChange, object: self, userInfo: ["change": change])
    }
}

private struct Document: Codable {
    var version = 1
    var defaultProperties: DirectoryViewProperties?
    var policy = DirectoryViewPropertiesStore.Policy.perDirectory
    var directories: [String: DirectoryViewProperties] = [:]
}

extension Document {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(version: try values.decode(Int.self, forKey: .version))
        values.read(.defaultProperties, into: &defaultProperties)
        values.read(.policy, into: &policy)
        var records: [String: LossyDecoded<DirectoryViewProperties>] = [:]
        values.read(.directories, into: &records)
        directories = records.compactMapValues(\.value)
    }
}
