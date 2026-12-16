import Foundation

struct AttachmentDeliveryError: LocalizedError {
    let fileName: String
    let reason: String
    var errorDescription: String? { "附件「\(fileName)」未发送，\(reason)" }

    /// Only explicit file refusals may restore a consumed draft. Timeouts and
    /// generic network errors do not establish whether a request was accepted.
    static func rejection(_ error: Error, current: [FileAttachment]) -> Self? {
        if let delivery = error as? Self { return delivery }
        guard let client = error as? AIClientError, !current.isEmpty else { return nil }
        let files: [FileAttachment]
        let reason: String
        switch client {
        case .openAIModelFileUnsupported, .openAIFileBlockRejected, .openAIFilesUnsupported:
            files = current
            reason = "当前模型不接受该附件，请切换渠道或移除后重试"
        case .invalidatedFiles(let ids, _):
            files = current.filter { file in file.serverId.map(ids.contains) == true }
            reason = "文件引用已失效，请重新选择"
        case .tooManyImages(let cap, _):
            files = Array(current.filter(\.isImage).dropFirst(max(0, cap)))
            reason = "本轮图片数量超过渠道限制"
        default:
            return nil
        }
        guard !files.isEmpty else { return nil }
        return Self(fileName: files.map(\.name).joined(separator: "、"), reason: reason)
    }
}

/// Upload, inline and model expansion limits have different meanings. Only the
/// regular-file upload limit changes for the verified RankAI HTTPS origin.
struct AttachmentPolicy: Equatable, Sendable {
    static let mib = 1_048_576
    static let standard = AttachmentPolicy(baseURL: "", useAccount: false)
    private let isRankAI: Bool

    init(baseURL: String, useAccount: Bool) {
        let url = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        isRankAI = !useAccount && url?.scheme?.lowercased() == "https"
            && url?.host?.lowercased() == "api.rankai.rankchord.com"
            && (url?.port == nil || url?.port == 443) && url?.user == nil && url?.password == nil
    }

    @MainActor init(settings: SettingsStore) {
        self.init(baseURL: settings.effectiveBaseUrl, useAccount: settings.isUsingDeepSeekAccount)
    }

    func byteLimit(name: String, isImage: Bool) -> Int {
        if isRankAI, !isImage, AttachmentStore.isRegularChatFile(name) { return 50 * Self.mib }
        return (AttachmentStore.uploadPurpose(fileName: name, isImage: isImage) == "user_data"
                ? AttachmentStore.maxUserDataSizeMB : AttachmentStore.maxSizeMB) * Self.mib
    }

    func validate(name: String, isImage: Bool, bytes: Int) throws {
        let limit = byteLimit(name: name, isImage: isImage)
        guard bytes > 0 else { throw AttachmentDeliveryError(fileName: name, reason: "文件为空，请重新选择") }
        guard bytes <= limit else {
            throw AttachmentDeliveryError(fileName: name, reason: "当前渠道单文件上限为 \(limit / Self.mib) MiB")
        }
    }

    /// Draft files are already normalized locally. Keep the original image picker
    /// limit independent of the size that can be expanded as a vision input.
    func validateForDelivery(name: String, isImage: Bool, bytes: Int) throws {
        try validate(name: name, isImage: isImage, bytes: bytes)
        if isRankAI && isImage && bytes > 20 * Self.mib {
            throw AttachmentDeliveryError(fileName: name, reason: "处理后的图片超过 RankAI 单图展开上限 20 MiB，请缩小图片后重试")
        }
    }

    /// Some document providers do not report a size. Bound reads even when
    /// metadata is missing or the source grows between selection and copying.
    func read(_ url: URL, name: String, isImage: Bool, tighterLimit: Int? = nil) throws -> Data {
        let limit = min(byteLimit(name: name, isImage: isImage), tighterLimit ?? Int.max)
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            try validate(name: name, isImage: isImage, bytes: size)
            guard size <= limit else { throw AttachmentDeliveryError(fileName: name, reason: "超出本轮附件内联预算") }
        }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let count = min(256 * 1024, limit - data.count + 1)
            guard let chunk = try reader.read(upToCount: count), !chunk.isEmpty else { break }
            data.append(chunk)
            try validate(name: name, isImage: isImage, bytes: data.count)
            guard data.count <= limit else { throw AttachmentDeliveryError(fileName: name, reason: "超出本轮附件内联预算") }
        }
        try validate(name: name, isImage: isImage, bytes: data.count)
        return data
    }
}

struct AttachmentRequestContext: Equatable, Sendable {
    let apiProtocol: ApiProtocol
    let useAccount: Bool
    let baseURL: String
    let scope: String
    let model: String
    // The same endpoint and key can be selected again after a logout.
    private let generation: UUID?
    var isOpenAI: Bool { !useAccount && apiProtocol == .openai }
    var isGemini: Bool { !useAccount && apiProtocol == .gemini }
    var policy: AttachmentPolicy { AttachmentPolicy(baseURL: baseURL, useAccount: useAccount) }

    init(apiProtocol: ApiProtocol, useAccount: Bool, baseURL: String, secret: String, model: String,
         generation: UUID? = nil) {
        self.generation = generation
        self.apiProtocol = apiProtocol
        self.useAccount = useAccount
        self.baseURL = baseURL
        self.model = model
        self.scope = AIClient.providerScope(apiProtocol: apiProtocol, useAccount: useAccount, baseUrl: baseURL, secret: secret)
    }

    @MainActor init(settings: SettingsStore) {
        self.init(apiProtocol: settings.effectiveProtocol, useAccount: settings.isUsingDeepSeekAccount,
                  baseURL: settings.effectiveBaseUrl, secret: settings.activeSecret, model: settings.effectiveModel,
                  generation: settings.providerGeneration)
    }
}

/// Imported archives can repeat file IDs. A successful upload may update only the
/// exact original in the active request, never a similarly named sibling branch.
struct AttachmentUploadKey: Hashable {
    let id: String
    let local: String?
    let serverId: String?
    let scope: String?

    init(_ file: FileAttachment) {
        id = file.id
        local = file.localFileName
        serverId = file.serverId
        scope = file.serverIdScope
    }

    static func applying(
        _ uploaded: [Self: String], scope: String, to message: ChatMessage
    ) -> ChatMessage {
        var updated = message
        for i in updated.files.indices {
            if let serverId = uploaded[Self(updated.files[i])] {
                updated.files[i].serverId = serverId
                updated.files[i].serverIdScope = scope
            }
        }
        return updated
    }
}

enum AttachmentRecovery {
    static func changesReference(_ id: String, replacing file: FileAttachment) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed == id && id != file.serverId
    }

    /// The transport has already intersected the error with IDs in its serialized
    /// body. Require one unambiguous local source per ID in this projected branch.
    static func candidates(
        targetIDs: Set<String>, projectedFiles: [FileAttachment], scope: String,
        isReadable: (FileAttachment) -> Bool
    ) -> [FileAttachment] {
        var files: [String: FileAttachment] = [:]
        for file in projectedFiles {
            guard let id = file.serverId, targetIDs.contains(id), file.serverIdScope == scope else { continue }
            guard let local = file.localFileName, !local.isEmpty, isReadable(file) else { return [] }
            if let previous = files[id], previous.localFileName != local { return [] }
            files[id] = file
        }
        guard files.count == targetIDs.count else { return [] }
        return files.values.sorted { $0.id < $1.id }
    }
}
