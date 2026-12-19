import Foundation

/// 模块职责：与 Web 端 `importShareLink.ts` 1:1 对齐，支持解析并导入 DeepSeek 对话公开分享链接（含短 ID、302 重定向链接、HTML 内嵌分享 ID）以及官方数据导出临时 ZIP 下载链接。
/// 调用链与依赖：上游由设置页/侧边栏“通过链接导入”入口调用；下游依赖 `URLSession`、`DeepSeekZipImporter`、`LockedState`、`ChatSession`、`ChatMessage` 与 `ReplyBlock`。
/// 核心约束：
/// 1. 临时文件生命周期：远程下载的归档先移入唯一命名的临时 `.zip`，仅在确认 ZIP 魔数签名并返回 `.archiveFile` 时保留（由调用方后续接管清理），其余分支与异常路径均在 `defer` 中自动清理磁盘文件。
/// 2. 线程安全日期解析：共享 `ISO8601DateFormatter` 通过 `LockedState` 互斥访问，同时兼容秒级与毫秒级数值时间戳。
/// 3. 消息拓扑重建：分享消息按数值 `message_id` 升序重建 `UUID` 映射，父节点缺失时按角色交替启发式回连并补齐 `selectedChildId` 链。

/// 链接导入流程的结构化本地化错误枚举。
enum ShareLinkImportError: LocalizedError {
    case invalidLink
    case expiredLink
    case networkError(String)
    case emptyConversation
    case unsupportedContent

    var errorDescription: String? {
        switch self {
        case .invalidLink:
            return "未识别到有效链接（支持 DeepSeek 分享链接或官方数据导出 ZIP 下载链接）。"
        case .expiredLink:
            return "导出链接已失效或无权访问（DeepSeek 导出链接有时效限制，请重新导出后再试）。"
        case .networkError(let msg):
            return msg
        case .emptyConversation:
            return "该分享链接中没有可导入的对话消息。"
        case .unsupportedContent:
            return "该链接返回的内容不是有效的 DeepSeek 导出压缩包（ZIP）或分享对话。"
        }
    }
}

/// 链接导入成功后的载荷类型：单条分享对话或待走完整归档导入流程的本地临时 ZIP 文件。
enum LinkImportPayload {
    case share(ChatSession)
    case archiveFile(URL, fileName: String)
}

/// DeepSeek 分享链接与数据导出下载链接解析与导入服务。
enum ShareLinkImporter {
    private static let dates = LockedState {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (fractional: fractional, standard: ISO8601DateFormatter())
    }

