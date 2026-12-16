import Foundation
import WhisperKit

/// Everything that talks to Hugging Face (or a mirror): download endpoint, model catalog, downloads, and tokenizer prefetch.
enum ModelHub {
    static let defaultEndpoint = Constants.defaultRemoteEndpoint
    /// A Hugging Face mirror commonly used in mainland China.
    static let mirrorEndpoint = "https://hf-mirror.com"

    /// Normalizes the user-entered download endpoint into an address WhisperKit can use: empty falls back to the official endpoint, a missing scheme gets `https://`, and a trailing `/` is removed.
    /// Returns `nil` for an unparsable address (WhisperKit force-unwraps the URL internally, so a bad address must never be passed in).
    static func normalizedEndpoint(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return defaultEndpoint }
        if !value.contains("://") { value = "https://" + value }
        while value.hasSuffix("/") { value.removeLast() }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false
        else { return nil }
        return value
    }

    /// The endpoint actually used: falls back to the official endpoint when the setting is invalid.
    static func endpoint(from setting: String) -> String {
        normalizedEndpoint(setting) ?? defaultEndpoint
    }

    // MARK: - Download

    /// Downloads one model variant (already downloaded files are skipped, interrupted chunks are resumed), then prefetches the tokenizer. Returns the model folder.
    ///
    /// Cancel the calling Task to cancel the download; unfinished chunks stay in the cache and resume next time.
    static func download(
        variant: String,
        storage: ModelStorage,
        endpoint: String,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> URL {
        let folder = try await WhisperKit.download(
            variant: variant,
            downloadBase: storage.base,
            from: ModelStorage.repo,
            endpoint: endpoint,
            progressCallback: progress
        )
        try Task.checkCancellation()
        await prefetchTokenizer(into: folder, variant: variant, endpoint: endpoint)
        return folder
    }

    // MARK: - Tokenizer

    /// WhisperKit downloads the tokenizer separately when loading a model, but that step ignores the custom endpoint (it only honors the `HF_ENDPOINT` environment variable),
    /// so users on a mirror get stuck there. Here we use the same endpoint to put the tokenizer ahead of time where WhisperKit looks for it inside the model folder
    /// (`<model>/models/openai/whisper-*/`); the model then carries its own tokenizer, loading needs no network, and deleting the model removes it too.
    /// Best effort: on failure nothing happens and WhisperKit downloads it itself.
    static func prefetchTokenizer(into modelFolder: URL, variant: String, endpoint: String) async {
        guard let repoId = tokenizerRepo(for: variant), !hasTokenizer(in: modelFolder, variant: variant) else { return }
        let hub = HubApiWrapper(downloadBase: modelFolder, endpoint: endpoint)
        _ = try? await hub.snapshot(
            from: HubApiWrapper.Repo(id: repoId),
            matching: ["config.json", "tokenizer.json", "tokenizer_config.json"]
        )
    }

    static func hasTokenizer(in modelFolder: URL, variant: String) -> Bool {
        if FileManager.default.fileExists(atPath: modelFolder.appendingPathComponent("tokenizer.json").path) { return true }
        guard let repoId = tokenizerRepo(for: variant) else { return false }
        let folder = HubApiWrapper(downloadBase: modelFolder).localRepoLocation(HubApiWrapper.Repo(id: repoId))
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("tokenizer.json").path)
    }

    /// Infers the tokenizer repo WhisperKit will use from the variant name (mirrors WhisperKit's internal `tokenizerNameForVariant`).
    /// A wrong guess is harmless: WhisperKit downloads it itself if it can't find it.
    static func tokenizerRepo(for variant: String) -> String? {
        let name = variant.lowercased()
        if name.contains("large-v3") || name.contains("turbo") { return "openai/whisper-large-v3" }
        if name.contains("large-v2") { return "openai/whisper-large-v2" }
        if name.contains("large") { return "openai/whisper-large" }
        for size in ["medium", "small", "base", "tiny"] where name.contains(size) {
            return name.contains("\(size).en") ? "openai/whisper-\(size).en" : "openai/whisper-\(size)"
        }
        return nil
    }

    // MARK: - Model catalog

    /// Remote model catalog: the variants in the repo that this machine supports, plus the default model WhisperKit recommends for this Mac.
    struct Catalog: Equatable, Sendable {
        var variants: [String]
        var recommended: String?
        /// Could not reach the endpoint; the built-in list is in use.
        var isFallback: Bool
    }

    /// Reads WhisperKit's model support table (`config.json`) from the endpoint. When unreachable, WhisperKit falls back to its built-in table,
    /// so only the few models built into NotchSub are listed, and the recommended model still comes from the built-in table.
    static func fetchCatalog(storage: ModelStorage, endpoint: String, timeout: Duration = .seconds(20)) async -> Catalog {
        let deviceName = WhisperKit.deviceName()
        let remote = await withTimeout(timeout) {
            await WhisperKit.fetchModelSupportConfig(from: ModelStorage.repo, downloadBase: storage.base, endpoint: endpoint)
        }
        guard let remote, remote.repoName != Constants.fallbackModelSupportConfig.repoName else {
            let support = Constants.fallbackModelSupportConfig.modelSupport(for: deviceName)
            return Catalog(variants: [], recommended: support.default, isFallback: true)
        }
        let support = remote.modelSupport(for: deviceName)
        return Catalog(variants: support.supported, recommended: support.default, isFallback: false)
    }

    /// Returns `nil` on timeout (and cancels the request still in flight).
    private static func withTimeout<T: Sendable>(
        _ timeout: Duration, _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
