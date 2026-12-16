import Foundation

/// Resolve a single, immutable destination before any credential check or upload.
enum ProviderRouting {
    static func baseURL(_ raw: String, api: ApiProtocol) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { return value }
        return api == .gemini ? AIClient.defaultGeminiBaseUrl : AIClient.deepSeekOrigin
    }

    static func isOfficial(_ value: String, host: String) -> Bool {
        guard let url = URL(string: value), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.host?.lowercased() == host else { return false }
        return true
    }

    static func isAnthropic(_ value: String) -> Bool {
        isOfficial(value, host: "api.anthropic.com")
    }

    static func isDeepSeek(_ value: String) -> Bool {
        isOfficial(value, host: "api.deepseek.com")
    }

    static func model(_ name: String, api: ApiProtocol, baseURL: String, thinking: Bool) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if api == .openai, isDeepSeek(baseURL) {
            if thinking && (trimmed.isEmpty || trimmed == "deepseek-chat") { return "deepseek-reasoner" }
            if !thinking && trimmed == "deepseek-reasoner" { return "deepseek-chat" }
        }
        if !trimmed.isEmpty { return trimmed }
        switch api {
        case .anthropic: return "deepseek-flash"
        case .gemini: return AIClient.defaultGeminiModel
        case .openai: return "deepseek-chat"
        }
    }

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

    static func verificationRequest(key: String, api: ApiProtocol, baseURL: String) throws -> URLRequest {
        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw AIClientError.missingConfiguration }
        guard cleanKey.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
            throw AIClientError.streamError("API Key 包含无效字符或空格，请仅粘贴纯英文与数字密钥。")
        }
        let base = self.baseURL(baseURL, api: api)
        let official = api == .anthropic && isAnthropic(base)
        let url: URL?
        switch api {
        case .gemini: url = AIClient.resolveGeminiModelsURL(base)
        case .openai: url = AIClient.resolveOpenAIEndpoint(base, endpoint: "models")
        case .anthropic:
            url = official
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
        } else if official {
            authenticateAnthropic(&request, secret: cleanKey, account: false, files: false)
        } else {
            request.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func filePurpose(_ purpose: String?, openAI: Bool, officialAnthropic: Bool, isImage: Bool) -> String? {
        if openAI { return purpose ?? "user_data" }
        if isImage || officialAnthropic { return nil }
        return purpose
    }
}

struct SpeechRoute: Equatable, Sendable {
    let baseURL: String
    let secret: String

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
