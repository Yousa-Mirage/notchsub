import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct WelcomeModelTests {
    private let variant = "openai_whisper-small_216MB"

    private func makeModel(_ fake: FakeModels, downloader: ModelManager.Downloader? = nil) -> WelcomeModel {
        let name = "notchsub-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let settings = AppSettings(defaults: defaults)
        settings.modelVariant = variant
        settings.transcriptionEngine = .whisper
        let models = ModelManager(
            storage: fake.storage,
            selectedVariant: { settings.modelVariant },
            endpoint: { "https://example.invalid" },
            downloader: downloader ?? { _, _, _ in throw URLError(.notConnectedToInternet) },
            fetchCatalog: { _ in ModelHub.Catalog(variants: [], recommended: nil, isFallback: true) }
        )
        return WelcomeModel(settings: settings, translator: AppleTranslator(), models: models, speechAssets: SpeechAssetManager())
    }

    @Test func reachingTheDoneStepCompletesTheSetup() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let model = makeModel(fake)
        #expect(model.step == .languages)
        #expect(!model.settings.setupCompleted)
        model.next()
        model.next()
        #expect(model.step == .permissions)
        #expect(!model.settings.setupCompleted)
        model.next()
        #expect(model.step == .done)
        #expect(model.settings.setupCompleted)
        model.next()
        #expect(model.step == .done)
        model.back()
        #expect(model.step == .permissions)
    }

    @Test func whisperIsReadyOnlyOnceItsModelIsOnDisk() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let model = makeModel(fake)
        #expect(!model.speechRecognitionReady)
        _ = try fake.installModel(variant)
        model.models.refresh()
        #expect(model.speechRecognitionReady)
    }

    @Test func nothingDownloadsUntilTheUserAsks() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let requests = Requests()
        let model = makeModel(fake) { variant, _, _ in
            await requests.add(variant)
            try await Task.sleep(for: .seconds(10))
        }
        // Looking at the speech step starts nothing.
        #expect(model.whisperStatus == .notDownloaded)
        #expect(await requests.all.isEmpty)

        model.settings.transcriptionEngine = .speech
        model.useWhisper()
        #expect(model.settings.transcriptionEngine == .whisper)
        #expect(model.whisperStatus.isDownloading)
        for _ in 0 ..< 100 where await requests.all.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await requests.all == [variant])
        model.cancelWhisperDownload()
    }

    private actor Requests {
        var all: [String] = []
        func add(_ variant: String) { all.append(variant) }
    }
}
