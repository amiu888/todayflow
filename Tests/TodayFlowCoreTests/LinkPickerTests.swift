import Foundation
import Testing
@testable import TodayFlowCore

struct LinkPickerTests {
    private let target = WorkItem(title: "Send Q3 report to Maria")

    @Test func emptyQueryPutsSuggestionsFirstThenRecent() {
        let old = WorkItem(title: "Old", updatedAt: .init(timeIntervalSince1970: 1))
        let recent = WorkItem(title: "Recent", updatedAt: .init(timeIntervalSince1970: 100))
        let suggested = WorkItem(title: "Ticket", updatedAt: .init(timeIntervalSince1970: 0))
        let suggestion = RelatedSuggestion(item: suggested, reasons: ["Same ticket CHG1"], score: 10)
        let rows = LinkPicker.rows(
            for: target, candidates: [old, recent, suggested, target], linked: [:],
            suggestions: [suggestion], query: "", filter: .all)
        #expect(rows.map(\.item.title) == ["Ticket", "Recent", "Old"])
        #expect(rows[0].reason == "Same ticket CHG1")
    }

    @Test func typeAheadMatchesWordPrefixesAndRanksTitlePrefixFirst() {
        let a = WorkItem(title: "Call the bank")
        let b = WorkItem(title: "Bank statement review")
        let c = WorkItem(title: "Unrelated")
        let rows = LinkPicker.rows(for: target, candidates: [a, b, c], linked: [:], query: "ban", filter: .all)
        #expect(rows.map(\.item.title) == ["Bank statement review", "Call the bank"])
    }

    @Test func everyWordMustMatchAndCaseAndAccentsAreIgnored() {
        let a = WorkItem(title: "Café menu draft")
        let b = WorkItem(title: "Menu photos")
        let rows = LinkPicker.rows(for: target, candidates: [a, b], linked: [:], query: "CAFE men", filter: .all)
        #expect(rows.map(\.item.title) == ["Café menu draft"])
    }

    @Test func hashTagFiltersByTag() {
        let a = WorkItem(title: "One", tags: ["work"])
        let b = WorkItem(title: "Two", tags: ["home"])
        let rows = LinkPicker.rows(for: target, candidates: [a, b], linked: [:], query: "#wo", filter: .all)
        #expect(rows.map(\.item.title) == ["One"])
    }

    @Test func statusFilter() {
        let open = WorkItem(title: "Open one", status: .inProgress)
        let done = WorkItem(title: "Done one", status: .done)
        let cancelled = WorkItem(title: "Cancelled one", status: .cancelled)
        let all = [open, done, cancelled]
        #expect(LinkPicker.rows(for: target, candidates: all, linked: [:], query: "one", filter: .open).map(\.item.title) == ["Open one"])
        #expect(Set(LinkPicker.rows(for: target, candidates: all, linked: [:], query: "one", filter: .done).map(\.item.title)) == ["Done one", "Cancelled one"])
        #expect(LinkPicker.rows(for: target, candidates: all, linked: [:], query: "one", filter: .all).count == 3)
    }

    @Test func leavesOutSelfAndDeleted() {
        let deleted = WorkItem(title: "Gone", deletedAt: .now)
        let rows = LinkPicker.rows(for: target, candidates: [target, deleted], linked: [:], query: "", filter: .all)
        #expect(rows.isEmpty)
    }

    @Test func marksLinkedAndDuplicates() {
        let linked = WorkItem(title: "Prepare slides")
        let dup = WorkItem(title: "send the Q3 report to maria")
        let rows = LinkPicker.rows(
            for: target, candidates: [linked, dup], linked: [linked.id: "Related"], query: "", filter: .all)
        #expect(rows.first?.item.id == dup.id, "a likely duplicate is listed first")
        #expect(rows.first { $0.id == dup.id }?.isPossibleDuplicate == true)
        #expect(rows.first { $0.id == linked.id }?.linkedAs == "Related")
        #expect(rows.first { $0.id == linked.id }?.isPossibleDuplicate == false)
    }

    @Test func duplicateTitleCheck() {
        #expect(LinkPicker.isLikelyDuplicate("Send Q3 report to Maria", of: "send the q3 REPORT to Maria!"))
        #expect(LinkPicker.isLikelyDuplicate("Report Q3 send Maria", of: "Send Q3 report to Maria"))
        #expect(LinkPicker.isLikelyDuplicate("Fix login bug on iOS app", of: "Fix login bug on iOS"))
        #expect(!LinkPicker.isLikelyDuplicate("Fix login bug", of: "Fix signup bug"))
        #expect(!LinkPicker.isLikelyDuplicate("Call", of: "Call Maria"))
        #expect(!LinkPicker.isLikelyDuplicate("", of: ""))
    }
}
