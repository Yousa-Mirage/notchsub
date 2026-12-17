import Foundation
import Testing
@testable import NotchSub

@Suite struct GlossaryTests {
    @Test func replaceTrimsAndDropsIncompleteRows() throws {
        let database = try AppDatabase.inMemory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try database.replaceGlossary(with: [
            GlossaryTerm(source: "  billing service ", target: " 计费服务 ", note: "  ", createdAt: start),
            GlossaryTerm(source: "", target: "空", createdAt: start.addingTimeInterval(1)),
            GlossaryTerm(source: "SLO", target: "SLO", enabled: false, createdAt: start.addingTimeInterval(2)),
        ])
        let all = try database.glossary()
        #expect(all.map(\.source) == ["billing service", "SLO"])
        #expect(all[0].target == "计费服务")
        #expect(all[0].note == nil)
        #expect(try database.glossary(enabledOnly: true).map(\.source) == ["billing service"])
        try database.replaceGlossary(with: [])
        #expect(try database.glossary().isEmpty)
    }

    @Test func onlyRelevantTermsReachThePrompt() {
        let glossary = [
            LLMTranslator.GlossaryEntry(source: "Billing Service", target: "计费服务"),
            LLMTranslator.GlossaryEntry(source: "onboarding", target: "新用户引导"),
            LLMTranslator.GlossaryEntry(source: "Kubernetes", target: "Kubernetes"),
        ]
        let relevant = LLMTranslator.relevantGlossary(
            glossary, text: "We migrated the billing service.", context: [("The onboarding screens are done.", "引导页做完了。")]
        )
        #expect(relevant.map(\.source) == ["Billing Service", "onboarding"])

        var configuration = LLMTranslator.Configuration(engineID: "llm:x", model: "m", targetCode: "zh-Hans", targetName: "Chinese", sourceName: nil)
        configuration.glossary = glossary
        let request = LLMTranslator.makeRequest(text: "Deploy it to Kubernetes.", context: [], configuration: configuration)
        #expect(request.system.contains("Kubernetes → Kubernetes"))
        #expect(!request.system.contains("计费服务"))
        let none = LLMTranslator.makeRequest(text: "Hello.", context: [], configuration: configuration)
        #expect(!none.system.contains("fixed translations"))
    }
}
