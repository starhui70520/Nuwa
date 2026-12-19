import Foundation

/// 模块职责：逐行解析 SSE（Server-Sent Events）流式响应帧（`event:` / `data:`），在提交回复前深度拦截流中夹带或 `[DONE]` 结束符之后追加的网关错误、异常终止状态码与损坏 JSON 帧。
/// 调用链与依赖：上游由 `AIClient` 流式读取循环逐行调用；依赖 `AIClient.StreamParams`、`AIClientError` 与 `ChatMessage`。
/// 核心约束：
/// 1. `[DONE]` 后置校验：看到 `data: [DONE]` 后置 `sawDone = true` 停止向业务层产出内容帧，但仍须继续校验同一 HTTP 响应剩余行中的错误事件或错误 JSON，防止网关在结束标记后才下发计费/截断异常却被误判为正常完成。
/// 2. 状态修正：`ChatMessage.markStreamFailed` 在标记流失败时清除此前提前收到的非 `"refusal"` `stopReason`，避免半截失败消息被当作完整回复。

/// SSE 流式响应帧读取与嵌入式错误校验器。
struct StreamFrameReader {
    private(set) var sawDone = false
    private(set) var pendingErrorEvent = false
    private var pendingErrorDataLines: [String] = []

    /// 解析单行 SSE 帧并递归检查顶层及 `message`/`delta`/`response`/`choices`/`candidates` 子节点中的错误字段；
    /// 遇到 `event: error`（或失败事件名）时先置 `pendingErrorEvent = true` 并累积后续 `data:` 行，直至空行帧边界（或流结束 `finish`）再提取结构化错误分类抛出。
    mutating func read(_ rawLine: String, for params: AIClient.StreamParams) throws -> [String: Any]? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty {
            if pendingErrorEvent {
                try flushPendingError(for: params)
            }
            return nil
        }
        if line.hasPrefix("event:") {
            if pendingErrorEvent {
                try flushPendingError(for: params)
            }
            let event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            if Self.failed(event) {
                pendingErrorEvent = true
                pendingErrorDataLines.removeAll()
            }
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if pendingErrorEvent {
            if !pendingErrorDataLines.isEmpty {
                let existing = pendingErrorDataLines.joined(separator: "\n")
                if (try? JSONSerialization.jsonObject(with: Data(existing.utf8))) is [String: Any] {
                    try flushPendingError(for: params)
                }
            }
            if payload == "[DONE]" {
                sawDone = true
                try flushPendingError(for: params)
            }
            if !payload.isEmpty {
                pendingErrorDataLines.append(payload)
            }
            return nil
        }
        guard !payload.isEmpty else { return nil }
        if payload == "[DONE]" {
            sawDone = true
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            try params.rejectMalformedFrame()
        }
        try Self.check(obj, for: params)
        for field in ["message", "delta", "response"] {
            if let value = obj[field] as? [String: Any] { try Self.check(value, for: params) }
        }
        for field in ["choices", "candidates"] {
            guard let first = (obj[field] as? [[String: Any]])?.first else { continue }
            try Self.check(first, for: params)
            if let delta = first["delta"] as? [String: Any] { try Self.check(delta, for: params) }
        }
        return sawDone ? nil : obj
    }

    /// 在字节流到达 EOF 时结算尚未遇到尾部空行的挂起 `event: error` 帧。
    mutating func finish(for params: AIClient.StreamParams) throws {
        if pendingErrorEvent {
            try flushPendingError(for: params)
        }
    }

    private mutating func flushPendingError(for params: AIClient.StreamParams) throws -> Never {
        let joined = pendingErrorDataLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        pendingErrorEvent = false
        pendingErrorDataLines.removeAll()
        guard !joined.isEmpty,
              let obj = (try? JSONSerialization.jsonObject(with: Data(joined.utf8))) as? [String: Any]
        else {
            try params.rejectMalformedFrame()
        }
        try Self.throwClassifiedError(from: obj, for: params)
    }

