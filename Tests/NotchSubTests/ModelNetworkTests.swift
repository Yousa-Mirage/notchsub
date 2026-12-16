import Foundation
import Testing
@testable import NotchSub

/// Downloads the smallest model over the real network into a temporary directory. Skipped by default: `NOTCHSUB_NETWORK_TESTS=1 swift test --filter ModelNetworkTests`
/// Set the download source with `NOTCHSUB_TEST_ENDPOINT=https://hf-mirror.com`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["NOTCHSUB_NETWORK_TESTS"] == "1"), .serialized)
struct ModelNetworkTests {
    private let variant = "openai_whisper-tiny"
    private var endpoint: String {
        ModelHub.endpoint(from: ProcessInfo.processInfo.environment["NOTCHSUB_TEST_ENDPOINT"] ?? "")
    }

    @Test func fetchesRemoteCatalog() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let catalog = await ModelHub.fetchCatalog(storage: fake.storage, endpoint: endpoint)
        #expect(!catalog.isFallback)
        #expect(catalog.variants.contains(variant))
        #expect(catalog.recommended != nil)
    }

    @Test func downloadsCancelsResumesAndDeletesTinyModel() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let storage = fake.storage

        // Start, then cancel: leaves an incomplete model behind.
        let started = Progress()
        let task = Task {
            try await ModelHub.download(variant: variant, storage: storage, endpoint: endpoint) { progress in
                started.completedUnitCount = progress.fractionCompleted > 0 ? 1 : 0
            }
        }
        for _ in 0 ..< 300 where started.completedUnitCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        _ = try? await task.value
        #expect(storage.completeFolder(for: variant) == nil)

        // Resume downloading to completion; the tokenizer is placed into the model folder as well.
        let folder = try await ModelHub.download(variant: variant, storage: storage, endpoint: endpoint) { _ in }
        #expect(folder.standardizedFileURL == storage.folder(for: variant).standardizedFileURL)
        #expect(storage.completeFolder(for: variant) != nil)
        #expect(ModelHub.hasTokenizer(in: folder, variant: variant))
        let model = try #require(storage.scan().first { $0.variant == variant })
        #expect(model.isComplete)
        #expect(model.sizeBytes > 10_000_000)

        try storage.delete(variant)
        #expect(storage.scan().isEmpty)
    }
}
