import Foundation
import WhisperKit

/// 和 Hugging Face（或镜像）打交道的部分：下载源、模型目录、下载和分词器预取。
enum ModelHub {
    static let defaultEndpoint = Constants.defaultRemoteEndpoint
    /// 国内常用的 Hugging Face 镜像。
    static let mirrorEndpoint = "https://hf-mirror.com"

    /// 把用户填写的下载源整理成 WhisperKit 能用的地址：空的用官方地址，缺协议补 `https://`，去掉结尾的 `/`。
    /// 无法解析的地址返回 `nil`（WhisperKit 内部会强制解包 URL，不能把坏地址传进去）。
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

    /// 实际使用的下载源：设置无效时退回官方地址。
    static func endpoint(from setting: String) -> String {
        normalizedEndpoint(setting) ?? defaultEndpoint
    }

    // MARK: - 下载

    /// 下载一个模型变体（已下载的文件会跳过，中断的分块会续传），然后预取分块器。返回模型文件夹。
    ///
    /// 取消调用它的 Task 即可取消下载；未下完的分块留在缓存里，下次继续。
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

    // MARK: - 分词器

    /// WhisperKit 加载模型时会另外下载分词器，但那一步不走自定义下载源（只认 `HF_ENDPOINT` 环境变量），
    /// 用镜像的用户会卡在这里。这里用同一个下载源，把分词器提前放进模型文件夹里 WhisperKit 会查找的位置
    /// （`<模型>/models/openai/whisper-*/`），模型从此自带分词器，加载时不用联网，删模型时一起删掉。
    /// 尽力而为：失败时什么都不做，交给 WhisperKit 自己下载。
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

    /// 由变体名推测 WhisperKit 会用的分词器仓库（对应 WhisperKit 内部的 `tokenizerNameForVariant`）。
    /// 推测错了也无妨：WhisperKit 找不到时会自己下载。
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

    // MARK: - 模型目录

    /// 远端模型目录：仓库里本机支持的变体，加上 WhisperKit 给这台 Mac 推荐的默认模型。
    struct Catalog: Equatable, Sendable {
        var variants: [String]
        var recommended: String?
        /// 没连上下载源，用的是内置列表。
        var isFallback: Bool
    }

    /// 从下载源读取 WhisperKit 的模型支持表（`config.json`）。连不上时 WhisperKit 会退回内置表，
    /// 这时只列出 NotchSub 内置的几个模型，推荐模型仍按内置表给出。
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

    /// 超时返回 `nil`（并取消仍在进行的请求）。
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
