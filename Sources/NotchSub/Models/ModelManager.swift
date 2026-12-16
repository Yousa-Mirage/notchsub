import AppKit
import Foundation
import Observation

/// Whisper model management: scans local models, reads the remote catalog, downloads (cancellable), deletes, imports, and cleans up.
///
/// Only manages the Whisper CoreML models that NotchSub downloaded itself. The disk is the single source of truth; it is rescanned after every operation.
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
        /// The download was cancelled or interrupted; it can be resumed or deleted.
        case incomplete
        case installed
        /// The model selected in Settings.
        case inUse
    }

    struct DownloadProgress: Equatable {
        var fraction: Double
        var bytesPerSecond: Double?
    }

    /// Downloads one variant; the progress callback may come from any thread. Replaced with a fake in tests.
    typealias Downloader = @Sendable (
        _ variant: String, _ endpoint: String, _ progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> Void
    typealias CatalogFetcher = @Sendable (_ endpoint: String) async -> ModelHub.Catalog

    let storage: ModelStorage
    private(set) var installed: [InstalledModel] = []
    /// `nil` until the remote catalog has been read.
    private(set) var catalog: ModelHub.Catalog?
    private(set) var isFetchingCatalog = false
    /// Downloads in progress that were started by this manager.
    private(set) var downloads: [String: DownloadProgress] = [:]
    /// The most recent error for each model.
    var errors: [String: String] = [:]
    private(set) var isImporting = false
    /// Called after a successful download (the argument is the variant name).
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

    // MARK: - Lists

    /// Rescans the disk.
    func refresh() {
        installed = storage.scan()
    }

    /// Reads the remote catalog; repeated calls cancel the previous one. The returned Task can be awaited (for tests).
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

    /// Downloadable variants: the ones built into NotchSub first, then the remaining variants from the remote catalog. Only the built-in ones when the endpoint is unreachable.
    static func availableVariants(catalog: ModelHub.Catalog?) -> [String] {
        var seen = Set<String>()
        return (ModelOption.all.map(\.variant) + (catalog?.variants ?? [])).filter { seen.insert($0).inserted }
    }

    /// Models on disk (including incomplete ones): the one currently in use comes first.
    var installedModels: [InstalledModel] {
        let selected = selected
        return installed.filter { $0.variant == selected } + installed.filter { $0.variant != selected }
    }

    /// Available models not yet downloaded.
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

    /// Options for the model picker in Settings: fully downloaded models plus the currently selected one (even if not yet downloaded or already deleted), so the selection is always in the list.
    static func pickerVariants(installed: [InstalledModel], selected: String) -> [String] {
        var list = installed.filter(\.isComplete).map(\.variant)
        if !list.contains(selected) { list.insert(selected, at: 0) }
        return list
    }

    var pickerVariants: [String] { Self.pickerVariants(installed: installed, selected: selected) }

    /// Built-in models show a friendly name; others show the variant name.
    static func displayName(for variant: String) -> String {
        ModelOption.all.first { $0.variant == variant }?.name ?? variant
    }

    /// One row in the Settings picker: built-in models show name plus description, others show variant name plus size; models not downloaded are marked "not downloaded".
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

    // MARK: - Download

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

    /// Cancels the download; fully downloaded files and unfinished chunks stay on disk and can be resumed or deleted.
    func cancelDownload(_ variant: String) {
        tasks[variant]?.cancel()
    }

    private func updateProgress(_ variant: String, fraction: Double, speed: Double?) {
        // Drop progress updates that arrive after the download has finished.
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

    // MARK: - Delete and cleanup

    /// A model that is in use or downloading cannot be deleted.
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

    /// Models that "Clean up unused models" would delete: everything except the ones kept (currently in use, downloading), including incomplete ones.
    static func cleanupCandidates(installed: [InstalledModel], keeping: Set<String>) -> [InstalledModel] {
        installed.filter { !keeping.contains($0.variant) }
    }

    var cleanupCandidates: [InstalledModel] {
        Self.cleanupCandidates(installed: installed, keeping: Set(tasks.keys).union([selected]))
    }

    /// Deletes all unused models and returns the bytes freed. Individual failures are recorded in `errors`; the rest are still deleted.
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

    // MARK: - Import and Finder

    /// Copies a custom model folder in (copied on a background thread) and returns the variant name.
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

/// Download progress callbacks are very frequent; only update the UI when the change exceeds 0.5% or 0.2 seconds have passed.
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
