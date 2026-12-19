import Foundation

/// 模块职责：集中解析大模型服务商（OpenAI / Anthropic / Gemini / DeepSeek）的不可变目标地址、模型名联动映射、鉴权头注入、API Key 连通性校验请求及云端语音识别路由。
/// 调用链与依赖：上游由 `AIClient`、`SettingsStore`、`SettingsView`、`OnboardingView` 及 `SpeechService` 调用；依赖 `ApiProtocol`、`SpeechEngineOption` 与 `AIClient` 端点解析辅助函数。
/// 核心约束：
/// 1. 必须在发送任何凭据校验或附件上传前先固化单一目标端点，且官方域名判定强制要求 `https`、无 URL 内嵌用户名/密码及默认/443 端口，防止凭据被重放或劫持到伪造源。
/// 2. DeepSeek 官方 OpenAI 协议下，`deepseek-chat` 与 `deepseek-reasoner` 根据 `thinking` 开关自动双向切换。
/// 3. 云端语音路由（`SpeechRoute`）仅在使用自定义 API Key、非 Gemini 且非官方 Anthropic 端点时启用（`auto` 模式仅限官方 DeepSeek 端点）。
/// Anthropic 协议三态网关路由分类：官方直连、DeepSeek/RankAI 私有扩展网关、第三方标准 Anthropic 兼容代理。
enum AnthropicRoutingMode: String, Equatable, Sendable {
    case officialAnthropic
    case deepSeekAnthropicExt
    case standardAnthropicProxy
}

