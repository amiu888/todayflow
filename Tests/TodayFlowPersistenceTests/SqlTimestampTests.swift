import Foundation
import Testing
import TodayFlowPersistence

@Suite("SqlTimestamp")
struct SqlTimestampTests {
    @Test("encodes whole-second dates with millisecond precision and a Z suffix")
    func encodesWholeSecond() {
        let date = Date.whole(year: 2026, month: 1, day: 5, hour: 9, minute: 30)
        #expect(SqlTimestamp.encode(date) == "2026-01-05T09:30:00.000Z")
    }

    @Test("round-trips")
    func roundTrips() {
        let date = Date.whole(year: 2026, month: 12, day: 31, hour: 23, minute: 59, second: 59)
        #expect(SqlTimestamp.decode(SqlTimestamp.encode(date)) == date)
    }

    @Test("decodes plain second-precision strings")
    func decodesPlain() {
        let date = SqlTimestamp.decode("2026-01-05T09:30:00Z")
        #expect(date == Date.whole(year: 2026, month: 1, day: 5, hour: 9, minute: 30))
    }

    @Test("returns nil for unparseable input")
    func decodesGarbage() {
        #expect(SqlTimestamp.decode("not a date") == nil)
        #expect(SqlTimestamp.decode("") == nil)
    }

    @Test("lexicographic order equals chronological order")
    func lexicographicOrder() {
        // `Date.whole` defaults to hour 9, so give `a` a distinct hour or the
        // two encodings would be identical.
        let a = Date.whole(year: 2026, month: 1, day: 5, hour: 8)
        let b = Date.whole(year: 2026, month: 1, day: 5, hour: 9)
        let c = Date.whole(year: 2026, month: 2, day: 1)
        let ea = SqlTimestamp.encode(a)
        let eb = SqlTimestamp.encode(b)
        let ec = SqlTimestamp.encode(c)
        #expect(ea < eb)
        #expect(eb < ec)
    }

    @Test("the fast reader gives exactly what the date formatter gives")
    func fastReaderMatchesTheFormatter() {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        fractional.timeZone = TimeZone(identifier: "UTC")!
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        plain.timeZone = TimeZone(identifier: "UTC")!
        var generator = SystemRandomNumberGenerator()
        var checked = 0
        for _ in 0..<20_000 {
            // 1600 … 2400, whole milliseconds.
            let milliseconds = Int64.random(in: -11_676_096_000_000...13_569_465_600_000, using: &generator)
            let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
            let withFraction = fractional.string(from: date)
            #expect(SqlTimestamp.decode(withFraction) == fractional.date(from: withFraction), "\(withFraction)")
            let whole = plain.string(from: date)
            #expect(SqlTimestamp.decode(whole) == plain.date(from: whole), "\(whole)")
            #expect(SqlTimestamp.encode(SqlTimestamp.decode(withFraction)!) == withFraction)
            checked += 1
        }
        #expect(checked == 20_000)
        // Leap days and the edges of a day.
        for text in ["2024-02-29T23:59:59.999Z", "2000-02-29T00:00:00.000Z", "1970-01-01T00:00:00.000Z",
                     "2026-12-31T23:59:59Z", "1969-12-31T23:59:59.001Z"] {
            #expect(SqlTimestamp.decode(text) == (fractional.date(from: text) ?? plain.date(from: text)), "\(text)")
        }
    }

    @Test("shapes the fast reader does not know still go to the formatter")
    func oddShapesStillDecode() {
        #expect(SqlTimestamp.decode("2026-01-05T09:30:00+00:00") == Date.whole(year: 2026, month: 1, day: 5, hour: 9, minute: 30))
        #expect(SqlTimestamp.decode("2026-13-05T09:30:00.000Z") == nil)
        // A day that does not exist is left to the formatter, as before.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")!
        #expect(SqlTimestamp.decode("2026-02-30T09:30:00.000Z") == formatter.date(from: "2026-02-30T09:30:00.000Z"))
        #expect(SqlTimestamp.decode("2026-01-05 09:30:00.000Z") == nil)
        #expect(SqlTimestamp.decode("2026-01-05T09:30:0x.000Z") == nil)
    }
}