    private static func throwClassifiedError(from obj: [String: Any], for params: AIClient.StreamParams) throws -> Never {
        let errDict = obj["error"] as? [String: Any]
        let rawDetail = (errDict?["message"] as? String)
            ?? (obj["error"] as? String)
            ?? (obj["message"] as? String)
            ?? (obj["detail"] as? String)
        let detail = rawDetail?
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errType = ((errDict?["type"] as? String) ?? (errDict?["code"] as? String) ?? (obj["type"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let statusCode: Int? = [errDict?["status"], errDict?["code"], obj["status"], obj["code"]]
            .lazy
            .compactMap { raw -> Int? in
                if let num = raw as? Int { return num }
                if let str = raw as? String { return Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) }
                return nil
            }
            .first

        if (params.requiresSummaryFinish || params.requiresStudioFinish) && detail.isEmpty {
            try params.rejectMalformedFrame()
        }
        if statusCode == 401 || errType == "authentication_error" {
            let msg = detail.isEmpty
                ? "API Key 无效或已过期，请检查后重试（HTTP 401）"
                : ((detail.contains("401") || detail.contains("API Key")) ? detail : "API Key 无效或鉴权失败（401）：\(detail)")
            throw AIClientError.streamError(msg)
        }
        if statusCode == 402 || errType == "insufficient_quota" || errType == "insufficient_balance" || errType == "billing_error" {
            let msg = detail.isEmpty
                ? "账户余额不足，请充值后重试（HTTP 402）"
                : ((detail.contains("402") || detail.contains("余额不足")) ? detail : "账户余额不足（402）：\(detail)")
            throw AIClientError.streamError(msg)
        }
        if statusCode == 429 || errType == "rate_limit_error" {
            let msg = detail.isEmpty
                ? "请求过于频繁（HTTP 429），请稍后再试"
                : (detail.contains("429") ? detail : "请求过于频繁（HTTP 429）：\(detail)")
            throw AIClientError.streamError(msg)
        }
        if errType == "overloaded_error" || statusCode == 529 {
            let msg = detail.isEmpty
                ? "服务器繁忙（HTTP 529），请稍后再试"
                : "服务器繁忙（HTTP 529）：\(detail)"
            throw AIClientError.streamError(msg)
        }
        if let code = statusCode, (500...599).contains(code) {
            let msg = detail.isEmpty
                ? "服务器繁忙（HTTP \(code)），请稍后再试"
                : "服务器繁忙（HTTP \(code)）：\(detail)"
            throw AIClientError.streamError(msg)
        }
        if !detail.isEmpty {
            throw AIClientError.streamError(detail)
        }
        try params.rejectMalformedFrame()
    }

    private static func check(_ obj: [String: Any], for params: AIClient.StreamParams) throws {
        if let error = obj["error"], !(error is NSNull) {
            if let detail = (error as? [String: Any])?["message"] as? String, !detail.isEmpty {
                throw AIClientError.streamError(detail)
            }
            if let detail = (error as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !detail.isEmpty,
               !params.requiresSummaryFinish,
               !params.requiresStudioFinish {
                throw AIClientError.streamError(detail)
            }
            try params.rejectMalformedFrame()
        }
        for key in ["event", "type", "status", "finish_reason", "stop_reason", "finishReason"] {
            if let name = obj[key] as? String, failed(name) { try params.rejectMalformedFrame() }
        }
        for key in ["status", "code"] {
            let number = (obj[key] as? Int) ?? (obj[key] as? String).flatMap(Int.init)
            if let number, (400...599).contains(number) { try params.rejectMalformedFrame() }
        }
    }

    private static func failed(_ value: String) -> Bool {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "error", "failed", "failure", "aborted", "cancelled", "canceled", "timeout", "interrupted",
             "server_error", "api_error", "response.error", "response.failed", "response.incomplete",
             "malformed_function_call", "unexpected_tool_call", "too_many_tool_calls", "image_other":
            return true
        default: return false
        }
    }
}

extension ChatMessage {
    /// 将当前消息标记为流式失败状态并记录错误详情，同时撤销非拒绝类的提前结束原因标记。
    mutating func markStreamFailed(_ detail: String) {
        status = .error
        errorMessage = detail
        // A stop reason received before a later failure is not a completion.
        if stopReason != "refusal" { stopReason = nil }
    }
}
