import Foundation
import Testing
@testable import NotchSub

@Suite struct TextSimilarityTests {
    @Test func normalizationIgnoresCasePunctuationSpacingAndWidth() {
        #expect(String(TextSimilarity.normalize("Let’s ship it, on FRIDAY!")) == "letsshipitonfriday")
        #expect(String(TextSimilarity.normalize("ＡＢＣ　１２３")) == "abc123")
        #expect(String(TextSimilarity.normalize("Café — naïve")) == "cafenaive")
        #expect(String(TextSimilarity.normalize("我们下周发布。")) == "我们下周发布")
    }

    @Test func diceAndContainment() {
        #expect(TextSimilarity.dice("abcd", "abcd") == 1)
        #expect(TextSimilarity.dice("abcd", "wxyz") == 0)
        #expect(TextSimilarity.dice("", "abc") == 0)
        // "abcd" has 3 bigrams, all of them inside "xxabcdxx".
        #expect(TextSimilarity.containment("abcd", "xxabcdxx") == 1)
    }

    @Test(arguments: [
        ("We migrated the billing service last week.", "we migrated the billing service last week", true),
        ("We migrated the billing service last week.", "We migrated a billing service last week", true),
        ("Let's ship it on Friday.", "Lets ship it Friday", true),
        // One pipeline cut the sentence differently: a long enough fragment still counts.
        ("the billing service last week", "Yesterday we migrated the billing service last week, and it went fine.", true),
        ("我们下周发布新版本", "我们下周发布新版本。", true),
        ("Can you hear me?", "Yes, loud and clear.", false),
        // A short reply is not matched against a longer sentence that merely contains it.
        ("Yes.", "Yes, I think so, let's do that.", false),
        ("OK", "OK so the next item on the agenda", false),
        ("我们下周发布新版本", "今天的会议到此结束", false),
        ("嗯", "嗯。", true),
        ("…", "…", false),
    ])
    func similarity(_ mine: String, _ remote: String, _ expected: Bool) {
        #expect(TextSimilarity.isSimilar(mine, remote) == expected)
        #expect(TextSimilarity.isSimilar(remote, mine) == expected)
    }
}

@Suite struct EchoDetectorTests {
    private func entry(_ text: String, _ start: Double, _ end: Double, id: UUID = UUID()) -> EchoDetector.Entry {
        EchoDetector.Entry(id: id, text: text, start: start, end: end)
    }

    @Test func meAfterMatchingRemoteIsEcho() {
        var detector = EchoDetector()
        let flagged = detector.addRemote(entry("The deploy is scheduled for Monday.", 10, 12.5))
        #expect(flagged.isEmpty)
        let isEcho = detector.checkMine(entry("the deploy is scheduled for monday", 10.4, 12.8))
        #expect(isEcho)
        #expect(detector.mine.isEmpty)
    }

    @Test func meBeforeMatchingRemoteIsFlaggedLater() {
        var detector = EchoDetector()
        let id = UUID()
        let isEcho = detector.checkMine(entry("The deploy is scheduled for Monday.", 10.3, 12.6, id: id))
        #expect(!isEcho)
        let unrelated = detector.addRemote(entry("Unrelated remark about lunch.", 20, 21))
        #expect(unrelated.isEmpty)
        let flagged = detector.addRemote(entry("The deploy is scheduled for Monday.", 10, 12.5))
        #expect(flagged == [id])
        // Reported once only.
        let again = detector.addRemote(entry("The deploy is scheduled for Monday.", 10, 12.5))
        #expect(again.isEmpty)
    }

    @Test func windowIsOnePointFiveSeconds() {
        var detector = EchoDetector()
        _ = detector.addRemote(entry("The deploy is scheduled for Monday.", 10, 12))
        // Starts 1.4 s after the remote sentence ends: still within the window.
        let nearby = detector.checkMine(entry("The deploy is scheduled for Monday.", 13.4, 15))
        #expect(nearby)
        // Starts 2 s after: the user really repeated it.
        let later = detector.checkMine(entry("The deploy is scheduled for Monday.", 14, 16))
        #expect(!later)
        // Ended 1.6 s before the remote sentence started.
        let earlier = detector.checkMine(entry("The deploy is scheduled for Monday.", 6, 8.4))
        #expect(!earlier)
    }

    @Test func differentTextAtTheSameTimeIsNotEcho() {
        var detector = EchoDetector()
        _ = detector.addRemote(entry("Can everyone see my screen?", 30, 32))
        let isEcho = detector.checkMine(entry("Yes, we can see it.", 30.5, 32))
        #expect(!isEcho)
    }

    @Test func oldSentencesArePruned() {
        var detector = EchoDetector()
        _ = detector.addRemote(entry("First remark of the meeting.", 0, 2))
        let isEcho = detector.checkMine(entry("Something I said.", 1, 3))
        #expect(!isEcho)
        _ = detector.addRemote(entry("Much later.", 200, 201))
        #expect(detector.remote.map(\.text) == ["Much later."])
        #expect(detector.mine.isEmpty)
    }
}
