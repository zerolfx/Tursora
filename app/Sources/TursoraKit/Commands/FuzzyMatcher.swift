import Foundation

/// Fuzzy subsequence matching for the command palette.
///
/// Pure and deterministic: no AppKit, window or filesystem state, so the smoke
/// suite can rank strings directly before any panel exists. A candidate matches
/// when every query character appears in order; the score rewards a prefix hit,
/// a word-boundary hit and consecutive runs, and charges a flat penalty for
/// each break in the run plus a small penalty for how late the first hit is.
enum FuzzyMatcher {

    struct Match: Equatable {
        /// Higher is better. Scores are only comparable within one query.
        let score: Int
        /// Character offsets in the candidate that the query matched, ascending.
        let matchedOffsets: [Int]
    }

    // Weights are chosen so a prefix hit always outranks the same run found
    // later: the prefix bonus exceeds the boundary bonus by more than the
    // largest leading penalty, so "New Folder" beats "Show New" for "new".
    private static let baseScore = 1
    private static let prefixBonus = 16
    private static let boundaryBonus = 8
    private static let consecutiveBonus = 6
    private static let gapPenalty = 3
    private static let maximumLeadingPenalty = 6
    private static let separators: Set<Character> = [" ", "-", "_", "/", ".", ":", ",", "'", "(", ")", "…", "→"]

    /// `nil` when `candidate` does not contain `query` as a subsequence.
    /// Whitespace in the query is ignored, so "new f" and "newf" behave alike;
    /// an empty query matches everything with score 0.
    static func match(_ query: String, in candidate: String) -> Match? {
        let needle = query.lowercased().filter { !$0.isWhitespace }.map { String($0) }
        guard !needle.isEmpty else { return Match(score: 0, matchedOffsets: []) }
        let haystack = Array(candidate)
        guard needle.count <= haystack.count else { return nil }
        let lowered = haystack.map { String($0).lowercased() }

        let impossible = Int.min / 4
        var scores = [[Int]](repeating: [Int](repeating: impossible, count: haystack.count), count: needle.count)
        var parents = [[Int]](repeating: [Int](repeating: -1, count: haystack.count), count: needle.count)

        func bonus(at index: Int) -> Int {
            if index == 0 { return baseScore + prefixBonus }
            let previous = haystack[index - 1]
            let boundary = separators.contains(previous)
                || (haystack[index].isUppercase && !previous.isUppercase)
                || (haystack[index].isNumber && !previous.isNumber)
            return baseScore + (boundary ? boundaryBonus : 0)
        }

        for column in 0..<haystack.count where lowered[column] == needle[0] {
            scores[0][column] = bonus(at: column) - min(column, maximumLeadingPenalty)
        }
        for row in 1..<needle.count {
            // Running best of the previous row keeps the sweep linear: the gap
            // penalty is flat, so only the best earlier predecessor matters.
            var bestEarlier = impossible
            var bestEarlierColumn = -1
            for column in 1..<haystack.count {
                if scores[row - 1][column - 1] > bestEarlier {
                    bestEarlier = scores[row - 1][column - 1]
                    bestEarlierColumn = column - 1
                }
                guard lowered[column] == needle[row] else { continue }
                let consecutive = scores[row - 1][column - 1]
                var best = impossible
                var parent = -1
                if bestEarlier > impossible {
                    best = bestEarlier - gapPenalty
                    parent = bestEarlierColumn
                }
                if consecutive > impossible, consecutive + consecutiveBonus > best {
                    best = consecutive + consecutiveBonus
                    parent = column - 1
                }
                guard best > impossible else { continue }
                scores[row][column] = best + bonus(at: column)
                parents[row][column] = parent
            }
        }

        var bestColumn = -1
        var bestScore = impossible
        for column in 0..<haystack.count where scores[needle.count - 1][column] > bestScore {
            bestScore = scores[needle.count - 1][column]
            bestColumn = column
        }
        guard bestColumn >= 0, bestScore > impossible else { return nil }
        var offsets = [Int]()
        var row = needle.count - 1
        var column = bestColumn
        while row >= 0, column >= 0 {
            offsets.append(column)
            let parent = parents[row][column]
            row -= 1
            column = parent
        }
        return Match(score: bestScore, matchedOffsets: offsets.reversed())
    }
}
