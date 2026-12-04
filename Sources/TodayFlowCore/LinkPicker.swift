import Foundation

/// Which tasks the "Add link" picker shows. "Closed" is done or cancelled.
public enum LinkPickerStatusFilter: String, CaseIterable, Sendable, Hashable, Identifiable {
    case open
    case done
    case all

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .open: return "Open"
        case .done: return "Closed"
        case .all: return "All"
        }
    }

    public func includes(_ status: Status) -> Bool {
        switch self {
        case .open: return !status.isTerminal
        case .done: return status.isTerminal
        case .all: return true
        }
    }
}

/// One row of the "Add link" picker.
public struct LinkPickerRow: Sendable, Hashable, Identifiable {
    public var item: WorkItem
    /// "Related", "Blocked by" or "Blocks" when this task is already linked.
    public var linkedAs: String?
    /// The title is the same, or nearly the same, as the task being edited.
    public var isPossibleDuplicate: Bool
    /// Why it was suggested ("Same ticket CHG001"), for an empty search.
    public var reason: String?

    public var id: UUIDv7 { item.id }
    public var isLinked: Bool { linkedAs != nil }
}

/// Search, type-ahead and duplicate checks for the "Add link" picker.
public enum LinkPicker {
    /// Rows for `query`, best first.
    ///
    /// - An empty query lists suggestions (`RelatedTasks`) first, then the most
    ///   recently changed tasks.
    /// - Typed text matches every word against the title and tags; titles that
    ///   start with the text come first, then titles with a word that starts with it.
    /// - Tasks already linked stay in the list, marked, so the user sees why they
    ///   can't be added twice.
    public static func rows(
        for target: WorkItem,
        candidates: [WorkItem],
        linked: [UUIDv7: String],
        suggestions: [RelatedSuggestion] = [],
        query: String,
        filter: LinkPickerStatusFilter,
        limit: Int = 60
    ) -> [LinkPickerRow] {
        let pool = candidates.filter {
            $0.id != target.id && !$0.isDeleted && filter.includes($0.status)
        }
        let parsed = TaskSearch.parse(query)
        let reasons = Dictionary(
            suggestions.map { ($0.item.id, $0.reasons.first ?? "Suggested") },
            uniquingKeysWith: { first, _ in first }
        )

        func row(_ item: WorkItem) -> LinkPickerRow {
            LinkPickerRow(
                item: item,
                linkedAs: linked[item.id],
                isPossibleDuplicate: isLikelyDuplicate(item.title, of: target.title),
                reason: reasons[item.id]
            )
        }

        guard !parsed.terms.isEmpty || !parsed.tags.isEmpty else {
            let rank = Dictionary(
                suggestions.enumerated().map { ($0.element.item.id, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            return pool
                .sorted { a, b in
                    let da = isLikelyDuplicate(a.title, of: target.title)
                    let db = isLikelyDuplicate(b.title, of: target.title)
                    if da != db { return da }
                    switch (rank[a.id], rank[b.id]) {
                    case let (x?, y?): return x < y
                    case (.some, nil): return true
                    case (nil, .some): return false
                    default: return a.updatedAt > b.updatedAt
                    }
                }
                .prefix(limit)
                .map(row)
        }

        let wantedTags = Set(parsed.tags.map { TaskSearch.normalize($0) })
        let phrase = TaskSearch.normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
        var scored: [(item: WorkItem, score: Int)] = []
        for item in pool {
            let title = TaskSearch.normalize(item.title)
            let tags = item.tags.map { TaskSearch.normalize($0) }
            if !wantedTags.isEmpty, !wantedTags.allSatisfy({ tag in tags.contains { $0.hasPrefix(tag) } }) {
                continue
            }
            let words = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            var score = 0
            var allMatch = true
            for term in parsed.terms {
                if words.contains(where: { $0.hasPrefix(term) }) {
                    score += 2
                } else if title.contains(term) || tags.contains(where: { $0.hasPrefix(term) }) {
                    score += 1
                } else {
                    allMatch = false
                    break
                }
            }
            guard allMatch else { continue }
            if !phrase.isEmpty, title.hasPrefix(phrase) { score += 10 }
            if !item.status.isTerminal { score += 1 }
            scored.append((item, score))
        }
        return scored
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.item.updatedAt > $1.item.updatedAt
            }
            .prefix(limit)
            .map { row($0.item) }
    }

    /// True when two titles are the same once case, accents, punctuation and
    /// word order are ignored, or when nearly all their words are shared
    /// ("Send Q3 report to Maria" and "send the Q3 report to maria").
    public static func isLikelyDuplicate(_ title: String, of other: String) -> Bool {
        let a = significantWords(title)
        let b = significantWords(other)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let shared = a.intersection(b).count
        let union = a.union(b).count
        return min(a.count, b.count) >= 3 && Double(shared) / Double(union) >= 0.75
    }

    private static let fillerWords: Set<String> = [
        "a", "an", "the", "to", "for", "of", "and", "on", "in", "re", "fw", "fwd",
    ]

    private static func significantWords(_ title: String) -> Set<String> {
        Set(
            TaskSearch.normalize(title)
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
                .filter { !fillerWords.contains($0) }
        )
    }
}