enum ProviderRouting {
    /// 解析有效的基础 URL；为空时按协议回退至 Gemini 官方地址或 DeepSeek 默认源站。
    static func baseURL(_ raw: String, api: ApiProtocol) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { return value }
        return api == .gemini ? AIClient.defaultGeminiBaseUrl : AIClient.deepSeekOrigin
    }

    /// 严格校验 URL 是否指向指定官方 HTTPS 主机（先行裁剪首尾空白，要求无自定义非 443 端口且无 URL 内嵌账号密码）。
    static func isOfficial(_ value: String, host: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.host?.lowercased() == host else { return false }
        return true
    }

    /// 判断端点是否为 Anthropic 官方 `api.anthropic.com`。
    static func isAnthropic(_ value: String) -> Bool {
        isOfficial(value, host: "api.anthropic.com")
    }

    /// 判断端点是否为 DeepSeek 官方 `api.deepseek.com`。
    static func isDeepSeek(_ value: String) -> Bool {
        isOfficial(value, host: "api.deepseek.com")
    }

    /// 判断原始 URL 路径是否显式声明了 DeepSeek 风格的 `/anthropic` 或 `/anthropic/v1` 兼容后缀。
    static func hasExplicitAnthropicPrefixPath(_ rawBaseURL: String) -> Bool {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let path = (URL(string: trimmed)?.path ?? trimmed)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else { return false }
        return path.range(
            of: #"(?:^|/)anthropic(?:/v1(?:/(?:messages|files|models))?)?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    /// 解析 Anthropic 协议请求的三态路由模式（官方直连、DeepSeek/RankAI 私有扩展或标准第三方 Anthropic 兼容代理）。
    static func anthropicMode(
        baseURL rawBaseURL: String,
        useAccount: Bool = false,
        authMode: AuthMode? = nil
    ) -> AnthropicRoutingMode {
        if useAccount || authMode == .deepseekAccount || authMode == .rankaiFree {
            return .deepSeekAnthropicExt
        }
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return .deepSeekAnthropicExt
        }
        if isAnthropic(trimmed) {
            return .officialAnthropic
        }
        if AIClient.isDeepSeekHost(trimmed)
            || AIClient.isRankChordHost(trimmed)
            || hasExplicitAnthropicPrefixPath(trimmed) {
            return .deepSeekAnthropicExt
        }
        return .standardAnthropicProxy
    }

    /// 解析实际请求模型名：处理 DeepSeek 官方端点下深度思考与普通模型的自动切换，以及空模型名的协议级默认值。
    static func model(_ name: String, api: ApiProtocol, baseURL: String, thinking: Bool) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if api == .openai, isDeepSeek(baseURL) {
            if thinking && (trimmed.isEmpty || trimmed == "deepseek-chat") { return "deepseek-reasoner" }
            if !thinking && trimmed == "deepseek-reasoner" { return "deepseek-chat" }
        }
        if !trimmed.isEmpty { return trimmed }
        switch api {
        case .anthropic:
            return anthropicMode(baseURL: baseURL, useAccount: false) == .deepSeekAnthropicExt
                ? "deepseek-flash"
                : "claude-sonnet-4-20250514"
        case .gemini: return AIClient.defaultGeminiModel
        case .openai: return "deepseek-chat"
        }
    }

    /// 为 Anthropic 协议请求注入鉴权头（账号模式使用 `x-dsh-auth-token`，标准 API Key 模式使用 `x-api-key` + `anthropic-version`，文件请求附加 Beta 头）。
    static func authenticateAnthropic(_ request: inout URLRequest, secret: String, account: Bool, files: Bool) {
        if account {
            request.setValue(secret, forHTTPHeaderField: "x-dsh-auth-token")
        } else {
            request.setValue(secret, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        if files {
            request.setValue(AIClient.filesBetaHeader, forHTTPHeaderField: "anthropic-beta")
        }
    }

    /// 校验 API Key 纯可见 ASCII 字符合法性并构建对应协议的 `/models` 连通性验证 GET 请求（超时 15 秒）。
    static func verificationRequest(key: String, api: ApiProtocol, baseURL: String) throws -> URLRequest {
        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw AIClientError.missingConfiguration }
        guard cleanKey.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
            throw AIClientError.streamError("API Key 包含无效字符或空格，请仅粘贴纯英文与数字密钥。")
        }
        let base = self.baseURL(baseURL, api: api)
        let anthropicRouting: AnthropicRoutingMode? = api == .anthropic
            ? anthropicMode(baseURL: base, useAccount: false)
            : nil
        let usesStandardAnthropicHeaders = anthropicRouting == .officialAnthropic
            || anthropicRouting == .standardAnthropicProxy
        let url: URL?
        switch api {
        case .gemini: url = AIClient.resolveGeminiModelsURL(base)
        case .openai: url = AIClient.resolveOpenAIEndpoint(base, endpoint: "models")
        case .anthropic:
            url = usesStandardAnthropicHeaders
                ? AIClient.resolveAnthropicEndpoint(base, useAccount: false, path: "models")
                : URL(string: "\(AIClient.normalizeOrigin(base))/models")
        }
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host != nil, url.user == nil, url.password == nil else { throw AIClientError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        if api == .gemini {
            request.setValue(cleanKey, forHTTPHeaderField: "x-goog-api-key")
        } else if usesStandardAnthropicHeaders {
            authenticateAnthropic(&request, secret: cleanKey, account: false, files: false)
        } else {
            request.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// 根据服务商协议与附件类型决定文件上传表单的 `purpose` 字段（OpenAI 默认 `"user_data"`，图片或官方 Anthropic 省略该字段）。
    static func filePurpose(_ purpose: String?, openAI: Bool, officialAnthropic: Bool, isImage: Bool) -> String? {
        if openAI { return purpose ?? "user_data" }
        if isImage || officialAnthropic { return nil }
        return purpose
    }
}

/// 云端语音转写（Whisper 兼容端点）的已验证路由快照；不满足协议或端点约束时构造返回 `nil` 以回退本地 Apple Speech。
struct SpeechRoute: Equatable, Sendable {
    let baseURL: String
    let secret: String

    /// 根据语音引擎偏好与当前 API Key 通道配置解析可用的云端语音转写路由。
    init?(engine: SpeechEngineOption, usesAPIKey: Bool, api: ApiProtocol, baseURL: String, secret: String) {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard usesAPIKey, api != .gemini, !key.isEmpty, !base.isEmpty,
              !ProviderRouting.isAnthropic(base), let url = URL(string: base),
              url.host != nil, url.user == nil, url.password == nil,
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              engine == .cloud || (engine == .auto && ProviderRouting.isDeepSeek(base))
        else { return nil }
        self.baseURL = base
        self.secret = key
    }
}
