import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 模块职责：集中实现角色工坊（Character Studio）与多角色创作项目（Creation Project）的全套 SwiftUI 界面组件，包括 1v1 角色气泡与打字指示器、创作会话输入栏快捷 `@角色`/世界书条、导演 `<call_character>` 子调用折叠卡片、角色名册与双轨记忆/二阶导卡编辑器（`CharacterStudioSheet`），以及创作项目/世界书/信息迷雾检索沙盒面板（`CreationGroupWorldbookSheet`）。
/// 调用链与依赖：上游由 `ChatView`、`ChatTimeline` 及 `SessionDrawerView` 挂载与弹出；下游依赖 `CharacterStudioStore`、`CharacterCreationService`、`CharacterCardImporter`、`SettingsStore`、`StudioSubmission` / `StudioDrafts`、`MarkdownMessageView` 与 `AvatarFiles`。
/// 核心约束：
/// 1. 头像暂存防泄漏：在角色编辑器中选取或导卡生成的本地头像先登记入 `stagedAvatars`，仅在表单成功保存且期间字段未被并发篡改（`submitted == cardEditorState`）时正式提交，取消返回或面板关闭时立即回收未提交头像。
/// 2. 二阶导卡隐私门控：PNG/JSON/CHARX 优先在设备本地零网络解析；仅当纯图片无内嵌元数据需走视觉大模型识图时，必须暂停并弹出 `cardVisionConfirmation` 获取“仅本次发送并识别”显式确认，且一旦账号/渠道代数或表单内容在途变更即刻取消导卡任务。
/// 3. 异步表单防误关：项目、记忆与世界书保存统一通过 `StudioSubmission` 跟踪挂起票据，仅在落库完成瞬间表单与提交快照一致时才自动清空输入框或收起子表单。

// MARK: - Cached Character Avatar Image Loader

/// 角色本地自定义头像内存缓存（容量上限 48 张 `UIImage`，避免消息流与角色列表滚动时重复磁盘解码）。
private enum CharacterAvatarCache {
    static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 48
        return c
    }()

    static func load(path: String?) -> UIImage? {
        let files = AvatarFiles(directory: CharacterStudioStore.avatarsDirectory)
        guard let url = files.existingURL(path) else { return nil }
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let img = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}

/// 圆形角色头像徽章组件：优先展示本地缓存头像图片，缺失时回退至预设渐变底色与角色名首字徽标。
struct CharacterAvatarBadgeView: View {
    let name: String
    let preset: CharacterAvatarPreset
    let avatarUri: String?
    var size: CGFloat = 38

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: preset.gradientColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            if let img = CharacterAvatarCache.load(path: avatarUri) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                let firstChar = name.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? preset.badgeGlyph
                Text(firstChar)
                    .font(.system(size: max(11, size * 0.42), weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.8))
    }
}

// MARK: - 1v1 Character IM Chat Bubble & Typing Indicator

/// 1v1 角色沉浸单聊模式下的三点呼吸打字指示气泡（支持附带实时联网搜索状态提示）。
struct CharacterTypingDotsBubbleView: View {
    let searchStatusLabel: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale
    @State private var phase: Int = 0

    private let timer = Timer.publish(every: 0.34, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 8) {
            if let label = searchStatusLabel, !label.isEmpty {
                Image(systemName: "globe")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.nuwaBrandText)
                Text(label)
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .lineLimit(1)
            }
            HStack(spacing: 4.5) {
                ForEach(0..<3, id: \.self) { idx in
                    Circle()
                        .fill(Color.nuwaLabelSecondary.opacity(phase == idx ? 0.92 : 0.34))
                        .frame(width: 6.5, height: 6.5)
                        .offset(y: phase == idx ? -2.2 : 0)
                        .animation(.easeInOut(duration: 0.28), value: phase)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            colorScheme == .dark ? Color(white: 1.0, opacity: 0.09) : Color(red: 0.95, green: 0.96, blue: 0.98),
            in: NuwaUnevenRoundedRectangle(
                topLeadingRadius: 6,
                bottomLeadingRadius: 18,
                bottomTrailingRadius: 18,
                topTrailingRadius: 18
            )
        )
        .onReceive(timer) { _ in
            phase = (phase + 1) % 3
        }
        .accessibilityIdentifier("nuwa.character.typingBubble")
    }
}

/// 1v1 角色沉浸单聊模式下的助手消息行：按分段语义将流式回复拆分为多条连续 IM 聊天气泡并联动分段打字动画、联网引用及重试菜单。
struct CharacterIMMessageRowView: View {
    let message: ChatMessage
    let reply: ReplyPresentation
    let character: CharacterCard?
    let fontSize: Double
    let locale: AppLocale
    let isLast: Bool
    let isGenerating: Bool
    let searchBlinkQuery: String?
    let searchBlinkToken: Int
    let onTapAvatar: () -> Void
    let onCopyText: (String) -> Void
    var onSelectText: (String) -> Void = { _ in }
    let onRetry: () -> Void
    let onOpenSources: ([WebSearchResultItem], Int?) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    private var liveSearchLabel: String? {
        guard message.isStreaming else { return nil }
        for step in reply.steps.reversed() {
            switch step.body {
            case .search(let s) where s.status == .active:
                let q = s.queries.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                    .map { String($0.prefix(14)) }
                if locale == .enUS {
                    return q.map { "Searching \"\($0)\"" } ?? "Searching web"
                } else {
                    return q.map { "正在搜索「\($0)」" } ?? "正在搜索网页"
                }
            case .pages(_, let items) where items.contains(where: { $0.status == .active }):
                return locale == .enUS ? "Reading pages" : "正在查阅网页"
            default:
                continue
            }
        }
        return nil
    }

    private var bubbleFill: Color {
        colorScheme == .dark
            ? Color(white: 1.0, opacity: 0.085)
            : Color(red: 0.955, green: 0.962, blue: 0.978)
    }

