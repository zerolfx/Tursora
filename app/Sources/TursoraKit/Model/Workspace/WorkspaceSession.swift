import Foundation

/// Durable navigation and view position. Running tasks, undo and navigation
/// history remain confined to the live workspace.
///
/// Decoding drops only what is damaged; `sanitized()` holds the rules every
/// value obeys, whether it was read, captured or is about to be written.
struct WorkspaceSessionState: Codable, Equatable {
    static let currentVersion = 1
    static let maximumWindows = 16
    static let maximumTabsPerWindow = 32

    var version = Self.currentVersion
    var windows: [WorkspaceWindowState] = []
    var activeWindowIndex = 0

    func sanitized() -> Self {
        var result = self
        (result.windows, result.activeWindowIndex) = surviving(
            windows.map { $0.sanitized() }, selected: activeWindowIndex, limit: Self.maximumWindows)
        return result
    }
}

extension WorkspaceSessionState {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(version: try values.decode(Int.self, forKey: .version))
        (windows, activeWindowIndex) = try values.entries(.windows, selected: .activeWindowIndex)
        self = sanitized()
        guard try !windows.isEmpty || values.nestedUnkeyedContainer(forKey: .windows).isAtEnd else {
            throw DecodingError.dataCorruptedError(forKey: .windows, in: values,
                                                  debugDescription: "No valid workspace windows remain.")
        }
    }
}

extension AdjustableSize {
    static let sidebarWidth = Self(range: 160...320, standard: 190)
    static let previewWidth = Self(range: 220...720, standard: 360)
    /// The part of the sidebar's height that the folder tree takes.
    static let foldersFraction = Self(range: 0.2...0.8, standard: 0.45)
    /// The part of a split tab's width that its left pane takes.
    static let splitFraction = Self(range: 0.01...0.99, standard: 0.5)
}

struct WorkspaceWindowFrame: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var sanitized: Self? {
        guard [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0,
              abs(x) <= 1_000_000, abs(y) <= 1_000_000 else { return nil }
        // Screen placement and the app's actual minimum size are applied by
        // the window controller, after the current displays are known.
        return Self(x: x, y: y, width: min(width, 16_384), height: min(height, 16_384))
    }
}

struct WorkspaceWindowState: Codable, Equatable {
    var tabs: [WorkspaceTabState]
    var selectedTabIndex = 0
    var frame: WorkspaceWindowFrame?
    var sidebarWidth = AdjustableSize.sidebarWidth.standard
    var sidebarCollapsed = false
    var isMiniaturized = false
    var foldersVisible = false
    var foldersFraction = AdjustableSize.foldersFraction.standard
    var foldersShowHidden = false
    var foldersLimitToHome = true
    var previewVisible = false
    var previewWidth = AdjustableSize.previewWidth.standard

    func sanitized() -> Self? {
        var result = self
        (result.tabs, result.selectedTabIndex) = surviving(
            tabs.map { $0.sanitized() }, selected: selectedTabIndex, limit: WorkspaceSessionState.maximumTabsPerWindow)
        guard !result.tabs.isEmpty else { return nil }
        result.frame = frame?.sanitized
        result.sidebarWidth = AdjustableSize.sidebarWidth.clamped(sidebarWidth)
        result.foldersFraction = AdjustableSize.foldersFraction.clamped(foldersFraction)
        result.previewWidth = AdjustableSize.previewWidth.clamped(previewWidth)
        return result
    }
}

extension WorkspaceWindowState {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tabs: [])
        (tabs, selectedTabIndex) = try values.entries(.tabs, selected: .selectedTabIndex)
        values.read(.frame, into: &frame)
        values.read(.sidebarWidth, into: &sidebarWidth)
        values.read(.sidebarCollapsed, into: &sidebarCollapsed)
        values.read(.isMiniaturized, into: &isMiniaturized)
        values.read(.foldersVisible, into: &foldersVisible)
        values.read(.foldersFraction, into: &foldersFraction)
        values.read(.foldersShowHidden, into: &foldersShowHidden)
        values.read(.foldersLimitToHome, into: &foldersLimitToHome)
        values.read(.previewVisible, into: &previewVisible)
        values.read(.previewWidth, into: &previewWidth)
    }
}

struct WorkspaceTabState: Codable, Equatable {
    var panes: [WorkspacePaneState]
    var activePaneIndex = 0
    var customTitle: String?
    var splitFraction = AdjustableSize.splitFraction.standard

