import Foundation

/// 磁盘上的一个 Whisper 模型（完整的或下了一半的）。
struct InstalledModel: Identifiable, Hashable, Sendable {
    let variant: String
    /// 模型文件夹（下载刚开始时可能还不存在，只有缓存里的分块）。
    let folder: URL
    /// 模型文件夹加上它的下载缓存（未下完的分块）在磁盘上占用的字节数。
    let sizeBytes: Int64
    /// 三个必需的 CoreML 模型齐全，且没有未下完的分块。
    let isComplete: Bool

    var id: String { variant }
}

/// Whisper 模型的磁盘布局。磁盘是唯一事实来源：不另存清单，每次都重新扫描。
///
/// 沿用 WhisperKit 下载时的目录结构：
/// - 模型：`<base>/models/argmaxinc/whisperkit-coreml/<变体>/`
/// - 下载元数据和未下完的分块（`*.incomplete`）：`<仓库目录>/.cache/huggingface/download/<变体>/`
///
/// 导入的自定义模型也放进仓库目录，和下载的模型一视同仁。
struct ModelStorage: Sendable {
    static let repo = "argmaxinc/whisperkit-coreml"
    /// WhisperKit 加载时必需的三个 CoreML 模型。
    static let requiredComponents = ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"]

    /// 应用数据目录（真实环境是 `WhisperEngine.modelsBase`，测试时传临时目录）。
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

    /// 完整可用的模型文件夹；缺文件或还有未下完的分块时返回 `nil`。
    func completeFolder(for variant: String) -> URL? {
        guard Self.isValidVariantName(variant) else { return nil }
        let folder = folder(for: variant)
        guard Self.missingComponents(in: folder).isEmpty, !hasPendingDownload(variant) else { return nil }
        return folder
    }

    /// 下载缓存里还有 `*.incomplete` 分块：下载被取消或中断过，模型不完整。
    func hasPendingDownload(_ variant: String) -> Bool {
        Self.files(under: cacheFolder(for: variant)).contains { $0.lastPathComponent.hasSuffix(".incomplete") }
    }

    // MARK: - 扫描

    /// 扫描仓库目录，按名字排序返回所有模型。只在缓存里有分块的（刚开始下载就中断的）也算作不完整的模型。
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

    // MARK: - 删除

    /// 删除模型文件夹和它的下载缓存。调用方负责检查模型是否正在使用。
    func delete(_ variant: String) throws {
        guard Self.isValidVariantName(variant) else { throw ModelStorageError.invalidName(variant) }
        let fileManager = FileManager.default
        for url in [folder(for: variant), cacheFolder(for: variant)] where fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    // MARK: - 导入

    /// 检查文件夹是不是可以直接加载的 WhisperKit 模型，不是就抛出说明缺了什么的错误。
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

    /// 把自定义模型文件夹复制进仓库目录，返回它的变体名（文件夹名，重名时加 `-2`、`-3`…）。
    ///
    /// 先复制到隐藏的临时文件夹再改名，复制到一半时扫描不会把它当成模型。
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

    /// 由文件夹名得到一个不和已有模型（包括下了一半的）重名的变体名。
    func availableVariantName(for proposed: String) -> String {
        let name = Self.sanitizedName(proposed)
        let taken = Set(Self.subfolders(of: repoFolder)).union(Self.subfolders(of: downloadCacheFolder))
        guard taken.contains(name) else { return name }
        var index = 2
        while taken.contains("\(name)-\(index)") { index += 1 }
        return "\(name)-\(index)"
    }

    // MARK: - 工具

    /// 变体名必须是单个、非隐藏的路径组件，防止删除或导入时越出仓库目录。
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

    /// 文件夹里缺少的必需组件。一个 `.mlmodelc` 至少要有 `coremldata.bin` 和网络描述
    /// （ML Program 的 `model.mil` 或旧格式的 `model.espresso.net`），只有空壳文件夹不算。
    static func missingComponents(in folder: URL) -> [String] {
        let fileManager = FileManager.default
        return requiredComponents.filter { component in
            let model = folder.appendingPathComponent(component, isDirectory: true)
            let has = { (name: String) in fileManager.fileExists(atPath: model.appendingPathComponent(name).path) }
            return !(has("coremldata.bin") && (has("model.mil") || has("model.espresso.net")))
        }
    }

    /// 非隐藏的子文件夹名。
    static func subfolders(of folder: URL) -> [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        return contents
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
    }

    /// 文件夹下所有普通文件（递归，包括隐藏文件）。
    static func files(under folder: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        ) else { return [] }
        return enumerator.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    /// 文件夹在磁盘上实际占用的字节数；不存在时为 0。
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
        case let .invalidName(name): L("Invalid model name: %@", name)
        case .notAFolder: L("Choose a folder that contains a WhisperKit CoreML model.")
        case .alreadyInModelsFolder: L("This folder is already in NotchSub’s models folder.")
        case let .missingComponents(names): L("This folder is not a complete WhisperKit model. Missing: %@", names.joined(separator: ", "))
        }
    }
}