    var body: some View {
        let staged = CharacterCreationService.splitStreamingCharacterBubbles(reply.answer, isStreaming: message.isStreaming)
        let bubbles: [String] = {
            var arr = staged.committedBubbles
            if let active = staged.activeBubble, !active.isEmpty { arr.append(active) }
            return arr
        }()
        let searchLabel = liveSearchLabel
        let showTyping = message.isStreaming && (staged.showTypingIndicator || searchLabel != nil || bubbles.isEmpty)

        HStack(alignment: .top, spacing: 10) {
            Button(action: onTapAvatar) {
                CharacterAvatarBadgeView(
                    name: character?.name ?? "角",
                    preset: character?.avatarPreset ?? .inkSword,
                    avatarUri: character?.avatarUri,
                    size: 34
                )
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.92))
            .accessibilityIdentifier("nuwa.character.chatAvatarButton")
            .accessibilityLabel(character?.name ?? "角色卡")

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(bubbles.enumerated()), id: \.offset) { idx, segment in
                    let isStreamingTail = message.isStreaming && staged.activeBubble != nil && idx == bubbles.count - 1
                    MarkdownMessageView(
                        text: segment,
                        citations: reply.citations,
                        searchSources: reply.sources,
                        fontSize: fontSize,
                        isStreaming: isStreamingTail,
                        searchBlinkQuery: searchBlinkQuery,
                        searchBlinkToken: searchBlinkToken,
                        onCopyCode: { onCopyText($0) },
                        onTapCitation: { num in
                            let panelList = reply.sources.isEmpty ? reply.results : reply.sources
                            guard !panelList.isEmpty else { return }
                            onOpenSources(panelList, num)
                        }
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        bubbleFill,
                        in: NuwaUnevenRoundedRectangle(
                            topLeadingRadius: idx == 0 ? 6 : 16,
                            bottomLeadingRadius: 18,
                            bottomTrailingRadius: 18,
                            topTrailingRadius: 18
                        )
                    )
                    .contextMenu {
                        Button {
                            onCopyText(segment)
                        } label: {
                            Label(L10n.t("copy", locale: locale), systemImage: "doc.on.doc")
                        }
                        Button {
                            onSelectText(segment)
                        } label: {
                            Label(L10n.t("selectText", locale: locale), systemImage: "selection.pin.in.out")
                        }
                        if !isGenerating && message.parentId != nil {
                            Button {
                                onRetry()
                            } label: {
                                Label(locale == .enUS ? "Regenerate" : "重新生成", systemImage: "arrow.clockwise")
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("nuwa.character.imBubble")
                }

                if showTyping {
                    CharacterTypingDotsBubbleView(searchStatusLabel: searchLabel)
                }

                if !message.isStreaming && !reply.results.isEmpty {
                    SearchSourcesButton(items: reply.results, locale: locale) {
                        onOpenSources(reply.results, nil)
                    }
                    .padding(.top, 2)
                }

                if let err = message.errorMessage, !err.isEmpty {
                    HStack(spacing: 8) {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(.red)
                        if !isGenerating && message.parentId != nil {
                            Button(locale == .enUS ? "Retry" : "重试", action: onRetry)
                                .font(NuwaFont.captionMedium(fontScale))
                                .foregroundStyle(Color.nuwaBrandText)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 26)
        }
    }
}

// MARK: - Creation Session Composer Strip (Shown ONLY in Creation Project Mode)

/// 创作项目会话专属的输入栏顶部横向快捷条：提供世界书入口按钮及参演角色一键 `@提及` 胶囊。
struct ActiveCreationComposerStripView: View {
    let group: CreationGroup
    let cast: [CharacterCard]
    let onMentionCharacter: (String) -> Void
    let onOpenWorldbook: () -> Void

    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                Button(action: onOpenWorldbook) {
                    HStack(spacing: 5) {
                        Image(systemName: "book.closed")
                            .font(.system(size: 12, weight: .semibold))
                        Text(group.name)
                            .font(NuwaFont.badge(fontScale))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.nuwaBrandText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.nuwaBrand.opacity(0.12), in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))

                ForEach(cast) { card in
                    Button {
                        onMentionCharacter(card.name)
                    } label: {
                        HStack(spacing: 5) {
                            CharacterAvatarBadgeView(
                                name: card.name,
                                preset: card.avatarPreset,
                                avatarUri: card.avatarUri,
                                size: 18
                            )
                            Text("@\(card.name)")
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(Color.nuwaLabelPrimary)
                                .lineLimit(1)
                        }
                        .padding(.leading, 5)
                        .padding(.trailing, 10)
                        .padding(.vertical, 5)
                        .background(Color.nuwaControlFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.nuwaControlBorder, lineWidth: 0.7))
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .accessibilityIdentifier("nuwa.creation.composerStrip")
    }
}

// MARK: - Creation Director `<call_character>` Invocation Cards

/// 创作导演主回复下方的 `<call_character>` 角色接口调用时间线折叠卡片（展示耗时、召回记忆/词条数、角色原话及手动提炼至角色记忆入口）。
struct CharacterInvocationTimelineView: View {
    let records: [CharacterInvocationRecord]
    let mayExtractMemory: Bool
    let extractingCharacterId: String?
    let onExtractMemory: (CharacterInvocationRecord) -> Void

    @State private var expandedIds: Set<String> = []
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(records) { rec in
                let isExpanded = expandedIds.contains(rec.id) || rec.status == .streaming
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            if expandedIds.contains(rec.id) {
                                expandedIds.remove(rec.id)
                            } else {
                                expandedIds.insert(rec.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            CharacterAvatarBadgeView(
                                name: rec.characterName,
                                preset: rec.avatarPreset,
                                avatarUri: rec.avatarUri,
                                size: 24
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text("角色接口 · \(rec.characterName)")
                                        .font(NuwaFont.captionMedium(fontScale))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .lineLimit(1)
                                    if rec.status == .streaming {
                                        ProgressView().controlSize(.mini)
                                    } else if let ms = rec.elapsedMs {
                                        Text(String(format: "%.1fs", Double(ms) / 1000.0))
                                            .font(NuwaFont.badge(fontScale).monospacedDigit())
                                            .foregroundStyle(Color.nuwaLabelTertiary)
                                    }
                                }
                                if rec.recalledMemoriesUsed > 0 || !rec.triggeredLoreTitles.isEmpty {
                                    Text("记忆 \(rec.recalledMemoriesUsed) 条 · 词条 \(rec.triggeredLoreTitles.count) 条")
                                        .font(NuwaFont.badge(fontScale))
                                        .foregroundStyle(Color.nuwaLabelTertiary)
                                }
                            }
                            Spacer(minLength: 4)
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.nuwaLabelTertiary)
                        }
                    }
                    .buttonStyle(.plain)

                    if isExpanded && !rec.characterReply.isEmpty {
                        Text(rec.characterReply)
                            .font(NuwaFont.sublabel(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 2)

                        if mayExtractMemory && rec.status == .done {
                            HStack {
                                Text("使用当前模型，可能计费")
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelSecondary)
                                Spacer()
                                let busy = extractingCharacterId == rec.characterId
                                Button {
                                    onExtractMemory(rec)
                                } label: {
                                    HStack(spacing: 4) {
                                        if busy {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            Image(systemName: "sparkles")
                                                .font(.system(size: 11, weight: .semibold))
                                        }
                                        Text(busy ? "提炼中…" : "提炼至角色记忆")
                                            .font(NuwaFont.badge(fontScale))
                                    }
                                    .foregroundStyle(Color.nuwaBrandText)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Color.nuwaBrand.opacity(0.11), in: Capsule())
                                }
                                .disabled(busy)
                            }
                        }
                    }
                }
                .padding(11)
                .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.7))
            }
        }
    }
}

// MARK: - Reusable iOS 15+ Multi-line Input Box

/// 兼容 iOS 15（`NuwaLegacyMultilineTextField`）与 iOS 16+（纵向自适应 `TextField`）的工坊多行圆角输入框。
private struct StudioMultilineInput: View {
    let placeholder: String
    @Binding var text: String
    var minLines: Int = 3
    var maxLines: Int = 8
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                TextField(placeholder, text: $text, axis: .vertical)
                    .lineLimit(minLines...maxLines)
                    .font(NuwaFont.control(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
            } else {
                NuwaLegacyMultilineTextField(
                    placeholder: placeholder,
                    text: $text,
                    uiFont: UIFont.systemFont(ofSize: 15 * fontScale),
                    minLines: minLines,
                    maxLines: maxLines
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75))
    }
}

