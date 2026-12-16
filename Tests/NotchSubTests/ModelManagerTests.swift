import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct ModelManagerTests {
    private static let offline: ModelManager.CatalogFetcher = { _ in
        ModelHub.Catalog(variants: [], recommended: "openai_whisper-base", isFallback: true)
    }

    private func makeManager(
        _ fake: FakeModels,
        selected: String = "openai_whisper-small_216MB",
        downloader: ModelManager.Downloader? = nil,
        fetchCatalog: ModelManager.CatalogFetcher? = nil
    ) -> ModelManager {
        ModelManager(
            storage: fake.storage,
            selectedVariant: { selected },
            endpoint: { "https://example.invalid" },
            downloader: downloader ?? { _, _, _ in throw URLError(.notConnectedToInternet) },
            fetchCatalog: fetchCatalog ?? Self.offline
        )
    }

    @Test func statusReflectsDisk() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("openai_whisper-small_216MB")
        try fake.installModel("openai_whisper-base")
        try fake.installModel("openai_whisper-tiny")
        try fake.writeIncompleteChunk("openai_whisper-tiny")
        let manager = makeManager(fake)
        #expect(manager.status(for: "openai_whisper-small_216MB") == .inUse)
        #expect(manager.status(for: "openai_whisper-base") == .installed)
        #expect(manager.status(for: "openai_whisper-tiny") == .incomplete)
        #expect(manager.status(for: "openai_whisper-medium") == .notDownloaded)
        #expect(manager.installedModels.first?.variant == "openai_whisper-small_216MB")
        #expect(manager.totalBytes == manager.installed.reduce(0) { $0 + $1.sizeBytes })
    }

    @Test func refusesToDeleteSelectedModel() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("openai_whisper-small_216MB")
        try fake.installModel("openai_whisper-base")
        let manager = makeManager(fake)
        #expect(!manager.canDelete("openai_whisper-small_216MB"))
        #expect(throws: ModelManagerError.inUse) { try manager.delete("openai_whisper-small_216MB") }
        #expect(fake.storage.completeFolder(for: "openai_whisper-small_216MB") != nil)
        try manager.delete("openai_whisper-base")
        #expect(manager.installed.map(\.variant) == ["openai_whisper-small_216MB"])
    }

    @Test func cleanupKeepsSelectedAndDownloadingModels() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        for variant in ["openai_whisper-small_216MB", "openai_whisper-base", "custom", "openai_whisper-tiny"] {
            try fake.installModel(variant)
        }
        try fake.writeIncompleteChunk("openai_whisper-tiny")
        let manager = makeManager(fake, downloader: { _, _, _ in
            try await Task.sleep(for: .seconds(60))
        })
        manager.download("openai_whisper-tiny")
        #expect(Set(manager.cleanupCandidates.map(\.variant)) == ["openai_whisper-base", "custom"])
        let expected = manager.cleanupCandidates.reduce(0) { $0 + $1.sizeBytes }
        #expect(manager.cleanUp() == expected)
        #expect(Set(manager.installed.map(\.variant)) == ["openai_whisper-small_216MB", "openai_whisper-tiny"])
        manager.cancelDownload("openai_whisper-tiny")

        let pure = ModelManager.cleanupCandidates(installed: manager.installed, keeping: ["openai_whisper-small_216MB"])
        #expect(pure.map(\.variant) == ["openai_whisper-tiny"])
    }

    @Test func downloadReportsProgressAndFinishes() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let storage = fake.storage
        let manager = makeManager(fake, downloader: { variant, endpoint, progress in
            #expect(endpoint == "https://example.invalid")
            let total = Progress(totalUnitCount: 2)
            total.completedUnitCount = 1
            progress(total)
            try FakeModels.writeModel(at: storage.folder(for: variant))
            total.completedUnitCount = 2
            progress(total)
        })
        var finished: [String] = []
        manager.onDownloadFinished = { finished.append($0) }
        manager.download("openai_whisper-base")
        #expect(manager.isDownloading("openai_whisper-base"))
        if case .downloading = manager.status(for: "openai_whisper-base") {} else { Issue.record("not downloading") }
        try await waitUntil { !manager.isDownloading("openai_whisper-base") }
        #expect(finished == ["openai_whisper-base"])
        #expect(manager.status(for: "openai_whisper-base") == .installed)
        #expect(manager.errors.isEmpty)
    }

    @Test func cancelledDownloadLeavesNoError() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let storage = fake.storage
        let manager = makeManager(fake, downloader: { variant, _, _ in
            try FakeModels.writeModel(at: storage.folder(for: variant), components: ["AudioEncoder.mlmodelc"])
            try await Task.sleep(for: .seconds(60))
        })
        manager.download("openai_whisper-base")
        try await Task.sleep(for: .milliseconds(50))
        #expect(!manager.canDelete("openai_whisper-base"))
        #expect(throws: ModelManagerError.downloading) { try manager.delete("openai_whisper-base") }
        manager.cancelDownload("openai_whisper-base")
        try await waitUntil { !manager.isDownloading("openai_whisper-base") }
        #expect(manager.errors.isEmpty)
        #expect(manager.status(for: "openai_whisper-base") == .incomplete)
    }

    @Test func failedDownloadRecordsError() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let manager = makeManager(fake)
        manager.download("openai_whisper-base")
        try await waitUntil { !manager.isDownloading("openai_whisper-base") }
        #expect(manager.errors["openai_whisper-base"] != nil)
        #expect(manager.status(for: "openai_whisper-base") == .notDownloaded)
    }

    @Test func catalogFallsBackToBuiltInModels() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let manager = makeManager(fake)
        #expect(manager.catalog == nil)
        #expect(manager.downloadableVariants == ModelOption.all.map(\.variant))
        await manager.refreshCatalog().value
        #expect(manager.catalog?.isFallback == true)
        #expect(manager.downloadableVariants == ModelOption.all.map(\.variant))
        #expect(manager.isRecommended("openai_whisper-base"))
    }

    @Test func catalogMergesRemoteVariantsAfterBuiltIns() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("openai_whisper-small_216MB")
        let manager = makeManager(fake, fetchCatalog: { _ in
            ModelHub.Catalog(
                variants: ["openai_whisper-tiny", "openai_whisper-small_216MB", "openai_whisper-large-v3-v20240930_turbo"],
                recommended: "openai_whisper-large-v3-v20240930_turbo",
                isFallback: false
            )
        })
        await manager.refreshCatalog().value
        #expect(manager.downloadableVariants == [
            "openai_whisper-large-v3-v20240930_turbo_632MB",
            "openai_whisper-large-v3-v20240930_turbo",
            "openai_whisper-tiny",
        ])
        #expect(manager.isRecommended("openai_whisper-large-v3-v20240930_turbo"))
    }

    @Test func pickerKeepsMissingSelectionVisible() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("openai_whisper-base")
        try fake.installModel("openai_whisper-tiny", components: ["AudioEncoder.mlmodelc"])
        let manager = makeManager(fake, selected: "openai_whisper-large-v3-v20240930_turbo_632MB")
        #expect(manager.pickerVariants == ["openai_whisper-large-v3-v20240930_turbo_632MB", "openai_whisper-base"])
        let installed = fake.storage.scan()
        #expect(ModelManager.pickerVariants(installed: installed, selected: "openai_whisper-base") == ["openai_whisper-base"])
    }

    @Test func importsCustomFolder() async throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let source = try FakeModels.writeModel(at: fake.base.appendingPathComponent("outside/whisper-zh", isDirectory: true))
        let manager = makeManager(fake)
        let variant = try await manager.importModel(from: source)
        #expect(variant == "whisper-zh")
        #expect(manager.status(for: "whisper-zh") == .installed)
        #expect(!manager.isImporting)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
}
