import Foundation
import SwiftUI

/// One selection, one immutable image and at most one approved vision request.
/// Changing accounts, closing the editor, or replacing its contents invalidates the selection.
@MainActor
final class CharacterCardImporter: ObservableObject {
    struct EditorState: Equatable, Sendable {
        let id: UUID
        let fields: [String]
    }

    struct Editor: Sendable {
        let state: @MainActor @Sendable () -> EditorState
        let apply: @MainActor @Sendable (CharacterCardImportOutcome) -> Void
        let discard: @MainActor @Sendable (String) -> Void
    }

    struct Confirmation: Identifiable, Sendable {
        let id: UUID
        let channel: String
        let model: String
        let origin: String

        var disclosure: String {
            "未找到内嵌角色卡。确认后会将这张图片的完整画面（多帧仅首帧，可能缩小）发送到 \(channel)（\(origin)），由 \(model) 识别。图片中的所有可见文字和个人信息都可能被读取。不会附带原文件名、其他图片或聊天记录。可能消耗该渠道额度或产生费用，已发送的内容无法撤回。"
        }

        @MainActor
        fileprivate init?(id: UUID, settings: SettingsStore) {
            guard settings.hasActiveCredential,
                  let url = URLComponents(string: settings.effectiveBaseUrl),
                  let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                  let host = url.host, !host.isEmpty else { return nil }
            self.id = id
            channel = settings.isUsingRankAIFree ? "RankAI（RankChord 账号）"
                : settings.isUsingDeepSeekAccount ? "DeepSeek 账号" : "当前自定义 API"
            model = settings.effectiveModel(thinkingEnabled: false)
            origin = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
        }
    }

    typealias Validate = @MainActor @Sendable () throws -> Void
    typealias Recognize = @Sendable (CharacterLLMConfig, Data, @escaping Validate) async throws -> ImportedCharacterDraft?
    private struct Selection: Sendable {
        let id = UUID()
        let provider: UUID
        let account: UUID
        let editor: EditorState
    }

    @Published private(set) var confirmation: Confirmation?
    @Published private(set) var progress = ""
    var isBusy: Bool { !progress.isEmpty || confirmation != nil }
    private var selection: Selection?
    private var picture: Data?
    private var task: Task<Void, Never>?
    private let recognize: Recognize
    private let stage: @Sendable (Data) -> String?

    init(
        recognize: @escaping Recognize = { config, image, validate in
            try await CharacterCreationService.extractCharacterCardFromImage(
                config: config, image: image, validate: validate
            )
        },
        stage: @escaping @Sendable (Data) -> String? = { CharacterStudioStore.saveAvatarImageData($0) }
    ) {
        self.recognize = recognize
        self.stage = stage
    }

    func cancel() {
        task?.cancel()
        clear()
    }

    private func clear() {
        selection = nil
        picture = nil
        confirmation = nil
        progress = ""
        task = nil
    }

    @discardableResult
    func select(_ url: URL, settings: SettingsStore, editor: Editor) -> Task<Void, Never> {
        cancel()
        let request = Selection(provider: settings.providerGeneration, account: settings.rankChordGeneration,
                                editor: editor.state())
        selection = request
        progress = "正在本机解析角色卡…"
        let work = Task { [weak self] in
            let source = await Task.detached(priority: .userInitiated) {
                CharacterCardSource.read(from: url)
            }.value
            guard let self, self.check(request, settings, editor) else { return }
            switch source {
            case .local(let draft, let avatar):
                await self.apply(draft, avatar: avatar, vision: false, request, settings, editor)
            case .image(let image):
                guard let confirmation = Confirmation(id: request.id, settings: settings) else {
                    self.fail("未找到内嵌角色卡。请先登录或配置可用的识图渠道。", editor)
                    return
                }
                self.picture = image
                self.confirmation = confirmation
                self.progress = ""
                self.task = nil
            case .failure(let message):
                self.fail(message, editor)
            }
        }
        task = work
        return work
    }

    @discardableResult
    func approve(_ id: UUID, settings: SettingsStore, editor: Editor) -> Task<Void, Never>? {
        guard let request = selection, request.id == id, confirmation?.id == id, let image = picture,
              check(request, settings, editor), settings.hasActiveCredential else { return nil }
        // Consume before launching any asynchronous work, including a second button action.
        confirmation = nil
        picture = nil
        progress = "正在识别图片中的角色设定…"
        let config = CharacterLLMConfig.from(settings)
        let validate: Validate = { [weak self] in
            guard let self, self.check(request, settings, editor), settings.hasActiveCredential else {
                throw CancellationError()
            }
        }
        let work = Task { [weak self] in
            guard let self else { return }
            do {
                try validate()
                let draft = try await self.recognize(config, image, validate)
                try validate()
                guard let draft else {
                    self.fail("未从图片中识别出有效的角色设定，请换一张清晰截图重试。", editor)
                    return
                }
                await self.apply(draft, avatar: image, vision: true, request, settings, editor)
            } catch {
                guard self.check(request, settings, editor) else { return }
                self.fail("图片识别未完成，请检查当前渠道是否支持识图。", editor)
            }
        }
        task = work
        return work
    }

    private func check(_ request: Selection, _ settings: SettingsStore, _ editor: Editor) -> Bool {
        guard selection?.id == request.id else { return false }
        guard !Task.isCancelled, settings.providerGeneration == request.provider,
              settings.rankChordGeneration == request.account, editor.state() == request.editor else {
            cancel()
            return false
        }
        return true
    }

    private func fail(_ message: String, _ editor: Editor) {
        clear()
        editor.apply(.failure(message))
    }

    private func apply(_ draft: ImportedCharacterDraft, avatar: Data?, vision: Bool,
                       _ request: Selection, _ settings: SettingsStore, _ editor: Editor) async {
        var path: String?
        if let avatar {
            let save = stage
            path = await Task.detached(priority: .userInitiated) { save(avatar) }.value
        }
        guard check(request, settings, editor) else {
            if let path { editor.discard(path) }
            return
        }
        clear()
        editor.apply(.success(draft: draft, savedAvatarPath: vision ? nil : path,
                              candidateAvatarPath: vision ? path : nil))
    }
}
