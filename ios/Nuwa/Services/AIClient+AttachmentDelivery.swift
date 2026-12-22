/// 模块职责：扩展 `AIClient` 的多协议（Anthropic/DeepSeek、OpenAI 兼容、Google Gemini 原生）附件预上传、草稿发送前准备与当轮/历史消息多模态载荷编码逻辑。
/// 调用链与依赖：由 `ChatStore` 在消费草稿发送前调用 `prepareDraft(_:context:secret:)`，由 `AIClient` 三大流式协议通道调用 `buildCurrentAnthropicTurn`、`buildAnthropicUserMessage`、`buildOpenAIUserTurn` 与 `buildGeminiUserParts`；底层依赖 `AttachmentStore`、`AttachmentPolicy` 及 `StreamImageSelection`。
/// 核心约束与不变量：当轮用户消息（`isHistory == false`）的附件校验与序列化采取严格失败语义（任一超限、原件丢失或超出图片配额立即抛出 `AttachmentDeliveryError` 阻止消费草稿）；历史轮次（`isHistory == true`）采取尽力而为降级语义（跳过失效/超预算图片并通过 `onHistoryOmitted` 统计省略数量，纯附件消息全部省略时保留 `[图片]` / `[附件: ...]` 文本占位符以维持问答交替拓扑）。

import Foundation

extension AIClient {
    /// 读取本地已存储附件并上传至当前渠道 `/files` 接口（图片上传前再次通过 `normalizeImageForUpload` 与 `validateForDelivery` 双重把关）。
    static func uploadStoredFile(
        _ file: FileAttachment, context: AttachmentRequestContext, secret: String
    ) async throws -> String {
        try Task.checkCancellation()
        guard let url = AttachmentStore.localURL(for: file), FileManager.default.isReadableFile(atPath: url.path) else {
            throw AttachmentDeliveryError(fileName: file.name, reason: "本地原件不可用，请重新选择")
        }
        if file.isImage {
            let raw = try context.policy.read(url, name: file.name, isImage: true)
            let image = AttachmentStore.normalizeImageForUpload(data: raw, fileName: file.name)
            try context.policy.validateForDelivery(name: file.name, isImage: true, bytes: image.data.count)
            return try await uploadFile(
                data: image.data, fileName: image.fileName, mimeType: image.mimeType, purpose: nil,
                secret: secret, useAccount: context.useAccount, baseUrl: context.baseURL, apiProtocol: context.apiProtocol
            )
        }
        // The multipart writer copies regular files in bounded chunks and enforces
        // the actual byte limit even if a file provider gave us stale metadata.
        return try await uploadFile(
            fileURL: url, fileName: file.name, mimeType: file.mimeType,
            purpose: AttachmentStore.uploadPurpose(fileName: file.name, isImage: false),
            secret: secret, useAccount: context.useAccount, baseUrl: context.baseURL, apiProtocol: context.apiProtocol
        )
    }

    static let anthropicProxyFilesUnsupportedReason = "当前 Anthropic 兼容代理不支持文件上传接口，仅支持图片、PDF 及 200KB 以内纯文本"

    /// 判断非图片文档是否可在标准第三方 Anthropic 兼容代理下走内联投递（≤200KB 可解码纯文本或 ≤20MiB PDF）。
    static func canInlineAnthropicProxyDocument(_ file: FileAttachment) -> Bool {
        if canReadInlineTextFile(for: file) { return true }
        let mime = file.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isPDF = mime == "application/pdf" || (file.name as NSString).pathExtension.lowercased() == "pdf"
        return isPDF && file.size > 0 && file.size <= maxOpenAIInlineImageBytes
    }

