import AppKit

/// Backs the sidebar. Mirrors Finder's sectioning (Favourites / Locations)
/// while keeping Dolphin's idea that places are user-editable and reorderable.
final class PlacesModel {

    struct Place {
        let name: String
        let url: URL
        let symbolName: String
        /// The entry of the saved order that shows this place; nil in Locations.
        var favouriteRef: String?
        /// A file or package (such as an app) kept in Favourites: clicking it
        /// opens it with its application instead of browsing into it.
        var opensAsFile = false

        /// Every favourite can be reordered and removed, like Finder's sidebar;
        /// Locations (volumes) cannot.
        var isRemovable: Bool { favouriteRef != nil }
    }

    struct Section {
        let title: String
        var places: [Place]
    }

    private(set) var sections: [Section] = []
    static let didChange = Notification.Name("PlacesModel.didChange")
    private func notify() { NotificationCenter.default.post(name: Self.didChange, object: self) }

    private var volumeChanges: [NotificationToken] = []

    init() {
        rebuild()
        volumeChanges = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                         NSWorkspace.didRenameVolumeNotification].map { name in
            NSWorkspace.shared.notificationCenter.observe(name) { [weak self] _ in
                self?.rebuild()
                self?.notify()
            }
        }
    }

    func rebuild() {
        sections = [
            Section(title: "Favourites", places: favourites()),
            Section(title: "Locations", places: locations()),
        ]
    }

    // MARK: - Favourites

    /// One ordered list covering built-ins ("builtin:desktop") and user
    /// folders ("path:/Users/…"), persisted whole so any item can move. An
    /// entry that leads nowhere at present is not shown but keeps its position.
    private let orderKey = "favouritesOrder"
    private static let builtInPrefix = "builtin:", pathPrefix = "path:"

    private struct BuiltIn {
        let key: String
        let symbol: String
        let url: URL?
    }

    private static func builtIns() -> [BuiltIn] {
        let fm = FileManager.default
        var out = [BuiltIn(key: "home", symbol: "house", url: fm.homeDirectoryForCurrentUser)]
        let standard: [(String, FileManager.SearchPathDirectory, String)] = [
            ("desktop", .desktopDirectory, "menubar.dock.rectangle"),
            ("documents", .documentDirectory, "doc"),
            ("downloads", .downloadsDirectory, "arrow.down.circle"),
            ("movies", .moviesDirectory, "film"),
            ("music", .musicDirectory, "music.note"),
            ("pictures", .picturesDirectory, "photo"),
            ("applications", .applicationDirectory, "square.grid.3x3"),
        ]
        for (key, dir, symbol) in standard {
            let url = fm.urls(for: dir, in: .userDomainMask).first
            out.append(BuiltIn(key: key, symbol: symbol, url: url.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }))
        }
        return out
    }

    private func storedOrder() -> [String] {
        if let order = AppDefaults.shared.stringArray(forKey: orderKey) { return order }
        return Self.builtIns().map { Self.builtInPrefix + $0.key }   // first run
    }

    private func saveOrder(_ order: [String]) {
        AppDefaults.shared.set(order, forKey: orderKey)
        rebuild(); notify()
    }

    private var favouriteRefs: [String] { sections[0].places.compactMap(\.favouriteRef) }

    private func favourites() -> [Place] {
        let builtIns = Self.builtIns()
        return storedOrder().compactMap { ref in
            var place: Place?
            if ref.hasPrefix(Self.builtInPrefix) {
                let key = String(ref.dropFirst(Self.builtInPrefix.count))
                guard let builtIn = builtIns.first(where: { $0.key == key }), let url = builtIn.url else { return nil }
                place = Place(name: key == "home" ? NSUserName() : url.lastPathComponent, url: url, symbolName: builtIn.symbol)
            } else if ref.hasPrefix(Self.pathPrefix) {
                place = Self.userFavourite(at: URL(fileURLWithPath: String(ref.dropFirst(Self.pathPrefix.count))))
            }
            place?.favouriteRef = ref
            return place
        }
    }

    /// Position among the shown favourites (== the sidebar row order), or nil.
    func favouriteIndex(of url: URL) -> Int? {
        sections.first?.places.firstIndex { $0.url.isSameItem(as: url) }
    }

    func isFavourite(_ url: URL) -> Bool { favouriteIndex(of: url) != nil }

    /// A user favourite for a path, or nil when nothing is there. A folder
    /// browses; a file or a package (an app, a bundle) opens as a file, shows
    /// a document or app symbol, and an app is named without ".app".
    static func userFavourite(at url: URL) -> Place? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        let isPackage = isDirectory.boolValue && NSWorkspace.shared.isFilePackage(atPath: url.path)
        guard !isDirectory.boolValue || isPackage else {
            return Place(name: url.lastPathComponent, url: url, symbolName: "folder")
        }
        let isApp = url.pathExtension.lowercased() == "app"
        return Place(name: isApp ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent,
                     url: url, symbolName: isApp ? "app" : "doc", opensAsFile: true)
    }

    /// Insert a folder, file or app at a favourites position (nil = append).
    func addFavourite(_ url: URL, at index: Int? = nil) {
        guard !isFavourite(url) else { return }
        var order = storedOrder()
        let refs = favouriteRefs
        let next = index.flatMap { refs.indices.contains($0) ? order.firstIndex(of: refs[$0]) : nil }
        order.insert(Self.pathPrefix + url.itemPath, at: next ?? order.count)
        saveOrder(order)
    }

    func removeFavourite(_ url: URL) {
        guard let ref = favouriteIndex(of: url).flatMap({ sections[0].places[$0].favouriteRef }) else { return }
        saveOrder(storedOrder().filter { $0 != ref })
    }

    /// Move within the shown favourites; indices are sidebar positions, the
    /// destination as seen once the place is out of its old one.
    func moveFavourite(from source: Int, to destination: Int) {
        var shown = favouriteRefs
        guard shown.indices.contains(source) else { return }
        let ref = shown.remove(at: source)
        var order = storedOrder().filter { $0 != ref }
        // Before the place shown there, or right after the last one: entries
        // that are not shown can follow it in the saved order.
        let next = destination < shown.count ? order.firstIndex(of: shown[destination])
            : shown.last.flatMap(order.firstIndex(of:)).map { $0 + 1 }
        order.insert(ref, at: next ?? order.count)
        saveOrder(order)
    }

    /// Back to the default built-in set and order.
    func resetFavourites() {
        AppDefaults.shared.removeObject(forKey: orderKey)
        rebuild(); notify()
    }

    // MARK: - Locations

    private func locations() -> [Place] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsRemovableKey,
                                      .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsLocalKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]) ?? []
        var places: [Place] = urls.compactMap { url in
            let v = try? url.resourceValues(forKeys: Set(keys))
            let name = v?.volumeName ?? url.lastPathComponent
            let removable = (v?.volumeIsRemovable ?? false) || (v?.volumeIsEjectable ?? false)
            let internalVolume = v?.volumeIsInternal ?? true
            let symbol = Self.volumeSymbol(isLocal: v?.volumeIsLocal ?? true,
                                           isInternal: internalVolume, isRemovable: removable)
            return Place(name: name, url: url, symbolName: symbol)
        }
        // Finder keeps the Trash at the bottom of the sidebar and never lets
        // it be removed or reordered, so it closes the Locations section.
        places.append(Place(name: TrashLocation.placeName, url: TrashLocation.userTrashPath(),
                            symbolName: TrashLocation.symbolName))
        return places
    }

    func isEjectable(_ url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIsEjectableKey, .volumeIsRemovableKey,
                                       .volumeIsLocalKey, .isVolumeKey]
        guard let v = try? url.resourceValues(forKeys: keys) else { return false }
        return Self.canEjectVolume(isVolume: v.isVolume ?? false, isLocal: v.volumeIsLocal ?? true,
                                   isRemovable: v.volumeIsRemovable ?? false,
                                   isEjectable: v.volumeIsEjectable ?? false)
    }

    /// A remote share can be unmounted without being a removable device.
    /// Only volume roots qualify, never an ordinary favourite within a disk.
    static func canEjectVolume(isVolume: Bool, isLocal: Bool, isRemovable: Bool, isEjectable: Bool) -> Bool {
        isVolume && (!isLocal || isRemovable || isEjectable)
    }

    static func volumeSymbol(isLocal: Bool, isInternal: Bool, isRemovable: Bool) -> String {
        if !isLocal { return "network" }
        return isRemovable ? "externaldrive"
            : isInternal ? "internaldrive" : "externaldrive.connected.to.line.below"
    }
}
