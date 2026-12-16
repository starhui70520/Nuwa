import Foundation

/// Compose transient request text without changing stored messages, their
/// branch IDs, or the number of user/assistant rounds used by compaction.
enum TurnContext {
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

    static func current(_ params: AIClient.StreamParams, hasRounds: Bool, includeReminder: Bool) -> ChatMessage {
        question(params.question, opening: hasRounds ? nil : opening(in: params.history),
                 reminder: includeReminder ? params.latestReminder : nil)
    }

    static func unsupportedStreamUsage(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let text = body.lowercased()
        guard text.contains("stream_options") || text.contains("include_usage") else { return false }
        return ["unsupported", "not supported", "unrecognized", "unknown", "unexpected", "not permitted",
                "extra_forbidden", "不支持", "未知参数"].contains(where: text.contains)
    }
}
