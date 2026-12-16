import Foundation

extension AIClient {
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

    /// Build the very same current-turn parts before consuming a draft and again
    /// on each transport attempt. History remains best effort, the current turn does not.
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
                if error is CancellationError || error is AttachmentDeliveryError { throw error }
                throw AttachmentDeliveryError(fileName: file.name, reason: "上传失败，请确认当前渠道和网络后重试")
            }
        }
        let question = ChatMessage(role: .user, content: prepared.text, files: prepared.attachments.map(\.file))
        try validateCurrentTurn(question, context: context)
        return prepared
    }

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
            _ = try buildCurrentAnthropicTurn(question, currentScope: context.scope, imageCap: maxRequestImages)
        }
    }

    static func buildCurrentAnthropicTurn(
        _ question: ChatMessage, currentScope: String, imageCap: Int
    ) throws -> ([String: Any], Bool) {
        var images = 0
        for file in question.files {
            guard file.serverIdScope == currentScope, file.serverId?.isEmpty == false else {
                throw AttachmentDeliveryError(fileName: file.name, reason: "没有当前渠道可用的文件引用，请重新选择")
            }
            if file.isImage {
                images += 1
                guard images <= imageCap else {
                    throw AttachmentDeliveryError(fileName: file.name, reason: "本轮图片数量超过渠道限制")
                }
            }
        }
        guard let turn = buildAnthropicUserMessage(question, rejectedFileIds: [], currentScope: currentScope) else {
            throw AIClientError.decodingError
        }
        return (turn.message, turn.hasFile)
    }

    static func buildAnthropicUserMessage(
        _ message: ChatMessage,
        rejectedFileIds: Set<String>,
        currentScope: String,
        projectedIndex: Int = 0
    ) -> (message: [String: Any], hasFile: Bool, images: [Int: StreamImageSelection.Position])? {
        let uploadedFiles = message.files.enumerated().filter { _, file in
            guard isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: currentScope),
                  let fid = file.serverId
            else { return false }
            return !(file.isImage && rejectedFileIds.contains(fid))
        }
        guard !uploadedFiles.isEmpty else {
            let hasRejectedImage = message.files.contains {
                guard $0.isImage, $0.serverIdScope == currentScope, let id = $0.serverId else { return false }
                return rejectedFileIds.contains(id)
            }
            guard !message.content.isEmpty || hasRejectedImage else { return nil }
            let text = message.content.isEmpty ? "[图片]" : message.content
            return (["role": "user", "content": text], false, [:])
        }
        var positions = [Int: StreamImageSelection.Position]()
        var blocks = [[String: Any]]()
        for (offset, file) in uploadedFiles {
            guard let fid = file.serverId else { continue }
            if file.isImage {
                positions[blocks.count] = .init(item: projectedIndex, offset: offset, id: file.id)
            }
            blocks.append([
                "type": file.isImage ? "image" : "document",
                "source": ["type": "file", "file_id": fid],
            ])
        }
        if !message.content.isEmpty {
            blocks.append(["type": "text", "text": message.content])
        }
        return (["role": "user", "content": blocks], true, positions)
    }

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

    private static func makeOpenAIFilePart(fileId: String, style: OpenAIFileBlockStyle) -> [String: Any] {
        switch style {
        case .deepseekFlat:
            return ["type": "file", "file_id": fileId]
        case .openaiNested:
            return ["type": "file", "file": ["file_id": fileId]]
        }
    }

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
        onHistoryOmitted: ((Int) -> Void)? = nil
    ) throws -> (content: Any?, usedFileBlock: Bool) {
        var mediaParts: [[String: Any]] = []
        var inlineTextParts: [String] = []
        var skippedBinaryNames: [String] = []
        var usedFileBlock = false

        for (offset, file) in message.files.enumerated() {
            if file.isImage {
                if let historyImages {
                    guard historyImages.allows(file, at: offset),
                          file.serverId.map({ !rejectedFileIds.contains($0) }) ?? true else { continue }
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
                    mediaParts.append(makeOpenAIFilePart(fileId: sid, style: fileBlockStyle))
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
                    mediaParts.append(part)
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
                continue
            }

            if let inlineText = readInlineTextFile(for: file) {
                inlineTextParts.append(inlineText)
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

    static func buildGeminiUserParts(
        _ message: ChatMessage,
        isHistory: Bool,
        remainingImages: inout Int,
        remainingBytes: inout Int,
        historyImages: StreamImageSelection.Turn? = nil,
        onHistoryOmitted: ((Int) -> Void)? = nil
    ) throws -> [[String: Any]] {
        var mediaParts: [[String: Any]] = []
        var inlineTextParts: [String] = []
        var skippedNames: [String] = []

        for (offset, file) in message.files.enumerated() {
            if file.isImage {
                if let historyImages, !historyImages.allows(file, at: offset) { continue }
                guard remainingImages > 0 else {
                    if isHistory { continue }
                    throw AttachmentDeliveryError(fileName: file.name, reason: "本轮可内联的图片数量已达上限")
                }
                if let part = buildGeminiInlinePart(for: file, remainingBytes: &remainingBytes) {
                    mediaParts.append(part)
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
        if finalText.isEmpty && mediaParts.isEmpty && !skippedNames.isEmpty {
            finalText = skippedNames.map { "[附件: \($0)]" }.joined(separator: " ")
        }
        if !finalText.isEmpty {
            mediaParts.append(["text": finalText])
        }
        return mediaParts
    }

}
