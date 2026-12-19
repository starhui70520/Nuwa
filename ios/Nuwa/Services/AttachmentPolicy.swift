/// 模块职责：定义聊天附件上传、内联传输与视觉展开的分渠道字节配额策略（`AttachmentPolicy`）、明确拒收错误归因（`AttachmentDeliveryError`）、请求级凭据作用域快照（`AttachmentRequestContext`）以及远端 `serverId` 精确回写与失效重传候选筛选工具。
/// 调用链与依赖：由 `ChatStore`、`DraftStore` 与 `AIClient+AttachmentDelivery` 调用，依赖 `AttachmentStore` 的文件类型分类与 `AIClient.providerScope` 作用域指纹。
/// 核心约束与不变量：仅服务端明确拒绝附件的错误才允许转化为 `AttachmentDeliveryError` 以回滚恢复已消费的输入草稿（超时或网络中断严禁回滚草稿以防重复扣费/重发）；远端上传成功拿到的 `serverId` 必须通过 `AttachmentUploadKey` 四元组精确匹配回写，防止归档导入产生的同 `id` 兄弟分支消息串改引用。

import Foundation

/// 标识特定附件因渠道限制、体积超限或引用失效而未能投递的本地化错误。
struct AttachmentDeliveryError: LocalizedError {
    let fileName: String
    let reason: String
    var errorDescription: String? { "附件「\(fileName)」未发送，\(reason)" }

    /// 将 `AIClientError` 中明确归因于本轮附件被模型/渠道拒收的错误映射为 `AttachmentDeliveryError`（用于安全恢复输入栏附件草稿）；普通网络超时返回 `nil`。
    static func rejection(_ error: Error, current: [FileAttachment]) -> Self? {
        if let delivery = error as? Self { return delivery }
        guard let client = error as? AIClientError, !current.isEmpty else { return nil }
        let files: [FileAttachment]
        let reason: String
        switch client {
        case .openAIModelFileUnsupported, .openAIFileBlockRejected, .openAIFilesUnsupported:
            files = current
            reason = "当前模型不接受该附件，请切换渠道或移除后重试"
        case .invalidatedFiles(let ids, _):
            files = current.filter { file in file.serverId.map(ids.contains) == true }
            reason = "文件引用已失效，请重新选择"
        case .tooManyImages(let cap, _):
            files = Array(current.filter(\.isImage).dropFirst(max(0, cap)))
            reason = "本轮图片数量超过渠道限制"
        default:
            return nil
        }
        guard !files.isEmpty else { return nil }
        return Self(fileName: files.map(\.name).joined(separator: "、"), reason: reason)
    }
}

/// 区分文件挑选上限、RankAI 渠道常规文件放宽上限（50 MiB）与单图视觉展开上限（20 MiB）的附件尺寸校验与流式限额读取策略。
struct AttachmentPolicy: Equatable, Sendable {
    static let mib = 1_048_576
    static let standard = AttachmentPolicy(baseURL: "", useAccount: false)
    private let isRankAI: Bool

    init(baseURL: String, useAccount: Bool) {
        let url = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        isRankAI = !useAccount && url?.scheme?.lowercased() == "https"
            && url?.host?.lowercased() == "api.rankai.rankchord.com"
            && (url?.port == nil || url?.port == 443) && url?.user == nil && url?.password == nil
    }

    @MainActor init(settings: SettingsStore) {
        self.init(baseURL: settings.effectiveBaseUrl, useAccount: settings.isUsingDeepSeekAccount)
    }

    /// 返回指定文件名与图片标记在当前渠道下允许的最大字节数（验证通过的 `api.rankai.rankchord.com` HTTPS 常规文档放宽至 50 MiB）。
    func byteLimit(name: String, isImage: Bool) -> Int {
        if isRankAI, !isImage, AttachmentStore.isRegularChatFile(name) { return 50 * Self.mib }
        return (AttachmentStore.uploadPurpose(fileName: name, isImage: isImage) == "user_data"
                ? AttachmentStore.maxUserDataSizeMB : AttachmentStore.maxSizeMB) * Self.mib
    }

    /// 校验附件字节数非空且不超过当前渠道单文件字节上限。
    func validate(name: String, isImage: Bool, bytes: Int) throws {
        let limit = byteLimit(name: name, isImage: isImage)
        guard bytes > 0 else { throw AttachmentDeliveryError(fileName: name, reason: "文件为空，请重新选择") }
        guard bytes <= limit else {
            throw AttachmentDeliveryError(fileName: name, reason: "当前渠道单文件上限为 \(limit / Self.mib) MiB")
        }
    }

    /// 发送前投递校验：除基础渠道上限外，对 RankAI 渠道额外强制校验归一化后的单张图片不超过 20 MiB 视觉展开上限。
    func validateForDelivery(name: String, isImage: Bool, bytes: Int) throws {
        try validate(name: name, isImage: isImage, bytes: bytes)
        if isRankAI && isImage && bytes > 20 * Self.mib {
            throw AttachmentDeliveryError(fileName: name, reason: "处理后的图片超过 RankAI 单图展开上限 20 MiB，请缩小图片后重试")
        }
    }

