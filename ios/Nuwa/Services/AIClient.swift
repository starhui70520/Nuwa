import Foundation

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
    case disablePrefix
}

enum OpenAIFileBlockStyle: String {
    case deepseekFlat
    case openaiNested
}

enum OpenAIFileCapability: Equatable {
    case deepseekFlat
    case openaiNested
    case unsupported
    case unknown
}

enum OpenAISearchMode: String, Hashable {
    case deepseekTools
    case openaiWebSearchOptions
    case none
}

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
        case .invalidatedFiles(_, let message):
            return AIClientError.httpError(400, message).errorDescription
        case .decodingError:
            return "解析服务端响应失败。"
        }
    }

    var is32kInputLimit: Bool {
        let message: String
        switch self {
        case .httpError(_, let text), .streamError(let text): message = text
        default: return false
        }
        return message.range(of: "user input too long.*exceeds max 32768 tokens", options: [.regularExpression, .caseInsensitive]) != nil
    }

    fileprivate func invalidatedFiles(in messages: [[String: Any]]) -> AIClientError? {
        guard case .httpError(let code, let message) = self,
              code == 400 || code == 422,
              message.range(
                of: #"file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id"#,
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
        let regex = try? NSRegularExpression(pattern: #"file-(?:api|rk)-[\w-]+|\bfile-[a-zA-Z0-9_-]{12,}\b"#)
        let range = NSRange(message.startIndex..., in: message)
        let mentioned = Set((regex?.matches(in: message, range: range) ?? []).compactMap {
            Range($0.range, in: message).map { String(message[$0]) }
        })
        let target = mentioned.isEmpty ? sentIds : sentIds.intersection(mentioned)
        return target.isEmpty ? nil : .invalidatedFiles(target, message: message)
    }

    fileprivate func tooManyImagesLimit() -> Int? {
        guard case .httpError(_, let msg) = self,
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

    fileprivate func unsupportedImageIndices() -> (messageIndex: Int, blockIndex: Int)? {
        guard case .httpError(400, let msg) = self,
              let regex = try? NSRegularExpression(
                pattern: "messages\\.(\\d+)\\.content\\.(\\d+):.*(?:unsupported image|invalid image|image is too large|too large to process)",
                options: [.caseInsensitive]
              )
        else { return nil }
        let range = NSRange(msg.startIndex..., in: msg)
        guard let m = regex.firstMatch(in: msg, range: range),
              m.numberOfRanges >= 3,
              let r1 = Range(m.range(at: 1), in: msg),
              let r2 = Range(m.range(at: 2), in: msg),
              let mi = Int(msg[r1]),
              let bi = Int(msg[r2])
        else { return nil }
        return (mi, bi)
    }
}

enum AIClient {
    static let deepSeekOrigin = "https://api.deepseek.com"
    static let defaultSystemPrompt = "该助手为DeepSeek，由深度求索公司创造。"
    static let filesBetaHeader = "files-api-2025-04-14"
    static let maxRequestImages = 600

    /// 专用流式会话：单帧空闲超时 300s（覆盖 450K+ 冷启动 Prefill / 深度思考停顿），单次流总时长上限 3600s。
    private static let streamSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    /// Opens SSE response headers with 1-shot recovery ONLY when URLSession hits a stale pooled keep-alive
    /// socket (`URLError.networkConnectionLost`) BEFORE receiving any HTTP response headers.
    private static func openStreamBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        do {
            return try await streamSession.bytes(for: request)
        } catch let urlErr as URLError where urlErr.code == .networkConnectionLost {
            try await Task.sleep(nanoseconds: 200_000_000)
            try Task.checkCancellation()
            var freshReq = request
            freshReq.setValue("close", forHTTPHeaderField: "Connection")
            return try await streamSession.bytes(for: freshReq)
        }
    }

    static func normalizeOrigin(_ rawBaseUrl: String) -> String {
        let trimmed = rawBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return deepSeekOrigin }
        if let range = trimmed.range(of: "/(v1|anthropic(?:/v1)?)$", options: [.regularExpression, .caseInsensitive]) {
            return String(trimmed[..<range.lowerBound])
        }
        return trimmed
    }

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

    static func resolveAnthropicEndpoint(_ rawBaseUrl: String, useAccount: Bool, path: String) -> URL? {
        if useAccount {
            return URL(string: "\(deepSeekOrigin)/anthropic/v1/\(path)")
        }
        let trimmed = rawBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.lowercased().contains("api.anthropic.com") {
            let origin = normalizeOrigin(trimmed)
            return URL(string: "\(origin)/v1/\(path)")
        }
        let origin = normalizeOrigin(trimmed)
        return URL(string: "\(origin)/anthropic/v1/\(path)")
    }

    static let defaultGeminiBaseUrl = "https://generativelanguage.googleapis.com"
    static let defaultGeminiModel = "gemini-flash-latest"
    private static let maxGeminiInlineFileBytes = 18 * 1024 * 1024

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

    static func verifyApiKey(apiKey: String, apiProtocol: ApiProtocol, baseUrl: String) async throws {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw AIClientError.missingConfiguration }
        guard cleanKey.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
            throw AIClientError.streamError("API Key 包含无效字符或空格，请仅粘贴纯英文与数字密钥。")
        }
        let url: URL?
        switch apiProtocol {
        case .gemini:
            url = resolveGeminiModelsURL(baseUrl)
        case .openai:
            url = resolveOpenAIEndpoint(baseUrl, endpoint: "models")
        case .anthropic:
            url = URL(string: "\(normalizeOrigin(baseUrl))/models")
        }
        guard let targetURL = url else { throw AIClientError.invalidURL }

        var request = URLRequest(url: targetURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        if apiProtocol == .gemini {
            request.setValue(cleanKey, forHTTPHeaderField: "x-goog-api-key")
        } else {
            request.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        if (200...299).contains(http.statusCode) { return }
        if (apiProtocol == .openai || apiProtocol == .gemini) && (http.statusCode == 404 || http.statusCode == 405) {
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

    private struct CachedOpenAICapability {
        let cap: OpenAIFileCapability
        let expiresAt: Date?
    }

    private struct CachedOpenAISearchMode {
        let mode: OpenAISearchMode
        let expiresAt: Date?
    }

    private static let capabilityLock = NSLock()
    private static var openAICapabilityCache: [String: CachedOpenAICapability] = [:]
    private static var openAISearchCache: [String: CachedOpenAISearchMode] = [:]
    private static var openAIThinkingUnsupportedCache: [String: Date] = [:]
    static let maxInlineTextFileBytes = 200 * 1024

    private static let inlineTextExtensions: Set<String> = [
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
        capabilityLock.lock()
        defer { capabilityLock.unlock() }
        if let entry = openAISearchCache[key] {
            if let exp = entry.expiresAt, Date().timeIntervalSinceReferenceDate >= exp.timeIntervalSinceReferenceDate {
                openAISearchCache.removeValue(forKey: key)
            } else {
                return entry.mode
            }
        }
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
        capabilityLock.lock()
        openAISearchCache[key] = CachedOpenAISearchMode(mode: mode, expiresAt: expiresAt)
        capabilityLock.unlock()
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
        capabilityLock.lock()
        defer { capabilityLock.unlock() }
        if let exp = openAIThinkingUnsupportedCache[key] {
            if Date().timeIntervalSinceReferenceDate < exp.timeIntervalSinceReferenceDate { return false }
            openAIThinkingUnsupportedCache.removeValue(forKey: key)
        }
        return true
    }

    static func markOpenAIThinkingUnsupported(for baseUrl: String, model: String) {
        let key = modelScopeKey(baseUrl: baseUrl, model: model)
        let exp = Date().addingTimeInterval(isRankAIHost(baseUrl) ? 120 : 600)
        capabilityLock.lock()
        openAIThinkingUnsupportedCache[key] = exp
        capabilityLock.unlock()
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
        capabilityLock.lock()
        defer { capabilityLock.unlock() }
        if let entry = openAICapabilityCache[key] {
            if let exp = entry.expiresAt, Date().timeIntervalSinceReferenceDate >= exp.timeIntervalSinceReferenceDate {
                openAICapabilityCache.removeValue(forKey: key)
            } else {
                return entry.cap
            }
        }
        return isKnownDeepSeekFilesHost(baseUrl) ? .deepseekFlat : .unknown
    }

    static func setOpenAIFileCapability(_ cap: OpenAIFileCapability, for baseUrl: String) {
        let key = normalizeOrigin(baseUrl).lowercased()
        let expiresAt: Date? = cap == .unsupported
            ? Date().addingTimeInterval(isRankAIHost(baseUrl) ? 120 : 600)
            : nil
        capabilityLock.lock()
        openAICapabilityCache[key] = CachedOpenAICapability(cap: cap, expiresAt: expiresAt)
        capabilityLock.unlock()
    }

    static func clearOpenAIFileCapability(for baseUrl: String? = nil) {
        capabilityLock.lock()
        if let baseUrl {
            openAICapabilityCache.removeValue(forKey: normalizeOrigin(baseUrl).lowercased())
        } else {
            openAICapabilityCache.removeAll()
        }
        capabilityLock.unlock()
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

    static func providerScope(apiProtocol: ApiProtocol, useAccount: Bool, baseUrl: String, secret: String) -> String {
        let fp = hashSecretFingerprint(secret)
        if useAccount {
            return "dsh:\(deepSeekOrigin):\(fp)"
        }
        let origin = normalizeOrigin(baseUrl).lowercased()
        return "\(apiProtocol.rawValue):\(origin):\(fp)"
    }

    static func isServerIdUsable(_ serverId: String?, scope: String?, currentScope: String, isOpenAI: Bool) -> Bool {
        guard let sid = serverId, !sid.isEmpty else { return false }
        if let scope, !scope.isEmpty {
            return scope == currentScope
        }
        // 旧版无 scope 的历史附件仅允许在 DeepSeek / Anthropic 原有通道兼容复用，避免泄漏给第三方 OpenAI 网关
        if !isOpenAI { return true }
        return currentScope.contains("deepseek.com")
    }

    static func canInlineTextFile(name: String, size: Int) -> Bool {
        guard size > 0 && size <= maxInlineTextFileBytes else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && inlineTextExtensions.contains(ext)
    }

    static func readInlineTextFile(for file: FileAttachment) -> String? {
        guard !file.isImage,
              canInlineTextFile(name: file.name, size: file.size),
              let url = AttachmentStore.localURL(for: file),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              data.count <= maxInlineTextFileBytes,
              !data.contains(0),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let safeName = file.name.replacingOccurrences(of: "\"", with: "'")
        return "<attached_file name=\"\(safeName)\">\n\(text)\n</attached_file>"
    }

    static func isOpenAIFilesEndpointUnsupportedError(_ error: Error) -> Bool {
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

        let effectivePurpose: String? = isOpenAI ? (purpose ?? "user_data") : purpose
        let safeMime = mimeType.isEmpty ? "application/octet-stream" : mimeType

        try await Task.detached(priority: .userInitiated) {
            FileManager.default.createFile(atPath: tempMultipartURL.path, contents: nil)
            let writer = try FileHandle(forWritingTo: tempMultipartURL)
            defer { try? writer.close() }

            var preamble = ""
            if let effectivePurpose {
                preamble += "--\(boundary)\r\n"
                preamble += "Content-Disposition: form-data; name=\"purpose\"\r\n\r\n"
                preamble += "\(effectivePurpose)\r\n"
            }
            preamble += "--\(boundary)\r\n"
            preamble += "Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n"
            preamble += "Content-Type: \(safeMime)\r\n\r\n"
            if let preambleData = preamble.data(using: .utf8) {
                try writer.write(contentsOf: preambleData)
            }

            if let fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                let reader = try FileHandle(forReadingFrom: fileURL)
                defer { try? reader.close() }
                while true {
                    let shouldContinue: Bool = try autoreleasepool {
                        guard let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty else {
                            return false
                        }
                        try writer.write(contentsOf: chunk)
                        return true
                    }
                    if !shouldContinue { break }
                }
            } else if let fallbackData {
                try writer.write(contentsOf: fallbackData)
            } else {
                throw AIClientError.uploadFailed("本地附件文件不存在")
            }

            if let epilogueData = "\r\n--\(boundary)--\r\n".data(using: .utf8) {
                try writer.write(contentsOf: epilogueData)
            }
        }.value

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // DeepSeek 服务端解析 PDF/Word/PPT 同步耗时最高可达 120s，上传超时放宽至 180s
        request.timeoutInterval = 180
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if isOpenAI {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        } else {
            request.setValue(filesBetaHeader, forHTTPHeaderField: "anthropic-beta")
            if useAccount {
                request.setValue(secret, forHTTPHeaderField: "x-dsh-auth-token")
            } else {
                request.setValue(secret, forHTTPHeaderField: "x-api-key")
            }
        }

        let respData: Data
        let response: URLResponse
        do {
            (respData, response) = try await URLSession.shared.upload(for: request, fromFile: tempMultipartURL)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw error
            }
            await AppLogStore.shared.record(.error, source: "api.upload", message: "POST /files network error", detail: error.localizedDescription)
            throw AIClientError.uploadFailed("网络连接异常（\(error.localizedDescription)）")
        }
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = extractErrorMessage(from: respData)
            await AppLogStore.shared.record(.error, source: "api.upload", message: "POST /files -> HTTP \(http.statusCode)", detail: msg)
            throw AIClientError.httpError(http.statusCode, msg)
        }
        if let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
           let id = obj["id"] as? String, !id.isEmpty {
            return id
        }
        throw AIClientError.decodingError
    }

    // MARK: - Multi-Provider Balance Query (1:1 balance.ts)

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
           hardLimit > 0 && hardLimit < 10_000_000 {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            let start = df.string(from: Date().addingTimeInterval(-99 * 86400))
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

    struct StreamParams {
        let history: [ChatMessage]
        let compactions: [CompactionSpan]?
        let question: ChatMessage
        let prefixReply: ChatMessage?
        let useAccount: Bool
        let apiProtocol: ApiProtocol
        let baseUrl: String
        let secret: String
        let model: String
        let customSystemPrompt: String
        let thinkingEnabled: Bool
        let searchEnabled: Bool
        let wantsTitle: Bool
        let latestReminder: String?
        let omitExtendedFor1M: Bool
        let rejectedFileIds: Set<String>
        let imageCap: Int
        var openAIFileBlockStyle: OpenAIFileBlockStyle = .deepseekFlat
        var openAIForceInlineFallback: Bool = false
        var openAISearchMode: OpenAISearchMode = .none
        var openAIIncludeThinking: Bool = false
    }

    /// 所有上下文压缩摘要统一走内置 RankAI 免费接口（显式携带 thinking: disabled，不消耗用户自有额度）。
    static func generateCompactionSummary(
        promptText: String,
        systemPrompt: String,
        secret: String = SettingsStore.rankAIKey
    ) async throws -> String {
        let resolvedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? SettingsStore.rankAIKey
            : secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let params = StreamParams(
            history: [],
            compactions: nil,
            question: ChatMessage(role: .user, content: promptText),
            prefixReply: nil,
            useAccount: false,
            apiProtocol: .openai,
            baseUrl: SettingsStore.rankAIBaseUrl,
            secret: resolvedSecret,
            model: SettingsStore.rankAIModel,
            customSystemPrompt: systemPrompt,
            thinkingEnabled: false,
            searchEnabled: false,
            wantsTitle: false,
            latestReminder: nil,
            omitExtendedFor1M: true,
            rejectedFileIds: [],
            imageCap: 0,
            openAIIncludeThinking: true
        )
        var rawSummary = ""
        for try await event in streamChat(params) {
            try Task.checkCancellation()
            switch event {
            case .blockStart(_, let block):
                if case .text(_, let text, _, _) = block, !text.isEmpty {
                    rawSummary += text
                }
            case .textDelta(_, let text):
                rawSummary += text
            default:
                break
            }
        }
        return rawSummary
    }

    static func streamChat(_ params: StreamParams) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !params.secret.isEmpty else {
                        throw AIClientError.missingConfiguration
                    }
                    if !params.useAccount && params.apiProtocol == .gemini {
                        try await streamGemini(params, continuation: continuation)
                    } else if !params.useAccount && params.apiProtocol == .openai {
                        try await streamOpenAI(params, continuation: continuation)
                    } else {
                        try await streamAnthropic(params, continuation: continuation)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    await AppLogStore.shared.record(.error, source: "api.stream", message: error.localizedDescription)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func contextRounds(_ history: [ChatMessage]) -> [(question: ChatMessage, reply: ChatMessage)] {
        history.indices.dropLast().compactMap { index in
            let question = history[index]
            let reply = history[index + 1]
            guard question.role == .user, reply.role == .assistant,
                  reply.status == .done || reply.status == .stopped,
                  reply.stopReason != "refusal", !reply.fullTextContent.isEmpty,
                  !reply.blocks.contains(where: {
                      if case .text(_, _, _, let isTemplate) = $0 { return isTemplate }
                      return false
                  })
            else { return nil }
            return (question, reply)
        }
    }

    private static func streamAnthropic(
        _ params: StreamParams,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = resolveAnthropicEndpoint(params.baseUrl, useAccount: params.useAccount, path: "messages") else {
            throw AIClientError.invalidURL
        }

        let host = url.host?.lowercased() ?? ""
        let isAnthropicOfficial = !params.useAccount && (host == "anthropic.com" || host.hasSuffix(".anthropic.com"))
        let isDeepSeekTarget = params.useAccount || !isAnthropicOfficial
        let systemPrompt = params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (isDeepSeekTarget ? defaultSystemPrompt : "")
            : params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        var payloadMessages: [[String: Any]] = []
        var hasAnyFile = false
        var previousReminder: String?

        func appendReminder(_ reminder: String?) {
            guard isDeepSeekTarget, let reminder, !reminder.isEmpty else { return }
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
        let projected = ContextCompaction.projectContextItems(history: params.history, compactions: params.compactions)
        for item in projected {
            switch item {
            case .compaction(let span, let carriedFiles):
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                if !carriedFiles.isEmpty,
                   let (message, hasFile) = buildAnthropicUserMessage(
                       ChatMessage(role: .user, content: pair.userText, files: carriedFiles),
                       rejectedFileIds: params.rejectedFileIds,
                       currentScope: currentScope
                   ) {
                    hasAnyFile = hasAnyFile || hasFile
                    payloadMessages.append(message)
                } else {
                    payloadMessages.append(["role": "user", "content": pair.userText])
                }
                payloadMessages.append(["role": "assistant", "content": [["type": "text", "text": pair.assistantText]]])

            case .round(let question, let reply):
                var effectiveQuestion = question
                if let recalledPrefix = reply.recalledMemory?.blockText, !recalledPrefix.isEmpty {
                    effectiveQuestion.content = effectiveQuestion.content.isEmpty
                        ? recalledPrefix
                        : "\(recalledPrefix)\n\n\(effectiveQuestion.content)"
                }
                guard let (message, hasFile) = buildAnthropicUserMessage(
                    effectiveQuestion,
                    rejectedFileIds: params.rejectedFileIds,
                    currentScope: currentScope
                )
                else { continue }
                let blocks = buildAnthropicAssistantBlocks(reply, includeReadLinks: isDeepSeekTarget)
                guard !blocks.isEmpty else { continue }
                hasAnyFile = hasAnyFile || hasFile
                appendReminder(reply.latestReminder)
                payloadMessages.append(message)
                payloadMessages.append(["role": "assistant", "content": blocks])
            }
        }

        appendReminder(params.latestReminder)
        let (qObj, qHasFile) = buildAnthropicUserMessage(
            params.question,
            rejectedFileIds: [],
            currentScope: currentScope
        )
            ?? (["role": "user", "content": params.question.content], false)
        hasAnyFile = hasAnyFile || qHasFile
        payloadMessages.append(qObj)

        if let prefix = params.prefixReply, prefix.canContinueReply {
            let prefixBlocks = buildAnthropicAssistantBlocks(prefix, isPrefix: true, thinking: params.thinkingEnabled)
            if prefixBlocks.contains(where: {
                let text = ($0["text"] ?? $0["thinking"]) as? String ?? ""
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                payloadMessages.append(["role": "assistant", "content": prefixBlocks])
            }
        }

        payloadMessages = limitRequestImages(payloadMessages, maxImages: params.imageCap)
        hasAnyFile = payloadMessages.contains { msg in
            guard msg["role"] as? String == "user",
                  let blocks = msg["content"] as? [[String: Any]] else { return false }
            return blocks.contains { block in
                let kind = block["type"] as? String
                return kind == "image" || kind == "document"
            }
        }

        var body: [String: Any] = [
            "model": params.model,
            "messages": payloadMessages,
            "stream": true,
        ]
        if !systemPrompt.isEmpty {
            body["system"] = systemPrompt
        }

        if isDeepSeekTarget {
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
                body["tools"] = tools
                if params.wantsTitle {
                    body["title"] = ["enabled": true]
                }
            }
        } else {
            body["max_tokens"] = 4096
            if params.thinkingEnabled {
                body["thinking"] = ["type": "enabled", "budget_tokens": 2048]
            }
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if params.useAccount {
            request.setValue(params.secret, forHTTPHeaderField: "x-dsh-auth-token")
        } else {
            request.setValue(params.secret, forHTTPHeaderField: "x-api-key")
            if !isDeepSeekTarget {
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            }
        }
        if hasAnyFile {
            request.setValue(filesBetaHeader, forHTTPHeaderField: "anthropic-beta")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await openStreamBytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        if !(200...299).contains(http.statusCode) {
            let errorText = try await collectErrorText(from: bytes)
            let error = AIClientError.httpError(http.statusCode, errorText)
            if let reportedCap = error.tooManyImagesLimit() {
                throw AIClientError.tooManyImages(maxImages: reportedCap, message: errorText)
            }
            if let (messageIndex, blockIndex) = error.unsupportedImageIndices() {
                let resolved = resolveBadHistoryImageIds(
                    in: payloadMessages,
                    messageIndex: messageIndex,
                    blockIndex: blockIndex,
                    alreadyRejected: params.rejectedFileIds
                )
                if !resolved.ids.isEmpty {
                    throw AIClientError.unsupportedImage(historyFileIds: resolved.ids, message: errorText)
                }
                if resolved.isCurrentTurn {
                    throw AIClientError.unsupportedImage(historyFileIds: [], message: errorText)
                }
            }
            throw error.invalidatedFiles(in: payloadMessages) ?? error
        }
        guard isEventStream(http) else {
            throw AIClientError.streamError("服务端没有返回流式回复。")
        }

        var currentEventName = ""
        var sawStopReason = false
        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                currentEventName = ""
                continue
            }
            if line.hasPrefix("event:") {
                currentEventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if jsonStr == "[DONE]" { break }

            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                if currentEventName == "error" {
                    throw AIClientError.streamError(jsonStr)
                }
                continue
            }

            if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
                throw AIClientError.streamError(msg)
            }
            if currentEventName == "error" {
                throw AIClientError.streamError(jsonStr)
            }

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
                    if let stopReason, !stopReason.isEmpty { sawStopReason = true }
                    let title = delta["title"] as? String
                    continuation.yield(.messageDelta(stopReason: stopReason, title: title))
                }

            case "message_stop":
                return

            default:
                break
            }
        }
        if !sawStopReason { throw AIClientError.interruptedStream }
    }

    /// Keeps at most `maxImages` image blocks walking backwards from the latest message (never mutating local history).
    private static func limitRequestImages(_ messages: [[String: Any]], maxImages: Int) -> [[String: Any]] {
        var remaining = max(0, maxImages)
        var changed = false
        var result = messages
        for i in stride(from: messages.count - 1, through: 0, by: -1) {
            let message = messages[i]
            guard message["role"] as? String == "user",
                  let blocks = message["content"] as? [[String: Any]]
            else { continue }
            var kept: [[String: Any]] = []
            var droppedInMessage = false
            for j in stride(from: blocks.count - 1, through: 0, by: -1) {
                let block = blocks[j]
                if block["type"] as? String == "image" {
                    if remaining > 0 {
                        remaining -= 1
                        kept.append(block)
                    } else {
                        droppedInMessage = true
                        changed = true
                    }
                } else {
                    kept.append(block)
                }
            }
            if droppedInMessage {
                kept.reverse()
                var updated = message
                updated["content"] = kept.isEmpty ? [["type": "text", "text": "[图片]"]] : kept
                result[i] = updated
            }
        }
        return changed ? result : messages
    }

    /// Resolves server-rejected historical image `file_id`s from `messages.{N}.content.{M}`,
    /// tolerating `latest_reminder` index offsets and content block shifts (matching Android v0.1.34).
    private static func resolveBadHistoryImageIds(
        in payloadMessages: [[String: Any]],
        messageIndex: Int,
        blockIndex: Int,
        alreadyRejected: Set<String>
    ) -> (ids: [String], isCurrentTurn: Bool) {
        let lastUserIndex = payloadMessages.lastIndex { ($0["role"] as? String) == "user" }
        let nonReminderIndices = payloadMessages.indices.filter {
            (payloadMessages[$0]["role"] as? String) != "latest_reminder"
        }
        var candidateIndices: [Int] = []
        if nonReminderIndices.indices.contains(messageIndex) {
            let mapped = nonReminderIndices[messageIndex]
            if mapped != messageIndex {
                candidateIndices.append(mapped)
            }
        }
        if payloadMessages.indices.contains(messageIndex) {
            candidateIndices.append(messageIndex)
        }

        func imageFileId(_ block: [String: Any]) -> String? {
            guard block["type"] as? String == "image",
                  let source = block["source"] as? [String: Any],
                  let fid = source["file_id"] as? String,
                  !fid.isEmpty
            else { return nil }
            return fid
        }

        for cIdx in candidateIndices {
            let msg = payloadMessages[cIdx]
            guard msg["role"] as? String == "user",
                  let blocks = msg["content"] as? [[String: Any]]
            else { continue }
            if cIdx == lastUserIndex {
                return ([], true)
            }
            for idx in [blockIndex, blockIndex - 1] where blocks.indices.contains(idx) {
                if let fid = imageFileId(blocks[idx]), !alreadyRejected.contains(fid) {
                    return ([fid], false)
                }
            }
            let imageBlocks = blocks.filter { ($0["type"] as? String) == "image" }
            if imageBlocks.indices.contains(blockIndex),
               let fid = imageFileId(imageBlocks[blockIndex]),
               !alreadyRejected.contains(fid) {
                return ([fid], false)
            }
        }

        for cIdx in candidateIndices {
            guard cIdx != lastUserIndex else { continue }
            let msg = payloadMessages[cIdx]
            guard msg["role"] as? String == "user",
                  let blocks = msg["content"] as? [[String: Any]]
            else { continue }
            let ids = blocks.compactMap { block -> String? in
                guard let fid = imageFileId(block), !alreadyRejected.contains(fid) else { return nil }
                return fid
            }
            if !ids.isEmpty {
                return (ids, false)
            }
        }

        return ([], false)
    }

    private static func buildAnthropicUserMessage(
        _ message: ChatMessage,
        rejectedFileIds: Set<String>,
        currentScope: String
    ) -> ([String: Any], Bool)? {
        let uploadedFiles = message.files.filter { file in
            guard isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: currentScope, isOpenAI: false),
                  let fid = file.serverId
            else { return false }
            return !(file.isImage && rejectedFileIds.contains(fid))
        }
        guard !uploadedFiles.isEmpty else {
            let hasRejectedImage = message.files.contains {
                guard $0.isImage, let id = $0.serverId else { return false }
                return rejectedFileIds.contains(id)
            }
            guard !message.content.isEmpty || hasRejectedImage else { return nil }
            let text = message.content.isEmpty ? "[图片]" : message.content
            return (["role": "user", "content": text], false)
        }
        var blocks: [[String: Any]] = uploadedFiles.compactMap { file in
            guard let fid = file.serverId else { return nil }
            return [
                "type": file.isImage ? "image" : "document",
                "source": ["type": "file", "file_id": fid],
            ]
        }
        if !message.content.isEmpty {
            blocks.append(["type": "text", "text": message.content])
        }
        return (["role": "user", "content": blocks], true)
    }

    private static func buildAnthropicAssistantBlocks(
        _ message: ChatMessage, isPrefix: Bool = false, thinking: Bool = false, includeReadLinks: Bool = false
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
                    blocks.append(["type": "thinking", "thinking": value, "signature": signature ?? ""])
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
                  let name = dict["name"] as? String,
                  let kind = dict["kind"] as? String,
                  let input = dict["input"] as? [String: Any],
                  let action = input["action"] as? String
            else { return nil }
            let queries = input["queries"] as? [String] ?? []
            let url = input["url"] as? String
            let pattern = input["pattern"] as? String
            return .serverToolUse(
                id: UUID(),
                info: ServerToolUseInfo(id: id, name: name, kind: kind, action: action, queries: queries, url: url, pattern: pattern)
            )

        case "web_search_tool_result":
            guard let toolUseId = dict["tool_use_id"] as? String,
                  let kind = dict["kind"] as? String,
                  let contentArr = dict["content"] as? [[String: Any]]
            else { return nil }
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

    private static var maxOpenAIInlineImages: Int {
        ChatMemoryBudget.isConstrainedDevice ? 8 : 16
    }
    private static let maxOpenAIInlineImageBytes = 20 * 1024 * 1024

    /// Serializes JSON request payloads inside an `autoreleasepool` and streams bodies >512KB from a
    /// temporary file via `httpBodyStream` so multimodal base64 payloads aren't duplicated in URLSession RAM.
    private static func attachStreamingJSONBody(_ jsonObject: [String: Any], to request: inout URLRequest) throws -> URL? {
        var tempURL: URL?
        var inlineData: Data?
        var serializedCount = 0
        try autoreleasepool {
            let encoded = try JSONSerialization.data(withJSONObject: jsonObject)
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
        if let spill = tempURL, let stream = InputStream(url: spill) {
            request.httpBodyStream = stream
            request.setValue(String(serializedCount), forHTTPHeaderField: "Content-Length")
            return spill
        }
        request.httpBody = inlineData
        return nil
    }

    private static func buildOpenAIImagePart(for file: FileAttachment) -> [String: Any]? {
        guard file.isImage,
              let url = AttachmentStore.localURL(for: file)
        else { return nil }
        return autoreleasepool {
            guard let rawData = try? Data(contentsOf: url, options: [.mappedIfSafe]),
                  !rawData.isEmpty
            else { return nil }
            let normalized = AttachmentStore.normalizeImageForUpload(data: rawData, fileName: file.name)
            guard !normalized.data.isEmpty, normalized.data.count <= maxOpenAIInlineImageBytes else {
                return nil
            }
            let mime = normalized.mimeType.isEmpty ? "image/jpeg" : normalized.mimeType
            let dataUrl = "data:\(mime);base64,\(normalized.data.base64EncodedString())"
            return [
                "type": "image_url",
                "image_url": ["url": dataUrl],
            ]
        }
    }

    private static func makeOpenAIFilePart(fileId: String, style: OpenAIFileBlockStyle) -> [String: Any] {
        switch style {
        case .deepseekFlat:
            return ["type": "file", "file_id": fileId]
        case .openaiNested:
            return ["type": "file", "file": ["file_id": fileId]]
        }
    }

    private static func buildOpenAIUserTurn(
        _ message: ChatMessage,
        isHistory: Bool,
        currentScope: String,
        allowFileBlocks: Bool,
        forceInlineImages: Bool,
        fileBlockStyle: OpenAIFileBlockStyle,
        rejectedFileIds: Set<String>,
        totalImageBudget: inout Int,
        inlineImageBudget: inout Int
    ) -> (content: Any?, usedFileBlock: Bool) {
        var mediaParts: [[String: Any]] = []
        var inlineTextParts: [String] = []
        var skippedBinaryNames: [String] = []
        var usedFileBlock = false

        for file in message.files {
            if file.isImage {
                guard totalImageBudget > 0 else { continue }
                if allowFileBlocks,
                   !forceInlineImages,
                   let sid = file.serverId,
                   isServerIdUsable(sid, scope: file.serverIdScope, currentScope: currentScope, isOpenAI: true),
                   !rejectedFileIds.contains(sid) {
                    mediaParts.append(makeOpenAIFilePart(fileId: sid, style: fileBlockStyle))
                    totalImageBudget -= 1
                    usedFileBlock = true
                    continue
                }
                guard inlineImageBudget > 0 else { continue }
                if let part = buildOpenAIImagePart(for: file) {
                    mediaParts.append(part)
                    totalImageBudget -= 1
                    inlineImageBudget -= 1
                }
                continue
            }

            if allowFileBlocks,
               let sid = file.serverId,
               isServerIdUsable(sid, scope: file.serverIdScope, currentScope: currentScope, isOpenAI: true) {
                mediaParts.append(makeOpenAIFilePart(fileId: sid, style: fileBlockStyle))
                usedFileBlock = true
                continue
            }

            if let inlineText = readInlineTextFile(for: file) {
                inlineTextParts.append(inlineText)
                continue
            }
            if isHistory {
                skippedBinaryNames.append(file.name)
            }
        }

        var textParts = inlineTextParts
        if !message.content.isEmpty {
            textParts.append(message.content)
        }
        var finalText = textParts.joined(separator: "\n\n")
        if finalText.isEmpty && mediaParts.isEmpty && !skippedBinaryNames.isEmpty {
            finalText = skippedBinaryNames.map { "[附件: \($0)]" }.joined(separator: " ")
        }
        if mediaParts.isEmpty {
            return (finalText.isEmpty ? nil : finalText, usedFileBlock)
        }
        if !finalText.isEmpty {
            mediaParts.append(["type": "text", "text": finalText])
        }
        return (mediaParts, usedFileBlock)
    }

    private static func streamOpenAI(
        _ params: StreamParams,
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

        let projected = ContextCompaction.projectContextItems(history: params.history, compactions: params.compactions)
        var totalImageBudget = max(0, params.imageCap)
        var inlineImageBudget = min(maxOpenAIInlineImages, totalImageBudget)
        var usedFileBlocks = false

        let currentTurn = buildOpenAIUserTurn(
            params.question,
            isHistory: false,
            currentScope: currentScope,
            allowFileBlocks: allowFileBlocks,
            forceInlineImages: params.openAIForceInlineFallback,
            fileBlockStyle: params.openAIFileBlockStyle,
            rejectedFileIds: params.rejectedFileIds,
            totalImageBudget: &totalImageBudget,
            inlineImageBudget: &inlineImageBudget
        )
        usedFileBlocks = usedFileBlocks || currentTurn.usedFileBlock

        var historyContentByItem: [Int: Any] = [:]
        for idx in stride(from: projected.count - 1, through: 0, by: -1) {
            switch projected[idx] {
            case .compaction(let span, let carriedFiles):
                guard !carriedFiles.isEmpty else { continue }
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                let built = buildOpenAIUserTurn(
                    ChatMessage(role: .user, content: pair.userText, files: carriedFiles),
                    isHistory: true,
                    currentScope: currentScope,
                    allowFileBlocks: allowFileBlocks,
                    forceInlineImages: params.openAIForceInlineFallback,
                    fileBlockStyle: params.openAIFileBlockStyle,
                    rejectedFileIds: params.rejectedFileIds,
                    totalImageBudget: &totalImageBudget,
                    inlineImageBudget: &inlineImageBudget
                )
                usedFileBlocks = usedFileBlocks || built.usedFileBlock
                if let content = built.content {
                    historyContentByItem[idx] = content
                }

            case .round(let question, let reply):
                var effectiveQuestion = question
                if let recalledPrefix = reply.recalledMemory?.blockText, !recalledPrefix.isEmpty {
                    effectiveQuestion.content = effectiveQuestion.content.isEmpty
                        ? recalledPrefix
                        : "\(recalledPrefix)\n\n\(effectiveQuestion.content)"
                }
                let built = buildOpenAIUserTurn(
                    effectiveQuestion,
                    isHistory: true,
                    currentScope: currentScope,
                    allowFileBlocks: allowFileBlocks,
                    forceInlineImages: params.openAIForceInlineFallback,
                    fileBlockStyle: params.openAIFileBlockStyle,
                    rejectedFileIds: params.rejectedFileIds,
                    totalImageBudget: &totalImageBudget,
                    inlineImageBudget: &inlineImageBudget
                )
                usedFileBlocks = usedFileBlocks || built.usedFileBlock
                if let content = built.content {
                    historyContentByItem[idx] = content
                }
            }
        }

        var payloadMessages: [[String: Any]] = []
        let trimmedSystem = params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSystem = trimmedSystem.isEmpty && (Self.isDeepSeekHost(params.baseUrl) || Self.isRankAIHost(params.baseUrl))
            ? Self.defaultSystemPrompt
            : trimmedSystem
        if !effectiveSystem.isEmpty {
            payloadMessages.append(["role": "system", "content": effectiveSystem])
        }
        for (idx, item) in projected.enumerated() {
            switch item {
            case .compaction(let span, let carriedFiles):
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                payloadMessages.append(["role": "user", "content": historyContentByItem[idx] ?? pair.userText])
                payloadMessages.append(["role": "assistant", "content": pair.assistantText])

            case .round(_, let reply):
                guard let userContent = historyContentByItem[idx] else {
                    continue
                }
                payloadMessages.append(["role": "user", "content": userContent])
                let text = buildAnthropicAssistantBlocks(reply).compactMap { $0["text"] as? String }.joined(separator: "\n")
                payloadMessages.append(["role": "assistant", "content": text])
            }
        }
        if let currentContent = currentTurn.content {
            payloadMessages.append(["role": "user", "content": currentContent])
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
        if params.openAIIncludeThinking {
            body["thinking"] = ["type": params.thinkingEnabled ? "enabled" : "disabled"]
        }
        switch params.openAISearchMode {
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
        let bodySpillURL = try attachStreamingJSONBody(body, to: &request)
        defer {
            if let bodySpillURL {
                try? FileManager.default.removeItem(at: bodySpillURL)
            }
        }

        let (bytes, response) = try await openStreamBytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIClientError.decodingError
        }
        if !(200...299).contains(http.statusCode) {
            let errText = try await collectErrorText(from: bytes)
            let err = AIClientError.httpError(http.statusCode, errText)
            if let reportedCap = err.tooManyImagesLimit() {
                throw AIClientError.tooManyImages(maxImages: reportedCap, message: errText)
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

        var blockIndex = 0
        var thinkingIdx: Int?
        var textIdx: Int?
        var finishReason: String?
        var sawDone = false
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

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if jsonStr == "[DONE]" {
                sawDone = true
                break
            }
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
                throw AIClientError.streamError(msg)
            }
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
            if let fr = first["finish_reason"] as? String { finishReason = fr }
            guard let delta = first["delta"] as? [String: Any] else { continue }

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

        guard sawDone || finishReason != nil else { throw AIClientError.interruptedStream }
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
        let mappedStop = finishReason == "length" ? "max_tokens" : (finishReason == "content_filter" ? "refusal" : "end_turn")
        continuation.yield(.messageDelta(stopReason: mappedStop, title: nil))
    }

    // MARK: - Google Gemini Native Streaming Protocol

    private static func inferGeminiMimeType(mimeType: String, fileName: String) -> String {
        let trimmed = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !trimmed.isEmpty && trimmed != "application/octet-stream" {
            return trimmed
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "application/pdf"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "flac": return "audio/flac"
        case "aac": return "audio/aac"
        case "m4a": return "audio/mp4"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "mpeg", "mpg": return "video/mpeg"
        default: return "application/octet-stream"
        }
    }

    private static func isGeminiNativeBinary(mimeType: String, fileName: String) -> Bool {
        let mime = inferGeminiMimeType(mimeType: mimeType, fileName: fileName)
        return mime.hasPrefix("image/")
            || mime == "application/pdf"
            || mime.hasPrefix("audio/")
            || mime.hasPrefix("video/")
    }

    private static func buildGeminiInlinePart(for file: FileAttachment, remainingBytes: inout Int) -> [String: Any]? {
        guard let url = AttachmentStore.localURL(for: file) else { return nil }
        var consumedBytes = 0
        let part: [String: Any]? = autoreleasepool {
            guard let rawData = try? Data(contentsOf: url, options: [.mappedIfSafe]),
                  !rawData.isEmpty
            else { return nil }
            let finalData: Data
            let mime: String
            if file.isImage {
                let normalized = AttachmentStore.normalizeImageForUpload(data: rawData, fileName: file.name)
                finalData = normalized.data
                mime = inferGeminiMimeType(mimeType: normalized.mimeType, fileName: normalized.fileName)
            } else {
                finalData = rawData
                mime = inferGeminiMimeType(mimeType: file.mimeType, fileName: file.name)
            }
            guard !finalData.isEmpty, finalData.count <= remainingBytes else { return nil }
            consumedBytes = finalData.count
            return [
                "inlineData": [
                    "mimeType": mime,
                    "data": finalData.base64EncodedString(),
                ],
            ]
        }
        if part != nil {
            remainingBytes -= consumedBytes
        }
        return part
    }

    private static func buildGeminiUserParts(
        _ message: ChatMessage,
        isHistory: Bool,
        remainingImages: inout Int,
        remainingBytes: inout Int
    ) -> [[String: Any]] {
        var mediaParts: [[String: Any]] = []
        var inlineTextParts: [String] = []
        var skippedNames: [String] = []

        for file in message.files {
            if file.isImage {
                guard remainingImages > 0 else { continue }
                if let part = buildGeminiInlinePart(for: file, remainingBytes: &remainingBytes) {
                    mediaParts.append(part)
                    remainingImages -= 1
                }
                continue
            }
            if let inlineText = readInlineTextFile(for: file) {
                inlineTextParts.append(inlineText)
                continue
            }
            if isGeminiNativeBinary(mimeType: file.mimeType, fileName: file.name),
               let part = buildGeminiInlinePart(for: file, remainingBytes: &remainingBytes) {
                mediaParts.append(part)
                continue
            }
            if isHistory {
                skippedNames.append(file.name)
            }
        }

        var textParts = inlineTextParts
        if !message.content.isEmpty {
            textParts.append(message.content)
        }
        var finalText = textParts.joined(separator: "\n\n")
        if finalText.isEmpty && mediaParts.isEmpty && !skippedNames.isEmpty {
            finalText = skippedNames.map { "[附件: \($0)]" }.joined(separator: " ")
        }
        if !finalText.isEmpty {
            mediaParts.append(["text": finalText])
        }
        return mediaParts
    }

    private static func isGeminiThinkingRejected(status: Int, message: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        return message.range(
            of: #"thinkingConfig|includeThoughts|thinking_config|include_thoughts|thinking is not supported|thought summaries"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func isGeminiSearchRejected(status: Int, message: String) -> Bool {
        if status == 429 && message.range(
            of: #"exceeded your current quota|RESOURCE_EXHAUSTED"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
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
        switch finishReason {
        case "MAX_TOKENS":
            return "max_tokens"
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY":
            return "refusal"
        default:
            return "end_turn"
        }
    }

    private static func streamGemini(
        _ params: StreamParams,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = resolveGeminiStreamURL(params.baseUrl, model: params.model) else {
            throw AIClientError.invalidURL
        }

        let projected = ContextCompaction.projectContextItems(history: params.history, compactions: params.compactions)
        var remainingImages = min(maxOpenAIInlineImages, max(0, params.imageCap))
        var remainingBytes = maxGeminiInlineFileBytes

        let currentParts = buildGeminiUserParts(
            params.question,
            isHistory: false,
            remainingImages: &remainingImages,
            remainingBytes: &remainingBytes
        )

        var historyPartsByItem: [Int: [[String: Any]]] = [:]
        for idx in stride(from: projected.count - 1, through: 0, by: -1) {
            switch projected[idx] {
            case .compaction(let span, let carriedFiles):
                guard !carriedFiles.isEmpty else { continue }
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                let built = buildGeminiUserParts(
                    ChatMessage(role: .user, content: pair.userText, files: carriedFiles),
                    isHistory: true,
                    remainingImages: &remainingImages,
                    remainingBytes: &remainingBytes
                )
                if !built.isEmpty {
                    historyPartsByItem[idx] = built
                }

            case .round(let question, let reply):
                var effectiveQuestion = question
                if let recalledPrefix = reply.recalledMemory?.blockText, !recalledPrefix.isEmpty {
                    effectiveQuestion.content = effectiveQuestion.content.isEmpty
                        ? recalledPrefix
                        : "\(recalledPrefix)\n\n\(effectiveQuestion.content)"
                }
                let built = buildGeminiUserParts(
                    effectiveQuestion,
                    isHistory: true,
                    remainingImages: &remainingImages,
                    remainingBytes: &remainingBytes
                )
                if !built.isEmpty {
                    historyPartsByItem[idx] = built
                }
            }
        }

        var contents: [[String: Any]] = []
        func appendTurn(role: String, parts: [[String: Any]]) {
            guard !parts.isEmpty else { return }
            if var last = contents.last, (last["role"] as? String) == role,
               var existingParts = last["parts"] as? [[String: Any]] {
                existingParts.append(contentsOf: parts)
                last["parts"] = existingParts
                contents[contents.count - 1] = last
            } else {
                contents.append(["role": role, "parts": parts])
            }
        }

        for (idx, item) in projected.enumerated() {
            switch item {
            case .compaction(let span, let carriedFiles):
                let pair = ContextCompaction.toCompactionMessagePair(span, carriedFiles: carriedFiles)
                appendTurn(role: "user", parts: historyPartsByItem[idx] ?? [["text": pair.userText]])
                appendTurn(role: "model", parts: [["text": pair.assistantText]])
            case .round(_, let reply):
                guard let userParts = historyPartsByItem[idx] else { continue }
                appendTurn(role: "user", parts: userParts)
                let text = buildAnthropicAssistantBlocks(reply).compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !text.isEmpty {
                    appendTurn(role: "model", parts: [["text": text]])
                }
            }
        }
        appendTurn(role: "user", parts: currentParts)

        let trimmedSystem = params.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var includeThinking = params.thinkingEnabled
        var includeSearch = params.searchEnabled

        for _ in 0..<3 {
            var body: [String: Any] = ["contents": contents]
            if !trimmedSystem.isEmpty {
                body["systemInstruction"] = ["parts": [["text": trimmedSystem]]]
            }
            if includeThinking {
                body["generationConfig"] = ["thinkingConfig": ["includeThoughts": true]]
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
            let bodySpillURL = try attachStreamingJSONBody(body, to: &request)
            defer {
                if let bodySpillURL {
                    try? FileManager.default.removeItem(at: bodySpillURL)
                }
            }

            let (bytes, response) = try await openStreamBytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AIClientError.decodingError
            }
            if !(200...299).contains(http.statusCode) {
                let errText = try await collectErrorText(from: bytes)
                if includeThinking && isGeminiThinkingRejected(status: http.statusCode, message: errText) {
                    includeThinking = false
                    continue
                }
                if includeSearch && isGeminiSearchRejected(status: http.statusCode, message: errText) {
                    includeSearch = false
                    continue
                }
                throw AIClientError.httpError(http.statusCode, errText)
            }
            guard isEventStream(http) else {
                throw AIClientError.streamError("服务端没有返回流式回复。")
            }

            var blockIndex = 0
            var thinkingIdx: Int?
            var textIdx: Int?
            var finishReason: String?
            var blockReason: String?
            var sawAnyChunk = false
            var searchQueries: [String] = []
            var seenQueries = Set<String>()
            var searchResults: [WebSearchResultItem] = []
            var seenUrls = Set<String>()

            for try await rawLine in bytes.lines {
                try Task.checkCancellation()
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if jsonStr.isEmpty || jsonStr == "[DONE]" { continue }
                guard let data = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }

                if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
                    throw AIClientError.streamError(msg)
                }
                sawAnyChunk = true

                if let pf = obj["promptFeedback"] as? [String: Any], let br = pf["blockReason"] as? String {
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

            guard sawAnyChunk || finishReason != nil || blockReason != nil else {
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
            let mappedStop = mapGeminiStopReason(finishReason: finishReason, blockReason: blockReason)
            continuation.yield(.messageDelta(stopReason: mappedStop, title: nil))
            return
        }
    }

    private static func isEventStream(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true
    }

    private static func collectErrorText(from bytes: URLSession.AsyncBytes) async throws -> String {
        var collected = ""
        for try await line in bytes.lines {
            collected.append(line)
            if collected.count > 500 { break }
        }
        return extractErrorMessage(from: Data(collected.utf8))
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
