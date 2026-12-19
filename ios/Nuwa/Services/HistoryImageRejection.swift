/// 模块职责：解析上游 Anthropic / DeepSeek / OpenAI / Gemini 接口针对 `messages[i].content[j]` 或 `contents[i].parts[j]` 返回的 400/422 图像格式或尺寸拒收报错，精确定位是当轮新发图片（直接报错退回草稿）还是历史轮次中的唯一旧图片（转化为可在本轮请求内自动剥离重试的 `AIClientError.unsupportedImage`）。
/// 调用链与依赖：由 `AIClient` 在三大协议流式请求收到 HTTP 400/422 错误后调用 `resolve(_:sent:...)`，由 `StreamRecovery` / 重试逻辑调用 `eligible(_:in:current:excluded:)` 确认单次自动降级候选。
/// 核心约束与不变量：服务端报错中的下标寻址的是包含系统提醒、压缩摘要投影及图片配额裁剪后的最终发送载荷 `sent`；必须当且仅当错误文本明确给出唯一一处消息块坐标、该坐标确为已登记的图片块且拒绝标识在整份载荷中仅出现一次时，才允许将其归因为单张历史坏图排除，绝不允许凭模糊文案或多重坐标盲目丢弃其他有效图片。

import Foundation

/// 历史消息内坏图/超限图片的精确报错坐标定位与单次请求级自动剔除判定器。
enum HistoryImageRejection {
    /// 单张已编入线上报文的图片块坐标元数据（不保留原始图片字节或 Base64 字符串）。
    struct WireImageSlot: Equatable, Sendable {
        let rejectionKey: String
        let fileName: String
        let isCurrentTurn: Bool
    }

    private static let imageErrorPattern = #"unsupported image|invalid image|image is too large|image too large|too large to process|unable to process input image"#

    /// 清理早期版本遗留在 `UserDefaults` 中的全局历史坏图缓存键（现改为每次逻辑发送独立持有内存排除集）。
    static func discardLegacyCache(in defaults: UserDefaults) {
        defaults.removeObject(forKey: "nuwa_rejected_history_images")
    }

    /// 解析错误文本中的唯一 `(messageIndex, blockIndex)` 坐标；若不存在坐标或出现多处坐标则返回 `nil`。
    private static func parseUniqueLocation(in message: String, allowGeminiContents: Bool) -> (mi: Int, bi: Int)? {
        let pattern = allowGeminiContents
            ? #"\b(?:messages(?:\.([0-9]+)|\[([0-9]+)\])\.content(?:\.([0-9]+)|\[([0-9]+)\])|contents(?:\.([0-9]+)|\[([0-9]+)\])\.parts(?:\.([0-9]+)|\[([0-9]+)\]))(?=[:.\s,]|$)"#
            : #"\bmessages(?:\.([0-9]+)|\[([0-9]+)\])\.content(?:\.([0-9]+)|\[([0-9]+)\])(?=[:.\s,]|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let locations = regex.matches(in: message, range: NSRange(message.startIndex..., in: message))
        guard locations.count == 1, let match = locations.first else { return nil }
        func groupInt(_ groups: [Int]) -> Int? {
            for group in groups where group < match.numberOfRanges {
                if let range = Range(match.range(at: group), in: message) {
                    return Int(message[range])
                }
            }
            return nil
        }
        let miGroups = allowGeminiContents ? [1, 2, 5, 6] : [1, 2]
        let biGroups = allowGeminiContents ? [3, 4, 7, 8] : [3, 4]
        guard let mi = groupInt(miGroups), let bi = groupInt(biGroups) else { return nil }
        return (mi, bi)
    }

