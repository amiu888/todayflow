import Foundation

/// ISO-8601 UTC encoding for the `*_at` TEXT columns (driver.md §6 sync-ready convention).
///
/// Timestamps are stored as UTC strings with millisecond precision, e.g.
/// `2026-01-05T09:30:00.123Z`. That keeps the columns human-readable in the raw
/// database, and — because every value shares one fixed-width format — lexicographic
/// comparison in SQL is the same as chronological comparison.
public enum SqlTimestamp {
    /// `ISO8601DateFormatter` is neither thread-safe nor `Sendable`, so the two
    /// formatters live in a single `@unchecked Sendable` box together with the
    /// lock that guards every access. The box is immutable after `init`, and
    /// `encode`/`decode` are the only entry points — both lock.
    private final class Formatters: @unchecked Sendable {
        let lock = NSLock()
        let fractional: ISO8601DateFormatter
        let plain: ISO8601DateFormatter

        init() {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            f.timeZone = TimeZone(identifier: "UTC")! // contract: UTC, never local
            fractional = f

            let p = ISO8601DateFormatter()
            p.formatOptions = [.withInternetDateTime]
            p.timeZone = TimeZone(identifier: "UTC")!
            plain = p
        }
    }

    private static let formatters = Formatters()

    /// Encodes a `Date` as an ISO-8601 UTC string with millisecond precision.
    public static func encode(_ date: Date) -> String {
        let f = formatters
        f.lock.lock()
        defer { f.lock.unlock() }
        return f.fractional.string(from: date)
    }

    /// Decodes an ISO-8601 UTC string, with or without fractional seconds.
    /// Returns `nil` for unparseable input.
    public static func decode(_ string: String) -> Date? {
        if let date = decodeFixedWidth(string) { return date }
        let f = formatters
        f.lock.lock()
        defer { f.lock.unlock() }
        return f.fractional.date(from: string) ?? f.plain.date(from: string)
    }

    /// Reads the two shapes this app writes itself, `2026-01-05T09:30:00.123Z`
    /// and `2026-01-05T09:30:00Z`, without a date formatter. The formatter
    /// took about 48 µs a value, which was half the time of loading a few
    /// thousand contacts. Anything else returns `nil` and goes to the formatter.
    static func decodeFixedWidth(_ string: String) -> Date? {
        var text = string
        return text.withUTF8 { bytes -> Date? in
            guard bytes.count == 24 || bytes.count == 20 else { return nil }
            func number(_ start: Int, _ length: Int) -> Int? {
                var value = 0
                for index in start..<(start + length) {
                    let digit = Int(bytes[index]) - 48
                    guard digit >= 0, digit <= 9 else { return nil }
                    value = value * 10 + digit
                }
                return value
            }
            guard bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
                  bytes[13] == 58, bytes[16] == 58, bytes[bytes.count - 1] == 90,
                  let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
                  let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
                  year >= 1583, (1...12).contains(month), hour < 24, minute < 60, second < 60
            else { return nil }
            var milliseconds = 0
            if bytes.count == 24 {
                guard bytes[19] == 46, let value = number(20, 3) else { return nil }
                milliseconds = value
            }
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard day >= 1, day <= lengths[month - 1] else { return nil }
            // Days since 1970-01-01 in the proleptic Gregorian calendar.
            let shiftedYear = month <= 2 ? year - 1 : year
            let era = shiftedYear / 400
            let yearOfEra = shiftedYear - era * 400
            let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            let days = era * 146_097 + dayOfEra - 719_468
            let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second
            return Date(timeIntervalSince1970: Double(seconds) + Double(milliseconds) / 1_000)
        }
    }
}
