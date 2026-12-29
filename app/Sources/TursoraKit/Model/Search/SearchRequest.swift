import Foundation
import UniformTypeIdentifiers

enum SearchScope: String, Codable, CaseIterable {
    case currentFolder, home
}

enum SearchKind: String, Codable, CaseIterable {
    case any, folder, document, image, audio, video, pdf

    var title: String {
        switch self {
        case .any: return "Any Type"
        case .folder: return "Folders"
        case .document: return "Documents"
        case .image: return "Images"
        case .audio: return "Audio"
        case .video: return "Video"
        case .pdf: return "PDF"
        }
    }

    var contentTypes: [UTType] {
        switch self {
        case .any: return []
        case .folder: return [.folder]
        case .document: return [.text, .pdf, .compositeContent, .spreadsheet, .presentation]
        case .image: return [.image]
        case .audio: return [.audio]
        case .video: return [.movie]
        case .pdf: return [.pdf]
        }
    }

    func matches(_ item: FileItem) -> Bool {
        if self == .any { return true }
        if self == .folder { return item.isNavigable }
        guard !item.isNavigable, let type = item.contentType else { return false }
        return contentTypes.contains { type.conforms(to: $0) }
    }
}

/// Where a content search looks. Spotlight is fast but only sees what it has
/// indexed, and it cannot tell "this folder is not indexed" from "nothing
/// matched" — both come back as zero results. Scanning reads the files itself,
/// so it works on an external drive, a network volume or a folder excluded from
/// indexing, at the cost of doing the reading. Dolphin exposes the same choice
/// as "Search using: File Indexing / Simple search" (D85).
enum ContentSource: String, Codable, CaseIterable {
    case index, disk

    var title: String {
        switch self {
        case .index: return "Spotlight Index"
        case .disk: return "Scan Files"
        }
    }
}

/// The Modified condition as the panel offers it. The ranges count whole days
/// of the user's calendar, today included.
enum SearchDateChoice: CaseIterable {
    case any, today, lastSevenDays, lastThirtyDays, custom

    var title: String {
        switch self {
        case .any: return "Modified Anytime"
        case .today: return "Modified Today"
        case .lastSevenDays: return "Last 7 Days"
        case .lastThirtyDays: return "Last 30 Days"
        case .custom: return "Custom Dates…"
        }
    }

    /// Custom has none of its own: the user sets its dates.
    func bounds(now: Date = Date(), calendar: Calendar = .current) -> (after: Date?, before: Date?) {
        let days: Int
        switch self {
        case .any, .custom: return (nil, nil)
        case .today: days = 0
        case .lastSevenDays: days = -6
        case .lastThirtyDays: days = -29
        }
        let today = calendar.startOfDay(for: now)
        return (calendar.date(byAdding: .day, value: days, to: today), calendar.date(byAdding: .day, value: 1, to: today))
    }
}

/// Conditions, never results, are persisted. A saved Home search follows the
/// current user's home; a saved folder search keeps its original absolute URL.
struct SearchRequest: Codable, Equatable {
    var rootURL: URL
    var scope: SearchScope = .currentFolder
    var name: String = ""
    var content: String = ""
    /// Only consulted when `content` is non-empty.
    var contentSource: ContentSource = .index
    var kind: SearchKind = .any
    /// Inclusive lower bound and exclusive upper bound.
    var modifiedAfter: Date?
    var modifiedBefore: Date?

    var effectiveRootURL: URL {
        (scope == .home ? FileManager.default.homeDirectoryForCurrentUser : rootURL).standardizedFileURL
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedContent: String { content.trimmingCharacters(in: .whitespacesAndNewlines) }
    var usesSpotlight: Bool { !trimmedContent.isEmpty && contentSource == .index }
    /// A content search that reads the files rather than asking the index.
    var scansContent: Bool { !trimmedContent.isEmpty && contentSource == .disk }

    /// Without a condition a search would list everything in its folder.
    var isEmpty: Bool {
        trimmedName.isEmpty && trimmedContent.isEmpty && kind == .any && modifiedAfter == nil && modifiedBefore == nil
    }

    var validationError: String? {
        guard rootURL.isFileURL else { return "Choose a local or mounted folder to search." }
        if let modifiedAfter, let modifiedBefore, modifiedAfter >= modifiedBefore {
            return "The Before date must be later than the Since date."
        }
        return nil
    }

    /// Every condition but the content, which only a backend can check.
    func matchesMetadata(_ item: FileItem) -> Bool {
        guard ContentScanner.contains(item.name, trimmedName), kind.matches(item) else { return false }
        if let modifiedAfter {
            guard let date = item.modificationDate, date >= modifiedAfter else { return false }
        }
        if let modifiedBefore {
            guard let date = item.modificationDate, date < modifiedBefore else { return false }
        }
        return true
    }

    /// Bind user strings as predicate values; no text is interpreted as query
    /// syntax. Disk metadata is checked again after Spotlight returns a URL.
    var metadataPredicate: NSPredicate {
        var conditions: [NSPredicate] = []
        if !trimmedName.isEmpty {
            conditions.append(NSPredicate(format: "%K CONTAINS[cd] %@", "kMDItemFSName", trimmedName))
        }
        if !trimmedContent.isEmpty {
            conditions.append(NSPredicate(format: "%K CONTAINS[cd] %@", "kMDItemTextContent", trimmedContent))
        }
        if kind != .any {
            let types = kind.contentTypes.map {
                NSPredicate(format: "%K == %@", "kMDItemContentTypeTree", $0.identifier)
            }
            // Spotlight rejects a compound predicate with only one child,
            // even though Foundation's ordinary evaluator accepts it.
            if types.count == 1 { conditions.append(types[0]) }
            else if !types.isEmpty { conditions.append(NSCompoundPredicate(orPredicateWithSubpredicates: types)) }
        }
        if let modifiedAfter {
            conditions.append(NSPredicate(format: "%K >= %@", "kMDItemFSContentChangeDate", modifiedAfter as NSDate))
        }
        if let modifiedBefore {
            conditions.append(NSPredicate(format: "%K < %@", "kMDItemFSContentChangeDate", modifiedBefore as NSDate))
        }
        // NSMetadataQuery also rejects TRUEPREDICATE. Use a supported match-all
        // filename comparison when constructing an unrestricted native query.
        if conditions.isEmpty { return NSPredicate(format: "%K LIKE %@", "kMDItemFSName", "*") }
        if conditions.count == 1 { return conditions[0] }
        return NSCompoundPredicate(andPredicateWithSubpredicates: conditions)
    }
}

extension SearchRequest {
    /// Every key but the folder falls back on its own. A synthesized decoder
    /// throws for one that is absent, and `SavedSearchStore` decodes the whole
    /// array at once, so a new field would empty the saved searches a user has.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(rootURL: try values.decode(URL.self, forKey: .rootURL))
        values.read(.scope, into: &scope)
        values.read(.name, into: &name)
        values.read(.content, into: &content)
        values.read(.contentSource, into: &contentSource)
        values.read(.kind, into: &kind)
        values.read(.modifiedAfter, into: &modifiedAfter)
        values.read(.modifiedBefore, into: &modifiedBefore)
    }
}
