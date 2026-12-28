/// 模块职责：独立于聊天主状态（`ChatStore`）的按会话隔离输入草稿管理器（`DraftStore`），负责管理各会话输入框文本、文件/相册并发读取占位锁、渠道预上传任务队列、语音转写票据校验及未引用草稿附件的垃圾回收通知。
/// 调用链与依赖：由 `ChatStore` 持有并向输入栏（Composer）单独注入，避免每次敲击键盘触发消息列表与侧边栏重绘掉帧；底层调用 `AttachmentStore`、`AttachmentPolicy`、`AIClient.uploadFile` 与 `AppLogStore`。
/// 核心约束与不变量：任何异步文件或相册读取开始前必须同步调用 `beginFileRead` 占位（`hasPendingFiles == true`），阻止用户极速点击发送导致仅发出文本而漏掉在途附件；渠道或账号切换（`cancelProviderWork`）必须取消所有旧代际上传任务并将附件置为需手动确认重试的失败态，同时使在途语音输入票据失效（防御 `A -> B -> A` 跨会话语音串写）。

import Foundation
import SwiftUI

/// 相册选择器确认批次瞬间在主线程同步创建的流式接收回调组，锁定发起选择时的目标会话与校验上下文。
struct PhotoSelection: Sendable {
    let receive: @MainActor @Sendable (Data, String, String?) async -> Void
    let failed: @MainActor @Sendable (String) -> Void
    let finish: @MainActor @Sendable () -> Void
}

/// Isolated per-session draft store so typing in the composer NEVER invalidates
/// ChatView, MessageList, or SessionDrawerView (zero keystroke frame drops!).
@MainActor
final class DraftStore: ObservableObject {
    @Published var drafts: [String: DraftEntry] = [:]
    @Published var preparingSend = false
    @Published private var fileReads: [UUID: String] = [:]
    var onDiscardFiles: ((Set<String>) -> Void)?
    private var pendingVoice: (id: UUID, session: UUID?, draft: DraftEntry)?
    private struct UploadKey: Hashable {
        let draft: String
        let file: String
    }
    private var uploads: [UploadKey: (ticket: UUID, generation: UUID, task: Task<Void, Never>)] = [:]
    typealias Upload = @Sendable (FileAttachment, AttachmentRequestContext, String) async throws -> String
    private let upload: Upload

    init(upload: @escaping Upload = { file, context, secret in
        try await AIClient.uploadFile(
            fileURL: AttachmentStore.localURL(for: file), fileName: file.name, mimeType: file.mimeType,
            purpose: AttachmentStore.uploadPurpose(fileName: file.name, isImage: file.isImage),
            secret: secret, useAccount: context.useAccount, baseUrl: context.baseURL, apiProtocol: context.apiProtocol
        )
    }) {
        self.upload = upload
    }

    /// 当服务商凭据代际变更时，作废进行中的语音输入，并取消所有非当前代际的附件上传任务将其标记为待重试。
    func cancelProviderWork(keeping generation: UUID) {
        invalidateVoiceInput()
        for (key, job) in uploads where job.generation != generation {
            job.task.cancel()
            uploads.removeValue(forKey: key)
            markForRetry(key)
        }
    }

    private func markForRetry(_ key: UploadKey) {
        guard var entry = drafts[key.draft],
              let index = entry.attachments.firstIndex(where: { $0.id == key.file && $0.status == .uploading })
        else { return }
        entry.attachments[index].file.serverId = nil
        entry.attachments[index].file.serverIdScope = nil
        entry.attachments[index].status = .failed("当前渠道已改变，请确认后重试上传")
        drafts[key.draft] = entry
    }

    /// 为指定会话开启一次语音识别输入事务并返回唯一票据 `UUID`（同时冻结此刻的草稿快照）。
    func beginVoiceInput(for sessionId: UUID?) -> UUID {
        let id = UUID()
        pendingVoice = (id, sessionId, draft(for: sessionId))
        return id
    }

    func invalidateVoiceInput() { pendingVoice = nil }