/// 工坊统一风格的单行圆角文本输入框。
private struct StudioSingleLineInput: View {
    let placeholder: String
    @Binding var text: String
    var accessibilityId: String? = nil
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        let field = TextField(placeholder, text: $text)
            .font(NuwaFont.control(fontScale))
            .foregroundStyle(Color.nuwaLabelPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75))
        if let accessibilityId {
            field.accessibilityIdentifier(accessibilityId)
        } else {
            field
        }
    }
}

// MARK: - Character Studio Sheet (Roster + Editor + Dual-Track Memories + 2-Tier Card Import)

/// 角色工坊主半屏/全屏面板：集成角色名册搜索、角色人设编辑、双轨角色记忆增删置顶与会话提炼，以及本机优先 + AI 识图二次确认的角色卡导入流程。
struct CharacterStudioSheet: View {
    @ObservedObject var studioStore: CharacterStudioStore
    @ObservedObject var settings: SettingsStore
    let initialEditingCharacter: CharacterCard?
    let createNewImmediately: Bool
    let attachToGroupIdOnSave: String?
    let hasActiveSessionMessages: Bool
    let onStartCharacterChat: (String) -> Void
    let onExtractMemories: (String) -> Void
    let onDeleteCharacter: (String) -> Void
    let onToast: (String) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    @State private var editingCardId: String?
    @State private var isCreatingNew: Bool = false
    @State private var rosterSearch: String = ""

    // Editor Form State
    @State private var draftId: String = UUID().uuidString
    @State private var draftName: String = ""
    @State private var draftAliases: String = ""
    @State private var draftPersona: String = ""
    @State private var draftGreeting: String = ""
    @State private var draftAvatarPreset: CharacterAvatarPreset = .inkSword
    @State private var draftAvatarUri: String? = nil
    @State private var stagedAvatars: Set<String> = []
    @State private var avatarDraft = UUID()
    @State private var localNewMemories: [CharacterMemoryEntry] = []

    @State private var initializedEditor = false
    @State private var memoryDrafts: [String: StudioMemoryDraft] = [:]
    @State private var memorySaves: [String: StudioSubmission<StudioMemoryDraft>] = [:]

    private var memoryInput: Binding<StudioMemoryDraft> {
        let owner = draftId
        return Binding(get: { memoryDrafts[owner] ?? StudioMemoryDraft() }, set: { memoryDrafts[owner] = $0 })
    }

    // Two-Tier Card Import State
    @State private var showAvatarPicker: Bool = false
    @State private var avatarRead: UUID?
    @State private var showCardImporter: Bool = false
    @State private var cardPickerOwner: UUID?
    @StateObject private var cardImporter = CharacterCardImporter()
    private var cardImportRunning: Bool { cardImporter.isBusy }
    @State private var savingCard = false
    @State private var editorVisible = false
    @State private var cardImportNotice: String? = nil
    @State private var cardImportError: String? = nil
    @State private var candidateScreenshotAvatarPath: String? = nil
    @State private var importedAltGreetings: [String] = []
    @State private var importedEmbeddedLore: [WorldbookEntry] = []
    @State private var importedLoreName: String = ""
    @State private var includeImportedLoreOnSave: Bool = true
    @State private var confirmDeleteCharacter: CharacterCard? = nil

    private var sheetBg: Color {
        colorScheme == .dark ? Color(red: 21 / 255, green: 21 / 255, blue: 23 / 255) : Color(red: 245 / 255, green: 246 / 255, blue: 249 / 255)
    }

    private var inEditorMode: Bool {
        isCreatingNew || editingCardId != nil
    }

    private var liveEditingCard: CharacterCard? {
        guard let id = editingCardId else { return nil }
        return studioStore.characterById(id)
    }

