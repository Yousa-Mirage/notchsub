import Foundation
import Testing
@testable import NotchSub

/// Fakes a WhisperKit model folder in a temporary directory, without touching the real model directory.
struct FakeModels {
    let base: URL
    var storage: ModelStorage { ModelStorage(base: base) }

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchsub-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    /// Writes a model folder; `components` defaults to the three required components, and `weightBytes` controls the size.
    @discardableResult
    static func writeModel(
        at folder: URL,
        components: [String] = ModelStorage.requiredComponents,
        weightBytes: Int = 64 * 1024
    ) throws -> URL {
        let fileManager = FileManager.default
        for component in components {
            let model = folder.appendingPathComponent(component, isDirectory: true)
            try fileManager.createDirectory(at: model.appendingPathComponent("weights"), withIntermediateDirectories: true)
            try Data("coreml".utf8).write(to: model.appendingPathComponent("coremldata.bin"))
            try Data("program".utf8).write(to: model.appendingPathComponent("model.mil"))
            try Data(count: weightBytes).write(to: model.appendingPathComponent("weights/weight.bin"))
        }
        try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
        return folder
    }

    @discardableResult
    func installModel(_ variant: String, components: [String] = ModelStorage.requiredComponents, weightBytes: Int = 64 * 1024) throws -> URL {
        try Self.writeModel(at: storage.folder(for: variant), components: components, weightBytes: weightBytes)
    }

    /// Simulates an interrupted download: leaves an `.incomplete` chunk in the cache.
    func writeIncompleteChunk(_ variant: String, bytes: Int = 32 * 1024) throws {
        let folder = storage.cacheFolder(for: variant).appendingPathComponent("TextDecoder.mlmodelc/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: bytes).write(to: folder.appendingPathComponent("weight.bin.0123abcd.incomplete"))
    }
}

@Suite struct ModelStorageTests {
    @Test func scanFindsCompleteAndPartialModels() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("openai_whisper-small_216MB")
        try fake.installModel("openai_whisper-base", components: ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc"])
        try fake.installModel("openai_whisper-tiny")
        try fake.writeIncompleteChunk("openai_whisper-tiny")
        // Interrupted right after starting: only the cached chunk exists, no model folder.
        try fake.writeIncompleteChunk("openai_whisper-medium")

        let models = fake.storage.scan()
        #expect(models.map(\.variant) == [
            "openai_whisper-base", "openai_whisper-medium", "openai_whisper-small_216MB", "openai_whisper-tiny",
        ])
        let byName = Dictionary(uniqueKeysWithValues: models.map { ($0.variant, $0) })
        #expect(byName["openai_whisper-small_216MB"]?.isComplete == true)
        #expect(byName["openai_whisper-base"]?.isComplete == false)
        #expect(byName["openai_whisper-tiny"]?.isComplete == false)
        #expect(byName["openai_whisper-medium"]?.isComplete == false)
        #expect(fake.storage.completeFolder(for: "openai_whisper-small_216MB") != nil)
        #expect(fake.storage.completeFolder(for: "openai_whisper-tiny") == nil)
    }

    @Test func scanIgnoresHiddenFoldersAndLooseFiles() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("openai_whisper-small")
        let repo = fake.storage.repoFolder
        try Data("{}".utf8).write(to: repo.appendingPathComponent("config.json"))
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".import-123"), withIntermediateDirectories: true)
        #expect(fake.storage.scan().map(\.variant) == ["openai_whisper-small"])
    }

    @Test func emptyComponentFoldersAreNotComplete() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let folder = fake.storage.folder(for: "shell")
        for component in ModelStorage.requiredComponents {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(component), withIntermediateDirectories: true)
        }
        #expect(ModelStorage.missingComponents(in: folder) == ModelStorage.requiredComponents)
        #expect(fake.storage.scan().first?.isComplete == false)
    }

    @Test func sizeIncludesModelAndPendingChunks() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("big", weightBytes: 1_000_000)
        try fake.installModel("small", weightBytes: 10_000)
        try fake.writeIncompleteChunk("small", bytes: 500_000)
        let byName = Dictionary(uniqueKeysWithValues: fake.storage.scan().map { ($0.variant, $0.sizeBytes) })
        let big = try #require(byName["big"])
        let small = try #require(byName["small"])
        // Three 1 MB weights, plus small files aligned to blocks.
        #expect(big >= 3_000_000 && big < 3_200_000)
        #expect(small >= 530_000 && small < 700_000)
    }

    @Test func deleteRemovesFolderAndDownloadCache() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        try fake.installModel("openai_whisper-tiny")
        try fake.writeIncompleteChunk("openai_whisper-tiny")
        try fake.installModel("openai_whisper-base")
        try fake.storage.delete("openai_whisper-tiny")
        #expect(!FileManager.default.fileExists(atPath: fake.storage.folder(for: "openai_whisper-tiny").path))
        #expect(!FileManager.default.fileExists(atPath: fake.storage.cacheFolder(for: "openai_whisper-tiny").path))
        #expect(fake.storage.scan().map(\.variant) == ["openai_whisper-base"])
    }

    @Test func deleteRejectsPathTraversal() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        for name in ["", "..", ".cache", "../models", "a/b"] {
            #expect(throws: ModelStorageError.invalidName(name)) { try fake.storage.delete(name) }
        }
    }

    @Test func importCopiesValidFolderUnderUniqueName() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let source = try FakeModels.writeModel(at: fake.base.appendingPathComponent("outside/my-whisper", isDirectory: true))
        let first = try fake.storage.importModel(from: source)
        let second = try fake.storage.importModel(from: source)
        #expect(first == "my-whisper")
        #expect(second == "my-whisper-2")
        #expect(fake.storage.completeFolder(for: first) != nil)
        #expect(fake.storage.completeFolder(for: second) != nil)
        // The original folder is kept and the temporary folder does not linger.
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(fake.storage.scan().map(\.variant) == ["my-whisper", "my-whisper-2"])
    }

    @Test func importRejectsIncompleteOrMisplacedFolders() throws {
        let fake = try FakeModels()
        defer { fake.remove() }
        let partial = try FakeModels.writeModel(
            at: fake.base.appendingPathComponent("outside/partial", isDirectory: true),
            components: ["AudioEncoder.mlmodelc"]
        )
        #expect(throws: ModelStorageError.missingComponents(["TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"])) {
            try fake.storage.importModel(from: partial)
        }
        #expect(throws: ModelStorageError.notAFolder) {
            try fake.storage.validateImport(fake.base.appendingPathComponent("missing"))
        }
        let installed = try fake.installModel("openai_whisper-tiny")
        #expect(throws: ModelStorageError.alreadyInModelsFolder) { try fake.storage.validateImport(installed) }
        #expect(fake.storage.scan().map(\.variant) == ["openai_whisper-tiny"])
    }

    @Test func sanitizesImportedNames() {
        #expect(ModelStorage.sanitizedName("  .hidden ") == "hidden")
        #expect(ModelStorage.sanitizedName("a:b") == "a-b")
        #expect(ModelStorage.sanitizedName("...") == "custom-model")
    }
}
