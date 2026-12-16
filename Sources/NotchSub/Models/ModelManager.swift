import AppKit
import Foundation
import Observation

/// Whisper 模型管理：扫描本地模型、读取远端目录、下载（可取消）、删除、导入和清理。
///
/// 只管 NotchSub 自己下载的 Whisper CoreML 模型。磁盘是唯一事实来源，每次操作后重新扫描。
@MainActor
@Observable
final class ModelManager {
    static let shared = ModelManager(
        storage: ModelStorage(base: WhisperEngine.modelsBase),
        selectedVariant: { AppSettings.shared.modelVariant },
        endpoint: { ModelHub.endpoint(from: AppSettings.shared.modelEndpoint) }
    )

    enum Status: Equatable {
        case notDownloaded
        case downloading(Double)
        /// 下载被取消或中断，可以继续下载或删除。
        case incomplete
        case installed
        /// 设置里选中的模型。
        case inUse
    }

    struct DownloadProgress: Equatable {
        var fraction: Double
        var bytesPerSecond: Double?
    }

    /// 下载一个变体；进度回调可能来自任意线程。测试时替换成假的。
    typealias Downloader = @Sendable (
        _ variant: String, _ endpoint: String, _ progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> Void
    typealias CatalogFetcher = @Sendable (_ endpoint: String) async -> ModelHub.Catalog

    let storage: ModelStorage
    private(set) var installed: [InstalledModel] = []
    /// 还没读取过远端目录时为 `nil`。
    private(set) var catalog: ModelHub.Catalog?
    private(set) var isFetchingCatalog = false
    /// 由本管理器发起、正在进行的下载。
    private(set) var downloads: [String: DownloadProgress] = [:]
    /// 每个模型最近一次操作的错误。
    var errors: [String: String] = [:]
    private(set) var isImporting = false
    /// 下载成功后调用（参数是变体名）。
    var onDownloadFinished: ((String) -> Void)?

    private let selectedVariant: @MainActor () -> String
    private let endpoint: @MainActor () -> String
    private let downloader: Downloader
    private let fetchCatalog: CatalogFetcher
    private var tasks: [String: Task<Void, Never>] = [:]
    private var catalogTask: Task<Void, Never>?

    init(
        storage: ModelStorage,
        selectedVariant: @escaping @MainActor () -> String,
        endpoint: @escaping @MainActor () -> String,
        downloader: Downloader? = nil,
        fetchCatalog: CatalogFetcher? = nil
    ) {
        self.storage = storage
        self.selectedVariant = selectedVariant
        self.endpoint = endpoint
        self.downloader = downloader ?? { variant, endpoint, progress in
            _ = try await ModelHub.download(variant: variant, storage: storage, endpoint: endpoint, progress: progress)
        }
        self.fetchCatalog = fetchCatalog ?? { endpoint in
            await ModelHub.fetchCatalog(storage: storage, endpoint: endpoint)
        }
        refresh()
    }

    var selected: String { selectedVariant() }

    // MARK: - 列表

    /// 重新扫描磁盘。
    func refresh() {
        installed = storage.scan()
    }

    /// 读取远端目录；重复调用会取消上一次。返回的 Task 可以等待（测试用）。
    @discardableResult
    func refreshCatalog() -> Task<Void, Never> {
        catalogTask?.cancel()
        isFetchingCatalog = true
        let endpoint = endpoint()
        let fetch = fetchCatalog
        let task = Task { [weak self] in
            let catalog = await fetch(endpoint)
            guard !Task.isCancelled, let self else { return }
            self.catalog = catalog
            self.isFetchingCatalog = false
        }
        catalogTask = task
        return task
    }

    /// 可下载的变体：NotchSub 内置的几个在前，远端目录里的其余变体在后。连不上下载源时只有内置的。
    static func availableVariants(catalog: ModelHub.Catalog?) -> [String] {
        var seen = Set<String>()
        return (ModelOption.all.map(\.variant) + (catalog?.variants ?? [])).filter { seen.insert($0).inserted }
    }

    /// 已在磁盘上的模型（包括不完整的）：当前使用的在最前。
    var installedModels: [InstalledModel] {
        let selected = selected
        return installed.filter { $0.variant == selected } + installed.filter { $0.variant != selected }
    }

    /// 还没下载的可用模型。
    var downloadableVariants: [String] {
        let present = Set(installed.map(\.variant))
        return Self.availableVariants(catalog: catalog).filter { !present.contains($0) }
    }

    var totalBytes: Int64 { installed.reduce(0) { $0 + $1.sizeBytes } }

    func isRecommended(_ variant: String) -> Bool { catalog?.recommended == variant }

    func status(for variant: String) -> Status {
        if let progress = downloads[variant] { return .downloading(progress.fraction) }
        guard let model = installed.first(where: { $0.variant == variant }) else { return .notDownloaded }
        guard model.isComplete else { return .incomplete }
        return variant == selected ? .inUse : .installed
    }

    /// 设置页模型下拉框的选项：完整下载的模型，加上当前选中的（即使还没下载或已被删），保证选中项总在列表里。
    static func pickerVariants(installed: [InstalledModel], selected: String) -> [String] {
        var list = installed.filter(\.isComplete).map(\.variant)
        if !list.contains(selected) { list.insert(selected, at: 0) }
        return list
    }

    var pickerVariants: [String] { Self.pickerVariants(installed: installed, selected: selected) }

    /// 内置模型显示友好名称，其他显示变体名。
    static func displayName(for variant: String) -> String {
        ModelOption.all.first { $0.variant == variant }?.name ?? variant
    }

    /// 设置页下拉框里的一行：内置模型是名称加说明，其他模型是变体名加大小；没下载的标出"未下载"。
    func pickerLabel(for variant: String) -> String {
        let name = Self.displayName(for: variant)
        guard let model = installed.first(where: { $0.variant == variant }), model.isComplete else {
            return "\(name) — \(L("Not downloaded"))"
        }
        if let option = ModelOption.all.first(where: { $0.variant == variant }) { return "\(name) — \(option.detail)" }
        return "\(name) — \(Self.formatBytes(model.sizeBytes))"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - 下载

    func isDownloading(_ variant: String) -> Bool { tasks[variant] != nil }

    func download(_ variant: String) {
        guard tasks[variant] == nil, ModelStorage.isValidVariantName(variant) else { return }
        errors[variant] = nil
        downloads[variant] = DownloadProgress(fraction: 0)
        let endpoint = endpoint()
        let downloader = downloader
        let throttle = ProgressThrottle()
        tasks[variant] = Task { [weak self] in
            do {
                try await downloader(variant, endpoint) { progress in
                    let fraction = progress.fractionCompleted
                    let speed = progress.userInfo[.throughputKey] as? Double
                    guard throttle.shouldReport(fraction) else { return }
                    Task { @MainActor in self?.updateProgress(variant, fraction: fraction, speed: speed) }
                }
                try Task.checkCancellation()
                self?.finishDownload(variant, error: nil)
            } catch {
                self?.finishDownload(variant, error: error)
            }
        }
    }

    /// 取消下载；已下完的文件和未下完的分块留在磁盘上，可以继续下载或删除。
    func cancelDownload(_ variant: String) {
        tasks[variant]?.cancel()
    }

    private func updateProgress(_ variant: String, fraction: Double, speed: Double?) {
        // 下载结束后才到的进度更新直接丢掉。
        guard downloads[variant] != nil else { return }
        downloads[variant] = DownloadProgress(fraction: fraction, bytesPerSecond: speed)
    }

    private func finishDownload(_ variant: String, error: Error?) {
        let cancelled = tasks[variant]?.isCancelled ?? false
        tasks[variant] = nil
        downloads[variant] = nil
        refresh()
        if let error {
            if !cancelled, !Self.isCancellation(error) { errors[variant] = error.localizedDescription }
        } else {
            onDownloadFinished?(variant)
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let error = error as? URLError, error.code == .cancelled { return true }
        return false
    }

    // MARK: - 删除和清理

    /// 正在使用或正在下载的模型不能删。
    func canDelete(_ variant: String) -> Bool {
        variant != selected && tasks[variant] == nil
    }

    func delete(_ variant: String) throws {
        if variant == selected { throw ModelManagerError.inUse }
        if tasks[variant] != nil { throw ModelManagerError.downloading }
        defer { refresh() }
        try storage.delete(variant)
        errors[variant] = nil
    }

    /// "清理未使用的模型"会删除的模型：除了保留的（当前使用、正在下载的）以外的全部，包括不完整的。
    static func cleanupCandidates(installed: [InstalledModel], keeping: Set<String>) -> [InstalledModel] {
        installed.filter { !keeping.contains($0.variant) }
    }

    var cleanupCandidates: [InstalledModel] {
        Self.cleanupCandidates(installed: installed, keeping: Set(tasks.keys).union([selected]))
    }

    /// 删除所有未使用的模型，返回释放的字节数。个别删除失败记进 `errors`，其余照删。
    @discardableResult
    func cleanUp() -> Int64 {
        var freed: Int64 = 0
        for model in cleanupCandidates {
            do {
                try storage.delete(model.variant)
                freed += model.sizeBytes
            } catch {
                errors[model.variant] = error.localizedDescription
            }
        }
        refresh()
        return freed
    }

    // MARK: - 导入和 Finder

    /// 复制一个自定义模型文件夹进来（在后台线程复制），返回变体名。
    func importModel(from source: URL) async throws -> String {
        isImporting = true
        defer {
            isImporting = false
            refresh()
        }
        let storage = storage
        return try await Task.detached(priority: .userInitiated) { try storage.importModel(from: source) }.value
    }

    func reveal(_ variant: String) {
        let folder = storage.folder(for: variant)
        if FileManager.default.fileExists(atPath: folder.path) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        } else {
            revealModelsFolder()
        }
    }

    func revealModelsFolder() {
        try? FileManager.default.createDirectory(at: storage.repoFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(storage.repoFolder)
    }
}

enum ModelManagerError: LocalizedError, Equatable {
    case inUse
    case downloading

    var errorDescription: String? {
        switch self {
        case .inUse: L("This model is in use. Switch to another model before deleting it.")
        case .downloading: L("Cancel the download before deleting this model.")
        }
    }
}

/// 下载进度回调很密，只在变化超过 0.5% 或隔了 0.2 秒时才更新界面。
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction = -1.0
    private var lastTime = Date.distantPast

    func shouldReport(_ fraction: Double) -> Bool {
        lock.withLock {
            let now = Date()
            guard fraction >= 1 || fraction - lastFraction >= 0.005 || now.timeIntervalSince(lastTime) >= 0.2 else {
                return false
            }
            lastFraction = fraction
            lastTime = now
            return true
        }
    }
}
