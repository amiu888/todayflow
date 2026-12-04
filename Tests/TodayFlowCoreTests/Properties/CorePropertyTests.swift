import Foundation
import Testing
@testable import TodayFlowCore

/// Property-based tests for Core: rules that hold for every input, checked on
/// many generated inputs (see `PropertyTesting.swift`).
struct CorePropertyTests {
    // MARK: FractionalIndex (drag-to-reorder keys)

    private static func key(_ g: inout Gen) -> String {
        let alphabet = FractionalIndex.alphabet
        var digits = g.array(1...8) { $0.pick(alphabet) }
        // Keys never end in "0" (midpoint strips trailing zeros), except "0" itself.
        while digits.count > 1, digits.last == "0" { digits.removeLast() }
        return String(digits)
    }

    @Test func midpointIsStrictlyBetweenItsNeighbours() {
        Property.forAll("a < midpoint(a, b) < b", { g -> (String?, String?) in
            var a: String? = g.bool() ? Self.key(&g) : nil
            var b: String? = g.bool() ? Self.key(&g) : nil
            if let x = a, let y = b {
                if x == y { b = nil } else if FractionalIndex.isLessThan(y, x) { (a, b) = (y, x) }
            }
            // Precondition: a < b, and nil (the bottom) has the value of "0", so
            // nothing fits below "0". No live task uses "0" (checked 2026-12-04).
            if a == nil, b == FractionalIndex.bottom { b = nil }
            return (a, b)
        }) { a, b in
            let mid = FractionalIndex.midpoint(a, b)
            if let a, !FractionalIndex.isLessThan(a, mid) { return "\(mid) is not after \(a)" }
            if let b, !FractionalIndex.isLessThan(mid, b) { return "\(mid) is not before \(b)" }
            return nil
        }
    }