    /// 校验语音票据、当前活跃会话及草稿未发生中途改动后，将识别文本安全追加到目标会话输入框。
    func acceptVoiceInput(_ transcript: String, ticket: UUID, activeSession: UUID?) -> Bool {
        guard let voice = pendingVoice, voice.id == ticket else { return false }
        pendingVoice = nil
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, voice.session == activeSession,
              draft(for: activeSession) == voice.draft, !preparingSend else { return false }
        let prefix = voice.draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        setText(prefix.isEmpty ? clean : "\(prefix) \(clean)", for: activeSession)
        return true
    }


    // Reserve the draft synchronously, before a provider read or local copy starts.
    // Otherwise a quick Send can consume just the text while files are still being read.
    func readFiles(for sessionId: UUID?, _ operation: @escaping @Sendable (UUID) async -> Void) {
        let token = beginFileRead(for: sessionId)
        Task.detached(priority: .userInitiated) {
            await operation(token)
            await self.finishFileRead(token)
        }
    }

    func beginFileRead(for sessionId: UUID?) -> UUID {
        let token = UUID()
        fileReads[token] = key(for: sessionId)
        return token
    }

    func isReading(_ token: UUID) -> Bool { fileReads[token] != nil }
    func finishFileRead(_ token: UUID) { fileReads.removeValue(forKey: token) }
    func hasPendingFiles(for sessionId: UUID?) -> Bool { fileReads.values.contains(key(for: sessionId)) }

    /// 构建带资源去重（`sourcePhotoAssetId`）与在途读取门控的相册多图流式接收器。
    func beginPhotoSelection(
        for sessionId: UUID?,
        onToast: @escaping (String) -> Void,
        save: @escaping @MainActor (Data, String, String?) -> Task<Bool, Never>?
    ) -> PhotoSelection {
        let token = beginFileRead(for: sessionId)
        let draftKey = key(for: sessionId)
        let reject: @MainActor @Sendable (String) -> Void = { [self] name in
            guard isReading(token) else { return }
            let reason = "照片「\(name)」读取失败，请移除后重新选择"
            var draft = draft(for: sessionId)
            if draft.attachments.count < AttachmentStore.maxCount {
                let file = FileAttachment(name: name, size: 0, isImage: true)
                draft.attachments.append(DraftAttachment(id: file.id, file: file, status: .failed(reason)))
                drafts[draftKey] = draft
            }
            onToast(reason)
        }
        return PhotoSelection(receive: { [self] data, name, assetId in
            guard isReading(token) else { return }
            if let assetId, draft(for: sessionId).attachments.contains(where: { $0.sourcePhotoAssetId == assetId }) {
                return
            }
            // Only PhotoKit reports unreadable images through failed(). Saving
            // already reports the concrete size, format, quota or disk error.
            if let task = save(data, name, assetId) { _ = await task.value }
        }, failed: reject, finish: { [self] in finishFileRead(token) })
    }

    func invalidateFileReads(for ids: Set<UUID>, clearAll: Bool) {
        let removed = Set(ids.map(\.uuidString))
        fileReads = fileReads.filter { !clearAll && !removed.contains($0.value) }
    }

    /// 仅当目标会话当前草稿仍为空且无在途文件读取时，恢复因明确附件拒收而退回的原草稿（避免覆盖用户新输入的内容）。
    func restoreIfUnchanged(_ draft: DraftEntry, for sessionId: UUID) {
        let draftKey = key(for: sessionId)
        guard !hasPendingFiles(for: sessionId), (drafts[draftKey] ?? DraftEntry()) == DraftEntry() else { return }
        drafts[draftKey] = draft
    }

    private func key(for sessionId: UUID?) -> String {
        sessionId?.uuidString ?? "new"
    }

    func draft(for sessionId: UUID?) -> DraftEntry {
        drafts[key(for: sessionId)] ?? DraftEntry()
    }

    func setText(_ text: String, for sessionId: UUID?) {
        let k = key(for: sessionId)
        var entry = drafts[k] ?? DraftEntry()
        if entry.text == text { return }
        entry.text = text
        drafts[k] = entry
    }

