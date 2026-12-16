import Foundation
import Testing
@testable import NotchSub

@Suite struct SummaryToolTests {
    @Test func parsesOptions() {
        #expect(SummaryTool.Options.parse([]) == nil)
        #expect(SummaryTool.Options.parse(["--fake"]) == nil)
        let options = SummaryTool.Options.parse(["a.sqlite", "--fake", "--session", "ABC", "--lang", "ja", "--budget", "apple", "--save"])
        #expect(options == SummaryTool.Options(path: "a.sqlite", session: "ABC", fake: true, profile: nil, language: "ja", fakeBudget: "apple", save: true))
        #expect(SummaryTool.Options.parse(["a.tsv", "--budget", "huge"]) == nil)
        #expect(SummaryTool.Options.parse(["a.tsv", "--profile"]) == nil)
    }

    @Test func readsSelfTestTSV() throws {
        let tsv = "index\tstart\tend\tconfirmed_at\tlatency\tlanguage\ttext\n1\t0.500\t2.000\t3\t1\ten\tHello.\n2\t2.5\t4\t5\t1\ten\tBye.\n"
        let lines = try SummaryTool.transcriptLines(tsv: tsv)
        #expect(lines.map(\.segment.original) == ["Hello.", "Bye."])
        #expect(lines.map(\.segment.startMs) == [500, 2500])
        let withChannel = try SummaryTool.transcriptLines(tsv: "start\tend\tchannel\ttext\n0\t1\tme\tHi.\n")
        #expect(withChannel.first?.segment.channel == .me)
        #expect(throws: SummaryTool.ToolError.self) { try SummaryTool.transcriptLines(tsv: "a\tb\n1\t2\n") }
    }
}
