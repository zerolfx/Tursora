import Foundation

struct SavedSearch: Codable, Equatable {
    let id: UUID
    var name: String
    var request: SearchRequest
}

/// The shared defaults are read on access so independent panes never keep a
/// stale list of saved conditions. Deleting a condition does no filesystem I/O.
final class SavedSearchStore {
    static let shared = SavedSearchStore()
    static let didChange = Notification.Name("tursoraSavedSearchesChanged")
    private let defaults: UserDefaults
    private let key = "savedSearches.v1"

    init(defaults: UserDefaults = AppDefaults.shared) { self.defaults = defaults }

    var items: [SavedSearch] {
        guard let data = defaults.data(forKey: key),
              let items = try? JSONDecoder().decode([SavedSearch].self, from: data) else { return [] }
        return items
    }

    @discardableResult
    func save(name: String, request: SearchRequest) -> SavedSearch {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = SavedSearch(id: UUID(), name: title.isEmpty ? "Saved Search" : title, request: request)
        write(items + [saved])
        return saved
    }

    func delete(id: UUID) { write(items.filter { $0.id != id }) }

    private func write(_ items: [SavedSearch]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
