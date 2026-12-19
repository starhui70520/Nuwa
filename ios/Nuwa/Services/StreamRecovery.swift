import Foundation

/// 模块职责：管理单次聊天发送或角色导演调用的协议兼容性自动降级与附件错误恢复状态机（`StreamRecovery`）。
/// 调用链与依赖：上游由 `ChatStore` 发送循环或角色编排器按次构造持有；下游依赖 `StreamRequestScope`、`AIClient` 能力记忆表、`HistoryImageRejection` 与 `AttachmentDeliveryError`。
/// 核心约束：
/// 1. 输出后禁重试铁律：一旦 `observe` 观测到任何实质性模型输出事件（`received == true`），`recover` 必定返回 `.stop`，绝不在已有半截输出后静默改参重发导致计费翻倍或上下文重复。
/// 2. 单调降级与有界重试：仅在总重试次数 `< maxRetries` 内针对明确的参数/附件拒绝（搜索参数不支持、思考参数不支持、文件块格式回退内联、图片超限裁剪历史图、远端文件 ID 失效单次重传刷新、32k 窗口剥离扩展字段）执行单向降级。
/// 3. 草稿恢复谨慎性：`attachmentFailure` 仅在尚未收到输出且确认属于当前轮附件明确被拒时才返回草稿恢复提示。
struct StreamRecovery {
    /// 失败恢复决策：改参原地重试、刷新指定失效远端文件 ID 后重试，或终止重试。
    enum Decision: Equatable { case retry, refresh(Set<String>), stop }

    let scope = StreamRequestScope()
    private let maxRetries: Int
    private let rememberCapabilities: Bool
    private var received = false
    private var refreshed = false
    private var tried = Set<OpenAISearchMode>()
    private var retries = 0
    private(set) var pending: AIClient.StreamParams?

    init(maxRetries: Int, rememberCapabilities: Bool = false) {
        self.maxRetries = maxRetries
        self.rememberCapabilities = rememberCapabilities
    }

    /// 记录已收到的流事件（忽略纯本地 `.historyAttachmentsOmitted` 提示），一旦收到服务端事件即锁定禁止后续改参重试。
    mutating func observe(_ event: AIStreamEvent) {
        if case .historyAttachmentsOmitted = event { return }
        received = true
    }

    /// 根据模型未开始输出前的明确拒绝错误类型，调整下一轮 `StreamParams` 并返回重试或刷新文件决策。
    mutating func recover(_ failure: Error, sent: AIClient.StreamParams?) -> Decision {
        pending = nil
        guard !received, retries < maxRetries, let error = failure as? AIClientError,
              var request = sent else { return .stop }
        retries += 1
        let openAI = !request.useAccount && request.apiProtocol == .openai
        switch error {
        case .openAISearchParamRejected where openAI && request.openAISearchMode != .none:
            tried.insert(request.openAISearchMode)
            let next = AIClient.nextOpenAISearchFallback(
                current: request.openAISearchMode, tried: tried, baseUrl: request.baseUrl
            )
            guard !tried.contains(next) else { return .stop }
            request.openAISearchMode = next
            if next == .none {
                request.searchEnabled = false
                if rememberCapabilities { AIClient.setOpenAISearchMode(.none, for: request.baseUrl, model: request.model) }
            }
        case .openAIThinkingParamRejected where openAI && request.openAIIncludeThinking:
            request.openAIIncludeThinking = false
            if rememberCapabilities { AIClient.markOpenAIThinkingUnsupported(for: request.baseUrl, model: request.model) }
        case .openAIFileBlockRejected where openAI && !request.openAIForceInlineFallback:
            if request.openAIFileBlockStyle == .deepseekFlat && !AIClient.isDeepSeekHost(request.baseUrl) {
                request.openAIFileBlockStyle = .openaiNested
            } else {
                if rememberCapabilities { AIClient.setOpenAIFileCapability(.unsupported, for: request.baseUrl) }
                guard request.question.files.allSatisfy({
                    $0.isImage || AIClient.canInlineTextFile(name: $0.name, size: $0.size)
                }) else { return .stop }
                request.openAIForceInlineFallback = true
            }
        case .tooManyImages(let cap, _) where cap > 0 && cap < request.imageCap:
            let current = request.question.files.filter(\.isImage).count
            guard current <= cap, let previous = request.requestScope?.historyImageCount,
                  current + previous > cap else { return .stop }
            request.imageCap = cap
        case .unsupportedImage(let ids, _):
            guard request.rejectedFileIds.count < 60,
                  let id = HistoryImageRejection.eligible(
                    ids, in: request.history, current: request.question.files, excluded: request.rejectedFileIds
                  ) else { return .stop }
            request.rejectedFileIds.insert(id)
        case .invalidatedFiles(let ids, _) where !refreshed && !ids.isEmpty:
            refreshed = true
            pending = request
            return .refresh(ids)
        default:
            guard !request.omitExtendedFor1M, error.is32kInputLimit,
                  request.requestScope?.canDropExtendedFields == true else { return .stop }
            request.omitExtendedFor1M = true
            request.searchEnabled = false
            request.openAISearchMode = .none
        }
        pending = request
        return .retry
    }

    /// 判断错误是否为发生在模型输出前的明确附件投递拒绝，若是则返回面向用户的本地化错误说明以便恢复输入草稿。
    func attachmentFailure(_ error: Error, current: [FileAttachment], baseURL: String) -> String? {
        guard !received else { return nil }
        if case AIClientError.openAIFileBlockRejected(let message) = error {
            if let file = current.first(where: { !$0.isImage && !AIClient.canInlineTextFile(name: $0.name, size: $0.size) }) {
                return AttachmentDeliveryError(fileName: file.name, reason: "当前模型不接受该文件，请切换渠道或移除附件").localizedDescription
            }
            let reason: AIClientError = AIClient.isDeepSeekHost(baseURL)
                ? .openAIModelFileUnsupported(message) : .openAIFilesUnsupported
            return reason.localizedDescription
        }
        if let detail = AttachmentDeliveryError.rejection(error, current: current) { return detail.localizedDescription }
        if let client = error as? AIClientError {
            switch client {
            case .invalidatedFiles, .tooManyImages: return client.localizedDescription
            default: break
            }
        }
        return nil
    }
}
