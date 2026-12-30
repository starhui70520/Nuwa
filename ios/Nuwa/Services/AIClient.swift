/// 模块职责：Nuwa 统一多协议大模型网络传输客户端（`AIClient`），完整实现 Anthropic / DeepSeek Messages API、OpenAI Chat Completions 兼容协议及 Google Gemini 原生 `streamGenerateContent` SSE 流式对话、分块流式 Multipart 文件上传、API Key 验证、多服务商余额查询以及端点能力（文件块格式、联网搜索方言、思考参数支持度）带 TTL 自适应探测缓存。
/// 调用链与依赖：被 `ChatStore`、`DraftStore`、`CharacterCreationService`、`DirectorTurn` 及设置页调用；依赖 `ContextCompaction` 投影压缩上下文、`HistoryImageRejection` 与 `invalidatedFiles` 定位失效附件、`ProviderRouting` 注入鉴权头、`StreamFrameReader` 解析 SSE 帧及 `AppLogStore` 记录脱敏日志。
/// 核心约束与不变量：`file_id` 必须严格校验 `providerScope`（协议 + 归一化 Origin + 密钥 FNV-1a 指纹）相等方可复用，严禁跨账号/跨服务商串发；失效文件重传候选必须与当次实际发出的 `payloadMessages` 求交集，杜绝服务端报错文本诱导批量重传无关文件；Multipart 上传与 >512KB 的 OpenAI/Gemini 请求体通过磁盘临时文件流式发送以防多模态 Base64 峰值撑爆 4GB 设备内存；流正常结束必须观察到协议级终止帧（`message_stop` / `[DONE]` / `finishReason`），否则抛出 `.interruptedStream`。

import Foundation

/// 跨协议归一化后的单帧流式对话事件枚举，驱动上层消息块拼装、思考计时、角标更新与用量统计。
enum AIStreamEvent {
    case blockStart(index: Int, block: ReplyBlock)
    case textDelta(index: Int, text: String)
    case thinkingDelta(index: Int, thinking: String)
    case signatureDelta(index: Int, signature: String)
    case citationDelta(index: Int, citation: TextCitation)
    case blockStop(index: Int)
    case prependToolBlocks([ReplyBlock])
    case messageDelta(stopReason: String?, title: String?)
    case usage(inputTokens: Int?, outputTokens: Int?, cachedInputTokens: Int?)
    case historyAttachmentsOmitted(Int)
    case disablePrefix
}

/// OpenAI 兼容协议中引用已上传 `file_id` 的两种 JSON 结构方言。
enum OpenAIFileBlockStyle: String {
    case deepseekFlat
    case openaiNested
}

/// 针对特定 OpenAI 兼容 BaseURL 探测并缓存的 `/files` 接口与文件块支持能力状态。
enum OpenAIFileCapability: Equatable {
    case deepseekFlat
    case openaiNested
    case unsupported
    case unknown
}

/// OpenAI 兼容协议下的联网搜索参数注入模式（DeepSeek 内置工具集、OpenAI `web_search_options` 或禁用）。
enum OpenAISearchMode: String, Hashable {
    case deepseekTools
    case openaiWebSearchOptions
    case none
}

/// 角色工坊与导演编排流在遇到非正常停止原因、模型拒答或畸形 `<call_character>` 标签时抛出的专用错误。
enum StudioResponseError: LocalizedError, Sendable {
    case incomplete, refused, invalidCall, characterUnavailable

    var errorDescription: String? {
        switch self {
        case .incomplete: return "创作回复未完整结束，请重试"
        case .refused: return "模型未提供可用的创作回复，请调整输入后重试"
        case .invalidCall: return "导演返回的角色调用不完整，请重试"
        case .characterUnavailable: return "无法确定本轮调用的项目角色，请检查角色名单后重试"
        }
    }
}

/// 大模型网络请求、文件上传、流式解析与服务端参数/附件拒收的统一领域错误类型。
enum AIClientError: LocalizedError {
    case missingConfiguration
    case invalidURL
    case httpError(Int, String)
    case uploadFailed(String)
    case openAIFilesUnsupported
    case openAIModelFileUnsupported(String)
    case openAIFileBlockRejected(message: String)
    case openAISearchParamRejected(message: String)
    case openAIThinkingParamRejected(message: String)
    case streamError(String)
    case interruptedStream
    case unsupportedImage(historyFileIds: [String], message: String)
    case tooManyImages(maxImages: Int, message: String)
    case invalidatedFiles(Set<String>, message: String)
    case decodingError