    func sanitized() -> Self? {
        var result = self
        (result.panes, result.activePaneIndex) = surviving(panes.map { $0.sanitized() }, selected: activePaneIndex, limit: 2)
        guard !result.panes.isEmpty else { return nil }
        let title = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).prefix(512) ?? ""
        result.customTitle = title.isEmpty ? nil : String(title)
        result.splitFraction = AdjustableSize.splitFraction.clamped(splitFraction)
        return result
    }
}

extension WorkspaceTabState {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(panes: [])
        (panes, activePaneIndex) = try values.entries(.panes, selected: .activePaneIndex)
        values.read(.customTitle, into: &customTitle)
        values.read(.splitFraction, into: &splitFraction)
    }
}

struct WorkspacePaneState: Codable, Equatable {
    var url: URL
    var search: SearchRequest?
    var viewState: WorkspacePaneViewState?

    func sanitized() -> Self? {
        guard let url = Self.localURL(url) else { return nil }
        return Self(url: url, search: search.flatMap(Self.sanitized), viewState: viewState?.sanitized())
    }

    private static func sanitized(_ search: SearchRequest) -> SearchRequest? {
        var search = search
        guard let root = localURL(search.rootURL), search.name.count <= 8_192, search.content.count <= 8_192,
              [search.modifiedAfter, search.modifiedBefore].allSatisfy({ $0?.timeIntervalSinceReferenceDate.isFinite != false })
        else { return nil }
        search.rootURL = root
        return search.validationError == nil ? search : nil
    }

    /// Validate syntax only: an absent volume, an inaccessible folder and a
    /// logical ZIP member must survive until asynchronous navigation handles it.
    /// Rebuilding a URL strips decorations but never resolves symlinks.
    static func localURL(_ url: URL) -> URL? {
        guard url.baseURL == nil, url.isFileURL,
              url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
              url.user == nil, url.password == nil, url.port == nil,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath.removingPercentEncoding,
              isAbsolutePath(path) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath).standardizedFileURL
    }

    fileprivate static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("\0") && path.utf8.count <= 32_768
    }
}

extension WorkspacePaneState {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(url: try values.decode(URL.self, forKey: .url))
        values.read(.search, into: &search)
        values.read(.viewState, into: &viewState)
    }
}

/// URLs are logical locations, including ZIP members, never extraction paths.
/// Optional in version 1 so older sessions continue to open unchanged.
struct WorkspacePaneViewState: Codable, Equatable {
    var mode: ViewMode
    var selectedURLs: [URL] = []
    var scrollOffset = 0.0
    var columnScrollOffsets: [String: Double] = [:]
    var listHorizontalScrollOffset: Double?

    func sanitized() -> Self {
        func offset(_ value: Double) -> Double { value.clamped(to: 0...10_000_000, or: 0) }
        var seen = Set<String>()
        var result = self
        result.selectedURLs = selectedURLs.prefix(1_000).compactMap(WorkspacePaneState.localURL)
            .filter { seen.insert($0.path).inserted }
        result.scrollOffset = offset(scrollOffset)
        let columns = columnScrollOffsets.sorted { $0.key < $1.key }.prefix(64)
            .filter { WorkspacePaneState.isAbsolutePath($0.key) && $0.value.isFinite }
        result.columnScrollOffsets = Dictionary(uniqueKeysWithValues: columns.map { ($0.key, offset($0.value)) })
        result.listHorizontalScrollOffset = listHorizontalScrollOffset.map(offset)
        return result
    }
}

private extension KeyedDecodingContainer {
    /// The entries at `key` that decode, and where the one chosen by the index at `selected` is among them.
    func entries<Entry: Decodable>(_ key: Key, selected: Key) throws -> (values: [Entry], selected: Int) {
        var index = 0
        read(selected, into: &index)
        return surviving(try decode([LossyDecoded<Entry>].self, forKey: key).map(\.value), selected: index)
    }
}

/// Keep the original selection when earlier siblings are malformed. If its
/// own entry is missing, prefer the next surviving sibling, then the last one.
private func surviving<Entry>(_ entries: [Entry?], selected: Int, limit: Int = .max) -> (values: [Entry], selected: Int) {
    let kept = entries.enumerated().compactMap { index, entry in entry.map { (index: index, value: $0) } }.prefix(limit)
    return (kept.map(\.value), kept.firstIndex { $0.index >= selected } ?? max(0, kept.count - 1))
}