    /// 将 HTTP 400/422 图像报错与实际发出的 Anthropic `file` 型消息数组 `sent` 对照，区分当轮图片投递失败与唯一历史图片失效。
    static func resolve(
        _ error: AIClientError, sent: [[String: Any]],
        current: [FileAttachment], excluded: Set<String>
    ) -> Error? {
        guard case .httpError(let status, let message) = error, status == 400 || status == 422,
              message.range(of: imageErrorPattern, options: [.caseInsensitive, .regularExpression]) != nil
        else { return nil }

        // A description alone, several locations or a text/document block
        // cannot authorize dropping any image or refreshing another file.
        guard let (mi, bi) = parseUniqueLocation(in: message, allowGeminiContents: false),
              sent.indices.contains(mi),
              sent[mi]["role"] as? String == "user",
              let blocks = sent[mi]["content"] as? [[String: Any]], blocks.indices.contains(bi),
              blocks[bi]["type"] as? String == "image",
              let source = blocks[bi]["source"] as? [String: Any], source["type"] as? String == "file",
              let id = source["file_id"] as? String, !id.isEmpty,
              let currentIndex = sent.lastIndex(where: { $0["role"] as? String == "user" }) else { return error }
        if mi == currentIndex {
            guard current.indices.contains(bi), current[bi].isImage, current[bi].serverId == id else { return error }
            return AttachmentDeliveryError(fileName: current[bi].name, reason: "当前渠道无法读取图片，请重新选择")
        }
        guard !excluded.contains(id), !current.contains(where: { $0.serverId == id }) else { return error }
        let occurrences = sent.reduce(into: 0) { count, turn in
            guard turn["role"] as? String == "user", let parts = turn["content"] as? [[String: Any]] else { return }
            for part in parts where (part["source"] as? [String: Any])?["file_id"] as? String == id { count += 1 }
        }
        guard occurrences == 1 else { return error }
        return AIClientError.unsupportedImage(historyFileIds: [id], message: message)
    }

    /// 基于构建报文阶段精确记录的线上图片坐标映射表 `wireImages`（支持 Anthropic / OpenAI `file` 与 `image_url` / Gemini `inlineData`）解析单张坏图拒绝信号。
    static func resolve(
        _ error: AIClientError,
        sent: [[String: Any]],
        wireImages: [Int: [Int: WireImageSlot]],
        current: [FileAttachment],
        excluded: Set<String>,
        partsKey: String = "content"
    ) -> Error? {
        guard case .httpError(let status, let message) = error, status == 400 || status == 422,
              message.range(of: imageErrorPattern, options: [.caseInsensitive, .regularExpression]) != nil
        else { return nil }

        guard let (mi, bi) = parseUniqueLocation(in: message, allowGeminiContents: partsKey == "parts"),
              sent.indices.contains(mi),
              sent[mi]["role"] as? String == "user",
              let blocks = sent[mi][partsKey] as? [[String: Any]], blocks.indices.contains(bi),
              let slot = wireImages[mi]?[bi], !slot.rejectionKey.isEmpty,
              isWireImageBlock(blocks[bi])
        else { return error }

        if slot.isCurrentTurn {
            return AttachmentDeliveryError(fileName: slot.fileName, reason: "当前渠道无法读取图片，请重新选择")
        }
        let currentKeys = Set(current.compactMap(\.serverId)).union(current.map(\.id))
        guard !excluded.contains(slot.rejectionKey), !currentKeys.contains(slot.rejectionKey) else {
            return error
        }
        let occurrences = wireImages.values.reduce(into: 0) { count, turnSlots in
            for item in turnSlots.values where item.rejectionKey == slot.rejectionKey {
                count += 1
            }
        }
        guard occurrences == 1 else { return error }
        return AIClientError.unsupportedImage(historyFileIds: [slot.rejectionKey], message: message)
    }

    private static func isWireImageBlock(_ block: [String: Any]) -> Bool {
        if let kind = block["type"] as? String {
            return kind == "image" || kind == "image_url" || kind == "file"
        }
        if let inlineData = block["inlineData"] as? [String: Any],
           let mime = inlineData["mimeType"] as? String {
            return mime.lowercased().hasPrefix("image/")
        }
        return false
    }

    /// 校验待剔除候选标识（`serverId` 或内联附件本地 `id`）不属于当轮附件、尚未被排除过且在输入 `history` 的用户消息中唯一对应一张图片附件。
    static func eligible(
        _ candidates: [String], in history: [ChatMessage], current: [FileAttachment], excluded: Set<String>
    ) -> String? {
        let currentKeys = Set(current.compactMap(\.serverId)).union(current.map(\.id))
        let remaining = Set(candidates).subtracting(currentKeys).subtracting(excluded)
        guard remaining.count == 1, let id = remaining.first, !id.isEmpty else { return nil }
        var found = false
        for turn in history where turn.role == .user {
            for file in turn.files where file.serverId == id || file.id == id {
                guard !found, file.isImage else { return nil }
                found = true
            }
        }
        return found ? id : nil
    }
}
