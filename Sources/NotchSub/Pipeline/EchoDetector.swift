import Foundation

/// How alike two transcribed sentences are, independent of case, punctuation, spacing and full/half-width forms.
///
/// Uses character bigrams instead of words so it works the same for languages written without spaces (Chinese, Japanese).
enum TextSimilarity {
    /// Dice coefficient at or above which two sentences count as the same.
    static let sameThreshold = 0.6
    /// Share of the shorter sentence's bigrams found in the longer one at or above which the shorter is a fragment of the longer
    /// (the two pipelines cut sentences at different places).
    static let fragmentThreshold = 0.8
    /// The shorter sentence needs at least this many bigrams to count as a fragment, so short replies such as
    /// "Yes" or "OK" are not matched against any longer sentence that happens to contain them.
    static let minFragmentBigrams = 8

    /// Lowercased, diacritic- and width-folded letters and digits; everything else is dropped.
    static func normalize(_ text: String) -> [Character] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
            .map { $0 }
    }

    /// Multiset of adjacent character pairs.
    static func bigrams(_ characters: [Character]) -> [String: Int] {
        guard characters.count >= 2 else { return [:] }
        var result: [String: Int] = [:]
        for index in 0 ..< characters.count - 1 {
            result[String(characters[index ... index + 1]), default: 0] += 1
        }
        return result
    }

    /// Dice coefficient of the bigram multisets (0 = nothing in common, 1 = same).
    static func dice(_ a: String, _ b: String) -> Double {
        let (x, y) = (bigrams(normalize(a)), bigrams(normalize(b)))
        let total = count(x) + count(y)
        guard total > 0 else { return 0 }
        return 2 * Double(shared(x, y)) / Double(total)
    }

    /// Share of the shorter sentence's bigrams that also occur in the longer one.
    static func containment(_ a: String, _ b: String) -> Double {
        let (x, y) = (bigrams(normalize(a)), bigrams(normalize(b)))
        let shorter = min(count(x), count(y))
        guard shorter > 0 else { return 0 }
        return Double(shared(x, y)) / Double(shorter)
    }

    /// Whether the two sentences say the same thing (or one is a long enough piece of the other).
    static func isSimilar(_ a: String, _ b: String) -> Bool {
        let (left, right) = (normalize(a), normalize(b))
        guard !left.isEmpty, !right.isEmpty else { return false }
        // One character (e.g. "嗯"): no bigrams, compare directly.
        if left.count < 2 || right.count < 2 { return left == right }
        let (x, y) = (bigrams(left), bigrams(right))
        let common = Double(shared(x, y))
        if 2 * common / Double(count(x) + count(y)) >= sameThreshold { return true }
        let shorter = min(count(x), count(y))
        return shorter >= minFragmentBigrams && common / Double(shorter) >= fragmentThreshold
    }

    private static func count(_ bigrams: [String: Int]) -> Int {
        bigrams.values.reduce(0, +)
    }

    private static func shared(_ x: [String: Int], _ y: [String: Int]) -> Int {
        x.reduce(0) { sum, item in sum + min(item.value, y[item.key] ?? 0) }
    }
}

/// Finds "me" sentences that are really the other side leaking from the speakers into the microphone:
/// a "me" sentence is an echo when a "remote" sentence within `window` seconds says the same thing.
///
/// Either side may be confirmed first (the two pipelines have different delays), so "me" sentences that did not
/// match yet are kept for `retention` seconds and checked again when later remote sentences arrive.
/// All times are on the session timeline (see `ChannelClock`).
struct EchoDetector {
    struct Entry: Equatable {
        var id: UUID
        var text: String
        var start: TimeInterval
        var end: TimeInterval
    }

    var window: TimeInterval = 1.5
    var retention: TimeInterval = 60
    private(set) var remote: [Entry] = []
    private(set) var mine: [Entry] = []

    /// Whether the two sentences are within `window` seconds of each other (their time ranges, widened by `window`, overlap).
    func isNear(_ a: Entry, _ b: Entry) -> Bool {
        a.start <= b.end + window && b.start <= a.end + window
    }

    /// Checks a new "me" sentence against recent remote sentences. Returns `true` if it is an echo;
    /// otherwise remembers it so a remote sentence confirmed later can still flag it (see `addRemote`).
    mutating func checkMine(_ entry: Entry) -> Bool {
        prune(now: entry.end)
        if remote.contains(where: { isNear($0, entry) && TextSimilarity.isSimilar($0.text, entry.text) }) {
            return true
        }
        mine.append(entry)
        return false
    }

    /// Remembers a remote sentence and returns the ids of earlier "me" sentences that turn out to be its echo.
    mutating func addRemote(_ entry: Entry) -> [UUID] {
        prune(now: entry.end)
        remote.append(entry)
        let echoes = mine.filter { isNear($0, entry) && TextSimilarity.isSimilar($0.text, entry.text) }
        mine.removeAll { echo in echoes.contains { $0.id == echo.id } }
        return echoes.map(\.id)
    }

    mutating func reset() {
        remote.removeAll()
        mine.removeAll()
    }

    private mutating func prune(now: TimeInterval) {
        let oldest = now - retention
        remote.removeAll { $0.end < oldest }
        mine.removeAll { $0.end < oldest }
    }
}