    private var displayedMemories: [CharacterMemoryEntry] {
        if isCreatingNew { return localNewMemories }
        return liveEditingCard?.memories ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            if inEditorMode {
                editorHeader
                    .disabled(savingCard)
                Divider().opacity(0.35)
                ScrollView {
                    editorContent
                        .disabled(savingCard)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }
                .clipped()
                .nuwaScrollDismissesKeyboardInteractively()
            } else {
                rosterHeader
                Divider().opacity(0.35)
                ScrollView {
                    rosterContent
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }
                .clipped()
                .nuwaScrollDismissesKeyboardInteractively()
            }
        }
        .background(sheetBg.ignoresSafeArea())
        .onAppear {
            editorVisible = true
            guard !initializedEditor else { return }
            initializedEditor = true
            if let initial = initialEditingCharacter {
                loadCardIntoDraft(initial)
                editingCardId = initial.id
                isCreatingNew = false
            } else if createNewImmediately {
                resetDraftForNew()
                isCreatingNew = true
            }
        }
        .onDisappear {
            editorVisible = false
            cardImporter.cancel()
            if !savingCard && !showAvatarPicker && !showCardImporter { discardUncommittedAvatars() }
        }
        .nuwaOnChange(of: settings.providerGeneration) { _ in invalidateCardRoute() }
        .nuwaOnChange(of: settings.rankChordGeneration) { _ in invalidateCardRoute() }
        .nuwaOnChange(of: cardEditorState) { _ in
            guard cardImporter.isBusy else { return }
            cardImporter.cancel()
            cardImportError = "角色资料已修改，本次导入已取消。"
        }
        .sheet(isPresented: $showAvatarPicker) {
            NuwaLegacyPhotoPicker(selectionLimit: 1) {
                let expected = avatarDraft
                let read = UUID()
                avatarRead = read
                return PhotoSelection(receive: { data, _, _ in
                    guard expected == avatarDraft, avatarRead == read else { return }
                    if let savedPath = CharacterStudioStore.saveAvatarImageData(data) {
                        stagedAvatars.insert(savedPath)
                        draftAvatarUri = savedPath
                    } else { onToast("头像保存失败，请重新选择") }
                }, failed: { _ in
                    if avatarRead == read { onToast("头像读取失败，请重新选择") }
                }, finish: {
                    if avatarRead == read { avatarRead = nil }
                })
            }
        }
        .background {
            Color.clear
                .frame(width: 0, height: 0)
                .fileImporter(
                    isPresented: $showCardImporter,
                    allowedContentTypes: [.png, .jpeg, .image, .json, .zip, .data],
                    allowsMultipleSelection: false
                ) { result in
                    switch result {
                    case .success(let urls):
                        guard inEditorMode, cardPickerOwner == avatarDraft, let url = urls.first else { return }
                        cardPickerOwner = nil
                        triggerCardImport(url)
                    case .failure(let err):
                        cardImportError = "选择文件失败：\(err.localizedDescription)"
                    }
                }
        }
        .alert("删除角色卡", isPresented: Binding(
            get: { confirmDeleteCharacter != nil },
            set: { if !$0 { confirmDeleteCharacter = nil } }
        )) {
            Button("取消", role: .cancel) { confirmDeleteCharacter = nil }
            Button("删除", role: .destructive) {
                if let target = confirmDeleteCharacter {
                    discardUncommittedAvatars()
                    onDeleteCharacter(target.id)
                    if editingCardId == target.id {
                        if initialEditingCharacter != nil {
                            onDismiss()
                        } else {
                            editingCardId = nil
                        }
                    }
                }
                confirmDeleteCharacter = nil
            }
        } message: {
            Text("删除后将一并清除该角色的记忆与专属单聊记录，且不可恢复。")
        }
    }

    // MARK: Roster Views

    private var rosterHeader: some View {
        HStack(spacing: 10) {
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .frame(width: 34, height: 34)
                    .nuwaGlass(in: Circle(), interactive: true)
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
            .accessibilityIdentifier("nuwa.characterStudio.closeButton")

            Text("角色卡")
                .font(NuwaFont.navTitle(fontScale))
                .foregroundStyle(Color.nuwaLabelPrimary)
            Spacer()

            Button {
                resetDraftForNew()
                isCreatingNew = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .bold))
                    Text("新建角色")
                        .font(NuwaFont.captionMedium(fontScale))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(Color.nuwaBrand, in: Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
            .accessibilityIdentifier("nuwa.characterStudio.createButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var rosterContent: some View {
        let q = rosterSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = q.isEmpty ? studioStore.characters : studioStore.characters.filter { c in
            c.name.localizedCaseInsensitiveContains(q)
                || c.aliases.contains { $0.localizedCaseInsensitiveContains(q) }
                || c.combinedPersona.localizedCaseInsensitiveContains(q)
                || c.openingGreeting.localizedCaseInsensitiveContains(q)
                || c.memories.contains { $0.content.localizedCaseInsensitiveContains(q) }
        }

        return VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.nuwaLabelTertiary)
                TextField("搜索角色名、别名、人设或记忆", text: $rosterSearch)
                    .font(NuwaFont.control(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .accessibilityIdentifier("nuwa.characterStudio.searchField")
                if !rosterSearch.isEmpty {
                    Button { rosterSearch = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.nuwaDrawerCardFill, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75))

            if filtered.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.plus")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                    Text(q.isEmpty ? "还没有角色卡" : "未找到匹配角色")
                        .font(NuwaFont.bodyMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                    if q.isEmpty {
                        Text("点击右上角「新建角色」，支持手动填写或从 PNG / JSON / 截图快速导入。")
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.vertical, 48)
                .frame(maxWidth: .infinity)
            } else {
                ForEach(filtered) { card in
                    HStack(spacing: 12) {
                        Button {
                            onDismiss()
                            onStartCharacterChat(card.id)
                        } label: {
                            HStack(spacing: 12) {
                                CharacterAvatarBadgeView(
                                    name: card.name,
                                    preset: card.avatarPreset,
                                    avatarUri: card.avatarUri,
                                    size: 44
                                )
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(card.name)
                                            .font(NuwaFont.bodyMedium(fontScale))
                                            .foregroundStyle(Color.nuwaLabelPrimary)
                                            .lineLimit(1)
                                        if !card.memories.isEmpty {
                                            Text("\(card.memories.count) 记忆")
                                                .font(NuwaFont.badge(fontScale))
                                                .foregroundStyle(Color.nuwaBrandText)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.nuwaBrand.opacity(0.11), in: Capsule())
                                        }
                                    }
                                    Text(card.combinedPersona.isEmpty ? "点击开始角色专属对话" : card.combinedPersona)
                                        .font(NuwaFont.caption(fontScale))
                                        .foregroundStyle(Color.nuwaLabelSecondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            loadCardIntoDraft(card)
                            editingCardId = card.id
                            isCreatingNew = false
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Color.nuwaLabelSecondary)
                                .frame(width: 34, height: 34)
                                .background(Color.nuwaControlFill, in: Circle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
                    }
                    .padding(12)
                    .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.7))
                }
            }
        }
    }

    // MARK: Editor Views

    private var editorHeader: some View {
        HStack(spacing: 10) {
            if initialEditingCharacter != nil || createNewImmediately {
                Button(action: {
                    discardUncommittedAvatars()
                    onDismiss()
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .frame(width: 34, height: 34)
                        .nuwaGlass(in: Circle(), interactive: true)
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                .accessibilityIdentifier("nuwa.characterStudio.closeButton")
            } else {
                Button {
                    discardUncommittedAvatars()
                    isCreatingNew = false
                    editingCardId = nil
                } label: {
                    Text("返回")
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.nuwaControlFill, in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.92))
            }

            Text(isCreatingNew ? "创建角色卡" : "编辑 · \(liveEditingCard?.name ?? draftName)")
                .font(NuwaFont.navTitle(fontScale))
                .foregroundStyle(Color.nuwaLabelPrimary)
                .lineLimit(1)
            Spacer()

            if !isCreatingNew, let live = liveEditingCard {
                Button {
                    confirmDeleteCharacter = live
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.red)
                        .frame(width: 34, height: 34)
                        .background(Color.red.opacity(0.11), in: Circle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
            }

            let canSave = !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !cardImportRunning && avatarRead == nil
            Button(action: saveDraft) {
                Text(savingCard ? "保存中" : "保存")
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(canSave ? Color.nuwaBrand : Color.nuwaControlBorder, in: Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
            .disabled(!canSave)
            .accessibilityIdentifier("nuwa.characterEditor.saveButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var editorContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. Clean centered clickable Avatar (zero redundant label, zero preset spam)
            VStack(spacing: 8) {
                Button {
                    showAvatarPicker = true
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        CharacterAvatarBadgeView(
                            name: draftName.isEmpty ? "角" : draftName,
                            preset: draftAvatarPreset,
                            avatarUri: draftAvatarUri,
                            size: 74
                        )
                        Image(systemName: "photo.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.nuwaBrand, in: Circle())
                            .overlay(Circle().strokeBorder(sheetBg, lineWidth: 2))
                    }
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))

                if let uri = draftAvatarUri, !uri.isEmpty {
                    Button("移除图片") {
                        draftAvatarUri = nil
                    }
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)

            // 2. Two-Tier Character Card Import Banner
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("从图片 / 角色卡快速填入")
                            .font(NuwaFont.controlMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        Text("PNG / JSON / CHARX 优先在本机解析，AI 识图需单独确认")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                    }
                    Spacer(minLength: 4)
                    Button {
                        cardPickerOwner = avatarDraft
                        showCardImporter = true
                    } label: {
                        HStack(spacing: 5) {
                            if cardImporter.confirmation != nil {
                                Text("待确认")
                            } else if cardImportRunning {
                                ProgressView().controlSize(.mini)
                                Text("处理中…")
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("选择图片/卡")
                            }
                        }
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Color.nuwaBrand.opacity(0.13), in: Capsule())
                    }
                    .disabled(cardImportRunning)
                }

                if let confirmation = cardImporter.confirmation {
                    cardVisionConfirmation(confirmation)
                } else if cardImportRunning {
                    HStack(spacing: 10) {
                        Text(cardImporter.progress)
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaBrandText)
                        Spacer(minLength: 0)
                        Button("取消") { cardImporter.cancel() }
                            .font(NuwaFont.controlMedium(fontScale))
                    }
                }

                if let notice = cardImportNotice {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.nuwaBrand)
                        Text(notice)
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaBrandText)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.nuwaBrand.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if let candidatePath = candidateScreenshotAvatarPath, (draftAvatarUri ?? "").isEmpty {
                    Button {
                        draftAvatarUri = candidatePath
                        candidateScreenshotAvatarPath = nil
                    } label: {
                        Label("将刚选的截图也设为头像", systemImage: "photo")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .overlay(Capsule().strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75))
                    }
                }

                if !importedEmbeddedLore.isEmpty {
                    Toggle(isOn: $includeImportedLoreOnSave) {
                        Text("保存时同时将内嵌的 \(importedEmbeddedLore.count) 条世界书建为创作项目")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                    }
                    .tint(Color.nuwaBrand)
                }

                if importedAltGreetings.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Text("切换开场白：")
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(Color.nuwaLabelTertiary)
                            ForEach(Array(importedAltGreetings.enumerated()), id: \.offset) { idx, greet in
                                let selected = draftGreeting == greet
                                Button(idx == 0 ? "默认" : "备选 \(idx + 1)") {
                                    draftGreeting = greet
                                }
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(selected ? Color.nuwaBrand.opacity(0.14) : Color.clear, in: Capsule())
                                .overlay(Capsule().strokeBorder(selected ? Color.nuwaBrand : Color.nuwaControlBorder, lineWidth: 0.75))
                            }
                        }
                    }
                }

                if let err = cardImportError {
                    Text(err)
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(.red)
                }
            }
            .padding(13)
            .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.7))

            // 3. Name, Aliases, Unified Persona, Opening Greeting
            fieldGroup(label: "角色名称（必填）") {
                StudioSingleLineInput(placeholder: "例如：林澈", text: $draftName, accessibilityId: "nuwa.characterEditor.nameField")
            }

            fieldGroup(label: "别名 / 触发称呼（选填，顿号分隔）") {
                StudioSingleLineInput(placeholder: "例如：小澈、阿澈", text: $draftAliases)
            }

            fieldGroup(label: "角色设定（性格语气、口癖、身世背景、行为底线）") {
                StudioMultilineInput(
                    placeholder: "描述角色的性格底色、说话语气口癖、身份来历、人际关系与核心行为动机…",
                    text: $draftPersona,
                    minLines: 4,
                    maxLines: 10
                )
            }

            fieldGroup(label: "角色开场白（选填 · 新对话首次出现）") {
                StudioMultilineInput(
                    placeholder: "例如：这么晚了，怎么还没歇息？",
                    text: $draftGreeting,
                    minLines: 2,
                    maxLines: 5
                )
            }

            // 4. Dual-Track Character Memories
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("角色记忆（\(displayedMemories.count) 条）")
                            .font(NuwaFont.controlMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        Text("使用当前模型提炼近期对话与角色资料，可能产生费用")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                    }
                    Spacer()
                    if !isCreatingNew && hasActiveSessionMessages {
                        let busy = studioStore.extractingMemoryCharacterId == draftId
                        Button {
                            onExtractMemories(draftId)
                        } label: {
                            HStack(spacing: 4) {
                                if busy {
                                    ProgressView().controlSize(.mini).tint(.white)
                                } else {
                                    Image(systemName: "sparkles").font(.system(size: 11, weight: .semibold))
                                }
                                Text(busy ? "提炼中…" : "从会话提炼")
                                    .font(NuwaFont.badge(fontScale))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.nuwaBrand, in: Capsule())
                        }
                        .disabled(busy)
                    }
                }

                // Quick add memory box
                VStack(alignment: .leading, spacing: 8) {
                    StudioMultilineInput(placeholder: "新增角色关键记忆（如忌口、约定、称呼或重要经历）", text: memoryInput.content, minLines: 2, maxLines: 4)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(CharacterMemoryEntry.categories, id: \.self) { cat in
                                let selected = memoryInput.wrappedValue.category == cat
                                Button(cat) { memoryInput.wrappedValue.category = cat }
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(selected ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                                    .overlay(Capsule().strokeBorder(selected ? Color.nuwaBrand : Color.nuwaControlBorder, lineWidth: 0.7))
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        StudioSingleLineInput(placeholder: "检索关键词（选填）", text: memoryInput.keywords)
                        Button {
                            memoryInput.wrappedValue.pinned.toggle()
                        } label: {
                            Text(memoryInput.wrappedValue.pinned ? "常驻" : "按需")
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(memoryInput.wrappedValue.pinned ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(memoryInput.wrappedValue.pinned ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                        }
                        let canAdd = !memoryInput.wrappedValue.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Button {
                            addMemoryEntry()
                        } label: {
                            Text("添加")
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(canAdd ? Color.nuwaBrand : Color.nuwaControlBorder, in: Capsule())
                        }
                        .disabled(!canAdd)
                    }
                }
                .padding(10)
                .background(sheetBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                ForEach(displayedMemories) { mem in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(mem.category)
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(Color.nuwaBrandText)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.nuwaBrand.opacity(0.12), in: Capsule())
                            if !mem.slotKey.isEmpty {
                                Text("槽位·\(mem.slotKey)")
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelSecondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.nuwaControlFill, in: Capsule())
                            }
                            Spacer()
                            if mem.slotKey.isEmpty {
                                Button {
                                    toggleMemoryPinned(mem)
                                } label: {
                                    Image(systemName: mem.isPinned ? "pin.fill" : "pin")
                                        .font(.system(size: 12))
                                        .foregroundStyle(mem.isPinned ? Color.nuwaBrand : Color.nuwaLabelTertiary)
                                }
                            }
                            Button {
                                removeMemoryEntry(mem)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                        }
                        Text(mem.content)
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        if !mem.keywords.isEmpty {
                            Text("关键词：\(mem.keywords.joined(separator: "、"))")
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(Color.nuwaLabelTertiary)
                        }
                    }
                    .padding(10)
                    .background(sheetBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.6))
                }
            }
            .padding(13)
            .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.7))

            Spacer(minLength: 24)
        }
    }

    private func fieldGroup<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
            content()
        }
    }

    private func discardUncommittedAvatars() {
        cardPickerOwner = nil
        cardImporter.cancel()
        avatarDraft = UUID()
        avatarRead = nil
        studioStore.discardStagedAvatars(Array(stagedAvatars))
        stagedAvatars.removeAll()
    }

    private func resetDraftForNew() {
        discardUncommittedAvatars()
        draftId = UUID().uuidString
        draftName = ""
        draftAliases = ""
        draftPersona = ""
        draftGreeting = ""
        draftAvatarPreset = .inkSword
        draftAvatarUri = nil
        localNewMemories = []
        clearImportNotices()
    }

    private func loadCardIntoDraft(_ card: CharacterCard) {
        discardUncommittedAvatars()
        draftId = card.id
        draftName = card.name
        draftAliases = card.aliases.joined(separator: "、")
        draftPersona = card.combinedPersona
        draftGreeting = card.openingGreeting
        draftAvatarPreset = card.avatarPreset
        draftAvatarUri = card.avatarUri
        localNewMemories = []
        clearImportNotices()
    }

    private func clearImportNotices() {
        cardImportNotice = nil
        cardImportError = nil
        candidateScreenshotAvatarPath = nil
        importedAltGreetings = []
        importedEmbeddedLore = []
        importedLoreName = ""
        includeImportedLoreOnSave = true
    }

    private func invalidateCardRoute() {
        guard cardImporter.isBusy else { return }
        cardImporter.cancel()
        cardImportError = "账号或渠道已变更，请重新选择角色卡。"
    }

    private var cardEditorState: CharacterCardImporter.EditorState {
        .init(id: avatarDraft, fields: [
            draftId, draftName, draftAliases, draftPersona, draftGreeting, draftAvatarUri ?? ""
        ])
    }

    private var cardEditor: CharacterCardImporter.Editor {
        .init(state: { cardEditorState }, apply: { receiveCard($0) },
              discard: { studioStore.discardStagedAvatars([$0]) })
    }

    private func triggerCardImport(_ url: URL) {
        cardImportError = nil
        cardImportNotice = nil
        cardImporter.select(url, settings: settings, editor: cardEditor)
    }

    private func cardVisionConfirmation(_ prompt: CharacterCardImporter.Confirmation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("允许本次 AI 识图？")
                .font(NuwaFont.controlMedium(fontScale))
            Text(verbatim: prompt.disclosure)
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Button("取消") { cardImporter.cancel() }
                Spacer(minLength: 4)
                Button("仅本次发送并识别") {
                    cardImporter.approve(prompt.id, settings: settings, editor: cardEditor)
                }
                .foregroundStyle(Color.nuwaBrandText)
                .accessibilityIdentifier("nuwa.characterStudio.confirmVision")
            }
            .font(NuwaFont.controlMedium(fontScale))
        }
        .padding(.vertical, 6)
    }

    private func receiveCard(_ outcome: CharacterCardImportOutcome) {
        switch outcome {
        case .success(let d, let savedAvatar, let candidateAvatar):
            clearImportNotices()
            stagedAvatars.formUnion([savedAvatar, candidateAvatar].compactMap { $0 })
            if !d.name.isEmpty { draftName = d.name }
            if !d.aliases.isEmpty { draftAliases = d.aliases.joined(separator: "、") }
            if !d.persona.isEmpty { draftPersona = d.persona }
            if !d.openingGreeting.isEmpty { draftGreeting = d.openingGreeting }
            if let savedAvatar, !savedAvatar.isEmpty {
                draftAvatarUri = savedAvatar
            } else if let candidateAvatar, !candidateAvatar.isEmpty {
                candidateScreenshotAvatarPath = candidateAvatar
            }
            var alts: [String] = []
            if !d.openingGreeting.isEmpty { alts.append(d.openingGreeting) }
            for g in d.alternateGreetings where !alts.contains(g) { alts.append(g) }
            importedAltGreetings = alts
            importedEmbeddedLore = d.embeddedWorldbook
            importedLoreName = d.worldbookName
            includeImportedLoreOnSave = !d.embeddedWorldbook.isEmpty
            let loreSuffix = d.embeddedWorldbook.isEmpty ? "" : " · 含 \(d.embeddedWorldbook.count) 条内嵌世界书"
            cardImportNotice = "已导入：\(d.sourceKind.label)\(loreSuffix)，核对后点右上角保存"
        case .failure(let msg):
            cardImportError = msg
        }
    }

    private func addMemoryEntry() {
        let content = memoryInput.wrappedValue.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        let kws = memoryInput.wrappedValue.keywords.components(separatedBy: CharacterSet(charactersIn: "、,，/｜| \n\t"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let entry = CharacterMemoryEntry(
            characterId: draftId,
            content: content,
            keywords: kws,
            category: memoryInput.wrappedValue.category,
            isPinned: memoryInput.wrappedValue.pinned
        )
        let owner = draftId
        if isCreatingNew {
            localNewMemories.insert(entry, at: 0)
            memoryDrafts[owner]?.clearSavedText()
            return
        }
        guard let snapshot = memoryDrafts[owner],
              let ticket = memorySaves[owner, default: StudioSubmission()].begin(snapshot) else { return }
        studioStore.saveCharacterMemory(entry, onFailure: {
            memorySaves[owner]?.failed(ticket)
        }) {
            guard let current = memoryDrafts[owner],
                  memorySaves[owner]?.committed(ticket, current: current) == true else { return }
            memoryDrafts[owner]?.clearSavedText()
        }
    }

    private func toggleMemoryPinned(_ mem: CharacterMemoryEntry) {
        var copy = mem
        copy.isPinned.toggle()
        if isCreatingNew {
            if let idx = localNewMemories.firstIndex(where: { $0.id == mem.id }) {
                localNewMemories[idx] = copy
            }
        } else {
            studioStore.saveCharacterMemory(copy)
        }
    }

    private func removeMemoryEntry(_ mem: CharacterMemoryEntry) {
        if isCreatingNew {
            localNewMemories.removeAll { $0.id == mem.id }
        } else {
            studioStore.deleteCharacterMemory(characterId: draftId, memoryId: mem.id)
        }
    }

    private func saveDraft() {
        let cleanName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !savingCard, !cardImportRunning, avatarRead == nil else { return }
        let submitted = cardEditorState
        savingCard = true
        let aliases = draftAliases.components(separatedBy: CharacterSet(charactersIn: "、,，/｜| \n\t"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let card = CharacterCard(
            id: draftId,
            name: cleanName,
            aliases: aliases,
            avatarPreset: draftAvatarPreset,
            avatarUri: draftAvatarUri,
            personality: "",
            persona: draftPersona.trimmingCharacters(in: .whitespacesAndNewlines),
            openingGreeting: draftGreeting.trimmingCharacters(in: .whitespacesAndNewlines),
            memories: isCreatingNew ? localNewMemories : [],
            createdAt: liveEditingCard?.createdAt ?? Int64(Date().timeIntervalSince1970 * 1000),
            updatedAt: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let loreToSave = includeImportedLoreOnSave ? importedEmbeddedLore : []
        Task { @MainActor in
            defer { savingCard = false }
            do {
                try await studioStore.saveCharacter(
                    card,
                    attachToGroupId: attachToGroupIdOnSave,
                    embeddedWorldbook: loreToSave,
                    embeddedWorldbookName: importedLoreName,
                    onToast: onToast
                )
                guard submitted == cardEditorState else { return }
                discardUncommittedAvatars()
                if initialEditingCharacter != nil || createNewImmediately {
                    onDismiss()
                } else {
                    isCreatingNew = false
                    editingCardId = nil
                }
            } catch {
                // 只有保存期间已关闭编辑器才丢弃暂存头像；仍在页面上时保留文件供用户重试，避免草稿指向被删文件。
                if !editorVisible { discardUncommittedAvatars() }
                onToast("角色未保存，请检查存储空间后重试")
            }
        }
    }
}

// MARK: - Creation Project & Worldbook Sheet (Project Info / Worldbook / Retrieval Sandbox)

/// 创作项目与世界书配置主面板：通过分段控制器组织“项目与角色挂载”、“世界书词条与信息迷雾权限配置”及“多视角本地知识检索沙盒”三大页签。
struct CreationGroupWorldbookSheet: View {
    @ObservedObject var studioStore: CharacterStudioStore
    let initialGroup: CreationGroup?
    let onRequestCreateCharacterForGroup: (String) -> Void
    let onStartCreationSession: (String) -> Void
    let onExportProjectPackage: (String) -> Void
    let onToast: (String) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    @State private var activeTab: Int = 0
    @State private var initializedProject = false
    @State private var projectSave = StudioSubmission<StudioProjectDraft>()
    @State private var groupId: String = UUID().uuidString
    @State private var groupName: String = ""
    @State private var groupDesc: String = ""
    @State private var selectedCharIds: Set<String> = []

    // Worldbook editor
    @State private var selectedCategory: String? = nil
    @State private var editingLore: WorldbookEntry? = nil
    @State private var creatingNewLore: Bool = false
    @State private var loreForm = StudioLoreDraft(owner: "")
    @State private var loreSave = StudioSubmission<StudioLoreDraft>()

    // Retrieval Sandbox
    @State private var sandboxQuery: String = ""
    @State private var sandboxPerspectiveCharId: String? = nil
    @State private var sandboxResult: KnowledgeRetrievalResult? = nil
    @State private var showJsonImporter: Bool = false

    private var sheetBg: Color {
        colorScheme == .dark ? Color(red: 21 / 255, green: 21 / 255, blue: 23 / 255) : Color(red: 245 / 255, green: 246 / 255, blue: 249 / 255)
    }

    private var liveGroup: CreationGroup? {
        studioStore.groupById(groupId)
    }

    private var entries: [WorldbookEntry] {
        studioStore.worldbookByGroupId[groupId] ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            if liveGroup != nil {
                Picker("", selection: $activeTab) {
                    Text("项目与角色").tag(0)
                    Text("世界书 (\(entries.count))").tag(1)
                    Text("检索沙盒").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
            Divider().opacity(0.35)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch activeTab {
                    case 0: projectInfoTab
                    case 1: worldbookTab
                    default: sandboxTab
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .clipped()
            .nuwaScrollDismissesKeyboardInteractively()
        }
        .background(sheetBg.ignoresSafeArea())
        .onAppear {
            guard !initializedProject else { return }
            initializedProject = true
            if let initialGroup {
                groupId = initialGroup.id
                groupName = initialGroup.name
                groupDesc = initialGroup.description
                selectedCharIds = Set(initialGroup.characterIds)
            }
        }
        .background {
            Color.clear
                .frame(width: 0, height: 0)
                .fileImporter(
                    isPresented: $showJsonImporter,
                    allowedContentTypes: [.json, .plainText, .data],
                    allowsMultipleSelection: false
                ) { result in
                    if case .success(let urls) = result, let url = urls.first {
                        importJsonFile(url)
                    }
                }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .frame(width: 34, height: 34)
                    .nuwaGlass(in: Circle(), interactive: true)
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
            .accessibilityIdentifier("nuwa.projectSheet.closeButton")

            Text(liveGroup == nil ? "新建创作项目" : liveGroup!.name)
                .font(NuwaFont.navTitle(fontScale))
                .foregroundStyle(Color.nuwaLabelPrimary)
                .lineLimit(1)
            Spacer()

            if liveGroup != nil {
                Button {
                    onDismiss()
                    onStartCreationSession(groupId)
                } label: {
                    Text("新建会话")
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(Color.nuwaBrand, in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var projectInfoTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Button {
                    showJsonImporter = true
                } label: {
                    Label("导入项目/世界书 JSON", systemImage: "square.and.arrow.up")
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Color.nuwaControlFill, in: Capsule())
                }
                if liveGroup != nil {
                    Button {
                        onExportProjectPackage(groupId)
                    } label: {
                        Label("导出本项目 JSON", systemImage: "square.and.arrow.down")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Color.nuwaControlFill, in: Capsule())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("项目名称（必填）")
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                StudioSingleLineInput(placeholder: "例如：我的长篇创作项目", text: $groupName, accessibilityId: "nuwa.projectEditor.nameField")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("世界观基调 / 企划简介")
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                StudioMultilineInput(placeholder: "简述故事时代背景、核心冲突或文风基调…", text: $groupDesc, minLines: 2, maxLines: 5)
            }

            HStack {
                Text("挂载至本项目的角色卡")
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer()
                Button("+ 新建角色卡") {
                    if !groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && liveGroup == nil {
                        saveProject(switchToWorldbook: false) { onRequestCreateCharacterForGroup(groupId) }
                        return
                    }
                    onRequestCreateCharacterForGroup(groupId)
                }
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaBrandText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.nuwaBrand.opacity(0.13), in: Capsule())
            }

            if studioStore.characters.isEmpty {
                Text("暂无角色卡，保存项目后可随时新建角色并挂载。")
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            } else {
                ForEach(studioStore.characters) { c in
                    let checked = selectedCharIds.contains(c.id)
                    Button {
                        if checked { selectedCharIds.remove(c.id) } else { selectedCharIds.insert(c.id) }
                    } label: {
                        HStack(spacing: 10) {
                            CharacterAvatarBadgeView(name: c.name, preset: c.avatarPreset, avatarUri: c.avatarUri, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.name)
                                    .font(NuwaFont.controlMedium(fontScale))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                                Text(c.combinedPersona)
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelSecondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if checked {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(Color.nuwaBrand)
                            }
                        }
                        .padding(11)
                        .background(checked ? Color.nuwaToggleActiveFill : Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(checked ? Color.nuwaBrand : Color.nuwaControlBorder, lineWidth: checked ? 1.0 : 0.7)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            let canSave = !groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button {
                saveProject(switchToWorldbook: liveGroup == nil)
            } label: {
                Text(liveGroup == nil ? "创建项目并进入世界书配置" : "保存项目设置")
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(canSave ? Color.nuwaBrand : Color.nuwaControlBorder, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .disabled(!canSave)
            .accessibilityIdentifier("nuwa.projectEditor.saveButton")
        }
    }

    @ViewBuilder
    private var worldbookTab: some View {
        if creatingNewLore || editingLore != nil {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("取消") {
                        loreSave = StudioSubmission()
                        creatingNewLore = false
                        editingLore = nil
                    }
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    Spacer()
                    Text(editingLore == nil ? "新增世界书词条" : "编辑世界书词条")
                        .font(NuwaFont.controlMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Spacer()
                    let ok = !loreForm.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !loreForm.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button("保存词条") {
                        saveWorldbookEntry()
                    }
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(ok ? Color.nuwaBrandText : Color.nuwaLabelTertiary)
                    .disabled(!ok)
                    .accessibilityIdentifier("nuwa.worldbook.saveEntryButton")
                }

                HStack(spacing: 8) {
                    StudioSingleLineInput(placeholder: "词条标题", text: $loreForm.title, accessibilityId: "nuwa.worldbook.titleField")
                    StudioSingleLineInput(placeholder: "分类", text: $loreForm.category)
                        .frame(width: 100)
                }

                Toggle("启用该词条", isOn: $loreForm.enabled)
                    .font(NuwaFont.control(fontScale))
                    .tint(Color.nuwaBrand)

                Text("触发与装载策略")
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(LoreActivationMode.allCases) { mode in
                            let sel = loreForm.activation == mode
                            Button(mode.labelZh) { loreForm.activation = mode }
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(sel ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(sel ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                        }
                    }
                }

                if loreForm.activation != .always {
                    StudioSingleLineInput(placeholder: "触发关键词 / 别名（顿号分隔）", text: $loreForm.keywords)
                }

                Text("角色知情权限（信息迷雾隔离）")
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(LoreVisibilityScope.allCases) { scope in
                            let sel = loreForm.visibility == scope
                            Button(scope.labelZh) { loreForm.visibility = scope }
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(sel ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(sel ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                        }
                    }
                }

                if loreForm.visibility == .specificCharacters {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(studioStore.characters) { c in
                                let sel = loreForm.allowedChars.contains(c.id)
                                Button(c.name) {
                                    if sel { loreForm.allowedChars.remove(c.id) } else { loreForm.allowedChars.insert(c.id) }
                                }
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(sel ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(sel ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                            }
                        }
                    }
                }

                StudioMultilineInput(placeholder: "输入该设定的具体规则、背景渊源或隐藏伏笔…", text: $loreForm.content, minLines: 4, maxLines: 10)
                    .accessibilityIdentifier("nuwa.worldbook.contentField")
            }
        } else {
            var seenCats = Set<String>()
            let categories = entries.map(\.category).filter { seenCats.insert($0).inserted }
            let filtered = selectedCategory == nil ? entries : entries.filter { $0.category == selectedCategory }
            let enabledCount = entries.filter(\.enabled).count

            HStack {
                Text("已启用 \(enabledCount) / \(entries.count) 条")
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                Spacer()
                Button("导入") { showJsonImporter = true }
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.nuwaControlFill, in: Capsule())
                Button {
                    prepareLoreEditor(nil)
                    creatingNewLore = true
                } label: {
                    Label("新增词条", systemImage: "plus")
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.nuwaBrand, in: Capsule())
                }
                .accessibilityIdentifier("nuwa.worldbook.addButton")
            }

            if categories.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button("全部 (\(entries.count))") { selectedCategory = nil }
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(selectedCategory == nil ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(selectedCategory == nil ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                        ForEach(categories, id: \.self) { cat in
                            Button(cat) { selectedCategory = cat }
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(selectedCategory == cat ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(selectedCategory == cat ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                        }
                    }
                }
            }

            if filtered.isEmpty {
                Text("暂无世界书词条，点击「新增词条」或「导入」快速创建。")
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 36)
            } else {
                ForEach(filtered) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(item.title)
                                .font(NuwaFont.controlMedium(fontScale))
                                .foregroundStyle(item.enabled ? Color.nuwaLabelPrimary : Color.nuwaLabelTertiary)
                                .lineLimit(1)
                            Text(item.activationMode.labelZh)
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(Color.nuwaBrandText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.nuwaBrand.opacity(0.11), in: Capsule())
                            if item.visibilityScope == .directorOnly {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.orange)
                            }
                            Spacer()
                            Button {
                                var toggled = item
                                toggled.enabled.toggle()
                                studioStore.saveWorldbookEntry(toggled)
                            } label: {
                                Image(systemName: item.enabled ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 16))
                                    .foregroundStyle(item.enabled ? Color.nuwaBrand : Color.nuwaLabelTertiary)
                            }
                            Button {
                                prepareLoreEditor(item)
                                editingLore = item
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.nuwaLabelSecondary)
                            }
                            Button {
                                studioStore.deleteWorldbookEntry(groupId: groupId, entryId: item.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                        }
                        Text(item.content)
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .lineLimit(3)
                    }
                    .padding(12)
                    .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.7))
                }
            }
        }
    }

    private var sandboxTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择视角（验证信息迷雾隔离效果）")
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button("导演主会话") { sandboxPerspectiveCharId = nil }
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(sandboxPerspectiveCharId == nil ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(sandboxPerspectiveCharId == nil ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())

                    ForEach(studioStore.characters) { c in
                        let sel = sandboxPerspectiveCharId == c.id
                        Button(c.name) { sandboxPerspectiveCharId = c.id }
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(sel ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(sel ? Color.nuwaBrand.opacity(0.14) : Color.nuwaControlFill, in: Capsule())
                    }
                }
            }

            HStack(spacing: 8) {
                StudioSingleLineInput(placeholder: "输入测试句或触发关键词…", text: $sandboxQuery)
                Button("检索") {
                    let q = sandboxQuery
                    let cid = sandboxPerspectiveCharId
                    Task {
                        sandboxResult = await studioStore.previewLocalKnowledge(groupId: groupId, queryText: q, forCharacterId: cid)
                    }
                }
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.nuwaBrand, in: Capsule())
            }

            if let res = sandboxResult {
                VStack(alignment: .leading, spacing: 8) {
                    Text("共命中 \(res.totalHitCount) 条知识")
                        .font(NuwaFont.controlMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    if !res.blockedSecretTitles.isEmpty {
                        Label("已屏蔽机密（防串戏）：\(res.blockedSecretTitles.joined(separator: "、"))", systemImage: "lock.shield")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(.orange)
                    }
                    ForEach(res.pinnedLore + res.triggeredLore + res.ftsRecalledLore) { lore in
                        Text("· [世界书] 《\(lore.title)》：\(lore.content)")
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                    }
                    ForEach(res.pinnedMemories + res.activeStateMemories + res.recalledMemories) { mem in
                        Text("· [记忆·\(mem.category)] \(mem.content)")
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private var projectDraft: StudioProjectDraft {
        StudioProjectDraft(id: groupId, name: groupName, description: groupDesc, cast: selectedCharIds, tab: activeTab)
    }

    private func saveProject(switchToWorldbook: Bool, onCommit: (() -> Void)? = nil) {
        let cleanName = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return }
        let grp = CreationGroup(
            id: groupId,
            name: cleanName,
            description: groupDesc.trimmingCharacters(in: .whitespacesAndNewlines),
            characterIds: studioStore.characters.map(\.id).filter { selectedCharIds.contains($0) },
            createdAt: liveGroup?.createdAt ?? Int64(Date().timeIntervalSince1970 * 1000)
        )
        guard let ticket = projectSave.begin(projectDraft) else { return }
        studioStore.saveCreationGroup(grp, onToast: onToast, onFailure: { projectSave.failed(ticket) }) {
            guard projectSave.committed(ticket, current: projectDraft) else { return }
            if switchToWorldbook { activeTab = 1 }
            onCommit?()
        }
    }

    private func prepareLoreEditor(_ base: WorldbookEntry?) {
        loreSave = StudioSubmission()
        loreForm = StudioLoreDraft(owner: groupId, entry: base)
    }

    private func saveWorldbookEntry() {
        guard loreForm.owner == groupId, let ticket = loreSave.begin(loreForm) else { return }
        studioStore.saveWorldbookEntry(loreForm.entry, onFailure: { loreSave.failed(ticket) }) {
            guard loreSave.committed(ticket, current: loreForm) else { return }
            creatingNewLore = false
            editingLore = nil
        }
    }

    private func importJsonFile(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let raw = String(data: data, encoding: .utf8) else {
            onToast("无法读取项目或世界书文件")
            return
        }
        let target = liveGroup?.id
        let original = projectDraft
        let previousCast = Set(liveGroup?.characterIds ?? [])
        Task { @MainActor in
            do {
                guard let payload = try await studioStore.importStudioPackageJson(raw, targetGroupId: target) else {
                    onToast("未识别到有效的项目或世界书 JSON")
                    return
                }
                guard original == projectDraft else {
                    onToast("项目已导入，编辑中的草稿已保留")
                    return
                }
                if let g = payload.group, target == nil, liveGroup == nil {
                    groupId = g.id
                    groupName = g.name
                    groupDesc = g.description
                    selectedCharIds = Set(g.characterIds)
                } else if let g = payload.group, target == liveGroup?.id {
                    selectedCharIds.formUnion(Set(g.characterIds).subtracting(previousCast))
                }
                onToast("已导入 \(payload.worldbook.count) 条世界书、\(payload.characters.count) 个角色")
            } catch let error as StudioImportError {
                onToast(error.localizedDescription)
            } catch {
                onToast("导入未完成，创作数据未写入，请检查存储空间后重试")
            }
        }
    }
}