    /// 判断附件在当前请求上下文下是否可直接本地内联就绪（无需调用 `/files` 预上传）。
    /// - Gemini 原生协议：所有附件走 `inlineData` / 纯文本直传；
    /// - 标准第三方 Anthropic 代理：图片、≤20MiB PDF 及 ≤200KB 可解码纯文本走本地内联；
    /// - OpenAI 兼容协议：已确认不支持 `/files` 的可内联附件或未知端点的图片走本地内联。
    static func shouldPrepareAttachmentLocally(_ file: FileAttachment, in context: AttachmentRequestContext) -> Bool {
        if context.isGemini { return true }
        if context.isStandardAnthropicProxy {
            return file.isImage || canInlineAnthropicProxyDocument(file)
        }
        if context.isOpenAI {
            let cap = openAIFileCapability(for: context.baseURL)
            if cap == .unsupported {
                return file.isImage || canReadInlineTextFile(for: file)
            }
            return cap == .unknown && file.isImage
        }
        return false
    }

    /// 将本地图片归一化后编码为标准 Anthropic `source: { type: "base64", media_type, data }` 内联内容块（在 Base64 编码前校验剩余字节预算）。
    private static func buildAnthropicInlineImageBlock(
        for file: FileAttachment,
        maxBytes: Int = maxOpenAIInlineImageBytes
    ) -> (block: [String: Any], rawBytes: Int)? {
        guard file.isImage,
              maxBytes > 0,
              let url = AttachmentStore.localURL(for: file)
        else { return nil }
        return autoreleasepool {
            guard let rawData = try? AttachmentPolicy.standard.read(url, name: file.name, isImage: true),
                  !rawData.isEmpty
            else { return nil }
            let normalized = AttachmentStore.normalizeImageForUpload(data: rawData, fileName: file.name)
            let limit = min(maxOpenAIInlineImageBytes, maxBytes)
            guard !normalized.data.isEmpty, normalized.data.count <= limit else {
                return nil
            }
            let mime = normalized.mimeType.isEmpty ? "image/jpeg" : normalized.mimeType
            let block: [String: Any] = [
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": mime,
                    "data": normalized.data.base64EncodedString(),
                ],
            ]
            return (block, normalized.data.count)
        }
    }

    /// 将本地 PDF 文档编码为标准 Anthropic `document`（`source: { type: "base64", media_type: "application/pdf", data }`）块（在 Base64 编码前按整次请求剩余字节预算校验）。
    private static func buildAnthropicInlinePDFBlock(
        for file: FileAttachment,
        maxBytes: Int = maxOpenAIInlineImageBytes
    ) -> (block: [String: Any], rawBytes: Int)? {
        let mime = file.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isPDF = mime == "application/pdf" || (file.name as NSString).pathExtension.lowercased() == "pdf"
        guard !file.isImage, isPDF, maxBytes > 0, let url = AttachmentStore.localURL(for: file) else { return nil }
        let limit = min(maxOpenAIInlineImageBytes, maxBytes)
        return autoreleasepool {
            guard let rawData = try? AttachmentPolicy.standard.read(
                url, name: file.name, isImage: false, tighterLimit: limit
            ), !rawData.isEmpty, rawData.count <= limit else {
                return nil
            }
            let block: [String: Any] = [
                "type": "document",
                "source": [
                    "type": "base64",
                    "media_type": "application/pdf",
                    "data": rawData.base64EncodedString(),
                ],
            ]
            return (block, rawData.count)
        }
    }

    /// 在正式消费输入框草稿前，为草稿内所有尚未持有当前渠道有效 `serverId` 的附件执行预上传（若探测到 OpenAI 兼容端点或标准第三方 Anthropic 代理不支持 `/files` 则自动降级为内联模式），并对整条当轮消息执行发送可行性预演校验。
    static func prepareDraft(
        _ draft: DraftEntry, context: AttachmentRequestContext, secret: String
    ) async throws -> DraftEntry {
        guard !draft.attachments.isEmpty else { return draft }
        var prepared = draft
        for index in prepared.attachments.indices {
            try Task.checkCancellation()
            var file = prepared.attachments[index].file
            try context.policy.validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size)
            if context.isGemini { continue }
            if context.isStandardAnthropicProxy {
                if file.isImage || canInlineAnthropicProxyDocument(file) { continue }
            }
            let cap = context.isOpenAI ? openAIFileCapability(for: context.baseURL) : .deepseekFlat
            if cap == .unsupported || (cap == .unknown && file.isImage) { continue }
            if file.serverIdScope == context.scope, file.serverId?.isEmpty == false { continue }
            do {
                file.serverId = try await uploadStoredFile(file, context: context, secret: secret)
                file.serverIdScope = context.scope
                prepared.attachments[index].file = file
            } catch {
                if context.isOpenAI, isOpenAIFilesEndpointUnsupportedError(error) {
                    setOpenAIFileCapability(.unsupported, for: context.baseURL)
                    continue
                }
                if context.isStandardAnthropicProxy, isOpenAIFilesEndpointUnsupportedError(error) {
                    if file.isImage || canInlineAnthropicProxyDocument(file) { continue }
                    throw AttachmentDeliveryError(fileName: file.name, reason: anthropicProxyFilesUnsupportedReason)
                }
                if error is CancellationError || error is AttachmentDeliveryError { throw error }
                if isUnsupportedFileTypeError(error) {
                    throw AttachmentDeliveryError(fileName: file.name, reason: "当前渠道不支持该文件格式或无法解析，请确认文件编码与类型后重试")
                }
                throw AttachmentDeliveryError(fileName: file.name, reason: "上传失败，请确认当前渠道和网络后重试")
            }
        }
        let question = ChatMessage(role: .user, content: prepared.text, files: prepared.attachments.map(\.file))
        try validateCurrentTurn(question, context: context)
        return prepared
    }

    /// 按目标协议与渠道配额干跑（Dry-run）构建当轮用户消息载荷，确保所有当轮附件均可被无损编码或内联。
    static func validateCurrentTurn(_ question: ChatMessage, context: AttachmentRequestContext) throws {
        for file in question.files where file.size > 0 {
            try context.policy.validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size)
        }
        if context.isGemini {
            var images = maxOpenAIInlineImages
            var bytes = maxGeminiInlineFileBytes
            _ = try buildGeminiUserParts(question, isHistory: false, remainingImages: &images, remainingBytes: &bytes)
        } else if context.isOpenAI {
            var images = maxRequestImages
            var inlineImages = maxOpenAIInlineImages
            let cap = openAIFileCapability(for: context.baseURL)
            _ = try buildOpenAIUserTurn(
                question, isHistory: false, currentScope: context.scope, allowFileBlocks: cap != .unsupported,
                forceInlineImages: cap == .unsupported, fileBlockStyle: cap == .openaiNested ? .openaiNested : .deepseekFlat,
                rejectedFileIds: [], totalImageBudget: &images, inlineImageBudget: &inlineImages
            )
        } else {
            let cap = context.isStandardAnthropicProxy ? min(maxRequestImages, maxOpenAIInlineImages) : maxRequestImages
            _ = try buildCurrentAnthropicTurn(
                question,
                currentScope: context.scope,
                imageCap: cap,
                allowInlineFallback: context.isStandardAnthropicProxy
            )
        }
    }

    /// 构建 Anthropic / DeepSeek Messages 协议的当轮用户消息字典（标准第三方代理支持图片/PDF/小文本内联，官方与 DeepSeek 渠道要求有效同作用域 `serverId`）。
    static func buildCurrentAnthropicTurn(
        _ question: ChatMessage,
        currentScope: String,
        imageCap: Int,
        allowInlineFallback: Bool = false
    ) throws -> ([String: Any], Bool) {
        var images = 0
        var inlineImages = 0
        var remainingInlineBytes = maxOpenAIInlineImageBytes
        for file in question.files {
            if file.isImage {
                images += 1
                guard images <= imageCap else {
                    throw AttachmentDeliveryError(fileName: file.name, reason: "本轮图片数量超过渠道限制")
                }
                if allowInlineFallback, AttachmentStore.localURL(for: file) != nil {
                    inlineImages += 1
                    guard inlineImages <= maxOpenAIInlineImages else {
                        throw AttachmentDeliveryError(fileName: file.name, reason: "本轮可内联的图片数量已达上限")
                    }
                    guard let encoded = buildAnthropicInlineImageBlock(for: file, maxBytes: remainingInlineBytes) else {
                        throw AttachmentDeliveryError(fileName: file.name, reason: "图片原件不可用或本轮内联附件总大小超过 20 MiB，请重新选择")
                    }
                    remainingInlineBytes -= encoded.rawBytes
                    continue
                }
            }
            if isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: currentScope) {
                continue
            }
            if allowInlineFallback, !file.isImage {
                if readInlineTextFile(for: file) != nil {
                    continue
                }
                let mime = file.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let isPDF = mime == "application/pdf" || (file.name as NSString).pathExtension.lowercased() == "pdf"
                if isPDF {
                    guard let pdf = buildAnthropicInlinePDFBlock(for: file, maxBytes: remainingInlineBytes) else {
                        throw AttachmentDeliveryError(fileName: file.name, reason: "PDF 原件不可用或本轮内联附件总大小超过 20 MiB，请减少附件或分批发送")
                    }
                    remainingInlineBytes -= pdf.rawBytes
                    continue
                }
            }
            throw AttachmentDeliveryError(fileName: file.name, reason: "没有当前渠道可用的文件引用，请重新选择")
        }
        var inlineBudget = maxOpenAIInlineImages
        var payloadBytesBudget = maxOpenAIInlineImageBytes
        guard let turn = buildAnthropicUserTurnDetails(
            question,
            rejectedFileIds: [],
            currentScope: currentScope,
            projectedIndex: 0,
            allowInlineFallback: allowInlineFallback,
            inlineImageBudget: &inlineBudget,
            inlinePayloadBytesBudget: &payloadBytesBudget,
            isCurrentTurn: true
        ) else {
            throw AIClientError.decodingError
        }
        return (turn.message, turn.hasFile)
    }

    struct AnthropicUserTurnDetails {
        let message: [String: Any]
        let hasFile: Bool
        let images: [Int: StreamImageSelection.Position]
        let wireSlots: [Int: HistoryImageRejection.WireImageSlot]
        let deliveredCount: Int
        let deliveredFileIds: Set<String>
    }

    struct GeminiUserTurnDetails {
        let parts: [[String: Any]]
        let imageSlots: [Int: HistoryImageRejection.WireImageSlot]
    }

    /// 构建 Anthropic / DeepSeek 协议的单条用户消息（过滤跨作用域与已被标记为坏图的 `rejectedFileIds`，标准第三方代理优先使用标准 Base64 图片块，同时记录每张图片在内容块数组中的精确坐标）。
    static func buildAnthropicUserMessage(
        _ message: ChatMessage,
        rejectedFileIds: Set<String>,
        currentScope: String,
        projectedIndex: Int = 0,
        allowInlineFallback: Bool = false
    ) -> (message: [String: Any], hasFile: Bool, images: [Int: StreamImageSelection.Position])? {
        var unlimitedInline = Int.max
        guard let details = buildAnthropicUserTurnDetails(
            message,
            rejectedFileIds: rejectedFileIds,
            currentScope: currentScope,
            projectedIndex: projectedIndex,
            allowInlineFallback: allowInlineFallback,
            inlineImageBudget: &unlimitedInline,
            isCurrentTurn: false
        ) else { return nil }
        return (details.message, details.hasFile, details.images)
    }

    static func buildAnthropicUserTurnDetails(
        _ message: ChatMessage,
        rejectedFileIds: Set<String>,
        currentScope: String,
        projectedIndex: Int = 0,
        allowInlineFallback: Bool,
        inlineImageBudget: inout Int,
        isCurrentTurn: Bool = false
    ) -> AnthropicUserTurnDetails? {
        var bytesBudget = maxOpenAIInlineImageBytes
        return buildAnthropicUserTurnDetails(
            message,
            rejectedFileIds: rejectedFileIds,
            currentScope: currentScope,
            projectedIndex: projectedIndex,
            allowInlineFallback: allowInlineFallback,
            inlineImageBudget: &inlineImageBudget,
            inlinePayloadBytesBudget: &bytesBudget,
            isCurrentTurn: isCurrentTurn
        )
    }

    static func buildAnthropicUserTurnDetails(
        _ message: ChatMessage,
        rejectedFileIds: Set<String>,
        currentScope: String,
        projectedIndex: Int = 0,
        allowInlineFallback: Bool,
        inlineImageBudget: inout Int,
        inlinePayloadBytesBudget: inout Int,
        isCurrentTurn: Bool = false
    ) -> AnthropicUserTurnDetails? {
        var positions = [Int: StreamImageSelection.Position]()
        var wireSlots = [Int: HistoryImageRejection.WireImageSlot]()
        var blocks = [[String: Any]]()
        var inlineTextParts = [String]()
        var usedFileReference = false
        var deliveredCount = 0
        var deliveredFileIds = Set<String>()
        var hasRejectedImage = false

        for (offset, file) in message.files.enumerated() {
            let usableServerId: String? = isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: currentScope)
                ? file.serverId : nil
            if file.isImage {
                let rejectedByServerId = usableServerId.map { rejectedFileIds.contains($0) } ?? false
                if rejectedByServerId || rejectedFileIds.contains(file.id) {
                    if usableServerId != nil || (allowInlineFallback && AttachmentStore.localURL(for: file) != nil) {
                        hasRejectedImage = true
                    }
                    continue
                }
                if allowInlineFallback, AttachmentStore.localURL(for: file) != nil {
                    if inlineImageBudget > 0, inlinePayloadBytesBudget > 0,
                       let encoded = buildAnthropicInlineImageBlock(for: file, maxBytes: inlinePayloadBytesBudget) {
                        let blockIdx = blocks.count
                        positions[blockIdx] = .init(item: projectedIndex, offset: offset, id: file.id)
                        wireSlots[blockIdx] = .init(rejectionKey: file.id, fileName: file.name, isCurrentTurn: isCurrentTurn)
                        blocks.append(encoded.block)
                        inlineImageBudget -= 1
                        inlinePayloadBytesBudget -= encoded.rawBytes
                        deliveredCount += 1
                        deliveredFileIds.insert(file.id)
                    }
                    continue
                }
                if let fid = usableServerId {
                    let blockIdx = blocks.count
                    positions[blockIdx] = .init(item: projectedIndex, offset: offset, id: file.id)
                    wireSlots[blockIdx] = .init(rejectionKey: fid, fileName: file.name, isCurrentTurn: isCurrentTurn)
                    blocks.append([
                        "type": "image",
                        "source": ["type": "file", "file_id": fid],
                    ])
                    usedFileReference = true
                    deliveredCount += 1
                    deliveredFileIds.insert(file.id)
                }
                continue
            }

            if let fid = usableServerId {
                blocks.append([
                    "type": "document",
                    "source": ["type": "file", "file_id": fid],
                ])
                usedFileReference = true
                deliveredCount += 1
                deliveredFileIds.insert(file.id)
                continue
            }
            if allowInlineFallback {
                if let inlineText = readInlineTextFile(for: file) {
                    inlineTextParts.append(inlineText)
                    deliveredCount += 1
                    deliveredFileIds.insert(file.id)
                    continue
                }
                if inlinePayloadBytesBudget > 0,
                   let pdf = buildAnthropicInlinePDFBlock(for: file, maxBytes: inlinePayloadBytesBudget) {
                    blocks.append(pdf.block)
                    inlinePayloadBytesBudget -= pdf.rawBytes
                    deliveredCount += 1
                    deliveredFileIds.insert(file.id)
                    continue
                }
            }
        }

        var textParts = inlineTextParts
        if !message.content.isEmpty {
            textParts.append(message.content)
        }
        let combinedText = textParts.joined(separator: "\n\n")

        guard !blocks.isEmpty else {
            guard !combinedText.isEmpty || hasRejectedImage else { return nil }
            let text = combinedText.isEmpty ? "[图片]" : combinedText
            return AnthropicUserTurnDetails(
                message: ["role": "user", "content": text],
                hasFile: false,
                images: [:],
                wireSlots: [:],
                deliveredCount: deliveredCount,
                deliveredFileIds: deliveredFileIds
            )
        }
        if !combinedText.isEmpty {
            blocks.append(["type": "text", "text": combinedText])
        }
        return AnthropicUserTurnDetails(
            message: ["role": "user", "content": blocks],
            hasFile: usedFileReference,
            images: positions,
            wireSlots: wireSlots,
            deliveredCount: deliveredCount,
            deliveredFileIds: deliveredFileIds
        )
    }

    /// 将本地图片归一化后编码为 OpenAI `image_url`（`data:<mime>;base64,...`）内联内容块（单图上限 20 MiB）。
    private static func buildOpenAIImagePart(for file: FileAttachment) -> [String: Any]? {
        guard file.isImage,
              let url = AttachmentStore.localURL(for: file)
        else { return nil }
        return autoreleasepool {
            guard let rawData = try? AttachmentPolicy.standard.read(url, name: file.name, isImage: true),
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

    /// 按端点支持的文件块方言生成扁平式（DeepSeek `{"type":"file","file_id":...}`）或嵌套式（OpenAI 官方 `{"type":"file","file":{"file_id":...}}`）文件引用块。
    private static func makeOpenAIFilePart(fileId: String, style: OpenAIFileBlockStyle) -> [String: Any] {
        switch style {
        case .deepseekFlat:
            return ["type": "file", "file_id": fileId]
        case .openaiNested:
            return ["type": "file", "file": ["file_id": fileId]]
        }
    }

    /// 构建 OpenAI 兼容协议的单轮用户 `content`（优先复用同作用域 `file_id`，否则图片回退至有界 Base64 `image_url`、≤200KB 文本文件回退至 `<attached_file>` 内联文本，并记录线上图片块精确坐标）。
    static func buildOpenAIUserTurn(
        _ message: ChatMessage,
        isHistory: Bool,
        currentScope: String,
        allowFileBlocks: Bool,
        forceInlineImages: Bool,
        fileBlockStyle: OpenAIFileBlockStyle,
        rejectedFileIds: Set<String>,
        totalImageBudget: inout Int,
        inlineImageBudget: inout Int,
        historyImages: StreamImageSelection.Turn? = nil,
        onHistoryOmitted: ((Int) -> Void)? = nil,
        onDeliveredFile: ((String) -> Void)? = nil
    ) throws -> (content: Any?, usedFileBlock: Bool, imageSlots: [Int: HistoryImageRejection.WireImageSlot]) {
        var mediaParts: [[String: Any]] = []
        var imageSlots: [Int: HistoryImageRejection.WireImageSlot] = [:]
        var inlineTextParts: [String] = []
        var skippedBinaryNames: [String] = []
        var usedFileBlock = false
        var hasRejectedImage = false

        for (offset, file) in message.files.enumerated() {
            if file.isImage {
                if isHistory {
                    let rejectedById = rejectedFileIds.contains(file.id)
                    let rejectedByServerId = file.serverId.map { rejectedFileIds.contains($0) } ?? false
                    if rejectedById || rejectedByServerId {
                        hasRejectedImage = true
                        continue
                    }
                }
                if let historyImages {
                    guard historyImages.allows(file, at: offset) else { continue }
                }
                guard totalImageBudget > 0 else {
                    if isHistory { continue }
                    throw AttachmentDeliveryError(fileName: file.name, reason: "本轮图片数量超过渠道限制")
                }
                if allowFileBlocks,
                   !forceInlineImages,
                   let sid = file.serverId,
                   isServerIdUsable(sid, scope: file.serverIdScope, currentScope: currentScope),
                   !rejectedFileIds.contains(sid) {
                    let slotIdx = mediaParts.count
                    mediaParts.append(makeOpenAIFilePart(fileId: sid, style: fileBlockStyle))
                    imageSlots[slotIdx] = .init(rejectionKey: sid, fileName: file.name, isCurrentTurn: !isHistory)
                    historyImages?.included(file, at: offset)
                    totalImageBudget -= 1
                    usedFileBlock = true
                    continue
                }
                guard inlineImageBudget > 0 else {
                    if isHistory { continue }
                    throw AttachmentDeliveryError(fileName: file.name, reason: "本轮可内联的图片数量已达上限")
                }
                if let part = buildOpenAIImagePart(for: file) {
                    let slotIdx = mediaParts.count
                    mediaParts.append(part)
                    imageSlots[slotIdx] = .init(rejectionKey: file.id, fileName: file.name, isCurrentTurn: !isHistory)
                    historyImages?.included(file, at: offset)
                    totalImageBudget -= 1
                    inlineImageBudget -= 1
                } else if !isHistory {
                    throw AttachmentDeliveryError(fileName: file.name, reason: "图片原件不可用或处理后超过 20 MiB，请重新选择")
                }
                continue
            }

            if allowFileBlocks,
               let sid = file.serverId,
               isServerIdUsable(sid, scope: file.serverIdScope, currentScope: currentScope) {
                mediaParts.append(makeOpenAIFilePart(fileId: sid, style: fileBlockStyle))
                usedFileBlock = true
                onDeliveredFile?(file.id)
                continue
            }

            if let inlineText = readInlineTextFile(for: file) {
                inlineTextParts.append(inlineText)
                onDeliveredFile?(file.id)
                continue
            }
            if isHistory {
                skippedBinaryNames.append(file.name)
            } else {
                throw AttachmentDeliveryError(fileName: file.name, reason: "无当前渠道可用的文件引用，且无法内联，请重新选择或切换渠道")
            }
        }

        if isHistory { onHistoryOmitted?(message.files.count - mediaParts.count - inlineTextParts.count) }
        var textParts = inlineTextParts
        if !message.content.isEmpty {
            textParts.append(message.content)
        }
        var finalText = textParts.joined(separator: "\n\n")
        if finalText.isEmpty && mediaParts.isEmpty {
            if !skippedBinaryNames.isEmpty {
                finalText = skippedBinaryNames.map { "[附件: \($0)]" }.joined(separator: " ")
            } else if hasRejectedImage {
                finalText = "[图片]"
            }
        }
        if mediaParts.isEmpty {
            return (finalText.isEmpty ? nil : finalText, usedFileBlock, [:])
        }
        if !finalText.isEmpty {
            mediaParts.append(["type": "text", "text": finalText])
        }
        return (mediaParts, usedFileBlock, imageSlots)
    }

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

    /// 读取并构建 Gemini 原生协议单个二进制附件的 `inlineData` Base64 分片，同时扣减整次请求共享的 18 MiB 内联字节预算 `remainingBytes`。
    private static func buildGeminiInlinePart(for file: FileAttachment, remainingBytes: inout Int) -> [String: Any]? {
        guard let url = AttachmentStore.localURL(for: file) else { return nil }
        var consumedBytes = 0
        let part: [String: Any]? = autoreleasepool {
            guard let rawData = try? AttachmentPolicy.standard.read(
                url, name: file.name, isImage: file.isImage, tighterLimit: file.isImage ? nil : remainingBytes
            ),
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

    /// 构建 Google Gemini `generateContent` 原生协议的单轮用户 `parts` 数组（图片与 PDF/音视频走 `inlineData`，小体积纯文本走内联文本）。
    static func buildGeminiUserParts(
        _ message: ChatMessage,
        isHistory: Bool,
        remainingImages: inout Int,
        remainingBytes: inout Int,
        rejectedFileIds: Set<String> = [],
        historyImages: StreamImageSelection.Turn? = nil,
        onHistoryOmitted: ((Int) -> Void)? = nil
    ) throws -> [[String: Any]] {
        try buildGeminiUserTurnDetails(
            message,
            isHistory: isHistory,
            remainingImages: &remainingImages,
            remainingBytes: &remainingBytes,
            rejectedFileIds: rejectedFileIds,
            historyImages: historyImages,
            onHistoryOmitted: onHistoryOmitted
        ).parts
    }

    /// 构建 Google Gemini `generateContent` 原生协议的单轮用户 `parts` 数组并返回线上图片块精确坐标。
    static func buildGeminiUserTurnDetails(
        _ message: ChatMessage,
        isHistory: Bool,
        remainingImages: inout Int,
        remainingBytes: inout Int,
        rejectedFileIds: Set<String> = [],
        historyImages: StreamImageSelection.Turn? = nil,
        onHistoryOmitted: ((Int) -> Void)? = nil
    ) throws -> GeminiUserTurnDetails {
        var mediaParts: [[String: Any]] = []
        var imageSlots: [Int: HistoryImageRejection.WireImageSlot] = [:]
        var inlineTextParts: [String] = []
        var skippedNames: [String] = []
        var hasRejectedImage = false

        for (offset, file) in message.files.enumerated() {
            if file.isImage {
                if isHistory {
                    let rejectedById = rejectedFileIds.contains(file.id)
                    let rejectedByServerId = file.serverId.map { rejectedFileIds.contains($0) } ?? false
                    if rejectedById || rejectedByServerId {
                        hasRejectedImage = true
                        continue
                    }
                }
                if let historyImages, !historyImages.allows(file, at: offset) { continue }
                guard remainingImages > 0 else {
                    if isHistory { continue }
                    throw AttachmentDeliveryError(fileName: file.name, reason: "本轮可内联的图片数量已达上限")
                }
                if let part = buildGeminiInlinePart(for: file, remainingBytes: &remainingBytes) {
                    let slotIdx = mediaParts.count
                    mediaParts.append(part)
                    imageSlots[slotIdx] = .init(rejectionKey: file.id, fileName: file.name, isCurrentTurn: !isHistory)
                    historyImages?.included(file, at: offset)
                    remainingImages -= 1
                } else if !isHistory {
                    throw AttachmentDeliveryError(fileName: file.name, reason: "图片不可读或本轮二进制附件合计超过 18 MiB")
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
            } else {
                let reason = isGeminiNativeBinary(mimeType: file.mimeType, fileName: file.name)
                    ? "原件不可读或本轮二进制附件合计超过 18 MiB"
                    : "Gemini 无法内联此格式，纯文本需为 UTF-8 且不超过 200 KiB"
                throw AttachmentDeliveryError(fileName: file.name, reason: reason)
            }
        }

        if isHistory { onHistoryOmitted?(message.files.count - mediaParts.count - inlineTextParts.count) }
        var textParts = inlineTextParts
        if !message.content.isEmpty {
            textParts.append(message.content)
        }
        var finalText = textParts.joined(separator: "\n\n")
        if finalText.isEmpty && mediaParts.isEmpty {
            if !skippedNames.isEmpty {
                finalText = skippedNames.map { "[附件: \($0)]" }.joined(separator: " ")
            } else if hasRejectedImage {
                finalText = "[图片]"
            }
        }
        if !finalText.isEmpty {
            mediaParts.append(["text": finalText])
        }
        return GeminiUserTurnDetails(parts: mediaParts, imageSlots: imageSlots)
    }

}
