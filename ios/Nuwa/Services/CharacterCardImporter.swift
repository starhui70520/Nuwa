/// 模块职责：角色卡导入会话与单次授权 AI 视觉识图状态机（`CharacterCardImporter`），协调本地零网络角色卡解析、无内嵌卡纯图片的外发隐私告知确认以及识别结果的原子回填或孤儿头像清理。
/// 调用链与依赖：由角色编辑页驱动 `select(_:settings:editor:)` 与 `approve(_:settings:editor:)`，底层调用 `CharacterCardSource.read`、`CharacterCreationService.extractCharacterCardFromImage` 及 `CharacterStudioStore.saveAvatarImageData`。
/// 核心约束与不变量：每次文件选择绑定唯一的 `(providerGeneration, rankChordGeneration, EditorState)` 快照；一旦未经内嵌卡命中的普通图片需要调用云端视觉模型，必须先生成明确列出目标渠道名称、域名与模型名的 `Confirmation` 征得用户一次性确认；在解析、上传或识图任一异步阶段，只要用户切换账号/渠道、关闭编辑器或改动表单字段，`check(...)` 必须立即中止任务并调用 `editor.discard` 回收已暂存的头像文件。

import Foundation
import SwiftUI

/// One selection, one immutable image and at most one approved vision request.
/// Changing accounts, closing the editor, or replacing its contents invalidates the selection.
@MainActor
final class CharacterCardImporter: ObservableObject {
    /// 角色编辑表单快照，用于检测异步导入期间用户是否手动修改过表单或切换了编辑目标。
    struct EditorState: Equatable, Sendable {
        let id: UUID
        let fields: [String]
    }

    /// 宿主角色编辑器注入的读取快照、应用导入结果及丢弃暂存头像回调组。
    struct Editor: Sendable {
        let state: @MainActor @Sendable () -> EditorState
        let apply: @MainActor @Sendable (CharacterCardImportOutcome) -> Void
        let discard: @MainActor @Sendable (String) -> Void
    }

    /// 触发云端 AI 视觉识图前向用户展示的隐私与计费知情确认模型（锁定目标渠道名、模型名与服务器 Origin）。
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

    /// 取消当前正在进行的解析或识图任务并清空待确认图片与进度状态。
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

    /// 启动角色卡文件导入：先在后台线程尝试本地离线解析 PNG / CHARX / JSON 角色卡；若仅解析为普通图片则挂起并生成一次性云端识图确认请求。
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

    /// 用户明确同意隐私告知后消费一次性确认令牌（防双击重入），向锁定的视觉模型发起角色设定提取请求并在落盘前后持续校验编辑上下文未变。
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