    /// 从用户输入文本或 URL 中提取 DeepSeek 分享 ID（支持 `deepseek.com/a/chat/s/<id>`、`deepseek.com/share/<id>` 或 8~64 位裸 ID）。
    static func extractShareId(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let regex = try? NSRegularExpression(
            pattern: "(?:https?://)?(?:[a-z0-9-]+\\.)*deepseek\\.com/(?:a/chat/s|share)/([A-Za-z0-9_-]{4,64})",
            options: .caseInsensitive
        ) {
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if let match = regex.firstMatch(in: trimmed, range: range),
               match.numberOfRanges > 1,
               let idRange = Range(match.range(at: 1), in: trimmed) {
                return String(trimmed[idRange])
            }
        }
        if trimmed.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression) != nil {
            return trimmed
        }
        return nil
    }

    /// 从混排分享口令文本中提取首个 `http`/`https` URL 并剥离末尾中英文标点。
    static func extractHttpUrl(from input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let regex = try? NSRegularExpression(pattern: "https?://[^\\s<>\"'`）)】》]+", options: .caseInsensitive)
        else { return nil }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, range: range),
              let urlRange = Range(match.range, in: trimmed)
        else { return nil }
        var raw = String(trimmed[urlRange])
        while let last = raw.last, ".,;:!?。，；：！？".contains(last) {
            raw.removeLast()
        }
        return URL(string: raw)
    }

    /// 识别输入链接类型并执行导入：直连分享 ID 直接拉取对话 JSON；普通 HTTP 链接下载后自动甄别重定向分享页、ZIP 导出包或小体积网页内嵌分享 ID。
    static func importFromLink(
        input: String,
        onStage: (@MainActor @Sendable (String) -> Void)? = nil
    ) async throws -> LinkImportPayload {
        if let directShareId = extractShareId(from: input) {
            await onStage?("正在拉取分享对话…")
            let session = try await fetchSharedSession(shareId: directShareId)
            return .share(session)
        }

        guard let remoteURL = extractHttpUrl(from: input) else {
            throw ShareLinkImportError.invalidLink
        }

        await onStage?("正在下载链接内容…")
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 60
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )

        let (downloadedURL, response) = try await URLSession.shared.download(for: request)
        var keepTempArchive = false
        let stagedArchiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa_link_import_\(UUID().uuidString).zip")
        defer {
            try? FileManager.default.removeItem(at: downloadedURL)
            if !keepTempArchive {
                try? FileManager.default.removeItem(at: stagedArchiveURL)
            }
        }

        let finalUrl = response.url?.absoluteString ?? remoteURL.absoluteString
        if let redirectedShareId = extractShareId(from: finalUrl) {
            await onStage?("正在拉取分享对话…")
            let session = try await fetchSharedSession(shareId: redirectedShareId)
            return .share(session)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 || status == 404 || status == 410 {
            throw ShareLinkImportError.expiredLink
        }
        guard (200...299).contains(status) else {
            throw ShareLinkImportError.networkError("链接下载失败（HTTP \(status > 0 ? "\(status)" : "网络错误")）")
        }

        try? FileManager.default.removeItem(at: stagedArchiveURL)
        try FileManager.default.moveItem(at: downloadedURL, to: stagedArchiveURL)

        let headerBytes: Data = {
            guard let handle = try? FileHandle(forReadingFrom: stagedArchiveURL) else { return Data() }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: 8)) ?? Data()
        }()
        let isZip = DeepSeekZipImporter.isZipData(headerBytes) || (
            headerBytes.count >= 4
                && headerBytes[0] == 0x50
                && headerBytes[1] == 0x4B
                && (headerBytes[2] == 0x03 || headerBytes[2] == 0x05)
        )
        if isZip {
            await onStage?("正在导入对话记录…")
            let name = response.suggestedFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
            keepTempArchive = true
            return .archiveFile(stagedArchiveURL, fileName: (name?.isEmpty == false ? name! : "deepseek_export.zip"))
        }

        let fileSize = (try? stagedArchiveURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if fileSize > 0 && fileSize <= 512 * 1024,
           let smallData = try? Data(contentsOf: stagedArchiveURL),
           let bodyText = String(data: smallData, encoding: .utf8),
           let embeddedShareId = extractShareId(from: bodyText) {
            await onStage?("正在拉取分享对话…")
            let session = try await fetchSharedSession(shareId: embeddedShareId)
            return .share(session)
        }

        throw ShareLinkImportError.unsupportedContent
    }

    /// 根据输入的分享链接或裸 ID 拉取并构建完整的 `ChatSession`。
    static func fetchSharedSession(input: String) async throws -> ChatSession {
        guard let shareId = extractShareId(from: input) else {
            throw ShareLinkImportError.invalidLink
        }
        return try await fetchSharedSession(shareId: shareId)
    }

    private static func fetchSharedSession(shareId: String) async throws -> ChatSession {
        guard let encoded = shareId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://chat.deepseek.com/api/v0/share/content?share_id=\(encoded)")
        else {
            throw ShareLinkImportError.invalidLink
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("https://chat.deepseek.com/share/\(encoded)", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw ShareLinkImportError.networkError("HTTP \(code)")
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ShareLinkImportError.networkError("解析分享数据失败")
        }
        let code = root["code"] as? Int
        let dataNode = root["data"] as? [String: Any]
        let bizCode = dataNode?["biz_code"] as? Int
        if code != 0 || bizCode != 0 {
            let errMsg = (dataNode?["biz_msg"] as? String)
                ?? (root["msg"] as? String)
                ?? "分享链接已失效或无法访问"
            throw ShareLinkImportError.networkError(errMsg)
        }
        guard let bizData = dataNode?["biz_data"] as? [String: Any],
              let rawMessages = bizData["messages"] as? [[String: Any]],
              !rawMessages.isEmpty
        else {
            throw ShareLinkImportError.emptyConversation
        }

        let sortedMessages = rawMessages.sorted { lhs, rhs in
            let idL = (lhs["message_id"] as? Int) ?? (lhs["id"] as? Int) ?? 0
            let idR = (rhs["message_id"] as? Int) ?? (rhs["id"] as? Int) ?? 0
            return idL < idR
        }

        let rawTitle = (bizData["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var idMap: [Int: UUID] = [:]
        var messages: [ChatMessage] = []
        var firstUserText = ""
        let now = Date()

        for item in sortedMessages {
            let numId = (item["message_id"] as? Int) ?? (item["id"] as? Int)
            guard let numId else { continue }
            let localId = UUID()
            idMap[numId] = localId
            let roleStr = (item["role"] as? String ?? "").uppercased()
            let rawParentNum = item["parent_id"] as? Int
            let parentId: UUID?
            if let rawParentNum, rawParentNum > 0 {
                if let mapped = idMap[rawParentNum] {
                    parentId = mapped
                } else {
                    let expectedParentRole: MessageRole = (roleStr == "USER") ? .assistant : .user
                    parentId = messages.last(where: { $0.role == expectedParentRole })?.id ?? messages.last?.id
                }
            } else {
                parentId = nil
            }
            let insertedDate = parseDate(item["inserted_at"], fallback: now)
            let fragments = item["fragments"] as? [[String: Any]] ?? []

            if roleStr == "USER" {
                let text = fragments
                    .filter { ($0["type"] as? String) == "REQUEST" }
                    .compactMap { $0["content"] as? String }
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var attachedFiles: [FileAttachment] = []
                for frag in fragments where (frag["type"] as? String)?.uppercased() == "FILE" {
                    if let rawFiles = frag["files"] as? [[String: Any]] {
                        for fo in rawFiles {
                            let fname = (fo["file_name"] as? String) ?? (fo["name"] as? String) ?? "file"
                            let fsize = (fo["file_size"] as? Int) ?? (fo["size"] as? Int) ?? 0
                            let lower = fname.lowercased()
                            let isImg = (fo["is_image"] as? Bool)
                                ?? (lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".webp") || lower.hasSuffix(".gif"))
                            attachedFiles.append(
                                FileAttachment(
                                    name: fname,
                                    size: fsize,
                                    isImage: isImg,
                                    mimeType: isImg ? "image/jpeg" : "application/octet-stream"
                                )
                            )
                        }
                    }
                }
                if firstUserText.isEmpty {
                    if !text.isEmpty {
                        firstUserText = text
                    } else if let firstFile = attachedFiles.first?.name, !firstFile.isEmpty {
                        firstUserText = firstFile
                    }
                }
                messages.append(
                    ChatMessage(
                        id: localId,
                        parentId: parentId,
                        role: .user,
                        content: text,
                        files: attachedFiles,
                        createdAt: insertedDate
                    )
                )
            } else if roleStr == "ASSISTANT" {
                var blocks: [ReplyBlock] = []
                var textParts: [String] = []
                var thinkParts: [String] = []
                var elapsedTotal: Double?

                for frag in fragments {
                    guard let content = frag["content"] as? String, !content.isEmpty else { continue }
                    let type = (frag["type"] as? String ?? "").uppercased()
                    if type == "THINK" {
                        let secs = frag["elapsed_secs"] as? Double
                        if let secs { elapsedTotal = secs }
                        thinkParts.append(content)
                        blocks.append(.thinking(id: UUID(), text: content, signature: nil, startedAt: nil, endedAt: nil, elapsedSeconds: secs))
                    } else if type == "RESPONSE" || type == "TEMPLATE_RESPONSE" {
                        textParts.append(content)
                        blocks.append(.text(id: UUID(), text: content, citations: [], isTemplate: type == "TEMPLATE_RESPONSE"))
                    }
                }
                let failed = (item["status"] as? String)?.uppercased() == "FAILED"
                messages.append(
                    ChatMessage(
                        id: localId,
                        parentId: parentId,
                        role: .assistant,
                        content: textParts.joined(separator: "\n"),
                        reasoning: thinkParts.joined(separator: "\n"),
                        thinkingSeconds: elapsedTotal,
                        blocks: blocks,
                        status: failed ? .error : .done,
                        thinkingEnabled: (item["thinking_enabled"] as? Bool) ?? false,
                        searchEnabled: (item["search_enabled"] as? Bool) ?? false,
                        createdAt: insertedDate
                    )
                )
            }
        }

        guard !messages.isEmpty else {
            throw ShareLinkImportError.emptyConversation
        }

        var indexById: [UUID: Int] = [:]
        indexById.reserveCapacity(messages.count)
        for idx in messages.indices {
            indexById[messages[idx].id] = idx
        }
        for idx in messages.indices {
            if let pid = messages[idx].parentId,
               let pIdx = indexById[pid] {
                messages[pIdx].selectedChildId = messages[idx].id
            }
        }
        let rootId = messages.first(where: { $0.parentId == nil })?.id ?? messages.first?.id
        let trimmedTitle = rawTitle ?? ""
        let isGenericTitle = trimmedTitle.isEmpty
            || trimmedTitle == "Shared Conversation"
            || trimmedTitle == "来自分享的对话"
        let collapsedUserText = firstUserText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let title = isGenericTitle
            ? (collapsedUserText.isEmpty ? "分享导入的对话" : String(collapsedUserText.prefix(28)))
            : trimmedTitle
        let firstTs = messages.first?.createdAt ?? now
        let lastTs = messages.last?.createdAt ?? now

        return ChatSession(
            title: title,
            rootMessageId: rootId,
            messages: messages,
            createdAt: firstTs,
            updatedAt: now.timeIntervalSinceReferenceDate >= lastTs.timeIntervalSinceReferenceDate ? now : lastTs
        )
    }

    private static func parseDate(_ raw: Any?, fallback: Date) -> Date {
        if let num = raw as? Double {
            return Date(timeIntervalSince1970: num > 1e12 ? num / 1000.0 : num)
        }
        if let num = raw as? Int {
            let d = Double(num)
            return Date(timeIntervalSince1970: d > 1e12 ? d / 1000.0 : d)
        }
        if let str = raw as? String {
            return dates.withLock { pair in
                pair.fractional.date(from: str) ?? pair.standard.date(from: str)
            } ?? fallback
        }
        return fallback
    }
}