    /// 按 256KB 分块流式限额读取本地或云盘文件字节（防御缺失 `fileSize` 元数据或读取期间持续增长的文件源撑爆内存，并响应协程取消）。
    func read(_ url: URL, name: String, isImage: Bool, tighterLimit: Int? = nil) throws -> Data {
        let limit = min(byteLimit(name: name, isImage: isImage), tighterLimit ?? Int.max)
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            try validate(name: name, isImage: isImage, bytes: size)
            guard size <= limit else { throw AttachmentDeliveryError(fileName: name, reason: "超出本轮附件内联预算") }
        }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let count = min(256 * 1024, limit - data.count + 1)
            guard let chunk = try reader.read(upToCount: count), !chunk.isEmpty else { break }
            data.append(chunk)
            try validate(name: name, isImage: isImage, bytes: data.count)
            guard data.count <= limit else { throw AttachmentDeliveryError(fileName: name, reason: "超出本轮附件内联预算") }
        }
        try validate(name: name, isImage: isImage, bytes: data.count)
        return data
    }
}

/// 单次发送请求锁定的协议、渠道 BaseURL、模型、凭据作用域指纹与提供商代际（`generation`）不可变快照。
struct AttachmentRequestContext: Equatable, Sendable {
    let apiProtocol: ApiProtocol
    let useAccount: Bool
    let baseURL: String
    let scope: String
    let model: String
    // The same endpoint and key can be selected again after a logout.
    private let generation: UUID?
    var isOpenAI: Bool { !useAccount && apiProtocol == .openai }
    var isGemini: Bool { !useAccount && apiProtocol == .gemini }
    var anthropicMode: AnthropicRoutingMode {
        ProviderRouting.anthropicMode(baseURL: baseURL, useAccount: useAccount)
    }
    var isStandardAnthropicProxy: Bool {
        !useAccount && apiProtocol == .anthropic && anthropicMode == .standardAnthropicProxy
    }
    var policy: AttachmentPolicy { AttachmentPolicy(baseURL: baseURL, useAccount: useAccount) }

    init(apiProtocol: ApiProtocol, useAccount: Bool, baseURL: String, secret: String, model: String,
         generation: UUID? = nil) {
        self.generation = generation
        self.apiProtocol = apiProtocol
        self.useAccount = useAccount
        self.baseURL = baseURL
        self.model = model
        self.scope = AIClient.providerScope(apiProtocol: apiProtocol, useAccount: useAccount, baseUrl: baseURL, secret: secret)
    }

    @MainActor init(settings: SettingsStore) {
        self.init(apiProtocol: settings.effectiveProtocol, useAccount: settings.isUsingDeepSeekAccount,
                  baseURL: settings.effectiveBaseUrl, secret: settings.activeSecret, model: settings.effectiveModel,
                  generation: settings.providerGeneration)
    }
}

/// 由 `(id, localFileName, serverId, serverIdScope)` 组成的精确附件身份键，确保上传所得 `serverId` 仅回写至发起请求的原始附件实例而不污染导入的同 ID 副本。
struct AttachmentUploadKey: Hashable {
    let id: String
    let local: String?
    let serverId: String?
    let scope: String?

    init(_ file: FileAttachment) {
        id = file.id
        local = file.localFileName
        serverId = file.serverId
        scope = file.serverIdScope
    }

    static func applying(
        _ uploaded: [Self: String], scope: String, to message: ChatMessage
    ) -> ChatMessage {
        var updated = message
        for i in updated.files.indices {
            if let serverId = uploaded[Self(updated.files[i])] {
                updated.files[i].serverId = serverId
                updated.files[i].serverIdScope = scope
            }
        }
        return updated
    }
}

/// 远端 `file_id` 过期或失效时的本地重传恢复辅助判定命名空间。
enum AttachmentRecovery {
    /// 校验重新上传返回的新 `serverId` 非空、无首尾空白且确实与失效的旧 `file.serverId` 不同（防止拿相同失效 ID 无限重试）。
    static func changesReference(_ id: String, replacing file: FileAttachment) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed == id && id != file.serverId
    }

    /// 从当前分支投影出的附件集合中，为服务端报错的所有失效 `targetIDs` 筛选出同作用域且每个 ID 均唯一对应可读本地文件的重传候选集；任一缺失或歧义即返回空数组放弃自动重试。
    static func candidates(
        targetIDs: Set<String>, projectedFiles: [FileAttachment], scope: String,
        isReadable: (FileAttachment) -> Bool
    ) -> [FileAttachment] {
        var files: [String: FileAttachment] = [:]
        for file in projectedFiles {
            guard let id = file.serverId, targetIDs.contains(id), file.serverIdScope == scope else { continue }
            guard let local = file.localFileName, !local.isEmpty, isReadable(file) else { return [] }
            if let previous = files[id], previous.localFileName != local { return [] }
            files[id] = file
        }
        guard files.count == targetIDs.count else { return [] }
        return files.values.sorted { $0.id < $1.id }
    }
}
