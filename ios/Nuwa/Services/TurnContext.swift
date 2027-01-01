import Foundation

/// 模块职责：在不修改持久化消息内容、消息树分支 ID 及上下文压缩轮次计数的条件下，按需为单次模型请求合成瞬态的用户侧上下文前缀（首轮角色开场白衔接 + 当前时间/地点/语言环境提示）并识别网关对 `stream_options.include_usage` 的参数拒绝。
/// 调用链与依赖：上游由 `AIClient` 在构造各协议请求载荷与解析 HTTP 400/422 错误响应时调用；依赖 `ChatMessage`、`AIClient.StreamParams` 与 `LocationCatalog`。
/// 核心约束：
/// 1. 零落盘污染：开场白与 `latestReminder` 仅拼接在发送给服务商的瞬态 `ChatMessage` 副本上，且保持在 `user` 角色权限内，绝不跨渠道重放历史地理位置。
/// 2. 严格首轮开场白提取：仅当历史首条消息为无父节点、已完成、非拒绝且不含模板块的纯文本助手消息，且当前尚未产生正式问答轮次（`hasRounds == false`）时才注入角色开场白。
enum TurnContext {
    /// 从历史消息序列头部提取有效的角色独立开场白文本；不满足首条已完成纯文本助手消息条件时返回 `nil`。
    static func opening(in history: [ChatMessage]) -> String? {
        guard let first = history.first, first.role == .assistant, first.parentId == nil,
              first.status == .done, first.stopReason != "refusal",
              first.blocks.allSatisfy({ block in
                  if case .text(_, _, _, let template) = block { return !template }
                  return false
              }) else { return nil }
        let text = first.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// 基于原始用户提问合成附带可选角色开场白与归一化环境提示串的瞬态请求消息副本。
    static func question(_ original: ChatMessage, opening: String?, reminder: String? = nil) -> ChatMessage {
        var question = original
        var parts = [String]()
        if let opening {
            parts.append("【角色先前的开场白】\n\(opening)\n【用户消息】")
        }
        if let value = reminder?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            // A reminder can include the user's current city. Keep it at user
            // privilege and do not replay historical locations on a new route.
            parts.append("【本轮时间、地点与语言】\(LocationCatalog.normalizeLatestReminder(value))")
        }
        if !parts.isEmpty {
            if !question.content.isEmpty { parts.append(question.content) }
            question.content = parts.joined(separator: "\n")
        }
        return question
    }

    /// 根据流式请求参数、是否已有问答轮次及是否允许携带环境提示生成本轮最终发送的瞬态用户消息。
    static func current(_ params: AIClient.StreamParams, hasRounds: Bool, includeReminder: Bool,
                        documentUnavailable: Bool = false, hasLongTermRules: Bool = false,
                        fixedMemory: FixedMemory.Projection? = nil) -> ChatMessage {
        var current = question(params.question, opening: hasRounds ? nil : opening(in: params.history),
                               reminder: includeReminder ? params.latestReminder : nil)
        if documentUnavailable {
            let notice = "【历史文档未提供】本次未能唯一定位或读取用户指定的原件。请告知用户并请其确认轮次、文件名或重新上传，勿依据其他同名资料猜测。"
            current.content = notice + "\n\n" + current.content
        }
        if hasLongTermRules {
            let reminder = "【历史规则提醒】请核对本次可见材料中用户明确要求长期遵守的规则，仅沿用仍适用的部分，以用户后续修改及本轮要求为准。"
            current.content = reminder + "\n\n" + current.content
        }
        let query = params.originalDocumentQuery ?? params.question.content
        let pins = fixedMemory ?? FixedMemory.projection(params.fixedMemories, history: params.history,
            query: query, allowFocus: !documentUnavailable && params.question.files.isEmpty)
        if let memory = pins.prompt {
            // Insert *after* transient recall and role knowledge, next to the actual
            // instruction. Never mutate the transcript, system prompt or lookup query.
            if !query.isEmpty, current.content.hasSuffix(query) {
                let prefix = current.content.dropLast(query.count)
                current.content = String(prefix) + memory + "\n" + query
            } else {
                current.content = memory + "\n" + current.content
            }
        }
        if let reference = params.searchReference {
            current.content += "\n\n" + reference.prompt
        }
        return current
    }

    /// 检测 HTTP 400/422 错误响应体是否表明兼容网关不支持 OpenAI `stream_options` / `include_usage` 扩展字段。
    static func unsupportedStreamUsage(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let text = body.lowercased()
        guard text.contains("stream_options") || text.contains("include_usage") else { return false }
        return ["unsupported", "not supported", "unrecognized", "unknown", "unexpected", "not permitted",
                "extra_forbidden", "不支持", "未知参数"].contains(where: text.contains)
    }
}