    /// 判定目标会话当前是否满足发送条件：非忙碌、无在途文件读取、至少含非空文本或附件，且所有附件均已准备/上传完毕（`.done`）。
    func canSend(for sessionId: UUID?, isBusy: Bool) -> Bool {
        guard !isBusy, !preparingSend, !hasPendingFiles(for: sessionId) else { return false }
        let d = draft(for: sessionId)
        let hasText = !d.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasFiles = !d.attachments.isEmpty
        guard hasText || hasFiles else { return false }
        return d.attachments.allSatisfy { $0.status == .done }
    }

    /// 原子取出并清空指定会话的当前输入草稿（同时作废绑定该会话的在途语音票据）。
    func consumeDraft(for sessionId: UUID?) -> DraftEntry {
        let k = key(for: sessionId)
        if pendingVoice?.session == sessionId { invalidateVoiceInput() }
        let current = drafts[k] ?? DraftEntry()
        drafts[k] = DraftEntry()
        return current
    }

    func removeDraft(for sessionId: UUID?) {
        let draftKey = key(for: sessionId)
        fileReads = fileReads.filter { $0.value != draftKey }
        if pendingVoice?.session == sessionId { invalidateVoiceInput() }
        if let removed = drafts.removeValue(forKey: draftKey) {
            discard(removed.attachments)
        }
    }

    func clearAll() {
        invalidateVoiceInput()
        fileReads.removeAll()
        let discarded = drafts.values.flatMap(\.attachments)
        drafts.removeAll()
        discard(discarded)
    }

