/**
 * 模块职责：角色创作工作室（Character Studio）ArkUI 原生组件与半模态面板集合，包含：
 * - `NativeCharacterAvatar`：支持本地头像 URI 与 8 种渐变徽章预设回退的圆形角色头像组件；
 * - `NativeCharacterTypingBubble`：角色流式短句缓冲期间的三点脉冲“正在输入”指示气泡；
 * - `NativeCharacterInvocationCards`：导演主会话中子角色独立演绎调用的可折叠详情卡片列表；
 * - `NativeCharacterStudioSheet`：角色工坊名册搜索、新建/编辑角色卡、相册/文件导卡（PNG/CHARX/JSON/AI 识图）与双轨记忆管理面板；
 * - `NativeCreationProjectSheet`：创作项目（企划设置/参演角色、世界书编辑器与信息迷雾三层检索测试沙盒）三页签面板。
 * 调用链与依赖：
 * - 上游：由 `pages/NativeChat.ets` 在消息流气泡与底部/侧边弹出的 `bindSheet` 中挂载；
 * - 下游：依赖 `@kit.CoreFileKit`（`fileUri`、`picker`）、`@kit.MediaLibraryKit`（`photoAccessHelper`）、`./NativeCharacterStudio` 与 `./NativeStudioProjectImport`。
 * 核心约束：
 * 1. 暂存头像防泄漏：`NativeCharacterStudioSheet` 通过 `editorGeneration` / `avatarGeneration` 双代数计数器追踪异步选图与导卡任务，任何中途取消、切换角色、卸载面板或保存失败均必须回调 `onDiscardAvatar` 回收未提交的暂存头像文件；
 * 2. 并发外部导入三路协调：`NativeCreationProjectSheet` 监听 `@Watch('syncProjectSnapshot')`，当项目打开期间后台完成 JSON 导入或外部更新时，基于 `projectBaseline` 调用 `reconcileStudioProject` 无损融合用户在表单中的未保存草稿改动。
 */
import { reconcileStudioProject } from './NativeStudioProjectImport';
import { common } from '@kit.AbilityKit';
import { fileUri, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { LengthMetrics } from '@kit.ArkUI';
import { NativeLocale } from './NativeLocation';
import {
  CHARACTER_AVATAR_PRESETS,
  CharacterAvatarPresetSpec,
  CharacterCard,
  CharacterInvocationRecord,
  CharacterMemoryEntry,
  CharacterStudioSnapshot,
  combinedCharacterPersona,
  CreationGroup,
  generateStudioId,
  ImportedCharacterDraft,
  isMutableMemoryCategory,
  KnowledgeRetrievalResult,
  LoreActivationMode,
  LoreVisibilityScope,
  MEMORY_CATEGORIES,
  MEMORY_DEFAULT_CATEGORY,
  normalizeMemorySlotKey,
  resolveAvatarPreset,
  retrieveLocalKnowledge,
  WorldbookEntry,
} from './NativeCharacterStudio';

/** 将本地沙箱绝对路径规范化为 ArkUI `Image` 可加载的 `file://` URI（已是 `file://` 或 `http(s)://` 时原样返回）。 */
function resolveLocalImageSrc(uri?: string): string {
  const clean = (uri ?? '').trim();
  if (!clean) return '';
  if (clean.startsWith('file://') || clean.startsWith('http://') || clean.startsWith('https://')) {
    return clean;
  }
  try {
    return fileUri.getUriFromPath(clean);
  } catch {
    return `file://${clean}`;
  }
}

/** 按中英文逗号、顿号、分号与换行拆分并去重关键词输入串。 */
function splitCommaKeywords(raw: string): string[] {
  const parts = raw.split(/[,，、;；\n]+/);
  const seen = new Set<string>();
  const out: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    const t = parts[i].trim();
    if (t.length > 0 && !seen.has(t)) {
      seen.add(t);
      out.push(t);
    }
  }
  return out;
}

/** 角色圆形头像组件：优先渲染本地自定义头像图片，缺省时渲染渐变底色与角色首字/预设徽章字。 */
@Component
export struct NativeCharacterAvatar {
  @Prop avatarPreset: string = 'ink_sword';
  @Prop avatarUri: string = '';
  @Prop characterName: string = '';
  @Prop avatarSize: number = 36;
  onAvatarClick?: () => void;

  private resolvedSpec(): CharacterAvatarPresetSpec {
    return resolveAvatarPreset(this.avatarPreset);
  }

  private monogram(): string {
    const trimmed = this.characterName.trim();
    const first = Array.from(trimmed)[0];
    if (first) return first;
    return this.resolvedSpec().badgeGlyph;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.avatarUri.trim().length > 0) {
        Image(resolveLocalImageSrc(this.avatarUri))
          .width(this.avatarSize)
          .height(this.avatarSize)
          .borderRadius(this.avatarSize / 2)
          .objectFit(ImageFit.Cover)
          .draggable(false)
      } else {
        Column() {
          Text(this.monogram())
            .fontSize(Math.max(12, Math.round(this.avatarSize * 0.44)))
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFF')
            .maxLines(1)
        }
        .width(this.avatarSize)
        .height(this.avatarSize)
        .borderRadius(this.avatarSize / 2)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .linearGradient({
          direction: GradientDirection.RightBottom,
          colors: [
            [this.resolvedSpec().startColor, 0.0],
            [this.resolvedSpec().endColor, 1.0],
          ],
        })
      }
    }
    .width(this.avatarSize)
    .height(this.avatarSize)
    .borderRadius(this.avatarSize / 2)
    .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
    .clip(true)
    .onClick(() => {
      if (this.onAvatarClick) this.onAvatarClick();
    })
  }
}

/** 角色单聊流式打字脉冲气泡组件（卸载时自动清理 340ms 动画定时器）。 */
@Component
export struct NativeCharacterTypingBubble {
  @Prop statusText: string = '';
  @Prop fontScale: number = 1;
  @State private phase: number = 0;
  private pulseTimer: number = -1;

  aboutToAppear(): void {
    this.pulseTimer = setInterval((): void => {
      this.phase = (this.phase + 1) % 3;
    }, 340);
  }

  aboutToDisappear(): void {
    if (this.pulseTimer >= 0) {
      clearInterval(this.pulseTimer);
      this.pulseTimer = -1;
    }
  }

