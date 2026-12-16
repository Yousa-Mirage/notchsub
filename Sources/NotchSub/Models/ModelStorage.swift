import Foundation

/// A Whisper model on disk (complete or half-downloaded).
struct InstalledModel: Identifiable, Hashable, Sendable {
    let variant: String
    /// The model folder (may not exist yet right after a download starts, when only cached chunks exist).
    let folder: URL
    /// Bytes on disk used by the model folder plus its download cache (unfinished chunks).
    let sizeBytes: Int64
    /// All three required CoreML models are present and there are no unfinished chunks.
    let isComplete: Bool

    var id: String { variant }
}

/// Disk layout of Whisper models. The disk is the single source of truth: no separate manifest is kept, and it is rescanned every time.
///
/// Follows the directory structure WhisperKit uses when downloading:
/// - Model: `<base>/models/argmaxinc/whisperkit-coreml/<variant>/`
/// - Download metadata and unfinished chunks (`*.incomplete`): `<repo dir>/.cache/huggingface/download/<variant>/`
///
/// Imported custom models are also placed in the repo directory and treated the same as downloaded ones.
struct ModelStorage: Sendable {
    /// The app's own model storage.
    static var standard: ModelStorage { ModelStorage(base: AppPaths.applicationSupport) }

    static let repo = "argmaxinc/whisperkit-coreml"
    /// The three CoreML models WhisperKit requires when loading.
    static let requiredComponents = ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"]

    /// App data directory (`AppPaths.applicationSupport` in production; tests pass a temporary directory).
    let base: URL

    var repoFolder: URL {
        base.appendingPathComponent("models/\(Self.repo)", isDirectory: true)
    }

    var downloadCacheFolder: URL {
        repoFolder.appendingPathComponent(".cache/huggingface/download", isDirectory: true)
    }

    func folder(for variant: String) -> URL {
        repoFolder.appendingPathComponent(variant, isDirectory: true)
    }

    func cacheFolder(for variant: String) -> URL {
        downloadCacheFolder.appendingPathComponent(variant, isDirectory: true)
    }

    /// The fully usable model folder; returns `nil` if files are missing or unfinished chunks remain.
    func completeFolder(for variant: String) -> URL? {
        guard Self.isValidVariantName(variant) else { return nil }
        let folder = folder(for: variant)
        guard Self.missingComponents(in: folder).isEmpty, !hasPendingDownload(variant) else { return nil }
        return folder
    }

    /// The download cache still has `*.incomplete` chunks: the download was cancelled or interrupted and the model is incomplete.
    func hasPendingDownload(_ variant: String) -> Bool {
        Self.files(under: cacheFolder(for: variant)).contains { $0.lastPathComponent.hasSuffix(".incomplete") }
    }

    // MARK: - Scan

    /// Scans the repo directory and returns all models sorted by name. A variant with only cached chunks (interrupted right after starting to download) also counts as an incomplete model.
    func scan() -> [InstalledModel] {
        var variants = Set(Self.subfolders(of: repoFolder))
        variants.formUnion(Self.subfolders(of: downloadCacheFolder).filter(hasPendingDownload))
        return variants
            .map { variant in
                let folder = folder(for: variant)
                return InstalledModel(
                    variant: variant,
                    folder: folder,
                    sizeBytes: Self.allocatedSize(of: folder) + Self.allocatedSize(of: cacheFolder(for: variant)),
                    isComplete: completeFolder(for: variant) != nil
                )
            }
            .sorted { $0.variant.localizedStandardCompare($1.variant) == .orderedAscending }
    }

    // MARK: - Delete

    /// Deletes the model folder and its download cache. The caller is responsible for checking that the model is not in use.
    func delete(_ variant: String) throws {
        guard Self.isValidVariantName(variant) else { throw ModelStorageError.invalidName(variant) }
        let fileManager = FileManager.default
        for url in [folder(for: variant), cacheFolder(for: variant)] where fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    // MARK: - Import

    /// Checks whether the folder is a WhisperKit model that can be loaded directly; if not, throws an error explaining what is missing.
    func validateImport(_ source: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ModelStorageError.notAFolder
        }
        let resolved = source.standardizedFileURL.resolvingSymlinksInPath().path
        let repo = repoFolder.standardizedFileURL.resolvingSymlinksInPath().path
        if resolved == repo || resolved.hasPrefix(repo + "/") {
            throw ModelStorageError.alreadyInModelsFolder
        }
        let missing = Self.missingComponents(in: source)
        if !missing.isEmpty { throw ModelStorageError.missingComponents(missing) }
    }

    /// Copies a custom model folder into the repo directory and returns its variant name (the folder name, with `-2`, `-3`… appended on a name clash).
    ///
    /// Copies to a hidden temporary folder first and then renames, so a scan never mistakes a half-copied folder for a model.
    @discardableResult
    func importModel(from source: URL) throws -> String {
        try validateImport(source)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: repoFolder, withIntermediateDirectories: true)
        let variant = availableVariantName(for: source.lastPathComponent)
        let staging = repoFolder.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.copyItem(at: source, to: staging)
            try fileManager.moveItem(at: staging, to: folder(for: variant))
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
        return variant
    }

    /// Derives a variant name from a folder name that doesn't clash with an existing model (including half-downloaded ones).
    func availableVariantName(for proposed: String) -> String {
        let name = Self.sanitizedName(proposed)
        let taken = Set(Self.subfolders(of: repoFolder)).union(Self.subfolders(of: downloadCacheFolder))
        guard taken.contains(name) else { return name }
        var index = 2
        while taken.contains("\(name)-\(index)") { index += 1 }
        return "\(name)-\(index)"
    }

    // MARK: - Utilities

    /// The variant name must be a single, non-hidden path component, to prevent deleting or importing outside the repo directory.
    static func isValidVariantName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":")
    }

    static func sanitizedName(_ name: String) -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        return cleaned.isEmpty ? "custom-model" : cleaned
    }

    /// The required components missing from the folder. A `.mlmodelc` needs at least `coremldata.bin` and a network description
    /// (`model.mil` for ML Program or `model.espresso.net` for the legacy format); an empty shell folder doesn't count.
    static func missingComponents(in folder: URL) -> [String] {
        let fileManager = FileManager.default
        return requiredComponents.filter { component in
            let model = folder.appendingPathComponent(component, isDirectory: true)
            let has = { (name: String) in fileManager.fileExists(atPath: model.appendingPathComponent(name).path) }
            return !(has("coremldata.bin") && (has("model.mil") || has("model.espresso.net")))
        }
    }

    /// Names of non-hidden subfolders.
    static func subfolders(of folder: URL) -> [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        return contents
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
    }

    /// All regular files under the folder (recursive, including hidden files).
    static func files(under folder: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        ) else { return [] }
        return enumerator.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    /// Bytes the folder actually occupies on disk; 0 if it doesn't exist.
    static func allocatedSize(of folder: URL) -> Int64 {
        files(under: folder).reduce(Int64(0)) { total, file in
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            return total + Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
    }
}

enum ModelStorageError: LocalizedError, Equatable {
    case invalidName(String)
    case notAFolder
    case alreadyInModelsFolder
    case missingComponents([String])

    var errorDescription: String? {
        switch self {
        case let .invalidName(name): String(localized: "Invalid model name: \(name)")
        case .notAFolder: String(localized: "Choose a folder that contains a WhisperKit CoreML model.")
        case .alreadyInModelsFolder: String(localized: "This folder is already in NotchSub’s models folder.")
        case let .missingComponents(names): String(localized: "This folder is not a complete WhisperKit model. Missing: \(names.joined(separator: ", "))")
        }
    }
}
