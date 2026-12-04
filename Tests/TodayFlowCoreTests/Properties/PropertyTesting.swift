import Foundation
import Testing

/// A small property-based testing helper (no package needed).
///
/// `forAll` runs a property on many generated inputs. Inputs start small and
/// grow, so the first failure is usually a small case. A failure reports the
/// seed and input; replay it with `PBT_SEED=<seed> swift test --filter …`.
///
/// - `PBT_COUNT`: cases per property (default 200; use 2000+ to dig deeper).
/// - `PBT_SEED`: a fixed seed, or `random` for a new seed each run.
struct Gen: RandomNumberGenerator {
    private var state: UInt64
    /// Grows from 0 to `maxSize` over a run; generators use it to size lists and strings.
    var size: Int = 0

    init(seed: UInt64) { state = seed }

    /// SplitMix64.
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func bool() -> Bool { Bool.random(using: &self) }
    mutating func pick<T>(_ options: [T]) -> T { options[int(0...(options.count - 1))] }

    /// Mostly `small`, sometimes an edge case from `edges`.
    mutating func oneOf<T>(_ edges: [T], else small: (inout Gen) -> T) -> T {
        int(0...4) == 0 ? pick(edges) : small(&self)
    }

    mutating func array<T>(_ range: ClosedRange<Int>? = nil, _ element: (inout Gen) -> T) -> [T] {
        let upper = range.map { min($0.upperBound, max($0.lowerBound, size)) } ?? size
        let count = int((range?.lowerBound ?? 0)...max(range?.lowerBound ?? 0, upper))
        return (0..<count).map { _ in element(&self) }
    }

    /// A string drawn from `alphabet`, length within `range` (capped by `size`).
    mutating func string(from alphabet: [Character], _ range: ClosedRange<Int> = 0...20) -> String {
        String(array(range) { $0.pick(alphabet) })
    }

    static let letters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
    static let words = ["send", "the", "Q3", "report", "to", "Maria", "call", "bank", "a", "fix",
                        "café", "CAFÉ", "Ünïcode", "日本語", "re", "fw", "and", "CHG001", "1,234"]
    /// Text people paste: letters, digits, punctuation, spaces, accents, emoji, backslashes, pipes.
    static let messy = Array("ab Z09 .,:;-_/\\|#*`[]()<>!?'\"éÜ日本😀\u{00A0}")
}

enum Property {
    static var count: Int { ProcessInfo.processInfo.environment["PBT_COUNT"].flatMap(Int.init) ?? 200 }

    static var seed: UInt64 {
        switch ProcessInfo.processInfo.environment["PBT_SEED"] {
        case "random"?: return UInt64.random(in: 1...UInt64.max)
        case let value?: return UInt64(value) ?? 0x7F0D_A7F1
        case nil: return 0x7F0D_A7F1
        }
    }

    /// Runs `property` on `count` inputs from `generate`. The property returns
    /// nil when it holds, or a message saying what went wrong.
    static func forAll<Input>(
        _ name: String,
        count: Int = Property.count,
        maxSize: Int = 30,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ generate: (inout Gen) -> Input,
        _ property: (Input) -> String?
    ) {
        let seed = Property.seed
        var gen = Gen(seed: seed)
        for index in 0..<count {
            gen.size = count <= 1 ? maxSize : index * maxSize / (count - 1)
            let input = generate(&gen)
            if let problem = property(input) {
                Issue.record(
                    """
                    Property "\(name)" failed on case \(index + 1) of \(count) (PBT_SEED=\(seed)).
                    \(problem)
                    Input: \(String(reflecting: input))
                    """,
                    sourceLocation: sourceLocation
                )
                return
            }
        }
    }
}