  build() {
    Row({ space: 8 }) {
      Row({ space: 5 }) {
        ForEach([0, 1, 2], (idx: number) => {
          Circle({ width: 7, height: 7 })
            .fill($r('app.color.native_chat_secondary'))
            .opacity(this.phase === idx ? 0.95 : 0.3)
            .translate({ y: this.phase === idx ? -2 : 0 })
            .animation({ duration: 240, curve: Curve.EaseInOut })
        }, (idx: number): string => idx.toString())
      }
      .alignItems(VerticalAlign.Center)

      if (this.statusText.length > 0) {
        Text(this.statusText)
          .fontSize(Math.round(12.5 * this.fontScale))
          .fontColor($r('app.color.native_chat_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }
    .padding({ left: 14, right: 14, top: 11, bottom: 11 })
    .borderRadius({ topLeft: 6, topRight: 18, bottomLeft: 18, bottomRight: 18 })
    .backgroundColor($r('app.color.native_chat_surface'))
    .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
  }
}

/** 创作会话消息下方展示的“角色独立演绎”调用记录折叠卡片组组件。 */
@Component
export struct NativeCharacterInvocationCards {
  @Prop records: CharacterInvocationRecord[] = [];
  @Prop fontScale: number = 1;
  @Prop locale: NativeLocale = 'zh-CN';
  @State private expandedIds: string[] = [];

  private isExpanded(id: string): boolean {
    return this.expandedIds.indexOf(id) >= 0;
  }

  private toggleExpand(id: string): void {
    if (this.isExpanded(id)) {
      this.expandedIds = this.expandedIds.filter((item: string): boolean => item !== id);
    } else {
      this.expandedIds = [...this.expandedIds, id];
    }
  }

  build() {
    if (this.records.length > 0) {
      Column({ space: 6 }) {
        ForEach(this.records, (rec: CharacterInvocationRecord) => {
          Column({ space: 6 }) {
            Row({ space: 8 }) {
              NativeCharacterAvatar({
                avatarPreset: rec.avatarPreset,
                avatarUri: rec.avatarUri ?? '',
                characterName: rec.characterName,
                avatarSize: 22,
              })
              Text(rec.characterName)
                .fontSize(Math.round(13 * this.fontScale))
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.native_chat_primary'))
                .maxLines(1)
              Text(rec.status === 'streaming'
                ? (this.locale === 'en-US' ? 'Speaking…' : '正在独立演绎…')
                : rec.status === 'error'
                  ? (this.locale === 'en-US' ? 'Failed' : '调用失败')
                  : (this.locale === 'en-US' ? 'Independent reply' : '角色独立演绎'))
                .fontSize(Math.round(11.5 * this.fontScale))
                .fontColor(rec.status === 'error' ? $r('app.color.native_chat_error') : $r('app.color.native_chat_blue_text'))
                .maxLines(1)
              Blank()
              if (rec.recalledMemoriesUsed > 0 || rec.triggeredLoreTitles.length > 0) {
                Text(`${rec.recalledMemoriesUsed} 记忆 · ${rec.triggeredLoreTitles.length} 词条`)
                  .fontSize(Math.round(11 * this.fontScale))
                  .fontColor($r('app.color.native_chat_secondary'))
                  .maxLines(1)
              }
              Text(this.isExpanded(rec.id) ? '收起' : '展开')
                .fontSize(Math.round(11.5 * this.fontScale))
                .fontColor($r('app.color.native_chat_secondary'))
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            .onClick(() => { this.toggleExpand(rec.id); })

            if (this.isExpanded(rec.id)) {
              if (rec.promptToCharacter.trim().length > 0) {
                Text(`导演指令：${rec.promptToCharacter.trim()}`)
                  .fontSize(Math.round(12 * this.fontScale))
                  .fontColor($r('app.color.native_chat_secondary'))
                  .width('100%')
              }
              if (rec.characterReply.trim().length > 0) {
                Text(rec.characterReply.trim())
                  .fontSize(Math.round(13 * this.fontScale))
                  .lineHeight(Math.round(19 * this.fontScale))
                  .fontColor($r('app.color.native_chat_primary'))
                  .width('100%')
              }
            }
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
          .borderRadius(12)
          .backgroundColor($r('app.color.native_chat_field'))
          .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
        }, (rec: CharacterInvocationRecord): string => `${rec.id}_${rec.status}_${rec.characterReply.length}`)
      }
      .width('100%')
    }
  }
}

/**
 * 角色工坊主半模态面板组件：提供角色列表检索、发起单聊、多渠道角色卡导入（相册/文件）及角色人设与双轨记忆编辑。
 */
@Component
export struct NativeCharacterStudioSheet {
  @Prop snapshot: CharacterStudioSnapshot = {
    version: 1,
    characters: [],
    creationGroups: [],
    worldbookEntries: [],
    bindings: [],
    invocations: [],
  };
  @Prop initialCharacterId: string = '';
  @Prop openNewEditor: boolean = false;
  @Prop canExtractFromActiveSession: boolean = false;
  /** 当前活跃会话绑定的角色 ID；仅当正在编辑的角色正是该单聊对象时才允许提炼记忆，防止跨会话污染。 */
  @Prop activeChatCharacterId: string = '';
  @Prop fontScale: number = 1;
  @Prop locale: NativeLocale = 'zh-CN';
  onSaveCharacter?: (card: CharacterCard, groupName: string, entries: WorldbookEntry[]) => Promise<boolean>;
  onDeleteCharacter?: (characterId: string) => Promise<boolean>;
  onStartCharacterChat?: (card: CharacterCard) => Promise<boolean>;
  onSaveMemory?: (memory: CharacterMemoryEntry) => Promise<boolean>;
  onDeleteMemory?: (characterId: string, memoryId: string) => Promise<boolean>;
  onExtractMemories?: (character: CharacterCard) => Promise<number>;
  onCancelCardImport?: () => void;
  onImportCharacterCardUri?: (uri: string, fileName: string) => Promise<ImportedCharacterDraft | undefined>;
  onSaveAvatarFromUri?: (uri: string) => Promise<string | undefined>;
  onSaveAvatarBytes?: (bytes: Uint8Array, ext: string) => Promise<string>;
  onDiscardAvatar?: (path: string) => void;
  private editorGeneration: number = 0;
  private avatarGeneration: number = 0;
  private stagedAvatar: string = '';
  onToast?: (msg: string) => void;
  onClose?: () => void;

  @State private searchQuery: string = '';
  @State private editing: boolean = false;
  @State private editingId: string = '';
  @State private nameInput: string = '';
  @State private aliasesInput: string = '';
  @State private avatarPreset: string = 'ink_sword';
  @State private avatarUri: string = '';
  @State private personaInput: string = '';
  @State private openingInput: string = '';
  @State private newMemContent: string = '';
  @State private newMemKeywords: string = '';
  @State private newMemCategory: string = MEMORY_DEFAULT_CATEGORY;
  @State private newMemSlotKey: string = '';
  @State private newMemPinned: boolean = false;
  @State private importingBusy: boolean = false;
  @State private extractingBusy: boolean = false;
  @State private pendingEmbeddedLore: WorldbookEntry[] = [];
  @State private pendingWorldbookName: string = '';

  aboutToAppear(): void {
    if (this.initialCharacterId.length > 0) {
      const found = this.snapshot.characters.find((c: CharacterCard): boolean => c.id === this.initialCharacterId);
      if (found) {
        this.beginEdit(found);
        return;
      }
    }
    if (this.openNewEditor) {
      this.beginCreate();
    }
  }

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private fs(base: number): number {
    return Math.round(base * this.fontScale * 10) / 10;
  }

  private editingCard(): CharacterCard | undefined {
    if (!this.editingId) return undefined;
    return this.snapshot.characters.find((c: CharacterCard): boolean => c.id === this.editingId);
  }

  private filteredCharacters(): CharacterCard[] {
    const q = this.searchQuery.trim().toLowerCase();
    if (!q) return this.snapshot.characters;
    return this.snapshot.characters.filter((c: CharacterCard): boolean => {
      if (c.name.toLowerCase().indexOf(q) >= 0) return true;
      for (let i = 0; i < c.aliases.length; i++) {
        if (c.aliases[i].toLowerCase().indexOf(q) >= 0) return true;
      }
      if (combinedCharacterPersona(c).toLowerCase().includes(q) || c.openingGreeting.toLowerCase().includes(q)) return true;
      return c.memories.some((entry: CharacterMemoryEntry): boolean =>
        entry.content.toLowerCase().includes(q) || entry.keywords.some((key: string): boolean => key.toLowerCase().includes(q)));
    });
  }

  /** 重置角色编辑器状态，递增代数取消在途导入/选图任务，并回收尚未保存提交的暂存头像文件。 */
  private resetEditor(): void {
    if (this.importingBusy) this.onCancelCardImport?.();
    this.editorGeneration++;
    this.avatarGeneration++;
    if (this.stagedAvatar && !this.savingCard) this.onDiscardAvatar?.(this.stagedAvatar);
    this.stagedAvatar = '';
    this.editing = false;
    this.avatarPending = false;
    this.expandedText = '';
    this.editingId = '';
    this.nameInput = '';
    this.aliasesInput = '';
    this.avatarPreset = CHARACTER_AVATAR_PRESETS[0].key;
    this.avatarUri = '';
    this.personaInput = '';
    this.openingInput = '';
    this.pendingEmbeddedLore = [];
    this.pendingWorldbookName = '';
    this.resetMemoryDraft();
  }

  aboutToDisappear(): void {
    this.resetEditor();
  }

  private beginCreate(): void {
    this.resetEditor();
    this.editing = true;
  }

  private setDraftAvatar(path: string): void {
    if (this.stagedAvatar && this.stagedAvatar !== path) this.onDiscardAvatar?.(this.stagedAvatar);
    this.stagedAvatar = path;
    this.avatarUri = path;
  }

  private beginEdit(card: CharacterCard): void {
    this.resetEditor();
    this.editing = true;
    this.editingId = card.id;
    this.nameInput = card.name;
    this.aliasesInput = card.aliases.join('，');
    this.avatarPreset = card.avatarPreset || CHARACTER_AVATAR_PRESETS[0].key;
    this.avatarUri = card.avatarUri ?? '';
    this.personaInput = combinedCharacterPersona(card);
    this.openingInput = card.openingGreeting;
    this.pendingEmbeddedLore = [];
    this.pendingWorldbookName = '';
    this.resetMemoryDraft();
  }

  private resetMemoryDraft(): void {
    this.newMemContent = '';
    this.newMemKeywords = '';
    this.newMemCategory = MEMORY_DEFAULT_CATEGORY;
    this.newMemSlotKey = '';
    this.newMemPinned = false;
  }

  /** 将解析出的外部角色卡草稿（PNG/CHARX/JSON/AI 识图）填入新建表单并异步持久化其附带头像字节。 */
  private async applyImportedDraft(draft: ImportedCharacterDraft): Promise<void> {
    this.beginCreate();
    const generation = this.editorGeneration;
    this.nameInput = draft.name;
    this.aliasesInput = draft.aliases.join('，');
    this.personaInput = draft.persona;
    this.openingInput = draft.openingGreeting;
    this.pendingEmbeddedLore = draft.embeddedWorldbook;
    this.pendingWorldbookName = draft.worldbookName;
    if (draft.avatarImageBytes && draft.avatarImageBytes.length > 0 && this.onSaveAvatarBytes) {
      const saved = await this.onSaveAvatarBytes(draft.avatarImageBytes, draft.avatarExt);
      if (generation !== this.editorGeneration) {
        if (saved) this.onDiscardAvatar?.(saved);
        return;
      }
      if (saved) this.setDraftAvatar(saved);
    }
    if (this.onToast) {
      const loreHint = draft.embeddedWorldbook.length > 0 ? `，附带 ${draft.embeddedWorldbook.length} 条世界书` : '';
      this.onToast(`已通过「${draft.sourceKind}」填入角色设定${loreHint}`);
    }
  }

  /** 拉起系统相册单选图片作为角色自定义头像（带 `avatarGeneration` 防过期竞态保护）。 */
  private async pickAvatarPhoto(): Promise<void> {
    if (!this.onSaveAvatarFromUri || this.savingCard || this.importingBusy || this.avatarPending) return;
    this.avatarPending = true;
    const generation = ++this.avatarGeneration;
    try {
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 1;
      const res = await photoPicker.select(opts);
      if (res && res.photoUris && res.photoUris.length > 0) {
        if (generation !== this.avatarGeneration || !this.editing) return;
        const saved = await this.onSaveAvatarFromUri(res.photoUris[0]);
        if (!saved) throw new Error('Avatar unavailable');
        if (generation !== this.avatarGeneration || !this.editing) {
          this.onDiscardAvatar?.(saved);
          return;
        }
        this.setDraftAvatar(saved);
      }
    } catch {
      if (generation === this.avatarGeneration && this.onToast) {
        this.onToast(this.label('无法读取所选头像图片', 'Unable to read selected photo'));
      }
    } finally {
      if (generation === this.avatarGeneration) this.avatarPending = false;
    }
  }

  /** 从系统相册选择角色卡图片（内嵌元数据 PNG 或普通人物设定图触发 AI 识图建卡）。 */
  private async importFromPhotoCard(): Promise<void> {
    if (!this.onImportCharacterCardUri || this.importingBusy) return;
    const generation = this.editorGeneration;
    this.importingBusy = true;
    try {
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 1;
      const res = await photoPicker.select(opts);
      if (res && res.photoUris && res.photoUris.length > 0) {
        const uri = res.photoUris[0];
        if (generation !== this.editorGeneration) return;
        const draft = await this.onImportCharacterCardUri(uri, uri.split('/').pop() ?? 'card.png');
        if (draft && generation === this.editorGeneration) await this.applyImportedDraft(draft);
      }
    } catch (err) {
      if (this.onToast) this.onToast((err as Error).message || this.label('角色卡导入失败', 'Import failed'));
    } finally {
      this.importingBusy = false;
    }
  }

  /** 从系统文件选择器导入 `.png` / `.charx` / `.json` / `.zip` 等角色卡文件。 */
  private async importFromDocumentCard(): Promise<void> {
    if (!this.onImportCharacterCardUri || this.importingBusy) return;
    const generation = this.editorGeneration;
    this.importingBusy = true;
    try {
      const host = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(host);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.png', '.jpg', '.jpeg', '.webp', '.charx', '.json', '.zip'];
      const uris = await docPicker.select(opts);
      if (uris && uris.length > 0) {
        const uri = uris[0];
        if (generation !== this.editorGeneration) return;
        const draft = await this.onImportCharacterCardUri(uri, uri.split('/').pop() ?? 'card.json');
        if (draft && generation === this.editorGeneration) await this.applyImportedDraft(draft);
      }
    } catch (err) {
      if (this.onToast) this.onToast((err as Error).message || this.label('角色卡导入失败', 'Import failed'));
    } finally {
      this.importingBusy = false;
    }
  }

  @State private savingCard: boolean = false;
  @State private avatarPending: boolean = false;
  @State private expandedText: string = '';

  /** 校验并异步提交保存当前新建或编辑的角色卡（含随卡导入的内嵌世界书词条）。 */
  private async commitSave(): Promise<void> {
    if (!this.editing || this.savingCard || this.importingBusy || this.avatarPending || !this.onSaveCharacter) return;
    const cleanName = this.nameInput.trim();
    if (!cleanName) {
      if (this.onToast) this.onToast(this.label('请先输入角色名称', 'Please enter a character name'));
      return;
    }
    const existing = this.editingCard();
    const now = Date.now();
    const cid = existing ? existing.id : generateStudioId();
    const card: CharacterCard = {
      id: cid,
      name: cleanName,
      aliases: splitCommaKeywords(this.aliasesInput),
      avatarPreset: this.avatarPreset,
      avatarUri: this.avatarUri.trim().length > 0 ? this.avatarUri.trim() : undefined,
      personality: '',
      persona: this.personaInput.trim(),
      openingGreeting: this.openingInput.trim(),
      memories: existing ? existing.memories : [],
      createdAt: existing ? existing.createdAt : now,
      updatedAt: now,
    };
    const groupName = this.pendingWorldbookName || `${cleanName} · 角色世界书`;
    const generation = this.editorGeneration;
    const staged = this.stagedAvatar;
    this.avatarGeneration++;
    this.savingCard = true;
    let saved = false;
    try {
      saved = await this.onSaveCharacter(card, groupName, this.pendingEmbeddedLore);
    } finally {
      this.savingCard = false;
      if (!saved && staged && generation !== this.editorGeneration) this.onDiscardAvatar?.(staged);
    }
    if (!saved || generation !== this.editorGeneration) return;
    this.stagedAvatar = '';
    this.resetEditor();
    if (this.initialCharacterId || this.openNewEditor) this.onClose?.();
    if (this.onToast) this.onToast(this.label('角色卡已保存', 'Character saved'));
  }

  /** 校验并向当前编辑角色手动新增一条长期记忆或可变状态槽记录。 */
  private async commitAddMemory(): Promise<void> {
    const card = this.editingCard();
    const content = this.newMemContent.trim();
    if (!card || !content || !this.onSaveMemory) return;
    const now = Date.now();
    const slotKey = normalizeMemorySlotKey(this.newMemSlotKey);
    const entry: CharacterMemoryEntry = {
      id: generateStudioId(),
      characterId: card.id,
      content,
      keywords: splitCommaKeywords(this.newMemKeywords),
      category: this.newMemCategory || MEMORY_DEFAULT_CATEGORY,
      slotKey,
      isPinned: slotKey.length > 0 ? false : this.newMemPinned,
      createdAt: now,
      updatedAt: now,
    };
    if (!await this.onSaveMemory(entry)) return;
    this.resetMemoryDraft();
    if (this.onToast) this.onToast(this.label('已添加角色记忆', 'Memory added'));
  }

  /** 调用当前活跃对话渠道从最近聊天记录中自动提炼当前角色的新增事件与状态槽更新。 */
  private async runMemoryExtraction(): Promise<void> {
    const card = this.editingCard();
    if (!card || !this.onExtractMemories || this.extractingBusy) return;
    if (!this.canExtractFromActiveSession || this.activeChatCharacterId !== card.id) {
      if (this.onToast) {
        this.onToast(this.label('只能从该角色自己的单聊会话中提炼记忆，请先切换到与TA的单聊。',
          'Memories can only be extracted from this character\'s own chat. Open this character\'s chat first.'));
      }
      return;
    }
    this.extractingBusy = true;
    try {
      const count = await this.onExtractMemories(card);
      if (this.onToast) {
        this.onToast(count > 0
          ? this.label(`已从当前会话提炼 ${count} 条角色记忆`, `Extracted ${count} memories`)
          : this.label('当前会话暂无新的可沉淀记忆', 'No new memories found'));
      }
    } catch (err) {
      if (this.onToast) this.onToast((err as Error).message || this.label('提炼失败', 'Extraction failed'));
    } finally {
      this.extractingBusy = false;
    }
  }

  @Builder
  private rosterView() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Column({ space: 3 }) {
          Text(this.label('角色卡中心', 'Characters')).fontSize(this.fs(18)).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.native_chat_primary'))
          Text(this.label('管理角色设定与长期记忆', 'Profiles and long-term memory')).fontSize(this.fs(12))
            .fontColor($r('app.color.native_chat_secondary')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Button(this.label('新建', 'New'), { type: ButtonType.Capsule })
          .height(32)
          .fontSize(this.fs(13))
          .backgroundColor($r('app.color.native_chat_blue'))
          .fontColor('#FFFFFF')
          .onClick(() => { this.beginCreate(); })
        Button(this.label('完成', 'Done'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32)
          .fontSize(this.fs(13))
          .fontColor($r('app.color.native_chat_secondary'))
          .onClick(() => { if (this.onClose) this.onClose(); })
      }
      .width('100%')

      Row({ space: 8 }) {
        TextInput({ text: this.searchQuery, placeholder: this.label('搜索名称、别名、设定或记忆…', 'Search profiles and memories…') })
          .height(38)
          .layoutWeight(1)
          .fontSize(this.fs(14))
          .fontColor($r('app.color.native_chat_primary'))
          .placeholderColor($r('app.color.native_chat_secondary'))
          .backgroundColor($r('app.color.native_chat_field'))
          .borderRadius(12)
          .padding({ left: 12, right: 12 })
          .onChange((v: string) => { this.searchQuery = v; })
      }
      .width('100%')

      Row({ space: 8 }) {
        Button(this.importingBusy ? this.label('解析中…', 'Importing…') : this.label('从相册导入卡片', 'From Photos'),
          { type: ButtonType.Capsule })
          .height(34)
          .layoutWeight(1)
          .fontSize(this.fs(12.5))
          .backgroundColor($r('app.color.native_chat_selected'))
          .fontColor($r('app.color.native_chat_blue_text'))
          .enabled(!this.importingBusy)
          .onClick(() => { void this.importFromPhotoCard(); })
        Button(this.label('从文件导入卡片', 'From Files'), { type: ButtonType.Capsule })
          .height(34)
          .layoutWeight(1)
          .fontSize(this.fs(12.5))
          .backgroundColor($r('app.color.native_chat_field'))
          .fontColor($r('app.color.native_chat_primary'))
          .enabled(!this.importingBusy)
          .onClick(() => { void this.importFromDocumentCard(); })
      }
      .width('100%')

      if (this.filteredCharacters().length === 0) {
        Column({ space: 8 }) {
          Text(this.snapshot.characters.length === 0
            ? this.label('还没有创建任何角色', 'No characters yet')
            : this.label('未找到匹配的角色', 'No matching characters'))
            .fontSize(this.fs(15))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
          Text(this.label('可新建专属角色卡，或导入 PNG / CHARX / SillyTavern JSON 角色卡。',
            'Create a character card or import PNG / CHARX / JSON cards.'))
            .fontSize(this.fs(13))
            .fontColor($r('app.color.native_chat_secondary'))
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .padding({ top: 36, bottom: 36, left: 16, right: 16 })
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: 10 }) {
          ForEach(this.filteredCharacters(), (card: CharacterCard) => {
            ListItem() {
              Row({ space: 12 }) {
                NativeCharacterAvatar({
                  avatarPreset: card.avatarPreset,
                  avatarUri: card.avatarUri ?? '',
                  characterName: card.name,
                  avatarSize: 44,
                })
                Column({ space: 3 }) {
                  Row({ space: 6 }) {
                    Text(card.name)
                      .fontSize(this.fs(15.5))
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.native_chat_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${card.memories.length} 记忆`)
                      .fontSize(this.fs(11))
                      .fontColor($r('app.color.native_chat_blue_text'))
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                      .borderRadius(8)
                      .backgroundColor($r('app.color.native_chat_selected'))
                  }
                  Text(combinedCharacterPersona(card) || this.label('暂未填写设定', 'No persona yet'))
                    .fontSize(this.fs(12.5))
                    .fontColor($r('app.color.native_chat_secondary'))
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Row({ space: 6 }) {
                  Button(this.label('对话', 'Chat'), { type: ButtonType.Capsule })
                    .height(30)
                    .fontSize(this.fs(12))
                    .backgroundColor($r('app.color.native_chat_selected'))
                    .fontColor($r('app.color.native_chat_blue_text'))
                    .onClick(async () => {
                      if (!this.onStartCharacterChat || !await this.onStartCharacterChat(card)) return;
                      if (this.onClose) this.onClose();
                    })
                  Button(this.label('编辑', 'Edit'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
                    .height(30)
                    .fontSize(this.fs(12))
                    .fontColor($r('app.color.native_chat_secondary'))
                    .onClick(() => { this.beginEdit(card); })
                }
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 10, bottom: 10 })
              .borderRadius(14)
              .backgroundColor($r('app.color.native_chat_surface'))
              .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
              .onClick(() => { this.beginEdit(card); })
            }
          }, (card: CharacterCard): string => `${card.id}_${card.updatedAt}_${card.memories.length}`)
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 18 })
  }

  @Builder
  private expandedEditor() {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        Text(this.expandedText === 'persona' ? this.label('角色设定', 'Character profile') : this.label('开场白', 'Opening greeting'))
          .fontSize(this.fs(18)).fontWeight(FontWeight.Bold).fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
        Button(this.label('完成', 'Done'), { type: ButtonType.Capsule }).height(36).fontSize(this.fs(14))
          .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
          .onClick(() => { this.expandedText = ''; })
      }.width('100%')
      TextArea({ text: this.expandedText === 'persona' ? this.personaInput : this.openingInput })
        .width('100%').layoutWeight(1).fontSize(this.fs(16)).fontColor($r('app.color.native_chat_primary'))
        .backgroundColor($r('app.color.native_chat_field')).borderRadius(18).padding(16)
        .onChange((value: string): void => {
          if (this.expandedText === 'persona') this.personaInput = value;
          else if (this.expandedText === 'opening') this.openingInput = value;
        })
    }.width('100%').height('100%').padding(16)
  }

  @Builder
  private editorView() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Button(this.initialCharacterId || this.openNewEditor ? this.label('关闭', 'Close') : this.label('返回', 'Back'),
          { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32)
          .fontSize(this.fs(13))
          .fontColor($r('app.color.native_chat_secondary'))
          .enabled(!this.savingCard)
          .onClick(() => {
            if (this.initialCharacterId || this.openNewEditor) this.onClose?.();
            else this.resetEditor();
          })
        Text(this.editingId ? this.label('角色卡设置', 'Character settings') : this.label('新建角色卡', 'New character'))
          .fontSize(this.fs(17))
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.native_chat_primary'))
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
        Button(this.label('保存', 'Save'), { type: ButtonType.Capsule })
          .height(32)
          .fontSize(this.fs(13))
          .backgroundColor($r('app.color.native_chat_blue'))
          .fontColor('#FFFFFF')
          .enabled(!!this.nameInput.trim() && !this.importingBusy && !this.avatarPending && !this.savingCard)
          .onClick(() => { void this.commitSave(); })
      }
      .width('100%')

      Scroll() {
        Column({ space: 14 }) {
          Row({ space: 14 }) {
            NativeCharacterAvatar({
              avatarPreset: this.avatarPreset,
              avatarUri: this.avatarUri,
              characterName: this.nameInput || '角',
              avatarSize: 64,
              onAvatarClick: (): void => { void this.pickAvatarPhoto(); },
            })
            Column({ space: 8 }) {
              Row({ space: 8 }) {
                Button(this.label('从相册选头像', 'Pick Photo'), { type: ButtonType.Capsule })
                  .height(30)
                  .fontSize(this.fs(12))
                  .backgroundColor($r('app.color.native_chat_selected'))
                  .fontColor($r('app.color.native_chat_blue_text'))
                  .onClick(() => { void this.pickAvatarPhoto(); })
                if (this.avatarUri.length > 0) {
                  Button(this.label('恢复默认', 'Clear'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
                    .height(30)
                    .fontSize(this.fs(12))
                    .fontColor($r('app.color.native_chat_secondary'))
                    .enabled(!this.avatarPending && !this.savingCard)
                    .onClick(() => { if (!this.savingCard) { this.avatarGeneration++; this.setDraftAvatar(''); } })
                }
              }
              Row({ space: 6 }) {
                Button(this.importingBusy ? this.label('解析中…', 'Parsing…') : this.label('相册导入卡片', 'Photo Card'),
                  { type: ButtonType.Capsule })
                  .height(28)
                  .fontSize(this.fs(11.5))
                  .backgroundColor($r('app.color.native_chat_field'))
                  .fontColor($r('app.color.native_chat_primary'))
                  .enabled(!this.importingBusy)
                  .onClick(() => { void this.importFromPhotoCard(); })
                Button(this.label('文件导入卡片', 'File Card'), { type: ButtonType.Capsule })
                  .height(28)
                  .fontSize(this.fs(11.5))
                  .backgroundColor($r('app.color.native_chat_field'))
                  .fontColor($r('app.color.native_chat_primary'))
                  .enabled(!this.importingBusy)
                  .onClick(() => { void this.importFromDocumentCard(); })
              }
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%').padding(12).borderRadius(18).backgroundColor($r('app.color.native_chat_surface'))

          Column({ space: 6 }) {
            Text(this.label('角色名称', 'Name'))
              .fontSize(this.fs(13))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_secondary'))
            TextInput({ text: this.nameInput, placeholder: this.label('例如：沈听澜', 'Character name') })
              .height(42)
              .fontSize(this.fs(15))
              .fontColor($r('app.color.native_chat_primary'))
              .backgroundColor($r('app.color.native_chat_field'))
              .borderRadius(12)
              .padding({ left: 12, right: 12 })
              .onChange((v: string) => { this.nameInput = v; })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text(this.label('称呼与别名', 'Aliases'))
              .fontSize(this.fs(13))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_secondary'))
            TextInput({ text: this.aliasesInput, placeholder: this.label('用逗号分隔，选填', 'Optional, separated by commas') })
              .height(40)
              .fontSize(this.fs(14))
              .fontColor($r('app.color.native_chat_primary'))
              .backgroundColor($r('app.color.native_chat_field'))
              .borderRadius(12)
              .padding({ left: 12, right: 12 })
              .onChange((v: string) => { this.aliasesInput = v; })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Row({ space: 6 }) {
              Text(this.label('角色设定', 'Character profile')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
              Button(this.label('展开编辑', 'Expand'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                .height(30).fontSize(this.fs(13)).fontColor($r('app.color.native_chat_blue_text'))
                .onClick(() => { this.expandedText = 'persona'; })
            }.width('100%')
            TextArea({
              text: this.personaInput,
              placeholder: this.label('描述角色的身份背景、性格脾气、说话习惯、价值观与边界…', 'Describe background, personality, tone…'),
            })
              .height(140)
              .fontSize(this.fs(14))
              .fontColor($r('app.color.native_chat_primary'))
              .backgroundColor($r('app.color.native_chat_field'))
              .borderRadius(12)
              .padding(12)
              .onChange((v: string) => { this.personaInput = v; })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Row({ space: 6 }) {
              Text(this.label('开场白', 'Opening greeting')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
              Button(this.label('展开编辑', 'Expand'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                .height(30).fontSize(this.fs(13)).fontColor($r('app.color.native_chat_blue_text'))
                .onClick(() => { this.expandedText = 'opening'; })
            }.width('100%')
            TextArea({
              text: this.openingInput,
              placeholder: this.label('角色对你说出的第一句话…', 'First greeting message…'),
            })
              .height(84)
              .fontSize(this.fs(14))
              .fontColor($r('app.color.native_chat_primary'))
              .backgroundColor($r('app.color.native_chat_field'))
              .borderRadius(12)
              .padding(12)
              .onChange((v: string) => { this.openingInput = v; })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          if (this.editingCard()) {
            Divider().color($r('app.color.native_chat_stroke'))

            Row({ space: 8 }) {
              Column({ space: 2 }) {
                Text(this.label('角色长期记忆', 'Long-term memory'))
                  .fontSize(this.fs(14.5))
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.native_chat_primary'))
                Text(this.label('提炼使用当前渠道的最近对话和角色资料，可能产生费用', 'Extraction sends recent turns and character details to this provider. Charges may apply.'))
                  .fontSize(this.fs(11.5))
                  .fontColor($r('app.color.native_chat_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              if (this.canExtractFromActiveSession && this.activeChatCharacterId === this.editingCard()?.id) {
                Button(this.extractingBusy ? this.label('提炼中…', 'Extracting…') : this.label('从会话提炼', 'Extract'),
                  { type: ButtonType.Capsule })
                  .height(30)
                  .fontSize(this.fs(12))
                  .backgroundColor($r('app.color.native_chat_selected'))
                  .fontColor($r('app.color.native_chat_blue_text'))
                  .enabled(!this.extractingBusy)
                  .onClick(() => { void this.runMemoryExtraction(); })
              }
            }
            .width('100%')

            Column({ space: 8 }) {
              TextInput({ text: this.newMemContent, placeholder: this.label('手动记录一条角色长期记忆…', 'Add a memory…') })
                .height(38)
                .fontSize(this.fs(13.5))
                .fontColor($r('app.color.native_chat_primary'))
                .backgroundColor($r('app.color.native_chat_field'))
                .borderRadius(10)
                .padding({ left: 10, right: 10 })
                .onChange((v: string) => { this.newMemContent = v; })

              Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
                ForEach(MEMORY_CATEGORIES, (cat: string) => {
                  Button(cat, { type: ButtonType.Capsule })
                    .height(26)
                    .fontSize(this.fs(11.5))
                    .backgroundColor(this.newMemCategory === cat ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                    .fontColor(this.newMemCategory === cat ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                    .onClick(() => {
                      if (cat !== '状态' && cat !== '关系' && cat !== '秘密') this.newMemSlotKey = '';
                      // FL-36：切入可变状态分类时同步复位隐藏的常驻勾选，避免从「事件」勾选的 newMemPinned 泄露为已不可见的置顶。
                      if (cat === '状态' || cat === '关系' || cat === '秘密') this.newMemPinned = false;
                      this.newMemCategory = cat;
                    })
                }, (cat: string): string => cat)
              }
              .width('100%')

              Row({ space: 8 }) {
                TextInput({ text: this.newMemKeywords, placeholder: this.label('关键词（逗号分隔）', 'Keywords') })
                  .height(34)
                  .layoutWeight(1)
                  .fontSize(this.fs(12.5))
                  .backgroundColor($r('app.color.native_chat_field'))
                  .borderRadius(10)
                  .padding({ left: 10, right: 10 })
                  .onChange((v: string) => { this.newMemKeywords = v; })
                if (this.newMemCategory === '状态' || this.newMemCategory === '关系' || this.newMemCategory === '秘密') {
                  TextInput({ text: this.newMemSlotKey, placeholder: this.label('状态槽位名', 'Slot key') })
                    .height(34)
                    .layoutWeight(1)
                    .fontSize(this.fs(12.5))
                    .backgroundColor($r('app.color.native_chat_field'))
                    .borderRadius(10)
                    .padding({ left: 10, right: 10 })
                    .onChange((v: string) => { this.newMemSlotKey = v; })
                } else {
                  Row({ space: 4 }) {
                    Checkbox().select(this.newMemPinned).width(16).height(16)
                      .onChange((checked: boolean) => { this.newMemPinned = checked; })
                    Text(this.label('常驻', 'Pin')).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                  }
                }
                Button(this.label('添加', 'Add'), { type: ButtonType.Capsule })
                  .height(34)
                  .fontSize(this.fs(12.5))
                  .backgroundColor($r('app.color.native_chat_blue'))
                  .fontColor('#FFFFFF')
                  .enabled(this.newMemContent.trim().length > 0)
                  .onClick(() => { void this.commitAddMemory(); })
              }
              .width('100%')
            }
            .width('100%')
            .padding(10)
            .borderRadius(12)
            .backgroundColor($r('app.color.native_chat_surface'))
            .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })

            ForEach(this.editingCard()?.memories ?? [], (mem: CharacterMemoryEntry) => {
              Row({ space: 8 }) {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    Text(mem.category || MEMORY_DEFAULT_CATEGORY)
                      .fontSize(this.fs(11))
                      .fontColor($r('app.color.native_chat_blue_text'))
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                      .borderRadius(6)
                      .backgroundColor($r('app.color.native_chat_selected'))
                    if (isMutableMemoryCategory(mem) && mem.slotKey.length > 0) {
                      Text(`槽位:${mem.slotKey}`)
                        .fontSize(this.fs(11))
                        .fontColor($r('app.color.native_chat_secondary'))
                    } else if (mem.isPinned) {
                      Text(this.label('常驻记忆', 'Pinned'))
                        .fontSize(this.fs(11))
                        .fontColor($r('app.color.native_chat_blue_text'))
                    }
                  }
                  Text(mem.content)
                    .fontSize(this.fs(13))
                    .fontColor($r('app.color.native_chat_primary'))
                    .width('100%')
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Button(this.label('删除', 'Del'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
                  .height(28)
                  .fontSize(this.fs(12))
                  .fontColor($r('app.color.native_chat_error'))
                  .onClick(() => {
                    if (this.onDeleteMemory) void this.onDeleteMemory(mem.characterId, mem.id);
                  })
              }
              .width('100%')
              .padding(10)
              .borderRadius(12)
              .backgroundColor($r('app.color.native_chat_surface'))
              .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
            }, (mem: CharacterMemoryEntry): string => `${mem.id}_${mem.updatedAt}`)

            Button(this.label('删除该角色卡', 'Delete Character'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
              .width('100%')
              .height(40)
              .fontSize(this.fs(14))
              .fontColor($r('app.color.native_chat_error'))
              .onClick(async () => {
                const cid = this.editingId;
                const generation = this.editorGeneration;
                if (cid && !this.savingCard && this.onDeleteCharacter) {
                  if (!await this.onDeleteCharacter(cid)) return;
                  if (generation === this.editorGeneration) this.resetEditor();
                }
              })
          }
        }
        .width('100%')
        .padding({ bottom: 32 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 16 })
  }

  build() {
    Column() {
      if (this.editing && this.expandedText) {
        this.expandedEditor()
      } else if (this.editing) {
        this.editorView()
      } else {
        this.rosterView()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.native_chat_bg'))
  }
}

/**
 * 多角色创作项目与世界书管理半模态面板组件（包含“项目信息”、“世界书”与“检索沙盒”三个子页签）。
 */
@Component
export struct NativeCreationProjectSheet {
  @Prop @Watch('syncProjectSnapshot') snapshot: CharacterStudioSnapshot = {
    version: 1,
    characters: [],
    creationGroups: [],
    worldbookEntries: [],
    bindings: [],
    invocations: [],
  };
  @Prop groupId: string = '';
  @Prop fontScale: number = 1;
  @Prop locale: NativeLocale = 'zh-CN';
  onSaveGroup?: (group: CreationGroup, baseline?: CreationGroup) => Promise<boolean>;
  onDeleteGroup?: (groupId: string) => Promise<boolean>;
  onStartCreationSession?: (group: CreationGroup) => Promise<boolean>;
  onSaveWorldbook?: (entry: WorldbookEntry) => Promise<boolean>;
  onDeleteWorldbook?: (entryId: string) => Promise<boolean>;
  onExportProject?: (group: CreationGroup) => void;
  onImportProject?: (groupId: string) => void;
  onToast?: (msg: string) => void;
  onClose?: () => void;

  @State private activeTab: number = 0;
  @State private savingProject: boolean = false;
  private projectBaseline?: CreationGroup;
  @State private resolvedGroupId: string = '';
  @State private nameInput: string = '';
  @State private descInput: string = '';
  @State private selectedCharIds: string[] = [];

  @State private editingLoreId: string = '';
  @State private loreEditorOpen: boolean = false;
  @State private loreTitle: string = '';
  @State private loreCategory: string = '设定';
  @State private loreContent: string = '';
  @State private loreKeywords: string = '';
  @State private loreActivation: LoreActivationMode = 'keyword';
  @State private loreVisibility: LoreVisibilityScope = 'all';
  @State private loreAllowedCharIds: string[] = [];
  @State private lorePriority: number = 60;
  @State private loreEnabled: boolean = true;

  @State private sandboxQuery: string = '';
  @State private sandboxActorId: string = '';
  @State private sandboxResult?: KnowledgeRetrievalResult = undefined;

  aboutToAppear(): void {
    const found = this.groupId
      ? this.snapshot.creationGroups.find((g: CreationGroup): boolean => g.id === this.groupId)
      : undefined;
    this.projectBaseline = found;
    if (found) {
      this.resolvedGroupId = found.id;
      this.nameInput = found.name;
      this.descInput = found.description;
      this.selectedCharIds = [...found.characterIds];
    } else {
      this.resolvedGroupId = generateStudioId();
      this.nameInput = '';
      this.descInput = '';
      this.selectedCharIds = [];
    }
  }

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private fs(base: number): number {
    return Math.round(base * this.fontScale * 10) / 10;
  }

  /** 当外部快照更新（如项目包导入完成）时，基于基线三路合并本地未保存表单草稿与最新项目数据。 */
  private syncProjectSnapshot(): void {
    if (!this.resolvedGroupId) return;
    const latest = this.existingGroup();
    if (!latest) return;
    const draft: CreationGroup = {
      id: latest.id, name: this.nameInput, description: this.descInput, characterIds: this.selectedCharIds,
      createdAt: latest.createdAt, updatedAt: latest.updatedAt,
    };
    const merged = this.projectBaseline ? reconcileStudioProject(draft, this.projectBaseline, latest) : latest;
    this.projectBaseline = latest;
    this.nameInput = merged.name;
    this.descInput = merged.description;
    this.selectedCharIds = merged.characterIds.slice();
    this.sandboxResult = undefined;
  }

  private existingGroup(): CreationGroup | undefined {
    return this.snapshot.creationGroups.find((g: CreationGroup): boolean => g.id === this.resolvedGroupId);
  }

  private groupEntries(): WorldbookEntry[] {
    return this.snapshot.worldbookEntries.filter((w: WorldbookEntry): boolean => w.groupId === this.resolvedGroupId);
  }

  private toggleGroupCharacter(cid: string): void {
    if (this.selectedCharIds.indexOf(cid) >= 0) {
      this.selectedCharIds = this.selectedCharIds.filter((id: string): boolean => id !== cid);
    } else {
      this.selectedCharIds = [...this.selectedCharIds, cid];
    }
  }

  private toggleAllowedCharacter(cid: string): void {
    if (this.loreAllowedCharIds.indexOf(cid) >= 0) {
      this.loreAllowedCharIds = this.loreAllowedCharIds.filter((id: string): boolean => id !== cid);
    } else {
      this.loreAllowedCharIds = [...this.loreAllowedCharIds, cid];
    }
  }

  /** 校验并保存创作项目基础信息与参演角色名单。 */
  private async commitSaveGroup(closeAfter: boolean): Promise<CreationGroup | undefined> {
    if (this.savingProject) return undefined;
    const name = this.nameInput.trim();
    if (!name) {
      if (this.onToast) this.onToast(this.label('请填写项目名称', 'Please enter a project name'));
      return undefined;
    }
    const existing = this.existingGroup();
    const now = Date.now();
    const grp: CreationGroup = {
      id: this.resolvedGroupId,
      name,
      description: this.descInput.trim(),
      characterIds: [...this.selectedCharIds],
      createdAt: existing ? existing.createdAt : now,
      updatedAt: now,
    };
    this.savingProject = true;
    try {
      if (!this.onSaveGroup || !await this.onSaveGroup(grp, this.projectBaseline)) return undefined;
    } finally {
      this.savingProject = false;
    }
    if (this.onToast) this.onToast(this.label('创作项目已保存', 'Project saved'));
    if (closeAfter && this.onClose) this.onClose();
    return grp;
  }

  private openNewLore(): void {
    this.loreEditorOpen = true;
    this.editingLoreId = '';
    this.loreTitle = '';
    this.loreCategory = '设定';
    this.loreContent = '';
    this.loreKeywords = '';
    this.loreActivation = 'keyword';
    this.loreVisibility = 'all';
    this.loreAllowedCharIds = [];
    this.lorePriority = 60;
    this.loreEnabled = true;
  }

  private openEditLore(entry: WorldbookEntry): void {
    this.loreEditorOpen = true;
    this.editingLoreId = entry.id;
    this.loreTitle = entry.title;
    this.loreCategory = entry.category;
    this.loreContent = entry.content;
    this.loreKeywords = entry.keywords.join('，');
    this.loreActivation = entry.activationMode;
    this.loreVisibility = entry.visibilityScope;
    this.loreAllowedCharIds = [...entry.allowedCharacterIds];
    this.lorePriority = entry.priority;
    this.loreEnabled = entry.enabled;
  }

  /** 保存新建或编辑的世界书词条（若所属新建项目尚未落盘则先自动保存项目）。 */
  private async commitSaveLore(): Promise<void> {
    const title = this.loreTitle.trim();
    const content = this.loreContent.trim();
    if (!title || !content) {
      if (this.onToast) this.onToast(this.label('请填写词条标题与内容', 'Title and content are required'));
      return;
    }
    if (!this.existingGroup()) {
      const created = await this.commitSaveGroup(false);
      if (!created) return;
    }
    const now = Date.now();
    const existingLore = this.editingLoreId
      ? this.snapshot.worldbookEntries.find((item: WorldbookEntry): boolean => item.id === this.editingLoreId)
      : undefined;
    const entry: WorldbookEntry = {
      id: this.editingLoreId || generateStudioId(),
      groupId: this.resolvedGroupId,
      title,
      category: this.loreCategory.trim() || '设定',
      content,
      keywords: splitCommaKeywords(this.loreKeywords),
      activationMode: this.loreActivation,
      visibilityScope: this.loreVisibility,
      allowedCharacterIds: this.loreVisibility === 'specific' ? [...this.loreAllowedCharIds] : [],
      priority: Math.max(0, Math.min(100, this.lorePriority)),
      enabled: this.loreEnabled,
      createdAt: existingLore ? existingLore.createdAt : now,
      updatedAt: now,
    };
    if (!this.onSaveWorldbook || !await this.onSaveWorldbook(entry)) return;
    this.loreEditorOpen = false;
    if (this.onToast) this.onToast(this.label('世界书词条已保存', 'Worldbook entry saved'));
  }

  /** 在检索沙盒页签按所选视角（导演全局视角或特定参演角色视角）模拟运行本地三层知识检索与信息迷雾过滤。 */
  private runSandbox(): void {
    const query = this.sandboxQuery.trim();
    if (!query) return;
    const actorCard = this.sandboxActorId.length > 0
      ? this.snapshot.characters.find((c: CharacterCard): boolean => c.id === this.sandboxActorId)
      : undefined;
    this.sandboxResult = retrieveLocalKnowledge(
      query,
      '',
      this.groupEntries(),
      actorCard,
      2800,
    );
  }

  @Builder
  private infoTab() {
    Scroll() {
      Column({ space: 14 }) {
        Column({ space: 6 }) {
          Text(this.label('项目名称', 'Project Name')).fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          TextInput({ text: this.nameInput, placeholder: this.label('例如：长安诡事录', 'Project name') })
            .height(42).fontSize(this.fs(15)).backgroundColor($r('app.color.native_chat_field')).borderRadius(12)
            .padding({ left: 12, right: 12 })
            .onChange((v: string) => { this.nameInput = v; })
        }
        .width('100%').alignItems(HorizontalAlign.Start)

        Column({ space: 6 }) {
          Text(this.label('世界观与创作背景', 'Synopsis & World Setup')).fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          TextArea({ text: this.descInput, placeholder: this.label('故事舞台、时代背景、主线基调…', 'Story backdrop…') })
            .height(100).fontSize(this.fs(14)).backgroundColor($r('app.color.native_chat_field')).borderRadius(12)
            .padding(12)
            .onChange((v: string) => { this.descInput = v; })
        }
        .width('100%').alignItems(HorizontalAlign.Start)

        Column({ space: 8 }) {
          Text(this.label(`参演角色（已选 ${this.selectedCharIds.length}）`, `Cast (${this.selectedCharIds.length})`))
            .fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_secondary'))
          if (this.snapshot.characters.length === 0) {
            Text(this.label('请先在侧边栏「角色」中创建角色卡后再添加到项目。', 'Create character cards first to cast them here.'))
              .fontSize(this.fs(12.5)).fontColor($r('app.color.native_chat_secondary'))
          } else {
            Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
              ForEach(this.snapshot.characters, (card: CharacterCard) => {
                Row({ space: 6 }) {
                  NativeCharacterAvatar({
                    avatarPreset: card.avatarPreset,
                    avatarUri: card.avatarUri ?? '',
                    characterName: card.name,
                    avatarSize: 22,
                  })
                  Text(card.name)
                    .fontSize(this.fs(13))
                    .fontColor(this.selectedCharIds.indexOf(card.id) >= 0 ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                }
                .padding({ left: 8, right: 12, top: 6, bottom: 6 })
                .borderRadius(999)
                .backgroundColor(this.selectedCharIds.indexOf(card.id) >= 0
                  ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                .onClick(() => { this.toggleGroupCharacter(card.id); })
              }, (card: CharacterCard): string => card.id)
            }
            .width('100%')
          }
        }
        .width('100%').alignItems(HorizontalAlign.Start)

        Row({ space: 8 }) {
          Button(this.label('导入世界书 / 项目包', 'Import JSON'), { type: ButtonType.Capsule })
            .height(34).layoutWeight(1).fontSize(this.fs(12.5))
            .backgroundColor($r('app.color.native_chat_field')).fontColor($r('app.color.native_chat_primary'))
            .onClick(async () => {
              if (!this.existingGroup() && !await this.commitSaveGroup(false)) return;
              if (this.onImportProject) this.onImportProject(this.resolvedGroupId);
            })
          if (this.existingGroup()) {
            Button(this.label('导出项目包', 'Export JSON'), { type: ButtonType.Capsule })
              .height(34).layoutWeight(1).fontSize(this.fs(12.5))
              .backgroundColor($r('app.color.native_chat_field')).fontColor($r('app.color.native_chat_primary'))
              .onClick(() => {
                const g = this.existingGroup();
                if (g && this.onExportProject) this.onExportProject(g);
              })
          }
        }
        .width('100%')

        if (this.existingGroup()) {
          Button(this.label('删除此创作项目', 'Delete Project'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
            .width('100%').height(38).fontSize(this.fs(13.5)).fontColor($r('app.color.native_chat_error'))
            .onClick(async () => {
              if (this.onDeleteGroup) {
                if (!await this.onDeleteGroup(this.resolvedGroupId)) return;
                if (this.onClose) this.onClose();
              }
            })
        }
      }
      .width('100%')
      .padding({ bottom: 28 })
    }
    .layoutWeight(1)
    .scrollBar(BarState.Off)
  }

  @Builder
  private worldbookTab() {
    if (this.loreEditorOpen) {
      Scroll() {
        Column({ space: 12 }) {
          Row({ space: 8 }) {
            Button(this.label('取消', 'Cancel'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
              .height(30).fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
              .onClick(() => { this.loreEditorOpen = false; })
            Text(this.editingLoreId ? this.label('编辑世界书词条', 'Edit Entry') : this.label('新建世界书词条', 'New Entry'))
              .fontSize(this.fs(15)).fontWeight(FontWeight.Medium).layoutWeight(1).textAlign(TextAlign.Center)
            Button(this.label('保存', 'Save'), { type: ButtonType.Capsule })
              .height(30).fontSize(this.fs(13)).backgroundColor($r('app.color.native_chat_blue')).fontColor('#FFFFFF')
              .onClick(() => { void this.commitSaveLore(); })
          }
          .width('100%')

          TextInput({ text: this.loreTitle, placeholder: this.label('词条标题', 'Entry title') })
            .height(40).fontSize(this.fs(14)).backgroundColor($r('app.color.native_chat_field')).borderRadius(10)
            .padding({ left: 10, right: 10 }).onChange((v: string) => { this.loreTitle = v; })

          Row({ space: 8 }) {
            TextInput({ text: this.loreCategory, placeholder: this.label('分类（如：势力/地点/秘密）', 'Category') })
              .height(38).layoutWeight(1).fontSize(this.fs(13.5)).backgroundColor($r('app.color.native_chat_field')).borderRadius(10)
              .padding({ left: 10, right: 10 }).onChange((v: string) => { this.loreCategory = v; })
            Row({ space: 4 }) {
              Text(this.label('启用', 'On')).fontSize(this.fs(12.5)).fontColor($r('app.color.native_chat_secondary'))
              Toggle({ type: ToggleType.Switch, isOn: this.loreEnabled })
                .onChange((isOn: boolean) => { this.loreEnabled = isOn; })
            }
          }
          .width('100%')

          Column({ space: 6 }) {
            Text(this.label('激活方式', 'Activation Mode')).fontSize(this.fs(12.5)).fontColor($r('app.color.native_chat_secondary'))
            Row({ space: 6 }) {
              Button(this.label('关键词触发', 'Keyword'), { type: ButtonType.Capsule })
                .height(30).layoutWeight(1).fontSize(this.fs(12))
                .backgroundColor(this.loreActivation === 'keyword' ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                .fontColor(this.loreActivation === 'keyword' ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                .onClick(() => { this.loreActivation = 'keyword'; })
              Button(this.label('常驻生效', 'Always'), { type: ButtonType.Capsule })
                .height(30).layoutWeight(1).fontSize(this.fs(12))
                .backgroundColor(this.loreActivation === 'always' ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                .fontColor(this.loreActivation === 'always' ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                .onClick(() => { this.loreActivation = 'always'; })
              Button(this.label('仅手动', 'Manual'), { type: ButtonType.Capsule })
                .height(30).layoutWeight(1).fontSize(this.fs(12))
                .backgroundColor(this.loreActivation === 'manual' ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                .fontColor(this.loreActivation === 'manual' ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                .onClick(() => { this.loreActivation = 'manual'; })
            }
            .width('100%')
          }
          .width('100%').alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text(this.label('信息迷雾权限', 'Information Fog Scope')).fontSize(this.fs(12.5)).fontColor($r('app.color.native_chat_secondary'))
            Row({ space: 6 }) {
              Button(this.label('全员可见', 'All'), { type: ButtonType.Capsule })
                .height(30).layoutWeight(1).fontSize(this.fs(12))
                .backgroundColor(this.loreVisibility === 'all' ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                .fontColor(this.loreVisibility === 'all' ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                .onClick(() => { this.loreVisibility = 'all'; })
              Button(this.label('仅特定角色', 'Specific'), { type: ButtonType.Capsule })
                .height(30).layoutWeight(1).fontSize(this.fs(12))
                .backgroundColor(this.loreVisibility === 'specific' ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                .fontColor(this.loreVisibility === 'specific' ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                .onClick(() => { this.loreVisibility = 'specific'; })
              Button(this.label('仅导演可见', 'Director'), { type: ButtonType.Capsule })
                .height(30).layoutWeight(1).fontSize(this.fs(12))
                .backgroundColor(this.loreVisibility === 'director' ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                .fontColor(this.loreVisibility === 'director' ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                .onClick(() => { this.loreVisibility = 'director'; })
            }
            .width('100%')

            if (this.loreVisibility === 'specific') {
              Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
                ForEach(this.snapshot.characters, (c: CharacterCard) => {
                  Button(c.name, { type: ButtonType.Capsule })
                    .height(26).fontSize(this.fs(11.5))
                    .backgroundColor(this.loreAllowedCharIds.indexOf(c.id) >= 0
                      ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
                    .fontColor(this.loreAllowedCharIds.indexOf(c.id) >= 0 ? '#FFFFFF' : $r('app.color.native_chat_primary'))
                    .onClick(() => { this.toggleAllowedCharacter(c.id); })
                }, (c: CharacterCard): string => c.id)
              }
              .width('100%')
            }
          }
          .width('100%').alignItems(HorizontalAlign.Start)

          TextInput({ text: this.loreKeywords, placeholder: this.label('触发关键词（逗号分隔）', 'Trigger keywords') })
            .height(38).fontSize(this.fs(13.5)).backgroundColor($r('app.color.native_chat_field')).borderRadius(10)
            .padding({ left: 10, right: 10 }).onChange((v: string) => { this.loreKeywords = v; })

          TextArea({ text: this.loreContent, placeholder: this.label('词条详细设定正文…', 'Worldbook entry content…') })
            .height(140).fontSize(this.fs(14)).backgroundColor($r('app.color.native_chat_field')).borderRadius(10)
            .padding(10).onChange((v: string) => { this.loreContent = v; })

          if (this.editingLoreId) {
            Button(this.label('删除词条', 'Delete Entry'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
              .width('100%').height(36).fontSize(this.fs(13)).fontColor($r('app.color.native_chat_error'))
              .onClick(async () => {
                if (!this.onDeleteWorldbook || !await this.onDeleteWorldbook(this.editingLoreId)) return;
                this.loreEditorOpen = false;
              })
          }
        }
        .width('100%')
        .padding({ bottom: 28 })
      }
      .layoutWeight(1)
    } else {
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Text(this.label(`共 ${this.groupEntries().length} 条词条`, `${this.groupEntries().length} entries`))
            .fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary')).layoutWeight(1)
          Button(this.label('新增词条', 'Add Entry'), { type: ButtonType.Capsule })
            .height(30).fontSize(this.fs(12.5)).backgroundColor($r('app.color.native_chat_blue')).fontColor('#FFFFFF')
            .onClick(() => { this.openNewLore(); })
        }
        .width('100%')

        if (this.groupEntries().length === 0) {
          Text(this.label('暂无世界书词条，点击右上角新增或导入 SillyTavern 世界书 JSON。', 'No worldbook entries yet.'))
            .fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
            .padding({ top: 32, bottom: 32 })
        } else {
          List({ space: 8 }) {
            ForEach(this.groupEntries(), (entry: WorldbookEntry) => {
              ListItem() {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    Text(entry.title)
                      .fontSize(this.fs(14.5)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
                    Text(entry.activationMode === 'always' ? '常驻' : (entry.activationMode === 'manual' ? '手动' : '关键词'))
                      .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_blue_text'))
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(6)
                      .backgroundColor($r('app.color.native_chat_selected'))
                    if (entry.visibilityScope !== 'all') {
                      Text(entry.visibilityScope === 'director' ? '仅导演' : '特定角色')
                        .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_error'))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(6)
                        .backgroundColor($r('app.color.native_chat_field'))
                    }
                  }
                  Text(entry.content)
                    .fontSize(this.fs(12.5)).fontColor($r('app.color.native_chat_secondary'))
                    .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
                }
                .width('100%').padding(10).borderRadius(12)
                .backgroundColor($r('app.color.native_chat_surface'))
                .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
                .opacity(entry.enabled ? 1 : 0.5)
                .onClick(() => { this.openEditLore(entry); })
              }
            }, (entry: WorldbookEntry): string => `${entry.id}_${entry.updatedAt}`)
          }
          .layoutWeight(1)
          .width('100%')
        }
      }
      .layoutWeight(1)
      .width('100%')
    }
  }

  @Builder
  private sandboxTab() {
    Column({ space: 10 }) {
      Text(this.label('输入测试剧情片段，验证世界书三层检索与信息迷雾隔离效果', 'Test 3-tier retrieval and Information Fog isolation'))
        .fontSize(this.fs(12.5)).fontColor($r('app.color.native_chat_secondary')).width('100%')

      Row({ space: 8 }) {
        TextInput({ text: this.sandboxQuery, placeholder: this.label('输入剧情文本或关键词…', 'Enter test scene…') })
          .height(38).layoutWeight(1).fontSize(this.fs(13.5)).backgroundColor($r('app.color.native_chat_field')).borderRadius(10)
          .padding({ left: 10, right: 10 }).onChange((v: string) => { this.sandboxQuery = v; })
        Button(this.label('检索', 'Run'), { type: ButtonType.Capsule })
          .height(38).fontSize(this.fs(13)).backgroundColor($r('app.color.native_chat_blue')).fontColor('#FFFFFF')
          .onClick(() => { this.runSandbox(); })
      }
      .width('100%')

      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        Button(this.label('导演视角', 'Director'), { type: ButtonType.Capsule })
          .height(26).fontSize(this.fs(11.5))
          .backgroundColor(this.sandboxActorId === '' ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
          .fontColor(this.sandboxActorId === '' ? '#FFFFFF' : $r('app.color.native_chat_primary'))
          .onClick(() => { this.sandboxActorId = ''; this.runSandbox(); })
        ForEach(this.snapshot.characters, (c: CharacterCard) => {
          Button(c.name, { type: ButtonType.Capsule })
            .height(26).fontSize(this.fs(11.5))
            .backgroundColor(this.sandboxActorId === c.id ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
            .fontColor(this.sandboxActorId === c.id ? '#FFFFFF' : $r('app.color.native_chat_primary'))
            .onClick(() => { this.sandboxActorId = c.id; this.runSandbox(); })
        }, (c: CharacterCard): string => c.id)
      }
      .width('100%')

      if (this.sandboxResult) {
        Scroll() {
          Column({ space: 8 }) {
            Text(`常驻词条 (${this.sandboxResult.pinnedLore.length}) · 关键词触发 (${this.sandboxResult.triggeredLore.length}) · 关联/语义补召 (${this.sandboxResult.ftsRecalledLore.length})`)
              .fontSize(this.fs(12.5)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary')).width('100%')
            ForEach([
              ...this.sandboxResult.pinnedLore,
              ...this.sandboxResult.triggeredLore,
              ...this.sandboxResult.ftsRecalledLore,
            ], (e: WorldbookEntry) => {
              Column({ space: 2 }) {
                Text(e.title).fontSize(this.fs(13.5)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_blue_text'))
                Text(e.content).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary')).maxLines(3)
              }
              .width('100%').alignItems(HorizontalAlign.Start).padding(10).borderRadius(10)
              .backgroundColor($r('app.color.native_chat_surface'))
              .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
            }, (e: WorldbookEntry): string => e.id)

            if (this.sandboxResult.blockedSecretTitles.length > 0) {
              Text(`信息迷雾已隔离 ${this.sandboxResult.blockedSecretTitles.length} 条机密：${this.sandboxResult.blockedSecretTitles.join('、')}`)
                .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_error')).width('100%')
            }
          }
          .width('100%')
        }
        .layoutWeight(1)
      }
    }
    .layoutWeight(1)
    .width('100%')
  }

  private async submitProject(): Promise<void> {
    if (this.savingProject) return;
    if (!this.existingGroup() || this.activeTab === 0) {
      if (await this.commitSaveGroup(false)) this.activeTab = 1;
      return;
    }
    const group = this.existingGroup();
    if (!group || !this.onStartCreationSession) return;
    this.savingProject = true;
    try {
      if (await this.onStartCreationSession(group)) this.onClose?.();
    } finally {
      this.savingProject = false;
    }
  }

  @Builder
  private tabButton(index: number, title: string) {
    Button(title, { type: ButtonType.Normal })
      .height(42).borderRadius(12).padding({ left: 4, right: 4 }).layoutWeight(1).fontSize(this.fs(13))
      .labelStyle({ maxLines: 2 })
      .backgroundColor(this.activeTab === index ? $r('app.color.native_chat_selected') : Color.Transparent)
      .fontColor(this.activeTab === index ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_primary'))
      .enabled(!this.savingProject)
      .onClick(() => {
        this.getUIContext().getFocusController().clearFocus();
        this.activeTab = index;
      })
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Button(this.label('关闭', 'Close'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(36).padding({ left: 6, right: 6 }).fontSize(this.fs(14))
          .fontColor($r('app.color.native_chat_secondary')).enabled(!this.savingProject)
          .onClick(() => { this.onClose?.(); })
        Text(this.existingGroup() ? (this.nameInput || this.label('创作项目', 'Project')) : this.label('创建项目', 'Create project'))
          .fontSize(this.fs(18)).fontWeight(FontWeight.Bold).fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
          .textAlign(TextAlign.Center).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button(!this.existingGroup() ? this.label('创建', 'Create') : this.activeTab === 0
          ? this.label('保存', 'Save') : this.label('开始创作', 'Start writing'), { type: ButtonType.Capsule })
          .height(36).padding({ left: 14, right: 14 }).fontSize(this.fs(14))
          .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
          .enabled(!this.savingProject && (this.activeTab !== 0 || this.nameInput.trim().length > 0))
          .onClick(() => { void this.submitProject(); })
      }.width('100%')
      if (this.existingGroup()) {
        Row({ space: 4 }) {
          this.tabButton(0, this.label('项目与角色', 'Project & cast'))
          this.tabButton(1, this.label('世界书 (' + this.groupEntries().length + ')', 'Lore (' + this.groupEntries().length + ')'))
          this.tabButton(2, this.label('知识库实测', 'Test knowledge'))
        }.width('100%').padding(4).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
      }

      if (this.activeTab === 0) {
        this.infoTab()
      } else if (this.activeTab === 1) {
        this.worldbookTab()
      } else {
        this.sandboxTab()
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 16 })
    .backgroundColor($r('app.color.native_chat_bg'))
  }
}