    private static func firstRegexCapture(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges >= 2,
              let captureRange = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[captureRange])
    }

    var errorDescription: String? {
        switch self {
        case .missingConfiguration:
            return "请先在设置中配置 API Key 或登录 DeepSeek 账号。"
        case .invalidURL:
            return "API 地址格式无效，请检查设置。"
        case .httpError(let code, let message):
            let clean = message
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if code == 401 { return "API Key 无效或已过期，请检查后重试" }
            if code == 402 { return "账户余额不足，请充值后重试" }
            if code == 413 {
                return clean.isEmpty
                    ? "文件体积超过服务端限制（HTTP 413），请压缩后重试"
                    : "文件体积超过服务端限制（HTTP 413）：\(clean)"
            }
            if code == 429 { return "请求过于频繁（HTTP 429），请稍后再试" }
            if code >= 500 { return "服务器繁忙（HTTP \(code)），请稍后再试" }
            if code == 400 {
                if let limit = Self.firstRegexCapture(clean, pattern: #"User file count limit exceeded.*?limit (\d+)"#) {
                    return "已上传文件数达到上限（\(limit) 个），请清理历史文件后重试"
                }
                if let limit = Self.firstRegexCapture(clean, pattern: #"User storage quota exceeded.*?limit ([\d.]+) GB"#) {
                    return "已上传文件占用空间达到上限（\(limit)GB），请清理历史文件后重试"
                }
                if clean.range(
                    of: #"You have uploaded an (unsupported|invalid) (file|image)|The image is too large to process|password-protected|Failed to recognize the file"#,
                    options: [.regularExpression, .caseInsensitive]
                ) != nil {
                    return "服务端无法解析该文件（HTTP 400）：\(clean)"
                }
            }
            return clean.isEmpty ? "请求失败（HTTP \(code)）" : "请求失败（HTTP \(code)）：\(clean)"
        case .uploadFailed(let detail):
            let clean = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty { return "附件上传失败" }
            return clean.hasPrefix("附件上传失败") || clean.hasPrefix("上传失败") ? clean : "附件上传失败：\(clean)"
        case .openAIFilesUnsupported:
            return "当前接口不支持上传文档，仅支持图片及 200KB 以内的纯文本/代码文件，如需解析文档请切换 DeepSeek 官方或 Anthropic 协议。"
        case .openAIModelFileUnsupported(let message):
            let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "当前模型或接口暂不支持读取该文件附件。" : "当前模型暂不支持读取该文件：\(clean)"
        case .openAIFileBlockRejected(let message):
            let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "当前接口不支持文件附件格式。" : clean
        case .openAISearchParamRejected(let message):
            let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "当前接口或模型不支持联网搜索参数。" : clean
        case .openAIThinkingParamRejected(let message):
            let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "当前接口或模型不支持深度思考参数。" : clean
        case .streamError(let message):
            return message
        case .interruptedStream:
            return "回复连接中断，请重试。"
        case .unsupportedImage(_, let message):
            let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "暂不支持解析该图片，请更换 JPG / PNG / WebP 图片后重试。" : clean
        case .tooManyImages(_, let message):
            return AIClientError.httpError(400, message).errorDescription
        case .invalidatedFiles:
            return "文件引用已失效，无法安全自动重传，请重新选择附件后再发送。"
        case .decodingError:
            return "解析服务端响应失败。"
        }
    }

    /// 判断是否为服务端返回的 32K 输入上下文硬限制超限错误（用于触发 1M 扩展字段省略降级重试）。
    var is32kInputLimit: Bool {
        guard case .httpError(let code, let message) = self,
              code == 400 || code == 413 || code == 422 else { return false }
        return message.range(of: "user input too long.*exceeds max 32768 tokens", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 从 HTTP 400/404/410/422 错误文本中提取失效或不属于当前账号的 `file_id`，并与本次实际发出的 `messages` 载荷求严格交集以生成安全的单轮重传信号 `.invalidatedFiles`。
    func invalidatedFiles(in messages: [[String: Any]]) -> AIClientError? {
        guard case .httpError(let code, let message) = self,
              code == 400 || code == 404 || code == 410 || code == 422,
              message.range(
                of: #"file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id|(?:file[_ ]?id|file)\b[^\n]{0,96}\b(?:expired|not found|has expired)\b|file_expired"#,
                options: [.regularExpression, .caseInsensitive]
              ) != nil
        else { return nil }
        let sentIds = Set(messages.flatMap { payload -> [String] in
            guard payload["role"] as? String == "user",
                  let blocks = payload["content"] as? [[String: Any]] else { return [] }
            return blocks.compactMap { block -> String? in
                if let fid = (block["source"] as? [String: Any])?["file_id"] as? String, !fid.isEmpty { return fid }
                if let fid = block["file_id"] as? String, !fid.isEmpty { return fid }
                if let fid = (block["file"] as? [String: Any])?["file_id"] as? String, !fid.isEmpty { return fid }
                return nil
            }
        })
        let regex = try? NSRegularExpression(pattern: #"\bfile-[a-zA-Z0-9_-]+\b"#)
        let range = NSRange(message.startIndex..., in: message)
        let mentioned = Set((regex?.matches(in: message, range: range) ?? []).compactMap {
            Range($0.range, in: message).map { String(message[$0]) }
        })
        // A vague failure with several possible IDs cannot authorize a bulk upload.
        // Never try an ID named by the server unless it was in this exact request.
        let explicit = mentioned.union(sentIds.filter { id in
            guard !id.isEmpty else { return false }
            let escaped = NSRegularExpression.escapedPattern(for: id)
            return message.range(of: "(?<![A-Za-z0-9_-])\(escaped)(?![A-Za-z0-9_-])", options: .regularExpression) != nil
        })
        let target = explicit.isEmpty && sentIds.count == 1 ? sentIds : sentIds.intersection(explicit)
        return target.isEmpty ? nil : .invalidatedFiles(target, message: message)
    }

    /// 解析服务端报错中的最大允许图片张数上限（`Too many images: max N images`），供自动收缩历史图片预算重试。
    fileprivate func tooManyImagesLimit() -> Int? {
        guard case .httpError(let code, let msg) = self, code == 400 || code == 422,
              let regex = try? NSRegularExpression(pattern: "Too many images:\\s*max\\s+(\\d+)\\s+images", options: [.caseInsensitive])
        else { return nil }
        let range = NSRange(msg.startIndex..., in: msg)
        guard let m = regex.firstMatch(in: msg, range: range),
              m.numberOfRanges >= 2,
              let r1 = Range(m.range(at: 1), in: msg),
              let limit = Int(msg[r1]),
              limit > 0
        else { return nil }
        return limit
    }
}

/// 多协议 AI 传输、端点归一化、能力协商缓存、流式上传与 SSE 对话核心命名空间。
enum AIClient {
    private static let balanceLimitCeilingUSD: Double = 10_000_000
    private static let usageLookback: TimeInterval = 99 * 86_400
    static let deepSeekOrigin = "https://api.deepseek.com"
    static let defaultSystemPrompt = "该助手为DeepSeek，由深度求索公司创造。"
    static let filesBetaHeader = "files-api-2025-04-14"
    static let maxRequestImages = 600

    /// 专用流式会话：单帧空闲超时 300s（覆盖 450K+ 冷启动 Prefill / 深度思考停顿），单次流总时长上限 3600s。
    @TaskLocal static var streamSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    /// A connection lost before headers does not prove the model POST was
    /// rejected. Let the user decide whether to submit the request again.
    private static func openStreamBytes(for request: URLRequest, markUnsent: Bool) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try Task.checkCancellation()
        do { return try await streamSession.bytes(for: request) }
        catch let error as URLError where markUnsent && ChatQuotaAttempt.definitelyUnsent(error.code) {
            throw QuotaUnavailable.notSent
        }
    }

    /// 逐行解码 `URLSession.AsyncBytes` 中的 UTF-8 文本并保留空行（`""`）作为标准 SSE 帧边界（系统 `bytes.lines` 会跳过空行）。
    private struct SSELineSequence: AsyncSequence {
        typealias Element = String
        let bytes: URLSession.AsyncBytes

        struct AsyncIterator: AsyncIteratorProtocol {
            var iterator: URLSession.AsyncBytes.AsyncIterator
            var buffer: [UInt8] = []
            var finished = false

            mutating func next() async throws -> String? {
                if finished { return nil }
                while let byte = try await iterator.next() {
                    if byte == 0x0A {
                        if buffer.last == 0x0D { buffer.removeLast() }
                        let line = String(decoding: buffer, as: UTF8.self)
                        buffer.removeAll(keepingCapacity: true)
                        return line
                    }
                    buffer.append(byte)
                    if buffer.count > 64 * 1024 * 1024 {
                        throw AIClientError.streamError("服务端返回单行数据过大，连接已中止。")
                    }
                }
                finished = true
                guard !buffer.isEmpty else { return nil }
                if buffer.last == 0x0D { buffer.removeLast() }
                let line = String(decoding: buffer, as: UTF8.self)
                buffer.removeAll()
                return line
            }
        }

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(iterator: bytes.makeAsyncIterator())
        }
    }

    /// 剥离首尾空白、尾部斜杠及 `/v1/messages`、`/v1`、`/anthropic`、`/anthropic/v1` 等路径后缀，提取统一的协议根 Origin。
    static func normalizeOrigin(_ rawBaseUrl: String) -> String {
        let trimmed = rawBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return deepSeekOrigin }
        if let range = trimmed.range(
            of: "/(?:anthropic/v1(?:/messages)?|anthropic|v1(?:/messages)?)$",
            options: [.regularExpression, .caseInsensitive]
        ) {
            return String(trimmed[..<range.lowerBound])
        }
        return trimmed
    }

    /// 解析 OpenAI 兼容协议的目标子端点 URL（智能兼容用户填写根域名、带 `/v1` 路径或直接填写完整 `/chat/completions` 地址的场景）。
    static func resolveOpenAIEndpoint(_ rawBaseUrl: String, endpoint: String) -> URL? {
        let trimmed = rawBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else {
            return URL(string: "\(deepSeekOrigin)/v1/\(endpoint)")
        }
        if trimmed.hasSuffix("/chat/completions") {
            if endpoint == "chat/completions" {
                return URL(string: trimmed)
            }
            let base = String(trimmed.dropLast("/chat/completions".count))
            return URL(string: "\(base)/\(endpoint)")
        }
        if let parsed = URL(string: trimmed) {
            let path = parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path.isEmpty {
                return URL(string: "\(trimmed)/v1/\(endpoint)")
            }
            return URL(string: "\(trimmed)/\(endpoint)")
        }
        return URL(string: "\(trimmed)/\(endpoint)")
    }

    /// 按三态 Anthropic 路由解析目标子端点 URL：账号模式与 DeepSeek/RankAI 私有扩展走 `/anthropic/v1/<path>`，Anthropic 官方与第三方标准兼容网关保留标准 `/v1/<path>`。
    static func resolveAnthropicEndpoint(_ rawBaseUrl: String, useAccount: Bool, path: String) -> URL? {
        if useAccount {
            return URL(string: "\(deepSeekOrigin)/anthropic/v1/\(path)")
        }
        let mode = ProviderRouting.anthropicMode(baseURL: rawBaseUrl, useAccount: false)
        let origin = normalizeOrigin(rawBaseUrl)
        switch mode {
        case .officialAnthropic, .standardAnthropicProxy:
            return URL(string: "\(origin)/v1/\(path)")
        case .deepSeekAnthropicExt:
            return URL(string: "\(origin)/anthropic/v1/\(path)")
        }
    }

    static let defaultGeminiBaseUrl = "https://generativelanguage.googleapis.com"
    static let defaultGeminiModel = "gemini-flash-latest"
    static let maxGeminiInlineFileBytes = 18 * 1024 * 1024

    /// 规范化 Google Gemini Base URL（自动剥离多余的 `/models/...` 或 `:streamGenerateContent` 后缀，未指定版本段时默认补齐 `/v1beta`）。
    static func resolveGeminiBaseUrl(_ rawBaseUrl: String) -> String {
        var trimmed = rawBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.isEmpty { trimmed = defaultGeminiBaseUrl }
        if let range = trimmed.range(of: #":(?:streamGenerateContent|generateContent)$"#, options: [.regularExpression, .caseInsensitive]) {
            trimmed.removeSubrange(range)
        }
        if let range = trimmed.range(of: #"/models(?:/[^/]+)?$"#, options: [.regularExpression, .caseInsensitive]) {
            trimmed.removeSubrange(range)
        }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.range(of: #"/v1(?:beta|alpha)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return trimmed
        }
        return "\(trimmed)/v1beta"
    }

    static func resolveGeminiModelsURL(_ rawBaseUrl: String) -> URL? {
        URL(string: "\(resolveGeminiBaseUrl(rawBaseUrl))/models?pageSize=1")
    }

    /// 构造 Gemini 原生 SSE 流式生成端点 URL（`.../models/<model>:streamGenerateContent?alt=sse`）。
    static func resolveGeminiStreamURL(_ rawBaseUrl: String, model: String) -> URL? {
        var cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanModel.isEmpty { cleanModel = defaultGeminiModel }
        if cleanModel.lowercased().hasPrefix("models/") {
            cleanModel = String(cleanModel.dropFirst(7))
        }
        let encoded = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanModel
        return URL(string: "\(resolveGeminiBaseUrl(rawBaseUrl))/models/\(encoded):streamGenerateContent?alt=sse")
    }

    // MARK: - Verify API Key (1:1 client.ts verifyApiKey)

    /// 发送轻量级探测请求校验用户配置的 API Key 与协议端点是否有效（兼容部分中转站未实现 `/models` 返回 404/405 的情况）。
    static func verifyApiKey(apiKey: String, apiProtocol: ApiProtocol, baseUrl: String) async throws {
        let request = try ProviderRouting.verificationRequest(key: apiKey, api: apiProtocol, baseURL: baseUrl)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        if (200...299).contains(http.statusCode) { return }
        let isStandardAnthropicProxy = apiProtocol == .anthropic
            && ProviderRouting.anthropicMode(baseURL: baseUrl, useAccount: false) == .standardAnthropicProxy
        if (apiProtocol == .openai || apiProtocol == .gemini || isStandardAnthropicProxy)
            && (http.statusCode == 404 || http.statusCode == 405) {
            return
        }
        let msg = extractErrorMessage(from: data)
        if apiProtocol == .gemini && http.statusCode == 400 &&
            (msg.localizedCaseInsensitiveContains("API_KEY_INVALID") || msg.localizedCaseInsensitiveContains("API key not valid")) {
            throw AIClientError.httpError(401, msg)
        }
        throw AIClientError.httpError(http.statusCode, msg)
    }

    // MARK: - OpenAI Files API Capability & Scope Isolation

    /// 带可选过期时间（TTL）的线程安全内存能力探测缓存，用于记住各端点/模型对 `/files`、联网搜索与思考参数的支持情况。
    private struct CapabilityCache<Value: Sendable> {
        private let entries = LockedState { [String: (value: Value, expires: Date?)]() }

        func value(for key: String) -> Value? {
            entries.withLock { values in
                guard let entry = values[key] else { return nil }
                if let expiry = entry.expires, Date() >= expiry {
                    values.removeValue(forKey: key)
                    return nil
                }
                return entry.value
            }
        }

        func set(_ value: Value, for key: String, expires: Date?) {
            entries.withLock { values in
                values[key] = (value, expires)
            }
        }

        func clear(_ key: String?) {
            entries.withLock { values in
                if let key { values[key] = nil } else { values.removeAll() }
            }
        }
    }

    private static let fileCapabilities = CapabilityCache<OpenAIFileCapability>()
    private static let searchModes = CapabilityCache<OpenAISearchMode>()
    private static let unsupportedThinking = CapabilityCache<Bool>()
    static let maxInlineTextFileBytes = 200 * 1024

    static let inlineTextExtensions: Set<String> = [
        "txt", "md", "markdown", "mkd", "csv", "tsv", "json", "json5", "jsonl", "yaml", "yml",
        "toml", "ini", "cfg", "conf", "env", "log", "xml", "html", "htm", "css", "scss", "less",
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "py", "pyi", "java", "kt", "kts",
        "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "cxx", "cs", "go", "rs", "rb", "php",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd", "sql", "graphql", "gql", "proto",
        "vue", "svelte", "astro", "dart", "lua", "r", "scala", "groovy", "gradle", "cmake",
        "dockerfile", "makefile", "diff", "patch", "tex", "rst", "adoc", "org", "properties",
        "plist", "srt", "vtt", "svg",
    ]

    static func isDeepSeekHost(_ baseUrl: String) -> Bool {
        let host = URL(string: normalizeOrigin(baseUrl))?.host?.lowercased() ?? ""
        return host == "deepseek.com" || host.hasSuffix(".deepseek.com")
    }

    static func isRankAIHost(_ baseUrl: String) -> Bool {
        let host = URL(string: normalizeOrigin(baseUrl))?.host?.lowercased() ?? ""
        return host == "rankai.rankchord.com" || host.hasSuffix(".rankai.rankchord.com")
    }

    static func isRankChordHost(_ baseUrl: String) -> Bool {
        let host = URL(string: normalizeOrigin(baseUrl))?.host?.lowercased() ?? ""
        return host == "rankchord.com" || host.hasSuffix(".rankchord.com")
    }

    static func isOpenAIOfficialHost(_ baseUrl: String) -> Bool {
        let host = URL(string: normalizeOrigin(baseUrl))?.host?.lowercased() ?? ""
        return host == "api.openai.com" || host.hasSuffix(".openai.com")
    }

    static func isKnownDeepSeekFilesHost(_ baseUrl: String) -> Bool {
        isDeepSeekHost(baseUrl) || isRankAIHost(baseUrl)
    }

    private static func modelScopeKey(baseUrl: String, model: String) -> String {
        "\(normalizeOrigin(baseUrl).lowercased())::\(model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    static func openAISearchMode(for baseUrl: String, model: String) -> OpenAISearchMode {
        let key = modelScopeKey(baseUrl: baseUrl, model: model)
        if let mode = searchModes.value(for: key) { return mode }
        if isDeepSeekHost(baseUrl) || isRankAIHost(baseUrl) {
            return .deepseekTools
        }
        if isOpenAIOfficialHost(baseUrl) {
            return .openaiWebSearchOptions
        }
        return model.lowercased().contains("deepseek") ? .deepseekTools : .openaiWebSearchOptions
    }

    static func setOpenAISearchMode(_ mode: OpenAISearchMode, for baseUrl: String, model: String) {
        let key = modelScopeKey(baseUrl: baseUrl, model: model)
        let expiresAt: Date? = mode == .none
            ? Date().addingTimeInterval(isRankAIHost(baseUrl) ? 120 : 600)
            : nil
        searchModes.set(mode, for: key, expires: expiresAt)
    }

    static func nextOpenAISearchFallback(
        current: OpenAISearchMode,
        tried: Set<OpenAISearchMode>,
        baseUrl: String
    ) -> OpenAISearchMode {
        if current == .deepseekTools && !tried.contains(.openaiWebSearchOptions) && !isDeepSeekHost(baseUrl) {
            return .openaiWebSearchOptions
        }
        if current == .openaiWebSearchOptions && !tried.contains(.deepseekTools) && !isOpenAIOfficialHost(baseUrl) {
            return .deepseekTools
        }
        return .none
    }

    static func shouldIncludeOpenAIThinking(for baseUrl: String, model: String) -> Bool {
        guard isDeepSeekHost(baseUrl) || isRankAIHost(baseUrl) else { return false }
        let key = modelScopeKey(baseUrl: baseUrl, model: model)
        return unsupportedThinking.value(for: key) != true
    }

    static func markOpenAIThinkingUnsupported(for baseUrl: String, model: String) {
        let key = modelScopeKey(baseUrl: baseUrl, model: model)
        let exp = Date().addingTimeInterval(isRankAIHost(baseUrl) ? 120 : 600)
        unsupportedThinking.set(true, for: key, expires: exp)
    }

    static func isOpenAISearchParamRejectedError(_ error: Error) -> Bool {
        guard case AIClientError.httpError(let status, let msg) = error, status == 400 || status == 422 else {
            return false
        }
        if msg.range(
            of: #"file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|invalid file_id"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return false
        }
        return msg.range(
            of: #"deepseek_web_search|deepseek_read_url|web_search_options|web_search.*not supported|(?:invalid|unknown|unsupported|unrecognized|unexpected).*(?:tool|web_search)|(?:tools?|web_search_options).*(?:not supported|not allowed|not permitted|extra_forbidden|invalid|unknown)|does not support.*(?:tools?|web_search|search)|not supported.*search"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func isOpenAIThinkingParamRejectedError(_ error: Error) -> Bool {
        guard case AIClientError.httpError(let status, let msg) = error, status == 400 || status == 422 else {
            return false
        }
        return msg.range(
            of: #"(?:unknown|unrecognized|unexpected|invalid|unsupported).*(?:parameter|field|property).*thinking|thinking.*(?:not supported|not allowed|not permitted|extra_forbidden|unknown|invalid|unsupported)|extra_forbidden.*thinking"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func openAIFileCapability(for baseUrl: String) -> OpenAIFileCapability {
        let key = normalizeOrigin(baseUrl).lowercased()
        if let cap = fileCapabilities.value(for: key) { return cap }
        return isKnownDeepSeekFilesHost(baseUrl) ? .deepseekFlat : .unknown
    }

    static func setOpenAIFileCapability(_ cap: OpenAIFileCapability, for baseUrl: String) {
        let key = normalizeOrigin(baseUrl).lowercased()
        let expiresAt: Date? = cap == .unsupported
            ? Date().addingTimeInterval(isRankAIHost(baseUrl) ? 120 : 600)
            : nil
        fileCapabilities.set(cap, for: key, expires: expiresAt)
    }

    static func clearOpenAIFileCapability(for baseUrl: String? = nil) {
        fileCapabilities.clear(baseUrl.map { normalizeOrigin($0).lowercased() })
    }

    private static func hashSecretFingerprint(_ secret: String) -> String {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "none" }
        var hash: UInt32 = 0x811c9dc5
        for byte in trimmed.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x01000193
        }
        return String(hash, radix: 16)
    }

    /// 计算绑定“协议 + 归一化 Origin + 凭据哈希指纹”的渠道作用域字符串，隔离不同平台或不同账号上传的 `file_id`。
    static func providerScope(apiProtocol: ApiProtocol, useAccount: Bool, baseUrl: String, secret: String) -> String {
        let fp = hashSecretFingerprint(secret)
        if useAccount {
            return "dsh:\(deepSeekOrigin):\(fp)"
        }
        let origin = normalizeOrigin(baseUrl).lowercased()
        return "\(apiProtocol.rawValue):\(origin):\(fp)"
    }

    /// 校验附件缓存的 `serverId` 非空且其归属作用域与当前活跃渠道作用域完全一致（拒绝无作用域的旧版遗留 ID）。
    static func isServerIdUsable(_ serverId: String?, scope: String?, currentScope: String) -> Bool {
        // A legacy ID without a provider and credential scope has no known owner.
        // Prefer the local original. If it is gone, report the missing attachment.
        guard let sid = serverId, !sid.isEmpty, !currentScope.isEmpty else { return false }
        return scope == currentScope
    }

    static func canInlineTextFile(name: String, size: Int) -> Bool {
        guard size > 0 && size <= maxInlineTextFileBytes else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && inlineTextExtensions.contains(ext)
    }

    /// 统一解码本地可内联纯文本（支持 UTF-8、UTF-16/UTF-32 BOM、无 BOM 中英文 UTF-16LE/BE 与 GB18030，严格拦截二进制魔数与控制字符）。
    static func decodeInlineText(_ data: Data) -> String? {
        AttachmentStore.decodePlainTextStrict(data, allowLegacy: true)
    }

    /// 判断附件是否满足内联纯文本规则且本地原件（若已落盘）确实可无损解码，确保上传跳过判定与实际内联读取口径一致。
    static func canReadInlineTextFile(for file: FileAttachment) -> Bool {
        guard !file.isImage, canInlineTextFile(name: file.name, size: file.size) else { return false }
        guard let url = AttachmentStore.localURL(for: file),
              FileManager.default.isReadableFile(atPath: url.path) else {
            return true
        }
        return readInlineTextFile(for: file) != nil
    }

    /// 读取 ≤200 KiB 的可解码纯文本/代码附件并包装为 `<attached_file name="...">` 标签，供不支持 `/files` 上传的渠道直接内联进提示词。
    static func readInlineTextFile(for file: FileAttachment) -> String? {
        guard !file.isImage,
              canInlineTextFile(name: file.name, size: file.size),
              let url = AttachmentStore.localURL(for: file),
              let data = try? AttachmentPolicy.standard.read(url, name: file.name, isImage: false, tighterLimit: maxInlineTextFileBytes),
              let text = decodeInlineText(data)
        else { return nil }
        let safeName = file.name.replacingOccurrences(of: "\"", with: "'")
        return "<attached_file name=\"\(safeName)\">\n\(text)\n</attached_file>"
    }

    /// 判断 HTTP 400/415/422 响应是否属于单文件格式不受支持或内容为空拒收（绝不应触发全局 `/files` 端点不支持缓存）。
    static func isUnsupportedFileTypeError(_ error: Error) -> Bool {
        guard case AIClientError.httpError(let status, let msg) = error else { return false }
        if status == 415 { return true }
        guard status == 400 || status == 422 else { return false }
        return msg.range(
            of: #"unsupported_file_type|unsupported file format|you have uploaded an (?:unsupported|invalid) file|failed to recognize the file|password-protected|empty_file|uploaded file is empty|invalid_file_type|unsupported_media_type"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func isOpenAIFilesEndpointUnsupportedError(_ error: Error) -> Bool {
        if isUnsupportedFileTypeError(error) { return false }
        if case AIClientError.decodingError = error { return true }
        if case AIClientError.openAIFilesUnsupported = error { return true }
        guard case AIClientError.httpError(let status, let msg) = error else { return false }
        if status == 404 || status == 405 || status == 501 { return true }
        if status == 400 || status == 422 {
            return msg.range(
                of: #"(?:files? endpoint|\/files).*(?:not supported|not implemented|not found)|unsupported.*(?:endpoint|route|purpose)|unknown endpoint|not implemented"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        }
        return false
    }

    static func isOpenAIModelFileUnsupportedError(_ error: Error) -> Bool {
        guard case AIClientError.httpError(let status, let msg) = error, status == 400 || status == 422 else {
            return false
        }
        return msg.range(
            of: #"does not support.*(?:file|document|multimodal|attachment)|model.*not support.*file|file.*not supported by (?:this )?model"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func isOpenAIFileBlockRejectedError(_ error: Error) -> Bool {
        guard case AIClientError.httpError(let status, let msg) = error, status == 400 || status == 422 else {
            return false
        }
        // 已失效的 file_id 交由重传自愈逻辑处理，不要误判为格式不支持
        if msg.range(
            of: #"file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return false
        }
        return msg.range(
            of: #"(?:invalid|unknown|unsupported).*(?:content.*type|part.*type|type.*['"]?file['"]?|variant.*['"]?file['"]?)|expected.*(?:text|image_url)|missing.*(?:field|required).*(?:file|file_id)|extra_forbidden.*file_id|file_id.*not permitted|invalid_type.*file|content\.\d+\.type"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    // MARK: - Files API Upload (1:1 client.ts uploadFile, supports Anthropic & OpenAI)

    static func uploadFile(
        data: Data,
        fileName: String,
        mimeType: String,
        purpose: String?,
        secret: String,
        useAccount: Bool,
        baseUrl: String,
        apiProtocol: ApiProtocol = .anthropic
    ) async throws -> String {
        try await uploadFile(
            fileURL: nil,
            fallbackData: data,
            fileName: fileName,
            mimeType: mimeType,
            purpose: purpose,
            secret: secret,
            useAccount: useAccount,
            baseUrl: baseUrl,
            apiProtocol: apiProtocol
        )
    }

    /// 将本地文件或内存数据按 256KB 分块流式拼装为临时磁盘 Multipart 文件并上传至 `/files` 端点（180s 超时覆盖大文档服务端版面解析耗时），返回分配的 `file_id`。
    /// 若服务端对纯文本文件返回 HTTP 400/415/422 `unsupported_file_type`，则在不改写本地原件的前提下做一次性严格 UTF-8 归一化重试。
    static func uploadFile(
        fileURL: URL?,
        fallbackData: Data? = nil,
        fileName: String,
        mimeType: String,
        purpose: String?,
        secret: String,
        useAccount: Bool,
        baseUrl: String,
        apiProtocol: ApiProtocol = .anthropic
    ) async throws -> String {
        let isImage = mimeType.lowercased().hasPrefix("image/") || AttachmentStore.isImageName(fileName)
        do {
            return try await performUploadFileAttempt(
                fileURL: fileURL,
                fallbackData: fallbackData,
                fileName: fileName,
                mimeType: mimeType,
                purpose: purpose,
                secret: secret,
                useAccount: useAccount,
                baseUrl: baseUrl,
                apiProtocol: apiProtocol,
                isImage: isImage
            )
        } catch {
            if !isImage, isUnsupportedFileTypeError(error),
               let normalized = AttachmentStore.normalizePlainTextForUpload(
                   fileURL: fileURL,
                   fallbackData: fallbackData,
                   fileName: fileName,
                   mimeType: mimeType
               ) {
                return try await performUploadFileAttempt(
                    fileURL: nil,
                    fallbackData: normalized,
                    fileName: fileName,
                    mimeType: "text/plain; charset=utf-8",
                    purpose: purpose,
                    secret: secret,
                    useAccount: useAccount,
                    baseUrl: baseUrl,
                    apiProtocol: apiProtocol,
                    isImage: false
                )
            }
            throw error
        }
    }

    private static func performUploadFileAttempt(
        fileURL: URL?,
        fallbackData: Data?,
        fileName: String,
        mimeType: String,
        purpose: String?,
        secret: String,
        useAccount: Bool,
        baseUrl: String,
        apiProtocol: ApiProtocol,
        isImage: Bool
    ) async throws -> String {
        let isOpenAI = !useAccount && apiProtocol == .openai
        let resolvedURL: URL? = isOpenAI
            ? resolveOpenAIEndpoint(baseUrl, endpoint: "files")
            : resolveAnthropicEndpoint(baseUrl, useAccount: useAccount, path: "files")
        guard let url = resolvedURL else {
            throw AIClientError.invalidURL
        }
        let boundary = "Boundary-\(UUID().uuidString)"
        let tempMultipartURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa_upload_\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: tempMultipartURL) }

        let policy = AttachmentPolicy(baseURL: baseUrl, useAccount: useAccount)
        let effectivePurpose = ProviderRouting.filePurpose(
            purpose, openAI: isOpenAI, officialAnthropic: !useAccount && ProviderRouting.isAnthropic(baseUrl), isImage: isImage
        )
        let safeMime = mimeType.isEmpty || mimeType.rangeOfCharacter(from: .controlCharacters) != nil
            ? "application/octet-stream" : mimeType
        let safeName = fileName.components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\"\\")))
            .joined(separator: "_")

        try await Task.detached(priority: .userInitiated) {
            guard FileManager.default.createFile(atPath: tempMultipartURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let writer = try FileHandle(forWritingTo: tempMultipartURL)
            defer { try? writer.close() }

            var preamble = ""
            if let effectivePurpose {
                preamble += "--\(boundary)\r\n"
                preamble += "Content-Disposition: form-data; name=\"purpose\"\r\n\r\n"
                preamble += "\(effectivePurpose)\r\n"
            }
            preamble += "--\(boundary)\r\n"
            preamble += "Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n"
            preamble += "Content-Type: \(safeMime)\r\n\r\n"
            if let preambleData = preamble.data(using: .utf8) {
                try writer.write(contentsOf: preambleData)
            }

            if let fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                var written = 0
                if let bytes = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    try policy.validate(name: fileName, isImage: isImage, bytes: bytes)
                }
                let reader = try FileHandle(forReadingFrom: fileURL)
                defer { try? reader.close() }
                while true {
                    let shouldContinue: Bool = try autoreleasepool {
                        guard let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty else {
                            return false
                        }
                        written += chunk.count
                        try policy.validate(name: fileName, isImage: isImage, bytes: written)
                        try writer.write(contentsOf: chunk)
                        return true
                    }
                    if !shouldContinue { break }
                }
                try policy.validate(name: fileName, isImage: isImage, bytes: written)
            } else if let fallbackData {
                try policy.validate(name: fileName, isImage: isImage, bytes: fallbackData.count)
                try writer.write(contentsOf: fallbackData)
            } else {
                throw AIClientError.uploadFailed("本地附件文件不存在")
            }

            if let epilogueData = "\r\n--\(boundary)--\r\n".data(using: .utf8) {
                try writer.write(contentsOf: epilogueData)
            }
        }.value

        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // DeepSeek 服务端解析 PDF/Word/PPT 同步耗时最高可达 120s，上传超时放宽至 180s
        request.timeoutInterval = 180
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if isOpenAI {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        } else {
            ProviderRouting.authenticateAnthropic(&request, secret: secret, account: useAccount, files: true)
        }

        let respData: Data
        let response: URLResponse
        do {
            (respData, response) = try await URLSession.shared.upload(for: request, fromFile: tempMultipartURL)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw error
            }
            await AppLogStore.shared.record(.error, source: "api.upload", message: ClientDiagnostics.failure(error))
            throw AIClientError.uploadFailed("网络连接异常（\(error.localizedDescription)）")
        }
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = extractUploadErrorMessage(from: respData)
            await AppLogStore.shared.record(.error, source: "api.upload", message: "HTTP \(http.statusCode)")
            throw AIClientError.httpError(http.statusCode, msg)
        }
        if let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
           let id = obj["id"] as? String, !id.isEmpty {
            return id
        }
        throw AIClientError.decodingError
    }

    private static func extractUploadErrorMessage(from data: Data) -> String {
        let msg = extractErrorMessage(from: data)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any],
           let code = err["code"] as? String, !code.isEmpty,
           !msg.localizedCaseInsensitiveContains(code) {
            return msg.isEmpty ? code : "\(msg) (\(code))"
        }
        return msg
    }

    // MARK: - Multi-Provider Balance Query (1:1 balance.ts)

    /// 多服务商账户余额查询：自动适配 DeepSeek 账号/API、RankAI、OpenRouter、SiliconFlow 及标准 OpenAI 账单订阅额度接口。
    static func fetchBalance(
        secret: String,
        useAccount: Bool,
        baseUrl: String,
        locale: AppLocale
    ) async -> AccountBalance? {
        guard !secret.isEmpty else { return nil }
        let origin = useAccount ? deepSeekOrigin : normalizeOrigin(baseUrl)

        if useAccount {
            guard let url = URL(string: "\(deepSeekOrigin)/user/balance") else { return nil }
            if let payload = await fetchJSON(url: url, headers: ["x-dsh-auth-token": secret]) {
                return parseDeepSeekBalance(payload, locale: locale)
            }
            return nil
        }

        let authHeaders = ["Authorization": "Bearer \(secret)"]

        if isRankAIHost(baseUrl) {
            if let v1URL = URL(string: "\(origin)/v1/user/balance"),
               let payload = await fetchJSON(url: v1URL, headers: authHeaders),
               let bal = parseDeepSeekBalance(payload, locale: locale) {
                return bal
            }
            if let dsURL = URL(string: "\(origin)/user/balance"),
               let payload = await fetchJSON(url: dsURL, headers: authHeaders),
               let bal = parseDeepSeekBalance(payload, locale: locale) {
                return bal
            }
            return nil
        }

        if let dsURL = URL(string: "\(origin)/user/balance"),
           let payload = await fetchJSON(url: dsURL, headers: authHeaders),
           let bal = parseDeepSeekBalance(payload, locale: locale) {
            return bal
        }
        if let v1URL = URL(string: "\(origin)/v1/user/balance"),
           let payload = await fetchJSON(url: v1URL, headers: authHeaders),
           let bal = parseDeepSeekBalance(payload, locale: locale) {
            return bal
        }

        let lower = origin.lowercased()

        if lower.contains("openrouter.ai"),
           let url = URL(string: "\(origin)/api/v1/credits"),
           let payload = await fetchJSON(url: url, headers: authHeaders) as? [String: Any] {
            let node = (payload["data"] as? [String: Any]) ?? payload
            if let total = node["total_credits"] as? Double,
               let used = node["total_usage"] as? Double {
                let remaining = total - used
                return buildBalance(currency: "USD", numeric: remaining, isAvailable: remaining > 0)
            }
            return nil
        }

        if lower.contains("siliconflow"),
           let url = URL(string: "\(origin)/v1/user/info"),
           let payload = await fetchJSON(url: url, headers: authHeaders) as? [String: Any] {
            let node = (payload["data"] as? [String: Any]) ?? payload
            if let str = node["totalBalance"] as? String, let num = Double(str) {
                return buildBalance(currency: "CNY", numeric: num, isAvailable: num > 0)
            }
            if let num = node["totalBalance"] as? Double {
                return buildBalance(currency: "CNY", numeric: num, isAvailable: num > 0)
            }
            return nil
        }

        if let subURL = URL(string: "\(origin)/v1/dashboard/billing/subscription"),
           let sub = await fetchJSON(url: subURL, headers: authHeaders) as? [String: Any],
           let hardLimit = sub["hard_limit_usd"] as? Double,
           hardLimit > 0 && hardLimit < balanceLimitCeilingUSD {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            let start = df.string(from: Date().addingTimeInterval(-usageLookback))
            let end = df.string(from: Date().addingTimeInterval(86400))
            if let usageURL = URL(string: "\(origin)/v1/dashboard/billing/usage?start_date=\(start)&end_date=\(end)"),
               let usage = await fetchJSON(url: usageURL, headers: authHeaders) as? [String: Any],
               let totalUsage = usage["total_usage"] as? Double {
                let remaining = hardLimit - totalUsage / 100.0
                return buildBalance(currency: "USD", numeric: remaining, isAvailable: remaining > 0)
            }
        }
        return nil
    }

    private static func fetchJSON(url: URL, headers: [String: String]) async -> Any? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func parseNumericField(_ raw: Any?) -> Double? {
        if let s = raw as? String {
            let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
            return (v?.isFinite == true) ? v : nil
        }
        if let d = raw as? Double, d.isFinite { return d }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func formatBalanceNumeric(_ numeric: Double) -> String {
        if numeric != 0 && abs(numeric) < 0.01 {
            var s = String(format: "%.4f", numeric)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return s
        }
        return String(format: "%.2f", numeric)
    }

    private static func parseDeepSeekBalance(_ payload: Any, locale: AppLocale) -> AccountBalance? {
        guard let dict = payload as? [String: Any],
              let infos = dict["balance_infos"] as? [[String: Any]]
        else { return nil }

        struct Candidate {
            let currency: String
            let numeric: Double
            let granted: Double?
            let toppedUp: Double?
        }
        let candidates: [Candidate] = infos.compactMap { item in
            guard let currency = item["currency"] as? String,
                  let value = parseNumericField(item["total_balance"])
            else { return nil }
            return Candidate(
                currency: currency,
                numeric: value,
                granted: parseNumericField(item["granted_balance"]),
                toppedUp: parseNumericField(item["topped_up_balance"])
            )
        }
        guard !candidates.isEmpty else { return nil }
        let preferred = locale == .zhCN ? "CNY" : "USD"
        let positive = candidates.filter { $0.numeric > 0 }
        let pool = positive.isEmpty ? candidates : positive
        guard let chosen = pool.first(where: { $0.currency.uppercased() == preferred }) ?? pool.first else {
            return nil
        }
        let isAvailable = (dict["is_available"] as? Bool) ?? (chosen.numeric > 0)

        var parsedLots: [GrantedCreditLot] = []
        if let rawLots = dict["granted_lots"] as? [[String: Any]] {
            for (idx, rawLot) in rawLots.enumerated() {
                // 兼容服务端实际字段 remaining_balance 与文档字段 remaining_credits
                guard let rem = parseNumericField(rawLot["remaining_balance"] ?? rawLot["remaining_credits"]) else {
                    continue
                }
                parsedLots.append(GrantedCreditLot(
                    id: (rawLot["id"] as? String) ?? String(idx),
                    remainingBalance: formatBalanceNumeric(rem),
                    expiresAt: rawLot["expires_at"] as? String,
                    channelScope: (rawLot["channel_scope"] as? String) ?? "global"
                ))
            }
        }

        let dailyQuotaMode = (dict["app_daily_quota_mode"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let unlimited = dict["unlimited"] as? Bool

        var result = buildBalance(currency: chosen.currency, numeric: chosen.numeric, isAvailable: isAvailable)
        result.grantedBalance = chosen.granted.map(formatBalanceNumeric)
        result.toppedUpBalance = chosen.toppedUp.map(formatBalanceNumeric)
        result.grantedLots = parsedLots.isEmpty ? nil : parsedLots
        result.dailyQuotaMode = (dailyQuotaMode?.isEmpty == false) ? dailyQuotaMode : nil
        result.unlimited = unlimited
        return result
    }

    private static func buildBalance(currency: String, numeric: Double, isAvailable: Bool) -> AccountBalance {
        let amount = formatBalanceNumeric(numeric)
        let upper = currency.uppercased()
        let formatted: String
        switch upper {
        case "CNY", "RMB": formatted = "¥\(amount)"
        case "USD": formatted = "$\(amount)"
        case "EUR": formatted = "€\(amount)"
        default: formatted = "\(upper) \(amount)"
        }
        return AccountBalance(currency: upper, totalBalance: amount, formatted: formatted, isAvailable: isAvailable)
    }

    // MARK: - Streaming Chat (Anthropic + DeepSeek Tools/Thinking + OpenAI Compatible)

    /// 发起单次流式对话的完整不可变/可变参数包，贯通历史消息、压缩跨度、当轮提问、前缀续写目标、鉴权路由及协议降级开关。
    struct StreamParams {
        var history: [ChatMessage]
        var compactions: [CompactionSpan]?
        var question: ChatMessage
        let prefixReply: ChatMessage?
        let useAccount: Bool
        let apiProtocol: ApiProtocol
        let baseUrl: String
        let secret: String
        var model: String
        let customSystemPrompt: String
        var thinkingEnabled: Bool
        var searchEnabled: Bool
        var wantsTitle: Bool
        let latestReminder: String?
        var omitExtendedFor1M: Bool
        var rejectedFileIds: Set<String>
        var imageCap: Int
        var openAIFileBlockStyle: OpenAIFileBlockStyle = .deepseekFlat
        var openAIForceInlineFallback: Bool = false
        var openAISearchMode: OpenAISearchMode = .none
        var openAIIncludeThinking: Bool = false
        var requiresSummaryFinish: Bool = false
        var requiresStudioFinish: Bool = false
        var requestScope: StreamRequestScope? = nil
        var compactionLimit: CompactionRequestLimit? = nil
        var maxOutputTokens: Int? = nil
        var imageMemory: ImageMemoryPlan? = nil
        var markUnsent = false
        /// User-authored text before recall, role knowledge or director synthesis is prefixed.
        var originalDocumentQuery: String? = nil
        var fixedMemories: [FixedMemory] = []
        /// Already fetched once for this user turn. Never add native web tools alongside it.
        var searchReference: SearchReference? = nil
        var allowAutomaticLinkReading = true

        /// Inspect the provider's reason before mapping it to the chat UI's stop reasons.
        func validateFinish(_ reason: String?) throws {
            if requiresSummaryFinish { try CompactionRejection.requireNormalFinish(reason) }
            guard requiresStudioFinish else { return }
            switch reason?.lowercased() {
            case "stop", "end_turn": return
            case "refusal", "content_filter", "safety", "recitation", "blocklist", "prohibited_content", "spii", "image_safety":
                throw StudioResponseError.refused
            default: throw StudioResponseError.incomplete
            }
        }

        func rejectMalformedFrame() throws -> Never {
            if requiresSummaryFinish { throw CompactionRejection.incomplete }
            if requiresStudioFinish { throw StudioResponseError.incomplete }
            throw AIClientError.streamError("服务端返回错误或不完整的数据，回复未完成。")
        }

        func rejectTemplateOrRefusal() throws {
            if requiresSummaryFinish { throw CompactionRejection.invalid }
            if requiresStudioFinish { throw StudioResponseError.refused }
        }
    }

    /// 消费摘要生成专用的 `AIStreamEvent` 流，拒绝任何模板/拒答块并强制校验收到正常结束停止原因后返回完整摘要文本。
    static func collectSummary(_ events: AsyncThrowingStream<AIStreamEvent, Error>) async throws -> String {
        var rawSummary = ""
        var endedNormally = false
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .blockStart(_, let block):
                if case .text(_, let text, _, let template) = block {
                    if template { throw CompactionRejection.invalid }
                    rawSummary += text
                }
            case .textDelta(_, let text):
                rawSummary += text
            case .messageDelta(let reason, _):
                guard let reason else { continue }
                try CompactionRejection.requireNormalFinish(reason)
                endedNormally = true
            default:
                break
            }
        }
        try Task.checkCancellation()
        guard endedNormally else { throw CompactionRejection.incomplete }
        return rawSummary
    }

    /// 统一流式对话总入口：校验凭据与当轮附件配额后，按协议分发至 Gemini、OpenAI 兼容或 Anthropic/DeepSeek SSE 流处理器，并在取消时联动终止底层网络任务。
    static func streamChat(_ params: StreamParams) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let requestInfo = ClientDiagnostics.request(params)
                do {
                    guard !params.secret.isEmpty else {
                        throw AIClientError.missingConfiguration
                    }
                    let policy = AttachmentPolicy(baseURL: params.baseUrl, useAccount: params.useAccount)
                    for file in params.question.files where file.size > 0 {
                        try policy.validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size)
                    }
                    let scope = params.requestScope ?? StreamRequestScope()
                    if !params.useAccount && params.apiProtocol == .gemini {
                        try await streamGemini(params, scope: scope, continuation: continuation)
                    } else if !params.useAccount && params.apiProtocol == .openai {
                        try await streamOpenAI(params, scope: scope, continuation: continuation)
                    } else {
                        try await streamAnthropic(params, scope: scope, continuation: continuation)
                    }
                    await AppLogStore.shared.record(.info, source: "api.stream", message: requestInfo + " completed")
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    await AppLogStore.shared.record(.error, source: "api.stream", message: requestInfo + " " + ClientDiagnostics.failure(error))
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 从线性可见历史消息序列中提取有效的 `(user, assistant)` 上下文问答轮次（剔除拒答、空回复、系统模板块以及标记了 `excludeFromMemory` 的隐私附件，并注入首轮开场白上下文）。
    static func contextRounds(_ history: [ChatMessage]) -> [(question: ChatMessage, reply: ChatMessage)] {
        var opening = TurnContext.opening(in: history)
        return history.indices.dropLast().compactMap { index in
            var question = history[index]
            let reply = history[index + 1]
            guard question.role == .user, reply.role == .assistant,
                  reply.status == .done || reply.status == .stopped,
                  reply.stopReason != "refusal", !reply.fullTextContent.isEmpty,
                  !reply.blocks.contains(where: {
                      if case .text(_, _, _, let isTemplate) = $0 { return isTemplate }
                      return false
                  })
            else { return nil }
            let optOut = !question.files.isEmpty && AttachmentHistoryIntent.excludesOriginals(in: question.content)
            question.files.removeAll { optOut || $0.excludeFromMemory == true }
            question = TurnContext.question(question, opening: opening)
            opening = nil
            return (question, reply)
        }
    }

    /// 执行 Anthropic / DeepSeek Messages SSE 协议流式请求：投影压缩摘要与召回记忆、注入 `latest_reminder`、裁剪历史图片配额、启用 DeepSeek 搜索/读链接工具并逐行解析内容块增量事件。
    private static func streamAnthropic(
        _ params: StreamParams, scope: StreamRequestScope,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = resolveAnthropicEndpoint(params.baseUrl, useAccount: params.useAccount, path: "messages") else {
            throw AIClientError.invalidURL
        }

        let anthropicMode = ProviderRouting.anthropicMode(baseURL: params.baseUrl, useAccount: params.useAccount)
        let isDeepSeekTarget = anthropicMode == .deepSeekAnthropicExt
        let allowInlineFallback = anthropicMode == .standardAnthropicProxy
        let effectiveImageCap = allowInlineFallback ? min(params.imageCap, maxOpenAIInlineImages) : params.imageCap
        let systemPrompt = params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (isDeepSeekTarget ? defaultSystemPrompt : "")
            : params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        var payloadMessages: [[String: Any]] = []
        let images = scope.beginImages()
        var positions = [Int: [Int: StreamImageSelection.Position]]()
        var originalBlockCounts = [Int: Int]()
        var slotByPosition = [StreamImageSelection.Position: HistoryImageRejection.WireImageSlot]()
        var previousReminder: String?

        func appendReminder(_ reminder: String?) {
            guard isDeepSeekTarget,
                  let currentReminder = params.latestReminder, !currentReminder.isEmpty,
                  let reminder, !reminder.isEmpty else { return }
            let normalized = LocationCatalog.normalizeLatestReminder(reminder)
            guard normalized != previousReminder else { return }
            payloadMessages.append(["role": "latest_reminder", "content": normalized])
            previousReminder = normalized
        }

        let currentScope = providerScope(
            apiProtocol: params.apiProtocol,
            useAccount: params.useAccount,
            baseUrl: params.baseUrl,
            secret: params.secret
        )
        var anthropicRuleTextCache: [AttachmentUploadKey: String?] = [:]
        let cachedAnthropicRuleText: (FileAttachment) -> String? = { file in
            let key = AttachmentUploadKey(file)
            if let existing = anthropicRuleTextCache[key] { return existing }
            let loaded = AttachmentStore.readCompleteRuleOriginal(for: file)
            anthropicRuleTextCache[key] = loaded
            return loaded
        }
        var omittedByProjection = 0
        var hasLongTermRules = false
        var pins = FixedMemory.Projection()
        let projected = ContextCompaction.groupedForWire(params.projectedItems(
            onDocumentOmitted: { omittedByProjection += 1 }, onLongTermRules: { hasLongTermRules = true },
            onFixedMemory: { pins = $0 },
            readRuleText: cachedAnthropicRuleText))

        let currentEffectiveQuestion = TurnContext.current(
            params, hasRounds: !projected.isEmpty, includeReminder: !isDeepSeekTarget,
            documentUnavailable: omittedByProjection > 0, hasLongTermRules: hasLongTermRules, fixedMemory: pins
        )
        _ = try buildCurrentAnthropicTurn(
            currentEffectiveQuestion,
            currentScope: currentScope,
            imageCap: effectiveImageCap,
            allowInlineFallback: allowInlineFallback
        )
        var inlineImageBudget = maxOpenAIInlineImages
        var inlinePayloadBytesBudget = maxOpenAIInlineImageBytes
        guard let currentBuiltTurn = buildAnthropicUserTurnDetails(
            currentEffectiveQuestion,
            rejectedFileIds: [],
            currentScope: currentScope,
            projectedIndex: projected.count,
            allowInlineFallback: allowInlineFallback,
            inlineImageBudget: &inlineImageBudget,
            inlinePayloadBytesBudget: &inlinePayloadBytesBudget,
            isCurrentTurn: true
        ) else {
            throw AIClientError.decodingError
        }
        let currentDeliveredCount = currentBuiltTurn.deliveredCount
        let currentWireSlots = currentBuiltTurn.wireSlots
        var fullyDeliveredFileIds = currentBuiltTurn.deliveredFileIds

        var historyTurnsByIndex = [Int: AnthropicUserTurnDetails]()
        for index in stride(from: projected.count - 1, through: 0, by: -1) {
            switch projected[index] {
            case .compaction(let span, let carriedFiles):
                guard !carriedFiles.isEmpty else { continue }
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                if let turn = buildAnthropicUserTurnDetails(
                    ChatMessage(role: .user, content: pair.userText, files: carriedFiles),
                    rejectedFileIds: params.rejectedFileIds,
                    currentScope: currentScope,
                    projectedIndex: index,
                    allowInlineFallback: allowInlineFallback,
                    inlineImageBudget: &inlineImageBudget,
                    inlinePayloadBytesBudget: &inlinePayloadBytesBudget,
                    isCurrentTurn: false
                ) {
                    historyTurnsByIndex[index] = turn
                    fullyDeliveredFileIds.formUnion(turn.deliveredFileIds)
                }

            case .round(let question, let reply):
                var effectiveQuestion = question
                if let recalledPrefix = reply.recalledMemory?.blockText, !recalledPrefix.isEmpty {
                    effectiveQuestion.content = effectiveQuestion.content.isEmpty
                        ? recalledPrefix
                        : "\(recalledPrefix)\n\n\(effectiveQuestion.content)"
                }
                if let turn = buildAnthropicUserTurnDetails(
                    effectiveQuestion,
                    rejectedFileIds: params.rejectedFileIds,
                    currentScope: currentScope,
                    projectedIndex: index,
                    allowInlineFallback: allowInlineFallback,
                    inlineImageBudget: &inlineImageBudget,
                    inlinePayloadBytesBudget: &inlinePayloadBytesBudget,
                    isCurrentTurn: false
                ) {
                    historyTurnsByIndex[index] = turn
                    fullyDeliveredFileIds.formUnion(turn.deliveredFileIds)
                }
            }
        }

        let postBudgetAnthropicAnchor: CompactionSpan? = (params.compactions?.contains(where: { $0.disabled != true }) == true && !params.documentRequest.declinesDocuments)
            ? ContextCompaction.buildAnchoredRuleSpan(
                history: params.history,
                compactions: params.compactions,
                excludingNames: params.documentRequest.currentOnlyNames,
                current: params.question.files,
                representedSources: pins.representedSources,
                readRuleText: cachedAnthropicRuleText,
                isTailFileDelivered: { fullyDeliveredFileIds.contains($0.id) }
            )
            : nil
        let hasTopAnthropicAnchor: Bool = {
            if case .compaction(let firstSpan, _) = projected.first,
               firstSpan.title == "全局规则与设定原文锚定", firstSpan.coveredRounds == 0 {
                return true
            }
            return false
        }()
        if let anchor = postBudgetAnthropicAnchor, !hasTopAnthropicAnchor {
            let pair = ContextCompaction.toCompactionMessagePair(anchor)
            payloadMessages.append(["role": "user", "content": pair.userText])
            payloadMessages.append(["role": "assistant", "content": [["type": "text", "text": pair.assistantText]]])
        }

        var totalBuiltDelivered = currentDeliveredCount
        var totalBuiltHistoryImages = 0

        for (index, item) in projected.enumerated() {
            switch item {
            case .compaction(let span, let carriedFiles):
                let effectiveSpan = (index == 0 && hasTopAnthropicAnchor) ? (postBudgetAnthropicAnchor ?? span) : span
                let pair = ContextCompaction.toCompactionMessagePair(effectiveSpan, carriedFiles: carriedFiles)
                if !carriedFiles.isEmpty, let turn = historyTurnsByIndex[index] {
                    let msgIdx = payloadMessages.count
                    if !turn.images.isEmpty {
                        positions[msgIdx] = turn.images
                        originalBlockCounts[msgIdx] = (turn.message["content"] as? [[String: Any]])?.count ?? 0
                        for (bi, pos) in turn.images {
                            if let slot = turn.wireSlots[bi] { slotByPosition[pos] = slot }
                        }
                        totalBuiltHistoryImages += turn.images.count
                    }
                    totalBuiltDelivered += turn.deliveredCount
                    payloadMessages.append(turn.message)
                } else {
                    payloadMessages.append(["role": "user", "content": pair.userText])
                }
                payloadMessages.append(["role": "assistant", "content": [["type": "text", "text": pair.assistantText]]])

            case .round(_, let reply):
                guard let turn = historyTurnsByIndex[index] else { continue }
                let blocks = buildAnthropicAssistantBlocks(reply, includeReadLinks: isDeepSeekTarget
                    && params.searchReference == nil && (params.allowAutomaticLinkReading || params.searchEnabled))
                guard !blocks.isEmpty else { continue }
                appendReminder(reply.latestReminder)
                let msgIdx = payloadMessages.count
                if !turn.images.isEmpty {
                    positions[msgIdx] = turn.images
                    originalBlockCounts[msgIdx] = (turn.message["content"] as? [[String: Any]])?.count ?? 0
                    for (bi, pos) in turn.images {
                        if let slot = turn.wireSlots[bi] { slotByPosition[pos] = slot }
                    }
                    totalBuiltHistoryImages += turn.images.count
                }
                totalBuiltDelivered += turn.deliveredCount
                payloadMessages.append(turn.message)
                payloadMessages.append(["role": "assistant", "content": blocks])
            }
        }

        appendReminder(params.latestReminder)
        let currentMsgIdx = payloadMessages.count
        payloadMessages.append(currentBuiltTurn.message)

        if let prefix = params.prefixReply, prefix.canContinueReply {
            let prefixBlocks = buildAnthropicAssistantBlocks(
                prefix,
                isPrefix: true,
                thinking: params.thinkingEnabled,
                requireThinkingSignature: !isDeepSeekTarget
            )
            if prefixBlocks.contains(where: {
                let text = ($0["text"] ?? $0["thinking"]) as? String ?? ""
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                payloadMessages.append(["role": "assistant", "content": prefixBlocks])
                let startsWithSignedThinking = (prefixBlocks.first?["type"] as? String) == "thinking"
                    && !((prefixBlocks.first?["signature"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                if !isDeepSeekTarget && params.thinkingEnabled && !startsWithSignedThinking {
                    payloadMessages.append([
                        "role": "user",
                        "content": "Continue the preceding reply in the same language and style. Output only new text after its final character.",
                    ])
                }
            }
        }

        let currentImageCount = params.question.files.filter(\.isImage).count
        images.limitAnthropicHistory(
            &payloadMessages, positions: positions, budget: effectiveImageCap - currentImageCount
        )

        var finalWireImages = [Int: [Int: HistoryImageRejection.WireImageSlot]]()
        if !currentWireSlots.isEmpty {
            finalWireImages[currentMsgIdx] = currentWireSlots
        }
        for (msgIdx, origPositions) in positions {
            guard let origCount = originalBlockCounts[msgIdx] else { continue }
            var mapped = [Int: HistoryImageRejection.WireImageSlot]()
            var newBi = 0
            for origBi in 0..<origCount {
                if let pos = origPositions[origBi] {
                    if images.sent.contains(pos) {
                        if let slot = slotByPosition[pos] {
                            mapped[newBi] = slot
                        }
                        newBi += 1
                    }
                } else {
                    newBi += 1
                }
            }
            if !mapped.isEmpty {
                finalWireImages[msgIdx] = mapped
            }
        }

        let hasAnyFile = payloadMessages.contains { message in
            guard message["role"] as? String == "user",
                  let blocks = message["content"] as? [[String: Any]] else { return false }
            return blocks.contains { ($0["source"] as? [String: Any])?["type"] as? String == "file" }
        }
        let trimmedHistoryImages = max(0, totalBuiltHistoryImages - images.sent.count)
        let actuallyDeliveredTotal = max(0, totalBuiltDelivered - trimmedHistoryImages)
        let totalRequestedAttachments = projected.reduce(params.question.files.count) { count, item in
            switch item {
            case .round(let question, _): return count + question.files.count
            case .compaction(_, let carried): return count + carried.count
            }
        }
        let omittedHistory = omittedByProjection + max(0, totalRequestedAttachments - actuallyDeliveredTotal)

        var body: [String: Any] = [
            "model": params.model,
            "messages": payloadMessages,
            "stream": true,
        ]
        if !systemPrompt.isEmpty {
            body["system"] = systemPrompt
        }

        let clampedMaxOutput = params.maxOutputTokens.map { min(131_072, max(256, $0)) }
        if isDeepSeekTarget {
            if let maxOut = clampedMaxOutput {
                body["max_tokens"] = maxOut
            }
            body["thinking"] = ["type": params.thinkingEnabled ? "enabled" : "disabled"]
            let hasDocWithoutSearch = !params.searchEnabled
                && params.question.files.contains(where: { !$0.isImage })
                && params.question.content.range(of: #"https?://"#, options: [.regularExpression, .caseInsensitive]) == nil
            let omitExtended = params.omitExtendedFor1M || hasDocWithoutSearch
            body["safety_check"] = ["level": omitExtended ? "low" : "high"]
            if !omitExtended {
                var tools: [[String: String]] = [
                    ["type": "deepseek_read_url", "name": "deepseek_read_url"],
                ]
                if params.searchEnabled {
                    tools.append(["type": "deepseek_web_search", "name": "deepseek_web_search"])
                }
                if params.searchReference == nil && (params.searchEnabled || params.allowAutomaticLinkReading) {
                    body["tools"] = tools
                }
                if params.wantsTitle {
                    body["title"] = ["enabled": true]
                }
            }
        } else {
            let budgetTokens = 2048
            let configuredMax = clampedMaxOutput ?? 8192
            body["max_tokens"] = params.thinkingEnabled ? max(configuredMax, budgetTokens + 1024) : configuredMax
            if params.thinkingEnabled {
                body["thinking"] = ["type": "enabled", "budget_tokens": budgetTokens]
            }
            if params.searchReference == nil && params.searchEnabled && !params.omitExtendedFor1M {
                body["tools"] = [
                    ["type": "web_search_20250305", "name": "web_search"],
                ]
            }
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        ProviderRouting.authenticateAnthropic(&request, secret: params.secret, account: params.useAccount, files: hasAnyFile)
        let bodySpillURL = try attachStreamingJSONBody(
            body, to: &request, scope: scope, images: images,
            canDropExtendedFields: body["tools"] != nil,
            compactionLimit: params.compactionLimit
        )
        defer {
            if let bodySpillURL {
                try? FileManager.default.removeItem(at: bodySpillURL)
            }
        }

        let (bytes, response) = try await openStreamBytes(for: request, markUnsent: params.markUnsent)
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        if !(200...299).contains(http.statusCode) {
            let errorText = try await collectErrorText(from: bytes)
            if params.compactionLimit != nil {
                throw AIClientError.httpError(http.statusCode, errorText)
            }
            let error = AIClientError.httpError(http.statusCode, errorText)
            if let reportedCap = error.tooManyImagesLimit() {
                guard currentImageCount + images.sent.count > reportedCap else { throw error }
                throw AIClientError.tooManyImages(maxImages: reportedCap, message: errorText)
            }
            if let rejection = HistoryImageRejection.resolve(
                error, sent: payloadMessages, wireImages: finalWireImages,
                current: params.question.files, excluded: params.rejectedFileIds
            ) {
                throw rejection
            }
            throw error.invalidatedFiles(in: payloadMessages) ?? error
        }
        guard isEventStream(http) else {
            throw AIClientError.streamError("服务端没有返回流式回复。")
        }

        if omittedHistory > 0 { continuation.yield(.historyAttachmentsOmitted(omittedHistory)) }
        var frames = StreamFrameReader()
        var sawMessageStop = false
        var sawStopReason = false
        for try await rawLine in SSELineSequence(bytes: bytes) {
            try Task.checkCancellation()
            guard let obj = try frames.read(rawLine, for: params), !sawMessageStop else { continue }
            let type = obj["type"] as? String ?? ""
            switch type {
            case "message_start":
                if let messageObj = obj["message"] as? [String: Any],
                   let usageObj = messageObj["usage"] as? [String: Any] {
                    let rawInput = usageObj["input_tokens"] as? Int
                    let cacheCreate = usageObj["cache_creation_input_tokens"] as? Int
                    let cacheRead = usageObj["cache_read_input_tokens"] as? Int
                    let totalInput: Int? = (rawInput != nil || cacheCreate != nil || cacheRead != nil)
                        ? (rawInput ?? 0) + (cacheCreate ?? 0) + (cacheRead ?? 0)
                        : nil
                    let outputTokens = usageObj["output_tokens"] as? Int
                    let cachedTokens: Int? = cacheRead.flatMap { ($0 > 0 || (totalInput ?? 0) > 0) ? $0 : nil }
                    if totalInput != nil || outputTokens != nil || cachedTokens != nil {
                        continuation.yield(.usage(inputTokens: totalInput, outputTokens: outputTokens, cachedInputTokens: cachedTokens))
                    }
                }

            case "content_block_start":
                guard let idx = obj["index"] as? Int,
                      let blockDict = obj["content_block"] as? [String: Any]
                else { continue }
                if let parsedBlock = parseAnthropicStartBlock(blockDict) {
                    if case .text(_, _, _, true) = parsedBlock { try params.rejectTemplateOrRefusal() }
                    continuation.yield(.blockStart(index: idx, block: parsedBlock))
                } else if (blockDict["type"] as? String) == "tool_use" {
                    continuation.yield(.disablePrefix)
                }

            case "content_block_delta":
                guard let idx = obj["index"] as? Int,
                      let delta = obj["delta"] as? [String: Any],
                      let deltaType = delta["type"] as? String
                else { continue }
                switch deltaType {
                case "text_delta":
                    if let text = delta["text"] as? String, !text.isEmpty {
                        continuation.yield(.textDelta(index: idx, text: text))
                    }
                case "thinking_delta":
                    if let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                        continuation.yield(.thinkingDelta(index: idx, thinking: thinking))
                    }
                case "signature_delta":
                    if let sig = delta["signature"] as? String, !sig.isEmpty {
                        continuation.yield(.signatureDelta(index: idx, signature: sig))
                    }
                case "citations_delta":
                    if let cite = delta["citation"] as? [String: Any],
                       let url = cite["url"] as? String {
                        continuation.yield(.citationDelta(
                            index: idx,
                            citation: TextCitation(
                                url: url,
                                title: cite["title"] as? String,
                                citedText: cite["cited_text"] as? String
                            )
                        ))
                    }
                default:
                    break
                }

            case "content_block_stop":
                if let idx = obj["index"] as? Int {
                    continuation.yield(.blockStop(index: idx))
                }

            case "message_delta":
                if let usageObj = obj["usage"] as? [String: Any] {
                    let rawInput = usageObj["input_tokens"] as? Int
                    let cacheCreate = usageObj["cache_creation_input_tokens"] as? Int
                    let cacheRead = usageObj["cache_read_input_tokens"] as? Int
                    let totalInput: Int? = (rawInput != nil || cacheCreate != nil || cacheRead != nil)
                        ? (rawInput ?? 0) + (cacheCreate ?? 0) + (cacheRead ?? 0)
                        : nil
                    let outputTokens = usageObj["output_tokens"] as? Int
                    let cachedTokens: Int? = cacheRead.flatMap { ($0 > 0 || (totalInput ?? 0) > 0) ? $0 : nil }
                    if totalInput != nil || outputTokens != nil || cachedTokens != nil {
                        continuation.yield(.usage(inputTokens: totalInput, outputTokens: outputTokens, cachedInputTokens: cachedTokens))
                    }
                }
                if let delta = obj["delta"] as? [String: Any] {
                    let stopReason = delta["stop_reason"] as? String
                    if let stopReason, !stopReason.isEmpty {
                        try params.validateFinish(stopReason)
                        sawStopReason = true
                    }
                    let title = delta["title"] as? String
                    continuation.yield(.messageDelta(stopReason: stopReason, title: title))
                }

            case "message_stop":
                if !sawStopReason { try params.validateFinish(nil) }
                sawMessageStop = true

            default:
                break
            }
        }
        try frames.finish(for: params)
        if !sawStopReason && !sawMessageStop {
            if params.compactionLimit != nil { throw CompactionRejection.incomplete }
            throw AIClientError.interruptedStream
        }
    }

    /// 将历史或待续写的助手消息序列化为 Anthropic `content` 块数组（前缀续写且开启思考时按需校验非空 `signature`，DeepSeek 渠道按需回传带签名的 `read_link` 网页抓取块）。
    private static func buildAnthropicAssistantBlocks(
        _ message: ChatMessage,
        isPrefix: Bool = false,
        thinking: Bool = false,
        includeReadLinks: Bool = false,
        requireThinkingSignature: Bool = false
    ) -> [[String: Any]] {
        if message.blocks.isEmpty, !message.content.isEmpty {
            return [["type": "text", "text": message.content]]
        }
        var blocks: [[String: Any]] = []
        var text = ""
        func flushText() {
            guard !text.isEmpty else { return }
            let separator = blocks.last?["type"] as? String == "text" ? "\n\n" : ""
            blocks.append(["type": "text", "text": separator + text])
            text = ""
        }
        let unsignedLinks = includeReadLinks ? Set(message.blocks.compactMap { block -> String? in
            guard case .webFetchResult(_, let toolUseId, "read_link", let result, let signature) = block,
                  result.errorCode == nil, signature?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            else { return nil }
            return toolUseId
        }) : []
        for block in message.blocks {
            switch block {
            case .text(_, let value, _, _):
                text += value
            case .thinking(_, let value, let signature, _, _, _):
                if isPrefix && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                flushText()
                if isPrefix && thinking {
                    let trimmedSignature = signature?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !requireThinkingSignature || !trimmedSignature.isEmpty {
                        blocks.append(["type": "thinking", "thinking": value, "signature": signature ?? ""])
                    }
                }
            case .serverToolUse(_, let info):
                flushText()
                if includeReadLinks, info.kind == "read_link", !unsignedLinks.contains(info.id), let url = info.url {
                    blocks.append(["type": "server_tool_use", "kind": "read_link", "id": info.id,
                                   "name": info.name, "input": ["action": info.action, "url": url]])
                }
            case .webFetchResult(_, let toolUseId, let kind, let result, let signature):
                flushText()
                guard includeReadLinks, kind == "read_link", !unsignedLinks.contains(toolUseId) else { continue }
                var content: [String: Any]
                if let code = result.errorCode {
                    content = ["type": "web_fetch_tool_result_error", "error_code": code]
                } else if let url = result.url {
                    let document: [String: Any] = [
                        "type": "document", "title": result.title as Any? ?? NSNull(),
                        "source": ["type": "text", "media_type": "text/plain", "data": result.documentText ?? ""],
                    ]
                    content = ["type": "web_fetch_result", "url": url, "content": document,
                               "published_at": result.publishedAt as Any? ?? NSNull()]
                } else {
                    continue
                }
                var resultBlock: [String: Any] = ["type": "web_fetch_tool_result", "tool_use_id": toolUseId,
                                                  "kind": kind, "content": content]
                if let signature { resultBlock["signature"] = signature }
                blocks.append(resultBlock)
            case .webSearchResult:
                flushText()
            }
        }
        flushText()
        return blocks
    }

    /// 解析 Anthropic `content_block_start` 事件中的初始内容块（`text`、`thinking`、`server_tool_use`、`web_search_tool_result`、`web_fetch_tool_result`）。
    private static func parseAnthropicStartBlock(_ dict: [String: Any]) -> ReplyBlock? {
        guard let type = dict["type"] as? String else { return nil }
        switch type {
        case "text":
            let text = dict["text"] as? String ?? ""
            let isTemplate = dict["is_template"] as? Bool ?? false
            var citations: [TextCitation] = []
            if let rawCites = dict["citations"] as? [[String: Any]] {
                for c in rawCites {
                    if let url = c["url"] as? String {
                        citations.append(TextCitation(url: url, title: c["title"] as? String, citedText: c["cited_text"] as? String))
                    }
                }
            }
            return .text(id: UUID(), text: text, citations: citations, isTemplate: isTemplate)

        case "thinking":
            let thinking = dict["thinking"] as? String ?? ""
            let signature = dict["signature"] as? String
            return .thinking(id: UUID(), text: thinking, signature: signature, startedAt: Date(), endedAt: nil, elapsedSeconds: nil)

        case "server_tool_use":
            guard let id = dict["id"] as? String,
                  let name = dict["name"] as? String
            else { return nil }
            let input = dict["input"] as? [String: Any] ?? [:]
            let isOfficialWebSearch = name == "web_search"
            guard let kind = (dict["kind"] as? String) ?? (isOfficialWebSearch ? "search" : nil),
                  let action = (input["action"] as? String) ?? (isOfficialWebSearch ? "search" : nil)
            else { return nil }
            var queries = input["queries"] as? [String] ?? []
            if let singleQuery = (input["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !singleQuery.isEmpty, !queries.contains(singleQuery) {
                queries.append(singleQuery)
            }
            let url = input["url"] as? String
            let pattern = input["pattern"] as? String
            return .serverToolUse(
                id: UUID(),
                info: ServerToolUseInfo(id: id, name: name, kind: kind, action: action, queries: queries, url: url, pattern: pattern)
            )

        case "web_search_tool_result":
            guard let toolUseId = dict["tool_use_id"] as? String else { return nil }
            let kind = (dict["kind"] as? String) ?? "search"
            let contentArr: [[String: Any]]
            if let arr = dict["content"] as? [[String: Any]] {
                contentArr = arr
            } else if let single = dict["content"] as? [String: Any] {
                contentArr = [single]
            } else {
                return nil
            }
            var items: [WebSearchResultItem] = []
            var errCode: String?
            for item in contentArr {
                let itemType = item["type"] as? String
                if itemType == "web_search_tool_result_error" {
                    errCode = item["error_code"] as? String
                } else if itemType == "web_search_result",
                          let url = item["url"] as? String {
                    func nonEmpty(_ key: String) -> String? {
                        guard let raw = item[key] as? String else { return nil }
                        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }
                    let title = nonEmpty("title") ?? url
                    let snippet = nonEmpty("snippet") ?? nonEmpty("content")
                    let siteName = nonEmpty("site_name") ?? nonEmpty("siteName")
                    let siteIcon = nonEmpty("site_icon") ?? nonEmpty("favicon") ?? nonEmpty("icon")
                    let pageAge = nonEmpty("page_age") ?? nonEmpty("published_at") ?? nonEmpty("date")
                    items.append(
                        WebSearchResultItem(
                            url: url,
                            title: title,
                            snippet: snippet,
                            siteName: siteName,
                            siteIcon: siteIcon,
                            pageAge: pageAge
                        )
                    )
                }
            }
            return .webSearchResult(id: UUID(), toolUseId: toolUseId, kind: kind, items: items, errorCode: errCode)

        case "web_fetch_tool_result":
            guard let toolUseId = dict["tool_use_id"] as? String,
                  let kind = dict["kind"] as? String,
                  let content = dict["content"] as? [String: Any]
            else { return nil }
            let contentType = content["type"] as? String
            var info: WebFetchResultInfo
            if contentType == "web_fetch_tool_result_error" {
                info = WebFetchResultInfo(url: nil, title: nil, publishedAt: nil, errorCode: content["error_code"] as? String)
            } else {
                let inner = content["content"] as? [String: Any]
                info = WebFetchResultInfo(
                    url: content["url"] as? String,
                    title: inner?["title"] as? String,
                    publishedAt: content["published_at"] as? String,
                    errorCode: nil
                )
                if kind == "read_link" {
                    info.documentText = (inner?["source"] as? [String: Any])?["data"] as? String
                }
            }
            return .webFetchResult(id: UUID(), toolUseId: toolUseId, kind: kind, result: info, signature: dict["signature"] as? String)

        default:
            return nil
        }
    }

    static var maxOpenAIInlineImages: Int {
        ChatMemoryBudget.isConstrainedDevice ? 8 : 16
    }
    static let maxOpenAIInlineImageBytes = 20 * 1024 * 1024

    /// Serializes JSON request payloads inside an `autoreleasepool` and streams bodies >512KB from a
    /// temporary file via `httpBodyStream` so multimodal base64 payloads aren't duplicated in URLSession RAM.
    private static func attachStreamingJSONBody(
        _ jsonObject: [String: Any], to request: inout URLRequest, scope: StreamRequestScope,
        images: StreamImageSelection, canDropExtendedFields: Bool, compactionLimit: CompactionRequestLimit? = nil
    ) throws -> URL? {
        var tempURL: URL?
        var inlineData: Data?
        var serializedCount = 0
        try autoreleasepool {
            let encoded = try scope.encode(jsonObject, images: images, canDropExtendedFields: canDropExtendedFields)
            // Check the exact bytes used for either the in-memory or file-backed POST.
            try compactionLimit?.admit(encoded.count)
            serializedCount = encoded.count
            if encoded.count > 512 * 1024 {
                let spill = FileManager.default.temporaryDirectory
                    .appendingPathComponent("nuwa_req_\(UUID().uuidString).json")
                try encoded.write(to: spill, options: [.atomic])
                tempURL = spill
            } else {
                inlineData = encoded
            }
        }
        if let spill = tempURL {
            guard let stream = InputStream(url: spill) else {
                try? FileManager.default.removeItem(at: spill)
                throw URLError(.cannotOpenFile)
            }
            request.httpBodyStream = stream
            request.setValue(String(serializedCount), forHTTPHeaderField: "Content-Length")
            return spill
        }
        request.httpBody = inlineData
        return nil
    }

    /// 执行 OpenAI Chat Completions 兼容 SSE 协议流式请求：自近向远分配图片与内联预算、协商 `stream_options.include_usage`、兼容 `reasoning_content` / 多种服务端搜索工具事件与 `annotations` 角标。
    private static func streamOpenAI(
        _ params: StreamParams, scope: StreamRequestScope,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = resolveOpenAIEndpoint(params.baseUrl, endpoint: "chat/completions") else {
            throw AIClientError.invalidURL
        }

        let currentScope = providerScope(
            apiProtocol: .openai,
            useAccount: false,
            baseUrl: params.baseUrl,
            secret: params.secret
        )
        let currentCap = openAIFileCapability(for: params.baseUrl)
        let allowFileBlocks = !params.openAIForceInlineFallback && currentCap != .unsupported

        var openAIRuleTextCache: [AttachmentUploadKey: String?] = [:]
        let cachedOpenAIRuleText: (FileAttachment) -> String? = { file in
            let key = AttachmentUploadKey(file)
            if let existing = openAIRuleTextCache[key] { return existing }
            let loaded = AttachmentStore.readCompleteRuleOriginal(for: file)
            openAIRuleTextCache[key] = loaded
            return loaded
        }
        var omittedHistory = 0
        var hasLongTermRules = false
        var pins = FixedMemory.Projection()
        let projected = ContextCompaction.groupedForWire(params.projectedItems(
            onDocumentOmitted: { omittedHistory += 1 }, onLongTermRules: { hasLongTermRules = true },
            onFixedMemory: { pins = $0 },
            readRuleText: cachedOpenAIRuleText))
        let images = scope.beginImages()
        let includeUsage = scope.allows(.usage)
        var totalImageBudget = max(0, params.imageCap)
        var inlineImageBudget = min(maxOpenAIInlineImages, totalImageBudget)
        var usedFileBlocks = false
        var fullyDeliveredFileIds = Set<String>()

        let currentTurn = try buildOpenAIUserTurn(
            TurnContext.current(params, hasRounds: !projected.isEmpty, includeReminder: true,
                                documentUnavailable: omittedHistory > 0, hasLongTermRules: hasLongTermRules, fixedMemory: pins),
            isHistory: false,
            currentScope: currentScope,
            allowFileBlocks: allowFileBlocks,
            forceInlineImages: params.openAIForceInlineFallback,
            fileBlockStyle: params.openAIFileBlockStyle,
            rejectedFileIds: [],
            totalImageBudget: &totalImageBudget,
            inlineImageBudget: &inlineImageBudget,
            onDeliveredFile: { fullyDeliveredFileIds.insert($0) }
        )
        usedFileBlocks = usedFileBlocks || currentTurn.usedFileBlock

        var historyContentByItem: [Int: Any] = [:]
        var historyImageSlotsByItem: [Int: [Int: HistoryImageRejection.WireImageSlot]] = [:]
        for idx in stride(from: projected.count - 1, through: 0, by: -1) {
            switch projected[idx] {
            case .compaction(let span, let carriedFiles):
                guard !carriedFiles.isEmpty else { continue }
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                let built = try buildOpenAIUserTurn(
                    ChatMessage(role: .user, content: pair.userText, files: carriedFiles),
                    isHistory: true,
                    currentScope: currentScope,
                    allowFileBlocks: allowFileBlocks,
                    forceInlineImages: params.openAIForceInlineFallback,
                    fileBlockStyle: params.openAIFileBlockStyle,
                    rejectedFileIds: params.rejectedFileIds,
                    totalImageBudget: &totalImageBudget,
                    inlineImageBudget: &inlineImageBudget,
                    historyImages: images.turn(idx),
                    onHistoryOmitted: { omittedHistory += $0 },
                    onDeliveredFile: { fullyDeliveredFileIds.insert($0) }
                )
                usedFileBlocks = usedFileBlocks || built.usedFileBlock
                if let content = built.content {
                    historyContentByItem[idx] = content
                    if !built.imageSlots.isEmpty {
                        historyImageSlotsByItem[idx] = built.imageSlots
                    }
                }

            case .round(let question, let reply):
                var effectiveQuestion = question
                if let recalledPrefix = reply.recalledMemory?.blockText, !recalledPrefix.isEmpty {
                    effectiveQuestion.content = effectiveQuestion.content.isEmpty
                        ? recalledPrefix
                        : "\(recalledPrefix)\n\n\(effectiveQuestion.content)"
                }
                let built = try buildOpenAIUserTurn(
                    effectiveQuestion,
                    isHistory: true,
                    currentScope: currentScope,
                    allowFileBlocks: allowFileBlocks,
                    forceInlineImages: params.openAIForceInlineFallback,
                    fileBlockStyle: params.openAIFileBlockStyle,
                    rejectedFileIds: params.rejectedFileIds,
                    totalImageBudget: &totalImageBudget,
                    inlineImageBudget: &inlineImageBudget,
                    historyImages: images.turn(idx),
                    onHistoryOmitted: { omittedHistory += $0 },
                    onDeliveredFile: { fullyDeliveredFileIds.insert($0) }
                )
                usedFileBlocks = usedFileBlocks || built.usedFileBlock
                if let content = built.content {
                    historyContentByItem[idx] = content
                    if !built.imageSlots.isEmpty {
                        historyImageSlotsByItem[idx] = built.imageSlots
                    }
                }
            }
        }

        let postBudgetOpenAIAnchor: CompactionSpan? = (params.compactions?.contains(where: { $0.disabled != true }) == true && !params.documentRequest.declinesDocuments)
            ? ContextCompaction.buildAnchoredRuleSpan(
                history: params.history,
                compactions: params.compactions,
                excludingNames: params.documentRequest.currentOnlyNames,
                current: params.question.files,
                representedSources: pins.representedSources,
                readRuleText: cachedOpenAIRuleText,
                isTailFileDelivered: { fullyDeliveredFileIds.contains($0.id) }
            )
            : nil
        let hasTopOpenAIAnchor: Bool = {
            if case .compaction(let firstSpan, _) = projected.first,
               firstSpan.title == "全局规则与设定原文锚定", firstSpan.coveredRounds == 0 {
                return true
            }
            return false
        }()

        var payloadMessages: [[String: Any]] = []
        var wireImages: [Int: [Int: HistoryImageRejection.WireImageSlot]] = [:]
        let trimmedSystem = params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSystem = trimmedSystem.isEmpty && (Self.isDeepSeekHost(params.baseUrl) || Self.isRankAIHost(params.baseUrl))
            ? Self.defaultSystemPrompt
            : trimmedSystem
        if !effectiveSystem.isEmpty {
            payloadMessages.append(["role": "system", "content": effectiveSystem])
        }
        if let anchor = postBudgetOpenAIAnchor, !hasTopOpenAIAnchor {
            let pair = ContextCompaction.toCompactionMessagePair(anchor)
            payloadMessages.append(["role": "user", "content": pair.userText])
            payloadMessages.append(["role": "assistant", "content": pair.assistantText])
        }
        for (idx, item) in projected.enumerated() {
            switch item {
            case .compaction(let span, let carriedFiles):
                let effectiveSpan = (idx == 0 && hasTopOpenAIAnchor) ? (postBudgetOpenAIAnchor ?? span) : span
                let pair = ContextCompaction.toCompactionMessagePair(effectiveSpan, carriedFiles: carriedFiles)
                let msgIdx = payloadMessages.count
                payloadMessages.append(["role": "user", "content": historyContentByItem[idx] ?? pair.userText])
                if let slots = historyImageSlotsByItem[idx] {
                    wireImages[msgIdx] = slots
                }
                payloadMessages.append(["role": "assistant", "content": pair.assistantText])

            case .round(_, let reply):
                guard let userContent = historyContentByItem[idx] else {
                    continue
                }
                let msgIdx = payloadMessages.count
                payloadMessages.append(["role": "user", "content": userContent])
                if let slots = historyImageSlotsByItem[idx] {
                    wireImages[msgIdx] = slots
                }
                let text = buildAnthropicAssistantBlocks(reply).compactMap { $0["text"] as? String }.joined(separator: "\n")
                payloadMessages.append(["role": "assistant", "content": text])
            }
        }
        guard let currentContent = currentTurn.content else { throw AIClientError.decodingError }
        let currentMsgIdx = payloadMessages.count
        payloadMessages.append(["role": "user", "content": currentContent])
        if !currentTurn.imageSlots.isEmpty {
            wireImages[currentMsgIdx] = currentTurn.imageSlots
        }
        if let prefix = params.prefixReply, prefix.canContinueReply {
            let text = buildAnthropicAssistantBlocks(prefix, isPrefix: true)
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                payloadMessages.append(["role": "assistant", "content": text])
            }
        }

        var body: [String: Any] = [
            "model": params.model,
            "messages": payloadMessages,
            "stream": true,
        ]
        if includeUsage { body["stream_options"] = ["include_usage": true] }
        if let maxOut = params.maxOutputTokens.map({ min(131_072, max(256, $0)) }) {
            body["max_tokens"] = maxOut
        }
        if params.openAIIncludeThinking {
            body["thinking"] = ["type": params.thinkingEnabled ? "enabled" : "disabled"]
        }
        switch params.searchReference == nil ? params.openAISearchMode : .none {
        case .deepseekTools:
            body["tools"] = [
                ["type": "deepseek_read_url", "name": "deepseek_read_url"],
                ["type": "deepseek_web_search", "name": "deepseek_web_search"],
            ]
        case .openaiWebSearchOptions:
            body["web_search_options"] = [String: Any]()
        case .none:
            break
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(params.secret)", forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let bodySpillURL = try attachStreamingJSONBody(
            body, to: &request, scope: scope, images: images,
            canDropExtendedFields: body["tools"] != nil || body["web_search_options"] != nil,
            compactionLimit: params.compactionLimit
        )
        defer {
            if let bodySpillURL {
                try? FileManager.default.removeItem(at: bodySpillURL)
            }
        }

        let (bytes, response) = try await openStreamBytes(for: request, markUnsent: params.markUnsent)
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        if !(200...299).contains(http.statusCode) {
            let errText = try await collectErrorText(from: bytes)
            // Platform-paid compaction allows only a smaller replacement after
            // an explicit input-size refusal. Never negotiate optional fields.
            if params.compactionLimit != nil {
                throw AIClientError.httpError(http.statusCode, errText)
            }
            // A legacy compatible server can explicitly reject this optional
            // field before the stream starts. Never replay a successful stream.
            if includeUsage, TurnContext.unsupportedStreamUsage(status: http.statusCode, body: errText) {
                try Task.checkCancellation()
                scope.reject(.usage)
                return try await streamOpenAI(params, scope: scope, continuation: continuation)
            }
            let err = AIClientError.httpError(http.statusCode, errText)
            if let reportedCap = err.tooManyImagesLimit() {
                guard params.imageCap - totalImageBudget > reportedCap else { throw err }
                throw AIClientError.tooManyImages(maxImages: reportedCap, message: errText)
            }
            if let rejection = HistoryImageRejection.resolve(
                err, sent: payloadMessages, wireImages: wireImages,
                current: params.question.files, excluded: params.rejectedFileIds
            ) {
                throw rejection
            }
            if let invalidated = err.invalidatedFiles(in: payloadMessages) {
                throw invalidated
            }
            if params.openAISearchMode != .none && isOpenAISearchParamRejectedError(err) {
                throw AIClientError.openAISearchParamRejected(message: errText)
            }
            if params.openAIIncludeThinking && isOpenAIThinkingParamRejectedError(err) {
                throw AIClientError.openAIThinkingParamRejected(message: errText)
            }
            if usedFileBlocks {
                if isOpenAIModelFileUnsupportedError(err) {
                    throw AIClientError.openAIModelFileUnsupported(errText)
                }
                if isOpenAIFileBlockRejectedError(err) {
                    throw AIClientError.openAIFileBlockRejected(message: errText)
                }
            }
            throw err
        }
        guard isEventStream(http) else {
            throw AIClientError.streamError("服务端没有返回流式回复。")
        }

        if omittedHistory > 0 { continuation.yield(.historyAttachmentsOmitted(omittedHistory)) }
        var blockIndex = 0
        var thinkingIdx: Int?
        var textIdx: Int?
        var finishReason: String?
        var sawRefusal = false
        var frames = StreamFrameReader()
        var confirmedCapabilities = false
        var emittedAnyText = false
        var syntheticToolSeq = 0
        var seenToolUseIds = Set<String>()
        var emittedToolResultIds = Set<String>()
        var fallbackSearchResults: [WebSearchResultItem] = []
        var fallbackIndexByUrl: [String: Int] = [:]
        var collectedAnnotations: [(url: String, title: String?)] = []
        var deferredToolBlocks: [ReplyBlock] = []
        let validToolKinds: Set<String> = ["search", "deep_search", "image_search", "deep_image_search", "read_link"]

        func trimmedNonEmpty(_ value: Any?) -> String? {
            guard let s = value as? String else { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        func parseSearchItem(_ raw: Any) -> WebSearchResultItem? {
            if let urlStr = trimmedNonEmpty(raw), urlStr.hasPrefix("http://") || urlStr.hasPrefix("https://") {
                return WebSearchResultItem(url: urlStr, title: urlStr, snippet: nil, siteName: nil, siteIcon: nil, pageAge: nil)
            }
            guard let item = raw as? [String: Any], let u = trimmedNonEmpty(item["url"]) else { return nil }
            let title = trimmedNonEmpty(item["title"]) ?? u
            let snippet = trimmedNonEmpty(item["snippet"]) ?? trimmedNonEmpty(item["content"])
            let siteName = trimmedNonEmpty(item["site_name"]) ?? trimmedNonEmpty(item["siteName"])
            let siteIcon = trimmedNonEmpty(item["site_icon"]) ?? trimmedNonEmpty(item["favicon"]) ?? trimmedNonEmpty(item["icon"])
            let pageAge = trimmedNonEmpty(item["page_age"]) ?? trimmedNonEmpty(item["published_at"]) ?? trimmedNonEmpty(item["date"])
            return WebSearchResultItem(
                url: u,
                title: title,
                snippet: snippet,
                siteName: siteName,
                siteIcon: siteIcon,
                pageAge: pageAge
            )
        }

        func recordFallbackSources(_ items: [WebSearchResultItem]) {
            for item in items {
                if let existingIdx = fallbackIndexByUrl[item.url] {
                    let prev = fallbackSearchResults[existingIdx]
                    fallbackSearchResults[existingIdx] = WebSearchResultItem(
                        url: prev.url,
                        title: (prev.title == prev.url && item.title != item.url) ? item.title : prev.title,
                        snippet: prev.snippet ?? item.snippet,
                        siteName: prev.siteName ?? item.siteName,
                        siteIcon: prev.siteIcon ?? item.siteIcon,
                        pageAge: prev.pageAge ?? item.pageAge
                    )
                } else {
                    fallbackIndexByUrl[item.url] = fallbackSearchResults.count
                    fallbackSearchResults.append(item)
                }
            }
        }

        func confirmOpenAICapabilitiesIfNeeded() {
            guard !confirmedCapabilities else { return }
            confirmedCapabilities = true
            if usedFileBlocks {
                setOpenAIFileCapability(
                    params.openAIFileBlockStyle == .openaiNested ? .openaiNested : .deepseekFlat,
                    for: params.baseUrl
                )
            }
            if params.openAISearchMode != .none {
                setOpenAISearchMode(params.openAISearchMode, for: params.baseUrl, model: params.model)
            }
        }

        func emitOrDeferToolBlock(_ block: ReplyBlock) {
            confirmOpenAICapabilitiesIfNeeded()
            if emittedAnyText {
                deferredToolBlocks.append(block)
                return
            }
            if let thIdx = thinkingIdx {
                continuation.yield(.blockStop(index: thIdx))
                thinkingIdx = nil
            }
            if let tIdx = textIdx {
                continuation.yield(.blockStop(index: tIdx))
                textIdx = nil
            }
            let idx = blockIndex
            blockIndex += 1
            continuation.yield(.blockStart(index: idx, block: block))
            continuation.yield(.blockStop(index: idx))
        }

        func emitOpenAIServerToolBlock(_ raw: [String: Any], forceComplete: Bool = false) {
            // 1. Native Anthropic content_block envelope (e.g. server_tool_use / web_search_tool_result)
            let blockDict = (raw["content_block"] as? [String: Any]) ?? raw
            if let parsed = parseAnthropicStartBlock(blockDict) {
                switch parsed {
                case .serverToolUse(_, let info):
                    if seenToolUseIds.insert(info.id).inserted {
                        emitOrDeferToolBlock(parsed)
                    }
                case .webSearchResult(_, let toolUseId, _, _, _):
                    if emittedToolResultIds.insert(toolUseId).inserted {
                        emitOrDeferToolBlock(parsed)
                    }
                case .webFetchResult(_, let toolUseId, _, _, _):
                    if emittedToolResultIds.insert(toolUseId).inserted {
                        emitOrDeferToolBlock(parsed)
                    }
                default:
                    emitOrDeferToolBlock(parsed)
                }
                return
            }

            // 2. OpenAI / RankAI server_tool_event.call & delta.server_tool_calls format
            let call = (raw["call"] as? [String: Any]) ?? raw
            let rawType = trimmedNonEmpty(call["type"]) ?? ""
            let rawName = trimmedNonEmpty(call["name"]) ?? ""
            let actionObj = call["action"] as? [String: Any]
            let hasToolShape = raw["call"] != nil
                || actionObj != nil
                || call["sources"] != nil
                || call["results"] != nil
                || call["result"] != nil
                || raw["sources"] != nil
                || raw["results"] != nil
                || rawType.contains("search")
                || rawType.contains("read_url")
                || rawName.contains("search")
                || rawName.contains("read_url")
            guard hasToolShape else { return }

            let toolId: String
            if let explicitId = trimmedNonEmpty(call["id"]) {
                toolId = explicitId
            } else if let callIndex = call["index"] as? Int, callIndex >= 0 {
                toolId = "srvtoolu_oai_\(callIndex)"
            } else {
                toolId = "srvtoolu_oai_\(syntheticToolSeq)"
                syntheticToolSeq += 1
            }
            let actionType = (
                trimmedNonEmpty(actionObj?["type"])
                ?? trimmedNonEmpty(actionObj?["action"])
                ?? trimmedNonEmpty(call["action"])
                ?? ""
            ).lowercased()
            let isReadUrl = rawType == "deepseek_read_url" || rawName == "deepseek_read_url" || actionType == "read_link"
            let rawKind = trimmedNonEmpty(call["kind"]) ?? trimmedNonEmpty(raw["kind"])
            let kind: String = {
                if let rawKind, validToolKinds.contains(rawKind) { return rawKind }
                return isReadUrl ? "read_link" : "search"
            }()
            let resolvedAction: String
            if actionType == "read_link" || isReadUrl {
                resolvedAction = "read_link"
            } else if actionType == "open_page" {
                resolvedAction = "open_page"
            } else if actionType == "find_in_page" {
                resolvedAction = "find_in_page"
            } else {
                resolvedAction = "search"
            }
            var queries: [String] = []
            if let arr = (actionObj?["queries"] as? [Any]) ?? (call["queries"] as? [Any]) {
                for entry in arr {
                    if let q = trimmedNonEmpty(entry), !queries.contains(q) { queries.append(q) }
                }
            }
            if let singleQ = trimmedNonEmpty(actionObj?["query"]) ?? trimmedNonEmpty(call["query"]), !queries.contains(singleQ) {
                queries.append(singleQ)
            }
            let actionUrl = trimmedNonEmpty(actionObj?["url"]) ?? trimmedNonEmpty(call["url"])
            let actionPattern = trimmedNonEmpty(actionObj?["pattern"]) ?? trimmedNonEmpty(call["pattern"])
            let rawEventType = (trimmedNonEmpty(raw["type"]) ?? "").lowercased()
            let effectiveComplete = forceComplete || rawEventType == "call_completed"
            let rawStatus = (trimmedNonEmpty(call["status"]) ?? trimmedNonEmpty(raw["status"]) ?? "").lowercased()
            let status = (rawStatus.isEmpty && effectiveComplete) ? "completed" : rawStatus

            if seenToolUseIds.insert(toolId).inserted {
                let useBlock = ReplyBlock.serverToolUse(
                    id: UUID(),
                    info: ServerToolUseInfo(
                        id: toolId,
                        name: isReadUrl ? "deepseek_read_url" : "deepseek_web_search",
                        kind: kind,
                        action: resolvedAction,
                        queries: queries,
                        url: actionUrl,
                        pattern: actionPattern
                    )
                )
                emitOrDeferToolBlock(useBlock)
            }

            if resolvedAction == "search" {
                let searchKind = kind == "read_link" ? "search" : kind
                let rawSources = (call["sources"] as? [Any])
                    ?? (call["results"] as? [Any])
                    ?? (raw["sources"] as? [Any])
                    ?? (raw["results"] as? [Any])
                if status == "failed" {
                    if emittedToolResultIds.insert(toolId).inserted {
                        emitOrDeferToolBlock(.webSearchResult(id: UUID(), toolUseId: toolId, kind: searchKind, items: [], errorCode: "unavailable"))
                    }
                } else if rawSources != nil || status == "completed" {
                    let items = (rawSources ?? []).compactMap(parseSearchItem)
                    if !items.isEmpty || status == "completed" {
                        if emittedToolResultIds.insert(toolId).inserted {
                            emitOrDeferToolBlock(.webSearchResult(id: UUID(), toolUseId: toolId, kind: searchKind, items: items, errorCode: nil))
                        }
                    }
                }
            } else {
                let resultObj = (call["result"] as? [String: Any]) ?? (raw["result"] as? [String: Any])
                if status == "completed" || status == "failed" || resultObj != nil {
                    let fetchKind = kind == "read_link" ? "read_link" : "deep_search"
                    let errCode = trimmedNonEmpty(resultObj?["error_code"]) ?? (status == "failed" ? "unavailable" : nil)
                    let info: WebFetchResultInfo
                    if let errCode {
                        info = WebFetchResultInfo(url: nil, title: nil, publishedAt: nil, errorCode: errCode)
                    } else {
                        info = WebFetchResultInfo(
                            url: trimmedNonEmpty(resultObj?["url"]) ?? actionUrl,
                            title: trimmedNonEmpty(resultObj?["title"]),
                            publishedAt: trimmedNonEmpty(resultObj?["published_at"]),
                            errorCode: nil
                        )
                    }
                    if emittedToolResultIds.insert(toolId).inserted {
                        emitOrDeferToolBlock(.webFetchResult(id: UUID(), toolUseId: toolId, kind: fetchKind, result: info, signature: nil))
                    }
                }
            }
        }

        for try await rawLine in SSELineSequence(bytes: bytes) {
            try Task.checkCancellation()
            guard let obj = try frames.read(rawLine, for: params) else { continue }
            if let usageObj = obj["usage"] as? [String: Any] {
                let promptTokens = usageObj["prompt_tokens"] as? Int
                let completionTokens = usageObj["completion_tokens"] as? Int
                let details = usageObj["prompt_tokens_details"] as? [String: Any]
                let cachedFromDetails = (details?["cached_tokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
                let cachedFromDeepSeek = (usageObj["prompt_cache_hit_tokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
                let cachedTokens = cachedFromDetails ?? cachedFromDeepSeek
                if promptTokens != nil || completionTokens != nil || cachedTokens != nil {
                    continuation.yield(.usage(inputTokens: promptTokens, outputTokens: completionTokens, cachedInputTokens: cachedTokens))
                }
            }
            if let topEvent = obj["server_tool_event"] as? [String: Any] {
                emitOpenAIServerToolBlock(topEvent, forceComplete: (topEvent["type"] as? String)?.lowercased() == "call_completed")
            }
            if let topCalls = obj["server_tool_calls"] as? [[String: Any]], !topCalls.isEmpty {
                for call in topCalls {
                    emitOpenAIServerToolBlock(call, forceComplete: true)
                }
            }
            if let rawResults = obj["search_results"] as? [Any], !rawResults.isEmpty {
                let items = rawResults.compactMap(parseSearchItem)
                if !items.isEmpty {
                    recordFallbackSources(items)
                }
            }
            if let rawCitations = obj["citations"] as? [Any], !rawCitations.isEmpty {
                let items = rawCitations.compactMap(parseSearchItem)
                if !items.isEmpty {
                    recordFallbackSources(items)
                }
            }
            guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first else { continue }
            if let choiceEvent = first["server_tool_event"] as? [String: Any] {
                emitOpenAIServerToolBlock(choiceEvent, forceComplete: (choiceEvent["type"] as? String)?.lowercased() == "call_completed")
            }
            if let fr = (first["finish_reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !fr.isEmpty {
                try params.validateFinish(fr)
                finishReason = fr
            }
            guard let delta = first["delta"] as? [String: Any] else { continue }
            if (delta["refusal"] as? String)?.isEmpty == false || delta["is_template"] as? Bool == true {
                try params.rejectTemplateOrRefusal()
                sawRefusal = true
            }

            if let toolCalls = delta["server_tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                for call in toolCalls {
                    emitOpenAIServerToolBlock(call, forceComplete: true)
                }
            }

            let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String)
            if let reasoning, !reasoning.isEmpty {
                confirmOpenAICapabilitiesIfNeeded()
                if let tIdx = textIdx {
                    continuation.yield(.blockStop(index: tIdx))
                    textIdx = nil
                }
                if thinkingIdx == nil {
                    let idx = blockIndex
                    blockIndex += 1
                    thinkingIdx = idx
                    continuation.yield(.blockStart(index: idx, block: .thinking(id: UUID(), text: "", signature: nil, startedAt: Date(), endedAt: nil, elapsedSeconds: nil)))
                }
                continuation.yield(.thinkingDelta(index: thinkingIdx!, thinking: reasoning))
            }

            if let content = delta["content"] as? String, !content.isEmpty {
                confirmOpenAICapabilitiesIfNeeded()
                emittedAnyText = true
                if let thIdx = thinkingIdx {
                    continuation.yield(.blockStop(index: thIdx))
                    thinkingIdx = nil
                }
                if textIdx == nil {
                    let idx = blockIndex
                    blockIndex += 1
                    textIdx = idx
                    continuation.yield(.blockStart(index: idx, block: .text(id: UUID(), text: "", citations: [], isTemplate: false)))
                }
                continuation.yield(.textDelta(index: textIdx!, text: content))
            }

            if let annotations = delta["annotations"] as? [[String: Any]], !annotations.isEmpty {
                for item in annotations {
                    let cite = (item["url_citation"] as? [String: Any]) ?? item
                    guard let citeUrl = trimmedNonEmpty(cite["url"]) else { continue }
                    let citeTitle = trimmedNonEmpty(cite["title"])
                    collectedAnnotations.append((url: citeUrl, title: citeTitle))
                    confirmOpenAICapabilitiesIfNeeded()
                    if let thIdx = thinkingIdx {
                        continuation.yield(.blockStop(index: thIdx))
                        thinkingIdx = nil
                    }
                    if textIdx == nil {
                        let idx = blockIndex
                        blockIndex += 1
                        textIdx = idx
                        continuation.yield(.blockStart(index: idx, block: .text(id: UUID(), text: "", citations: [], isTemplate: false)))
                    }
                    continuation.yield(.citationDelta(
                        index: textIdx!,
                        citation: TextCitation(url: citeUrl, title: citeTitle, citedText: nil)
                    ))
                }
            }
        }

        try frames.finish(for: params)
        guard frames.sawDone || finishReason?.isEmpty == false else {
            if params.compactionLimit != nil { throw CompactionRejection.incomplete }
            throw AIClientError.interruptedStream
        }
        try params.validateFinish(finishReason)
        if let thIdx = thinkingIdx { continuation.yield(.blockStop(index: thIdx)) }
        if let tIdx = textIdx { continuation.yield(.blockStop(index: tIdx)) }
        if emittedToolResultIds.isEmpty {
            if fallbackSearchResults.isEmpty && !collectedAnnotations.isEmpty {
                let annItems = collectedAnnotations.map {
                    WebSearchResultItem(url: $0.url, title: $0.title ?? $0.url, snippet: nil, siteName: nil, siteIcon: nil, pageAge: nil)
                }
                recordFallbackSources(annItems)
            }
            if !fallbackSearchResults.isEmpty {
                let synthId = "srvtoolu_oai_synth_\(syntheticToolSeq)"
                syntheticToolSeq += 1
                deferredToolBlocks.append(.serverToolUse(
                    id: UUID(),
                    info: ServerToolUseInfo(id: synthId, name: "deepseek_web_search", kind: "search", action: "search", queries: [], url: nil, pattern: nil)
                ))
                deferredToolBlocks.append(.webSearchResult(
                    id: UUID(),
                    toolUseId: synthId,
                    kind: "search",
                    items: fallbackSearchResults,
                    errorCode: nil
                ))
            }
        }
        if !deferredToolBlocks.isEmpty {
            continuation.yield(.prependToolBlocks(deferredToolBlocks))
        }
        let mappedStop: String
        switch finishReason?.lowercased() {
        case _ where sawRefusal: mappedStop = "refusal"
        case "length", "max_tokens", "max_output_tokens": mappedStop = "max_tokens"
        case "content_filter", "refusal": mappedStop = "refusal"
        case nil, "stop", "end_turn": mappedStop = "end_turn"
        default: mappedStop = finishReason ?? "end_turn"
        }
        continuation.yield(.messageDelta(stopReason: mappedStop, title: nil))
    }

    // MARK: - Google Gemini Native Streaming Protocol

    private static func isGeminiThinkingRejected(status: Int, message: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        return message.range(
            of: #"thinkingConfig|includeThoughts|thinking_config|include_thoughts|thinking is not supported|thought summaries"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func isGeminiSearchRejected(status: Int, message: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        return message.range(
            of: #"google_search|googleSearch|search grounding|grounding is not supported|tools.*not supported"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func mapGeminiStopReason(finishReason: String?, blockReason: String?) -> String {
        if let blockReason, !blockReason.isEmpty {
            return "refusal"
        }
        switch finishReason?.uppercased() {
        case "MAX_TOKENS":
            return "max_tokens"
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY":
            return "refusal"
        case "STOP", "END_TURN": return "end_turn"
        default: return finishReason ?? "end_turn"
        }
    }

    /// 执行 Google Gemini 原生 `streamGenerateContent?alt=sse` 协议流式请求：合并连续同角色 `parts`、支持 `thinkingConfig` 与 `google_search` 联网溯源参数被拒时的最多 3 次自动剥离降级重试。
    private static func streamGemini(
        _ params: StreamParams, scope: StreamRequestScope,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = resolveGeminiStreamURL(params.baseUrl, model: params.model) else {
            throw AIClientError.invalidURL
        }

        var omittedHistory = 0
        var hasLongTermRules = false
        var pins = FixedMemory.Projection()
        let projected = ContextCompaction.groupedForWire(params.projectedItems(
            onDocumentOmitted: { omittedHistory += 1 },
            onLongTermRules: { hasLongTermRules = true },
            onFixedMemory: { pins = $0 },
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) }
        ))
        let images = scope.beginImages()
        var remainingImages = min(maxOpenAIInlineImages, max(0, params.imageCap))
        var remainingBytes = maxGeminiInlineFileBytes

        let currentGeminiTurn = try buildGeminiUserTurnDetails(
            TurnContext.current(params, hasRounds: !projected.isEmpty, includeReminder: true,
                                documentUnavailable: omittedHistory > 0, hasLongTermRules: hasLongTermRules, fixedMemory: pins),
            isHistory: false,
            remainingImages: &remainingImages,
            remainingBytes: &remainingBytes
        )
        let currentParts = currentGeminiTurn.parts
        let currentImageSlots = currentGeminiTurn.imageSlots

        var historyPartsByItem: [Int: [[String: Any]]] = [:]
        var historyImageSlotsByItem: [Int: [Int: HistoryImageRejection.WireImageSlot]] = [:]
        for idx in stride(from: projected.count - 1, through: 0, by: -1) {
            switch projected[idx] {
            case .compaction(let span, let carriedFiles):
                guard !carriedFiles.isEmpty else { continue }
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                let built = try buildGeminiUserTurnDetails(
                    ChatMessage(role: .user, content: pair.userText, files: carriedFiles),
                    isHistory: true,
                    remainingImages: &remainingImages,
                    remainingBytes: &remainingBytes,
                    rejectedFileIds: params.rejectedFileIds,
                    historyImages: images.turn(idx),
                    onHistoryOmitted: { omittedHistory += $0 }
                )
                if !built.parts.isEmpty {
                    historyPartsByItem[idx] = built.parts
                    if !built.imageSlots.isEmpty { historyImageSlotsByItem[idx] = built.imageSlots }
                }

            case .round(let question, let reply):
                var effectiveQuestion = question
                if let recalledPrefix = reply.recalledMemory?.blockText, !recalledPrefix.isEmpty {
                    effectiveQuestion.content = effectiveQuestion.content.isEmpty
                        ? recalledPrefix
                        : "\(recalledPrefix)\n\n\(effectiveQuestion.content)"
                }
                let built = try buildGeminiUserTurnDetails(
                    effectiveQuestion,
                    isHistory: true,
                    remainingImages: &remainingImages,
                    remainingBytes: &remainingBytes,
                    rejectedFileIds: params.rejectedFileIds,
                    historyImages: images.turn(idx),
                    onHistoryOmitted: { omittedHistory += $0 }
                )
                if !built.parts.isEmpty {
                    historyPartsByItem[idx] = built.parts
                    if !built.imageSlots.isEmpty { historyImageSlotsByItem[idx] = built.imageSlots }
                }
            }
        }

        var contents: [[String: Any]] = []
        var wireImages: [Int: [Int: HistoryImageRejection.WireImageSlot]] = [:]
        func appendTurn(
            role: String,
            parts: [[String: Any]],
            imageSlots: [Int: HistoryImageRejection.WireImageSlot] = [:]
        ) {
            guard !parts.isEmpty else { return }
            if var last = contents.last, (last["role"] as? String) == role,
               var existingParts = last["parts"] as? [[String: Any]] {
                let baseOffset = existingParts.count
                existingParts.append(contentsOf: parts)
                last["parts"] = existingParts
                let turnIdx = contents.count - 1
                contents[turnIdx] = last
                if !imageSlots.isEmpty {
                    var merged = wireImages[turnIdx] ?? [:]
                    for (partOffset, slot) in imageSlots {
                        merged[baseOffset + partOffset] = slot
                    }
                    wireImages[turnIdx] = merged
                }
            } else {
                let turnIdx = contents.count
                contents.append(["role": role, "parts": parts])
                if !imageSlots.isEmpty {
                    wireImages[turnIdx] = imageSlots
                }
            }
        }

        for (idx, item) in projected.enumerated() {
            switch item {
            case .compaction(let span, let carriedFiles):
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                appendTurn(
                    role: "user",
                    parts: historyPartsByItem[idx] ?? [["text": pair.userText]],
                    imageSlots: historyImageSlotsByItem[idx] ?? [:]
                )
                appendTurn(role: "model", parts: [["text": pair.assistantText]])
            case .round(_, let reply):
                guard let userParts = historyPartsByItem[idx] else { continue }
                appendTurn(role: "user", parts: userParts, imageSlots: historyImageSlotsByItem[idx] ?? [:])
                let text = buildAnthropicAssistantBlocks(reply).compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !text.isEmpty {
                    appendTurn(role: "model", parts: [["text": text]])
                }
            }
        }
        guard !currentParts.isEmpty else { throw AIClientError.decodingError }
        appendTurn(role: "user", parts: currentParts, imageSlots: currentImageSlots)
        if let prefix = params.prefixReply, prefix.canContinueReply {
            let partial = prefix.fullTextContent
            if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                appendTurn(role: "model", parts: [["text": partial]])
                appendTurn(role: "user", parts: [["text": "Continue the preceding reply in the same language and style. Output only new text after its final character."]])
            }
        }

        let trimmedSystem = params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var includeThinking = params.thinkingEnabled && scope.allows(.geminiThinking)
        var includeSearch = params.searchReference == nil && params.searchEnabled && scope.allows(.geminiSearch)

        for _ in 0..<3 {
            var body: [String: Any] = ["contents": contents]
            if !trimmedSystem.isEmpty {
                body["systemInstruction"] = ["parts": [["text": trimmedSystem]]]
            }
            var genConfig: [String: Any] = [:]
            if includeThinking {
                genConfig["thinkingConfig"] = ["includeThoughts": true]
            }
            if let maxOut = params.maxOutputTokens.map({ min(131_072, max(256, $0)) }) {
                genConfig["maxOutputTokens"] = maxOut
            }
            if !genConfig.isEmpty {
                body["generationConfig"] = genConfig
            }
            if includeSearch {
                body["tools"] = [["google_search": [String: Any]()]]
            }

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 300
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(params.secret, forHTTPHeaderField: "x-goog-api-key")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            let bodySpillURL = try attachStreamingJSONBody(
                body, to: &request, scope: scope, images: images,
                canDropExtendedFields: includeSearch,
                compactionLimit: params.compactionLimit
            )
            defer {
                if let bodySpillURL {
                    try? FileManager.default.removeItem(at: bodySpillURL)
                }
            }

            let (bytes, response) = try await openStreamBytes(for: request, markUnsent: params.markUnsent)
            guard let http = response as? HTTPURLResponse else {
                throw AIClientError.decodingError
            }
            if !(200...299).contains(http.statusCode) {
                let errText = try await collectErrorText(from: bytes)
                if params.compactionLimit != nil {
                    throw AIClientError.httpError(http.statusCode, errText)
                }
                if includeThinking && isGeminiThinkingRejected(status: http.statusCode, message: errText) {
                    scope.reject(.geminiThinking)
                    includeThinking = false
                    continue
                }
                if includeSearch && isGeminiSearchRejected(status: http.statusCode, message: errText) {
                    scope.reject(.geminiSearch)
                    includeSearch = false
                    continue
                }
                let err = AIClientError.httpError(http.statusCode, errText)
                if let reportedCap = err.tooManyImagesLimit() {
                    let sentImageCount = wireImages.values.reduce(0) { $0 + $1.count }
                    guard sentImageCount > reportedCap else { throw err }
                    throw AIClientError.tooManyImages(maxImages: reportedCap, message: errText)
                }
                if let rejection = HistoryImageRejection.resolve(
                    err, sent: contents, wireImages: wireImages,
                    current: params.question.files, excluded: params.rejectedFileIds,
                    partsKey: "parts"
                ) {
                    throw rejection
                }
                throw err
            }
            guard isEventStream(http) else {
                throw AIClientError.streamError("服务端没有返回流式回复。")
            }

            if omittedHistory > 0 { continuation.yield(.historyAttachmentsOmitted(omittedHistory)) }
            var blockIndex = 0
            var thinkingIdx: Int?
            var textIdx: Int?
            var finishReason: String?
            var blockReason: String?
            var searchQueries: [String] = []
            var seenQueries = Set<String>()
            var searchResults: [WebSearchResultItem] = []
            var seenUrls = Set<String>()
            var frames = StreamFrameReader()
            for try await rawLine in SSELineSequence(bytes: bytes) {
                try Task.checkCancellation()
                guard let obj = try frames.read(rawLine, for: params) else { continue }
                if let pf = obj["promptFeedback"] as? [String: Any], let br = pf["blockReason"] as? String {
                    if !br.isEmpty { try params.rejectTemplateOrRefusal() }
                    blockReason = br
                }
                if let usageObj = obj["usageMetadata"] as? [String: Any] {
                    let promptTokens = usageObj["promptTokenCount"] as? Int
                    let cachedTokens = (usageObj["cachedContentTokenCount"] as? Int).flatMap { $0 > 0 ? $0 : nil }
                    let candTokens = usageObj["candidatesTokenCount"] as? Int
                    let thoughtTokens = usageObj["thoughtsTokenCount"] as? Int
                    let outTokens: Int? = (candTokens != nil || thoughtTokens != nil)
                        ? ((candTokens ?? 0) + (thoughtTokens ?? 0))
                        : nil
                    if promptTokens != nil || outTokens != nil || cachedTokens != nil {
                        continuation.yield(.usage(inputTokens: promptTokens, outputTokens: outTokens, cachedInputTokens: cachedTokens))
                    }
                }

                guard let candidates = obj["candidates"] as? [[String: Any]], let first = candidates.first else {
                    continue
                }
                if let fr = first["finishReason"] as? String, !fr.isEmpty {
                    try params.validateFinish(fr)
                    finishReason = fr
                }
                if let contentObj = first["content"] as? [String: Any],
                   let parts = contentObj["parts"] as? [[String: Any]] {
                    for part in parts {
                        guard let text = part["text"] as? String, !text.isEmpty else { continue }
                        let isThought = (part["thought"] as? Bool) == true
                        if isThought {
                            if let tIdx = textIdx {
                                continuation.yield(.blockStop(index: tIdx))
                                textIdx = nil
                            }
                            if thinkingIdx == nil {
                                let idx = blockIndex
                                blockIndex += 1
                                thinkingIdx = idx
                                continuation.yield(.blockStart(index: idx, block: .thinking(id: UUID(), text: "", signature: nil, startedAt: Date(), endedAt: nil, elapsedSeconds: nil)))
                            }
                            continuation.yield(.thinkingDelta(index: thinkingIdx!, thinking: text))
                        } else {
                            if let thIdx = thinkingIdx {
                                continuation.yield(.blockStop(index: thIdx))
                                thinkingIdx = nil
                            }
                            if textIdx == nil {
                                let idx = blockIndex
                                blockIndex += 1
                                textIdx = idx
                                continuation.yield(.blockStart(index: idx, block: .text(id: UUID(), text: "", citations: [], isTemplate: false)))
                            }
                            continuation.yield(.textDelta(index: textIdx!, text: text))
                        }
                    }
                }
                if let grounding = first["groundingMetadata"] as? [String: Any] {
                    if let queries = grounding["webSearchQueries"] as? [String] {
                        for q in queries {
                            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty && seenQueries.insert(clean).inserted {
                                searchQueries.append(clean)
                            }
                        }
                    }
                    if let chunks = grounding["groundingChunks"] as? [[String: Any]] {
                        for chunk in chunks {
                            guard let web = chunk["web"] as? [String: Any],
                                  let uri = (web["uri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !uri.isEmpty
                            else { continue }
                            let title = (web["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            if seenUrls.insert(uri).inserted {
                                searchResults.append(
                                    WebSearchResultItem(
                                        url: uri,
                                        title: (title?.isEmpty == false ? title! : uri),
                                        snippet: nil,
                                        siteName: nil,
                                        siteIcon: nil,
                                        pageAge: nil
                                    )
                                )
                            }
                        }
                    }
                }
            }

            try frames.finish(for: params)
            guard finishReason?.isEmpty == false || blockReason?.isEmpty == false else {
                if params.compactionLimit != nil { throw CompactionRejection.incomplete }
                throw AIClientError.interruptedStream
            }
            if let thIdx = thinkingIdx { continuation.yield(.blockStop(index: thIdx)) }
            if let tIdx = textIdx { continuation.yield(.blockStop(index: tIdx)) }
            if !searchResults.isEmpty || !searchQueries.isEmpty {
                let toolId = "srvtoolu_gemini_search_0"
                continuation.yield(.prependToolBlocks([
                    .serverToolUse(
                        id: UUID(),
                        info: ServerToolUseInfo(id: toolId, name: "deepseek_web_search", kind: "search", action: "search", queries: searchQueries, url: nil, pattern: nil)
                    ),
                    .webSearchResult(id: UUID(), toolUseId: toolId, kind: "search", items: searchResults, errorCode: nil),
                ]))
            }
            try params.validateFinish(finishReason)
            let mappedStop = mapGeminiStopReason(finishReason: finishReason, blockReason: blockReason)
            continuation.yield(.messageDelta(stopReason: mappedStop, title: nil))
            return
        }
    }

    private static func isEventStream(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true
    }

    /// 从错误响应字节流中有界读取最多 256 KiB 数据并提取可读错误详情（防御恶意或异常服务端无限返回无换行字节流撑爆内存）。
    private static func collectErrorText(from bytes: URLSession.AsyncBytes) async throws -> String {
        // Stop reading at a byte boundary even if the server never emits a newline.
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= 256 * 1024 { break }
        }
        return extractErrorMessage(from: data)
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return msg
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// 发送首条消息时并行依据用户输入需求生成对话标题的轻量总结与清洗服务（与 Android `ChatTitleGenerator` 1:1 对齐）。
enum ChatTitleGenerator {
    private static let maxQuestionChars = 800
    private static let maxCollectedChars = 2048
    private static let maxTitleChars = 32
    private static let provisionalTitleChars = 24
    private static let placeholderTitles: Set<String> = ["新对话", "未命名对话", "new chat", "untitled", "untitled chat"]

    static let systemPrompt =
        "You summarize the user's request into a single concise, descriptive chat title in the same language as the user's message " +
        "(4 to 14 Chinese characters or 2 to 6 English words). " +
        "Focus strictly on the user's intent, topic, or requirement. " +
        "Reply with ONLY the plain title text — no quotes, no book-title marks, no markdown, no prefixes, no trailing punctuation, no explanation."

    /// 未显式关闭时对所有渠道默认开启自动生成对话标题；显式关闭时严格尊重用户设置。
    static func effectiveAutoGenerateTitle(preference: Bool?, isUsingDeepSeekAccount: Bool) -> Bool {
        preference ?? true
    }

    static func questionSummary(_ message: ChatMessage) -> String {
        let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        return message.files
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    static func provisionalTitle(_ questionText: String, fallback: String = "新对话") -> String {
        let collapsed = questionText
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return fallback }
        return String(collapsed.prefix(provisionalTitleChars))
    }

    static func isProvisionalTitle(_ currentTitle: String, firstUserMessage: ChatMessage?, fallback: String = "新对话") -> Bool {
        let trimmed = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == fallback { return true }
        guard let first = firstUserMessage else { return false }
        let summary = questionSummary(first)
        guard !summary.isEmpty else { return false }
        let legacyTrimmed = first.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyProvisional = legacyTrimmed.isEmpty ? fallback : String(legacyTrimmed.prefix(provisionalTitleChars))
        return trimmed == provisionalTitle(summary, fallback: fallback) || trimmed == legacyProvisional
    }

    static func buildUserPrompt(question: String, locale: AppLocale) -> String {
        let q = String(question.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxQuestionChars))
        if locale == .enUS {
            return "User request:\n\(q)\n\nConcise title:"
        }
        return "用户需求：\(q)\n\n请根据用户的输入需求提炼一个简洁准确的会话标题："
    }

    static func sanitize(_ raw: String) -> String? {
        let withoutClosedThink = raw.replacingOccurrences(
            of: #"(?is)<(?:think|reasoning|thought)>[\s\S]*?</(?:think|reasoning|thought)>"#,
            with: " ",
            options: .regularExpression
        )
        let withoutThink = withoutClosedThink.replacingOccurrences(
            of: #"(?is)<(?:think|reasoning|thought)>[\s\S]*$"#,
            with: " ",
            options: .regularExpression
        )
        guard let firstLine = withoutThink
            .components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty }) else {
            return nil
        }
        var cleaned = firstLine
            .replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^[-*•·]\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)^(?:标题|对话标题|会话标题|题目|小说标题|主题|Title|Chat Title|Summary)\s*[:：\-—]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let trailingPunct = CharacterSet(charactersIn: "。.！!？?：:；;，,")
        while let last = cleaned.unicodeScalars.last, trailingPunct.contains(last) {
            cleaned.unicodeScalars.removeLast()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        let pairs: [(String, String)] = [
            ("\"", "\""), ("'", "'"), ("`", "`"), ("**", "**"), ("*", "*"),
            ("“", "”"), ("‘", "’"), ("「", "」"), ("『", "』"), ("《", "》"), ("【", "】"),
        ]
        var changed = true
        while changed && cleaned.count >= 2 {
            changed = false
            for (open, close) in pairs {
                if cleaned.hasPrefix(open), cleaned.hasSuffix(close), cleaned.count > open.count + close.count {
                    cleaned = String(cleaned.dropFirst(open.count).dropLast(close.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
        }
        while let last = cleaned.unicodeScalars.last, trailingPunct.contains(last) {
            cleaned.unicodeScalars.removeLast()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !placeholderTitles.contains(cleaned.lowercased()) else { return nil }
        let clamped = String(cleaned.prefix(maxTitleChars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return clamped.isEmpty ? nil : clamped
    }

    /// 解析本次标题总结的主用模型与回退模型：RankAI 渠道优先调用 `MiniCPM-V-4.7-35B-A3B`，未开通返回 404/模型不可用时自动回退至当前聊天主模型；DeepSeek 与其他 BYOK 保持当前模型。
    static func resolveModels(
        useAccount: Bool,
        apiProtocol: ApiProtocol,
        baseUrl: String,
        activeModel: String
    ) -> (primary: String, fallback: String?) {
        let trimmed = activeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRankAI = !useAccount && apiProtocol == .openai && AIClient.isRankAIHost(baseUrl)
        if isRankAI && trimmed != SettingsStore.rankAITitleModel {
            return (SettingsStore.rankAITitleModel, trimmed.isEmpty ? SettingsStore.rankAIModel : trimmed)
        }
        return (trimmed, nil)
    }

    static func isModelUnavailableError(_ error: Error) -> Bool {
        guard case AIClientError.httpError(let status, let msg) = error else { return false }
        if status == 404 { return true }
        guard status == 400 || status == 403 || status == 422 else { return false }
        return msg.range(
            of: #"model_not_available|model_not_found|not included in an active package|model\s+(?:is\s+)?not\s+(?:available|found|supported|allowed|enabled)|unknown\s+model|invalid\s+model|does not exist.*model|model.*does not exist"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func generate(
        useAccount: Bool,
        apiProtocol: ApiProtocol,
        baseUrl: String,
        secret: String,
        model: String,
        locale: AppLocale,
        question: String
    ) async -> String? {
        guard !secret.isEmpty else { return nil }
        let qTrim = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !qTrim.isEmpty else { return nil }
        let resolved = resolveModels(useAccount: useAccount, apiProtocol: apiProtocol, baseUrl: baseUrl, activeModel: model)
        guard !resolved.primary.isEmpty else { return nil }
        let prompt = buildUserPrompt(question: qTrim, locale: locale)

        enum AttemptOutcome {
            case title(String)
            case modelUnavailable
            case nonRetryable
            case transient
        }

        var currentModel = resolved.primary
        var fellBack = false
        var attempt = 0
        while attempt < 2 {
            if Task.isCancelled { return nil }
            let params = AIClient.StreamParams(
                history: [],
                compactions: nil,
                question: ChatMessage(role: .user, content: prompt),
                prefixReply: nil,
                useAccount: useAccount,
                apiProtocol: apiProtocol,
                baseUrl: baseUrl,
                secret: secret,
                model: currentModel,
                customSystemPrompt: systemPrompt,
                thinkingEnabled: false,
                searchEnabled: false,
                wantsTitle: false,
                latestReminder: nil,
                omitExtendedFor1M: true,
                rejectedFileIds: [],
                imageCap: 0,
                openAISearchMode: .none,
                openAIIncludeThinking: false
            )
            let outcome: AttemptOutcome = await withTaskGroup(of: AttemptOutcome.self) { group in
                group.addTask {
                    do {
                        var out = ""
                        for try await event in AIClient.streamChat(params) {
                            if case .textDelta(_, let delta) = event {
                                let remain = maxCollectedChars - out.count
                                if remain > 0 {
                                    out.append(String(delta.prefix(remain)))
                                }
                                if out.count >= maxCollectedChars { break }
                            }
                        }
                        if let cleaned = sanitize(out), !cleaned.isEmpty {
                            return .title(cleaned)
                        }
                        return .transient
                    } catch {
                        if isModelUnavailableError(error) { return .modelUnavailable }
                        if case AIClientError.httpError(let status, _) = error,
                           status == 401 || status == 402 || status == 403 {
                            return .nonRetryable
                        }
                        return .transient
                    }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 25_000_000_000)
                    return .transient
                }
                let first = await group.next() ?? .transient
                group.cancelAll()
                return first
            }
            switch outcome {
            case .title(let cleaned):
                return cleaned
            case .modelUnavailable:
                if !fellBack, let fallback = resolved.fallback, !fallback.isEmpty {
                    fellBack = true
                    currentModel = fallback
                    continue
                }
                return nil
            case .nonRetryable:
                return nil
            case .transient:
                attempt += 1
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                }
            }
        }
        return nil
    }
}