    @Test func fractionalOrderMatchesTheDatabaseByteOrder() {
        // SQLite sorts displayOrder by bytes; isLessThan must agree (oracle).
        Property.forAll("isLessThan == byte order", { g in (Self.key(&g), Self.key(&g)) }) { a, b in
            let bytes = Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8))
            return FractionalIndex.isLessThan(a, b) == bytes ? nil : "isLessThan disagrees with byte order"
        }
    }

    @Test func repeatedInsertsInOneSlotStayOrdered() {
        // "Hundreds of reorders of the same slot" (FractionalIndex.precision).
        Property.forAll("150 inserts at the top of a list", count: 40, { g in
            (Self.key(&g), g.bool())
        }) { start, fromBelow in
            var low: String? = fromBelow ? nil : FractionalIndex.midpoint(nil, start)
            var high: String? = fromBelow ? start : nil
            for step in 1...150 {
                let mid = FractionalIndex.midpoint(low, high)
                if let l = low, !FractionalIndex.isLessThan(l, mid) { return "step \(step): \(mid) ≤ \(l)" }
                if let h = high, !FractionalIndex.isLessThan(mid, h) { return "step \(step): \(mid) ≥ \(h)" }
                if fromBelow { high = mid } else { low = mid }
            }
            return nil
        }
    }

    // MARK: DescriptionLog (time-stamped notes)

    private static func noteText(_ g: inout Gen) -> String {
        let lines = g.array(1...4) { g in
            g.array(1...6) { $0.pick(Gen.words + ["|", "\\", "#", "-", "<!--", "**bold**"]) }.joined(separator: " ")
        }
        return lines.joined(separator: g.bool() ? "\n" : "\n\n")
    }

    private static func notes(_ g: inout Gen) -> [DescriptionLog.Note] {
        let base = 1_780_000_000
        return g.array(0...6) { g in
            let date = Date(timeIntervalSince1970: TimeInterval(base + g.int(0...5) * 3600))
            return DescriptionLog.Note(id: "", date: date, text: Self.noteText(&g))
        }
    }

    @Test func notesSurviveAWriteAndRead() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        Property.forAll("notes(markdown(notes)) keeps every note", { g in Self.notes(&g) }) { notes in
            let read = DescriptionLog.notes(in: DescriptionLog.markdown(for: notes), createdAt: created)
            let want = notes.map { "\($0.date.timeIntervalSince1970) \($0.text)" }.sorted()
            let got = read.map { "\($0.date.timeIntervalSince1970) \($0.text)" }.sorted()
            if want != got { return "wrote \(want)\nread \(got)" }
            if Set(read.map(\.id)).count != read.count { return "duplicate note ids \(read.map(\.id))" }
            return nil
        }
    }

    @Test func rewritingNotesIsIdempotent() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        Property.forAll("normalising a description twice changes nothing", { g -> String in
            var text = g.bool() ? Self.noteText(&g) : ""
            for note in Self.notes(&g) {
                text = DescriptionLog.adding(note.text, at: note.date, to: text, createdAt: created)
            }
            return text
        }) { markdown in
            let once = DescriptionLog.markdown(for: DescriptionLog.notes(in: markdown, createdAt: created))
            let twice = DescriptionLog.markdown(for: DescriptionLog.notes(in: once, createdAt: created))
            return once == twice ? nil : "second pass changed it:\n\(twice)"
        }
    }

    @Test func editingANoteChangesOnlyThatNote() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        Property.forAll("updating(id) touches one note", { g -> ([DescriptionLog.Note], Int, String) in
            var notes = Self.notes(&g)
            if notes.isEmpty { notes = [DescriptionLog.Note(id: "", date: .init(timeIntervalSince1970: 1_780_000_000), text: "x")] }
            return (notes, g.int(0...(notes.count - 1)), "EDITED " + Self.noteText(&g))
        }) { notes, pick, newText in
            let markdown = DescriptionLog.markdown(for: notes)
            let before = DescriptionLog.notes(in: markdown, createdAt: created)
            let target = before[pick % before.count]
            let after = DescriptionLog.notes(
                in: DescriptionLog.updating(target.id, to: newText, in: markdown, createdAt: created),
                createdAt: created)
            var expected = before
            expected[pick % before.count].text = newText
            let e = expected.map { "\($0.date.timeIntervalSince1970) \($0.text)" }.sorted()
            let a = after.map { "\($0.date.timeIntervalSince1970) \($0.text)" }.sorted()
            return e == a ? nil : "edited \(target.id)\nexpected \(e)\ngot \(a)"
        }
    }

    // MARK: TextTable (tables in notes)

    private static func cell(_ g: inout Gen) -> String {
        g.oneOf(["", "|", "\\", "a\\", "C:\\Users\\me", "\\|", "-", "---", ":--", "1,234.50"]) { g in
            g.string(from: Gen.messy, 0...12)
        }
        .trimmingCharacters(in: .whitespaces)
    }

    private static func table(_ g: inout Gen) -> TextTable.Table {
        let columns = g.int(1...5)
        let row = { (g: inout Gen) in (0..<columns).map { _ in Self.cell(&g) } }
        let alignments = (0..<columns).map { _ in g.pick([TextTable.Alignment.leading, .center, .trailing]) }
        return TextTable.Table(header: row(&g), alignments: alignments, rows: g.array(0...6, row))
    }

    @Test func tableMarkdownReadsBackAsTheSameTable() {
        Property.forAll("blocks(table.markdown) == [table]", { g in Self.table(&g) }) { table in
            let blocks = TextTable.blocks(in: table.markdown)
            return blocks == [.table(table)] ? nil : "markdown:\n\(table.markdown)\nread back: \(blocks)"
        }
    }

    private static func pastedRows(_ g: inout Gen) -> [[String]] {
        let columns = g.int(2...5)
        return g.array(2...6) { g in
            (0..<columns).map { _ in Self.cell(&g).replacingOccurrences(of: "\t", with: " ") }
        }
    }

    @Test func pastedRowsBecomeATableWithTheSameCells() {
        Property.forAll("tab-separated rows → table with the same cells", { g in Self.pastedRows(&g) }) { rows in
            let pasted = rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
            let converted = TextTable.convertingTabSeparatedRows(in: pasted)
            guard case let .table(table)? = TextTable.blocks(in: converted).first,
                  TextTable.blocks(in: converted).count == 1
            else { return "not one table:\n\(converted)" }
            let got = [table.header] + table.rows
            return got == rows ? nil : "converted:\n\(converted)\ncells: \(got)"
        }
    }

    @Test func convertingPastedRowsIsIdempotent() {
        Property.forAll("convert(convert(x)) == convert(x)", { g -> String in
            g.array(0...8) { g in
                g.bool() ? Self.pastedRows(&g).map { $0.joined(separator: "\t") }.joined(separator: "\n")
                         : g.string(from: Gen.messy + ["\t"], 0...20)
            }.joined(separator: "\n")
        }) { text in
            let once = TextTable.convertingTabSeparatedRows(in: text)
            let twice = TextTable.convertingTabSeparatedRows(in: once)
            return once == twice ? nil : "second pass changed it"
        }
    }

    // MARK: TagName

    @Test func tagNormalizingIsIdempotentAndKeepsItsLimits() {
        Property.forAll("normalize: idempotent, ≤ 40 tags of ≤ 40 chars, no spaces, no case duplicates", { g in
            g.array(0...60) { g in
                g.oneOf(["", " ", "Work", "work", "WORK ", "two words", String(repeating: "x", count: 45),
                         String(repeating: "y", count: 39) + " z", "\u{00A0}nb"]) { g in
                    g.string(from: Gen.messy, 0...50)
                }
            }
        }) { tags in
            let once = TagName.normalize(tags)
            if TagName.normalize(once) != once { return "second pass changed \(once) to \(TagName.normalize(once))" }
            if once.count > TagName.maximumCount { return "\(once.count) tags" }
            if let long = once.first(where: { $0.count > TagName.maximumLength }) { return "too long: \(long)" }
            if let spaced = once.first(where: { $0.contains(where: \.isWhitespace) || $0.isEmpty }) {
                return "blank or contains a space: \(spaced.debugDescription)"
            }
            if Set(once.map { $0.lowercased() }).count != once.count { return "case duplicates in \(once)" }
            return nil
        }
    }

    // MARK: UUIDv7

    @Test func uuidV7KeepsItsTimestampAndSortsByIt() {
        let maxMillis = Int64(1) << 48 - 1
        Property.forAll("ids keep and sort by their timestamp", { g in
            (g.oneOf([Int64(0), 1, maxMillis, 1_780_000_000_000]) { g in Int64(g.int(0...Int(maxMillis))) },
             Int64(g.int(1...86_400_000)))
        }) { millis, gap in
            let a = UUIDv7(timestampMilliseconds: millis)
            if a.timestampMilliseconds != millis { return "timestamp \(a.timestampMilliseconds) ≠ \(millis)" }
            guard millis + gap <= maxMillis else { return nil }
            let b = UUIDv7(timestampMilliseconds: millis + gap)
            if !(a < b) { return "\(a) is not before \(b)" }
            let decoded = try? JSONDecoder().decode(UUIDv7.self, from: JSONEncoder().encode(a))
            return decoded == a ? nil : "JSON round trip gave \(String(describing: decoded))"
        }
    }

    // MARK: TaskSchedule

    @Test func dueIsAlwaysAfterStart() {
        Property.forAll("dueAfterStart > start, and keeps a due that is already later", { g in
            (Date(timeIntervalSince1970: TimeInterval(g.int(0...2_000_000_000))),
             TimeInterval(g.oneOf([0, -1, 1, -3600, 3600]) { g in g.int(-200_000...200_000) }))
        }) { start, offset in
            let due = start.addingTimeInterval(offset)
            let fixed = TaskSchedule.dueAfterStart(start: start, due: due)
            if fixed <= start { return "due \(fixed) is not after start \(start)" }
            if offset > 0, fixed != due { return "a later due was changed" }
            if TaskSchedule.dueAfterStart(start: start, due: fixed) != fixed { return "not idempotent" }
            return nil
        }
    }

    // MARK: LinkPicker

    private static func title(_ g: inout Gen) -> String {
        g.array(1...6) { $0.pick(Gen.words) }.joined(separator: g.pick([" ", "  ", ", ", " - "]))
    }

    @Test func duplicateCheckIgnoresOrderAndCaseAndIsSymmetric() {
        Property.forAll("isLikelyDuplicate is symmetric and ignores word order and case", { g in
            (Self.title(&g), Self.title(&g))
        }) { a, b in
            if LinkPicker.isLikelyDuplicate(a, of: b) != LinkPicker.isLikelyDuplicate(b, of: a) {
                return "not symmetric"
            }
            let shuffled = a.split(separator: " ").reversed().joined(separator: " ").uppercased()
            if LinkPicker.isLikelyDuplicate(a, of: b) != LinkPicker.isLikelyDuplicate(shuffled, of: b) {
                return "reordering/uppercasing \(a.debugDescription) as \(shuffled.debugDescription) changed the result"
            }
            return nil
        }
    }

    @Test func pickerRowsFollowTheFilterAndNeverOfferTheTaskItself() {
        Property.forAll("rows: filter respected, no self, no deleted, unique, ≤ limit", { g -> ([WorkItem], String, LinkPickerStatusFilter, Int) in
            let items = g.array(0...25) { g in
                WorkItem(
                    title: Self.title(&g),
                    status: g.pick(Status.allCases),
                    tags: g.bool() ? [g.pick(["work", "home", "Café"])] : [],
                    updatedAt: Date(timeIntervalSince1970: TimeInterval(g.int(0...1000))),
                    deletedAt: g.int(0...5) == 0 ? .now : nil)
            }
            let query = g.oneOf(["", " ", "#", "#wo", "\"", "q3 rep", "CAFE"]) { g in
                g.array(0...2) { $0.pick(Gen.words).lowercased() }.joined(separator: " ")
            }
            return (items, query, g.pick(LinkPickerStatusFilter.allCases), g.int(1...30))
        }) { items, query, filter, limit in
            let target = items.first ?? WorkItem(title: "target")
            let rows = LinkPicker.rows(for: target, candidates: items, linked: [:], query: query, filter: filter, limit: limit)
            if rows.count > limit { return "\(rows.count) rows > limit \(limit)" }
            if rows.contains(where: { $0.id == target.id }) { return "offers the task itself" }
            if rows.contains(where: { $0.item.isDeleted }) { return "offers a deleted task" }
            if let bad = rows.first(where: { !filter.includes($0.item.status) }) {
                return "\(bad.item.status) shown under \(filter.label)"
            }
            if Set(rows.map(\.id)).count != rows.count { return "a task is listed twice" }
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                let pool = items.filter { $0.id != target.id && !$0.isDeleted && filter.includes($0.status) }
                if rows.count != min(limit, pool.count) { return "empty search shows \(rows.count) of \(pool.count)" }
            }
            return nil
        }
    }
}