    /// 校验单文件大小与数量配额、在后台线程执行图片归一化与本地原子落盘，再回主线程校验渠道未变后按协议决定直接标为本地就绪（Gemini / 不支持 `/files` 的 OpenAI 内联）或发起预上传。
    @discardableResult
    func addFile(
        data: Data,
        fileName: String,
        isImage: Bool,
        sourcePhotoAssetId: String? = nil,
        selectedContext: AttachmentRequestContext? = nil,
        for sessionId: UUID?,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) -> Task<Bool, Never>? {
        let k = key(for: sessionId)
        let entry = drafts[k] ?? DraftEntry()
        guard entry.attachments.count < AttachmentStore.maxCount else {
            onToast("上传文件最多支持 \(AttachmentStore.maxCount) 个")
            return nil
        }
        let policy = AttachmentPolicy(settings: settings)
        do {
            try policy.validate(name: fileName, isImage: isImage, bytes: data.count)
        } catch {
            onToast(error.localizedDescription)
            return nil
        }

        let isOpenAIMode = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == .openai
        let openAICap = isOpenAIMode ? AIClient.openAIFileCapability(for: settings.effectiveBaseUrl) : .unknown
        if isOpenAIMode && !isImage && openAICap == .unsupported && !AIClient.canInlineTextFile(name: fileName, size: data.count) {
            onToast(AIClientError.openAIFilesUnsupported.localizedDescription)
            return nil
        }

        let token = beginFileRead(for: sessionId)
        let expectedContext = selectedContext ?? AttachmentRequestContext(settings: settings)
        return Task.detached(priority: .userInitiated) {
            do {
                let file: FileAttachment = try autoreleasepool {
                    let (saved, _) = try AttachmentStore.saveLocally(data: data, originalName: fileName, isImage: isImage)
                    return saved
                }
                let added = await MainActor.run { () -> Bool in
                    guard self.isReading(token) else { return false }
                    defer { self.finishFileRead(token) }
                    var current = self.drafts[k] ?? DraftEntry()
                    guard current.attachments.count < AttachmentStore.maxCount else {
                        onToast("上传文件最多支持 \(AttachmentStore.maxCount) 个")
                        return false
                    }
                    let activePolicy = AttachmentPolicy(settings: settings)
                    do { try activePolicy.validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size) }
                    catch { onToast(error.localizedDescription); return false }
                    let context = AttachmentRequestContext(settings: settings)
                    let openAICap = context.isOpenAI ? AIClient.openAIFileCapability(for: context.baseURL) : .unknown
                    if context.isOpenAI && !file.isImage && openAICap == .unsupported && !AIClient.canInlineTextFile(name: file.name, size: file.size) {
                        onToast(AIClientError.openAIFilesUnsupported.localizedDescription)
                        return false
                    }
                    if let assetId = sourcePhotoAssetId,
                       current.attachments.contains(where: { $0.sourcePhotoAssetId == assetId }) {
                        return false
                    }
                    guard settings.hasChatCredential, context == expectedContext else {
                        let reason = "当前渠道已改变，请确认后重试上传"
                        current.attachments.append(DraftAttachment(id: file.id, file: file, status: .failed(reason), sourcePhotoAssetId: sourcePhotoAssetId))
                        self.drafts[k] = current
                        onToast(reason)
                        return true
                    }
                    if settings.chatQuotaOrder.count > 1 || AIClient.shouldPrepareAttachmentLocally(file, in: context) {
                        current.attachments.append(DraftAttachment(id: file.id, file: file, status: .done, sourcePhotoAssetId: sourcePhotoAssetId))
                        self.drafts[k] = current
                    } else {
                        current.attachments.append(DraftAttachment(id: file.id, file: file, status: .uploading, sourcePhotoAssetId: sourcePhotoAssetId))
                        self.drafts[k] = current
                        self.uploadAttachment(fileId: file.id, file: file, draftKey: k, settings: settings, onToast: onToast)
                    }
                    return true
                }
                if !added, let copy = AttachmentStore.localURL(for: file) {
                    // Only a just-created UUID copy which was never published.
                    try? FileManager.default.removeItem(at: copy)
                }
                return added
            } catch {
                await MainActor.run {
                    self.finishFileRead(token)
                    AppLogStore.shared.record(.error, source: "attachment.save", message: ClientDiagnostics.failure(error))
                    onToast("读取附件失败：\(error.localizedDescription)")
                }
                return false
            }
        }
    }

    /// 对上传失败的草稿附件执行手动重试（在 OpenAI 兼容模式下自动清除该端点的 `/files` 不支持负缓存以便重新探测）。
    @discardableResult
    func retryAttachment(
        fileId: String,
        for sessionId: UUID?,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) -> Task<Void, Never>? {
        let k = key(for: sessionId)
        guard var entry = drafts[k],
              let idx = entry.attachments.firstIndex(where: { $0.id == fileId })
        else { return nil }
        guard settings.hasChatCredential else { onToast("请先选择可用渠道"); return nil }
        let file = entry.attachments[idx].file
        do { try AttachmentPolicy(settings: settings).validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size) }
        catch { onToast(error.localizedDescription); return nil }
        guard let url = AttachmentStore.localURL(for: file), FileManager.default.isReadableFile(atPath: url.path) else {
            onToast("附件「\(file.name)」原件不可用，请重新选择")
            return nil
        }
        let context = AttachmentRequestContext(settings: settings)
        if context.isOpenAI {
            // 用户手动重试时清空该端点的 unsupported 缓存，便于服务端刚上线 /files 时立即重探
            if AIClient.openAIFileCapability(for: context.baseURL) == .unsupported {
                AIClient.clearOpenAIFileCapability(for: context.baseURL)
            }
        }
        if settings.chatQuotaOrder.count > 1 || AIClient.shouldPrepareAttachmentLocally(file, in: context) {
            entry.attachments[idx].file.serverId = nil
            entry.attachments[idx].file.serverIdScope = nil
            entry.attachments[idx].status = .done
            drafts[k] = entry
            return nil
        }
        entry.attachments[idx].status = .uploading
        drafts[k] = entry
        return uploadAttachment(fileId: fileId, file: file, draftKey: k, settings: settings, onToast: onToast)
    }

    /// 从指定会话草稿移除目标附件（及同源相册资产副本），取消其上传任务并通知外部回收不再被任何草稿引用的本地文件。
    func removeAttachment(fileId: String, for sessionId: UUID?) {
        let k = key(for: sessionId)
        guard var entry = drafts[k] else { return }
        let asset = entry.attachments.first(where: { $0.id == fileId })?.sourcePhotoAssetId
        let removed = entry.attachments.filter { $0.id == fileId || (asset?.isEmpty == false && $0.sourcePhotoAssetId == asset) }
        let ids = Set(removed.map(\.id))
        entry.attachments.removeAll { ids.contains($0.id) }
        drafts[k] = entry
        discard(removed)
    }

    private func discard(_ attachments: [DraftAttachment]) {
        for (key, job) in uploads where drafts[key.draft]?.attachments.contains(where: { $0.id == key.file }) != true {
            job.task.cancel()
            uploads.removeValue(forKey: key)
        }
        let names = Set(attachments.compactMap { $0.file.localFileName })
        guard !names.isEmpty else { return }
        let retained = Set(drafts.values.flatMap { $0.attachments.compactMap { $0.file.localFileName } })
        let unused = names.subtracting(retained)
        if !unused.isEmpty { onDiscardFiles?(unused) }
    }

    @discardableResult
    private func uploadAttachment(
        fileId: String,
        file: FileAttachment,
        draftKey k: String,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) -> Task<Void, Never> {
        let key = UploadKey(draft: k, file: fileId)
        let ticket = UUID()
        let generation = settings.providerGeneration
        let context = AttachmentRequestContext(settings: settings)
        let baseUrl = context.baseURL
        uploads[key]?.task.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.uploads[key]?.ticket == ticket { self.uploads.removeValue(forKey: key) }
            }
            @MainActor func mayContinue() -> Bool {
                guard self.uploads[key]?.ticket == ticket else { return false }
                guard !Task.isCancelled, settings.hasActiveCredential,
                      AttachmentRequestContext(settings: settings) == context else {
                    self.markForRetry(key)
                    return false
                }
                return true
            }
            guard mayContinue() else { return }
            if AIClient.shouldPrepareAttachmentLocally(file, in: context) {
                guard var entry = self.drafts[k],
                      let idx = entry.attachments.firstIndex(where: { $0.id == fileId })
                else { return }
                entry.attachments[idx].file.serverId = nil
                entry.attachments[idx].file.serverIdScope = nil
                entry.attachments[idx].status = .done
                self.drafts[k] = entry
                return
            }
            do {
                let serverId = try await self.upload(file, context, settings.activeSecret)
                guard mayContinue(), var entry = self.drafts[k],
                      let idx = entry.attachments.firstIndex(where: { $0.id == fileId })
                else { return }
                entry.attachments[idx].file.serverId = serverId
                entry.attachments[idx].file.serverIdScope = context.scope
                entry.attachments[idx].status = .done
                self.drafts[k] = entry
            } catch {
                guard mayContinue(), var entry = self.drafts[k],
                      let idx = entry.attachments.firstIndex(where: { $0.id == fileId })
                else { return }
                if context.isOpenAI && AIClient.isOpenAIFilesEndpointUnsupportedError(error) {
                    AIClient.setOpenAIFileCapability(.unsupported, for: baseUrl)
                    if file.isImage || AIClient.canInlineTextFile(name: file.name, size: file.size) {
                        entry.attachments[idx].file.serverId = nil
                        entry.attachments[idx].file.serverIdScope = nil
                        entry.attachments[idx].status = .done
                        self.drafts[k] = entry
                        return
                    }
                    let msg = AIClientError.openAIFilesUnsupported.localizedDescription
                    entry.attachments[idx].status = .failed(msg)
                    self.drafts[k] = entry
                    onToast(msg)
                    return
                }
                if context.isStandardAnthropicProxy && AIClient.isOpenAIFilesEndpointUnsupportedError(error) {
                    if file.isImage || AIClient.canInlineAnthropicProxyDocument(file) {
                        entry.attachments[idx].file.serverId = nil
                        entry.attachments[idx].file.serverIdScope = nil
                        entry.attachments[idx].status = .done
                        self.drafts[k] = entry
                        return
                    }
                    let msg = AIClient.anthropicProxyFilesUnsupportedReason
                    entry.attachments[idx].status = .failed(msg)
                    self.drafts[k] = entry
                    onToast(msg)
                    return
                }
                let desc = AIClient.isUnsupportedFileTypeError(error)
                    ? "当前渠道不支持该文件格式或无法解析，请确认文件编码与类型后重试"
                    : error.localizedDescription
                entry.attachments[idx].status = .failed(desc)
                self.drafts[k] = entry
                AppLogStore.shared.record(.error, source: "attachment.upload", message: ClientDiagnostics.failure(error))
                onToast(desc.hasPrefix("附件上传失败") || desc.hasPrefix("上传失败") ? desc : "附件上传失败：\(desc)")
            }
        }
        uploads[key] = (ticket, generation, task)
        return task
    }
}
