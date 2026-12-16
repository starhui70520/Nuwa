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
    if (trimmed.length > 0) return trimmed.slice(0, 1);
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
  @Prop fontScale: number = 1;
  @Prop locale: NativeLocale = 'zh-CN';
  onSaveCharacter?: (card: CharacterCard, groupName: string, entries: WorldbookEntry[]) => Promise<boolean>;
  onDeleteCharacter?: (characterId: string) => Promise<boolean>;
  onStartCharacterChat?: (card: CharacterCard) => Promise<boolean>;
  onSaveMemory?: (memory: CharacterMemoryEntry) => Promise<boolean>;
  onDeleteMemory?: (characterId: string, memoryId: string) => Promise<boolean>;
  onExtractMemories?: (character: CharacterCard) => Promise<number>;
  onImportCharacterCardUri?: (uri: string, fileName: string) => Promise<ImportedCharacterDraft | undefined>;
  onSaveAvatarFromUri?: (uri: string) => Promise<string | undefined>;
  onSaveAvatarBytes?: (bytes: Uint8Array, ext: string) => Promise<string>;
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
      return combinedCharacterPersona(c).toLowerCase().indexOf(q) >= 0;
    });
  }

  private beginCreate(): void {
    this.editing = true;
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

  private beginEdit(card: CharacterCard): void {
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

  private async applyImportedDraft(draft: ImportedCharacterDraft): Promise<void> {
    this.editing = true;
    this.nameInput = draft.name;
    this.aliasesInput = draft.aliases.join('，');
    this.personaInput = draft.persona;
    this.openingInput = draft.openingGreeting;
    this.pendingEmbeddedLore = draft.embeddedWorldbook;
    this.pendingWorldbookName = draft.worldbookName;
    if (draft.avatarImageBytes && draft.avatarImageBytes.length > 0 && this.onSaveAvatarBytes) {
      const saved = await this.onSaveAvatarBytes(draft.avatarImageBytes, draft.avatarExt);
      if (saved) this.avatarUri = saved;
    }
    if (this.onToast) {
      const loreHint = draft.embeddedWorldbook.length > 0 ? `，附带 ${draft.embeddedWorldbook.length} 条世界书` : '';
      this.onToast(`已通过「${draft.sourceKind}」填入角色设定${loreHint}`);
    }
  }

  private async pickAvatarPhoto(): Promise<void> {
    if (!this.onSaveAvatarFromUri) return;
    try {
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 1;
      const res = await photoPicker.select(opts);
      if (res && res.photoUris && res.photoUris.length > 0) {
        const saved = await this.onSaveAvatarFromUri(res.photoUris[0]);
        if (!saved) throw new Error('Avatar unavailable');
        this.avatarUri = saved;
      }
    } catch {
      if (this.onToast) this.onToast(this.label('无法读取所选头像图片', 'Unable to read selected photo'));
    }
  }

  private async importFromPhotoCard(): Promise<void> {
    if (!this.onImportCharacterCardUri || this.importingBusy) return;
    this.importingBusy = true;
    try {
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 1;
      const res = await photoPicker.select(opts);
      if (res && res.photoUris && res.photoUris.length > 0) {
        const uri = res.photoUris[0];
        const draft = await this.onImportCharacterCardUri(uri, uri.split('/').pop() ?? 'card.png');
        if (draft) await this.applyImportedDraft(draft);
      }
    } catch (err) {
      if (this.onToast) this.onToast((err as Error).message || this.label('角色卡导入失败', 'Import failed'));
    } finally {
      this.importingBusy = false;
    }
  }

  private async importFromDocumentCard(): Promise<void> {
    if (!this.onImportCharacterCardUri || this.importingBusy) return;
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
        const draft = await this.onImportCharacterCardUri(uri, uri.split('/').pop() ?? 'card.json');
        if (draft) await this.applyImportedDraft(draft);
      }
    } catch (err) {
      if (this.onToast) this.onToast((err as Error).message || this.label('角色卡导入失败', 'Import failed'));
    } finally {
      this.importingBusy = false;
    }
  }

  private savingCard: boolean = false;

  private async commitSave(): Promise<void> {
    if (this.savingCard || this.importingBusy || !this.onSaveCharacter) return;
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
    this.savingCard = true;
    try {
      if (!await this.onSaveCharacter(card, groupName, this.pendingEmbeddedLore)) return;
    } finally {
      this.savingCard = false;
    }
    this.pendingEmbeddedLore = [];
    this.pendingWorldbookName = '';
    this.editingId = cid;
    if (this.onToast) this.onToast(this.label('角色卡已保存', 'Character saved'));
    this.editing = false;
  }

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

  private async runMemoryExtraction(): Promise<void> {
    const card = this.editingCard();
    if (!card || !this.onExtractMemories || this.extractingBusy) return;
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
        Text(this.label('角色工坊', 'Characters'))
          .fontSize(this.fs(18))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
          .layoutWeight(1)
        Button(this.label('新建角色', 'New'), { type: ButtonType.Capsule })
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
        TextInput({ text: this.searchQuery, placeholder: this.label('搜索角色名、别名或设定…', 'Search characters…') })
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
        Button(this.label('从文件导入 PNG/CHARX/JSON', 'From Files'), { type: ButtonType.Capsule })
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
  private editorView() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Button(this.label('返回列表', 'Back'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32)
          .fontSize(this.fs(13))
          .fontColor($r('app.color.native_chat_secondary'))
          .onClick(() => { this.editing = false; })
        Text(this.editingId ? this.label('编辑角色卡', 'Edit Character') : this.label('新建角色卡', 'New Character'))
          .fontSize(this.fs(16.5))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
        Button(this.label('保存', 'Save'), { type: ButtonType.Capsule })
          .height(32)
          .fontSize(this.fs(13))
          .backgroundColor($r('app.color.native_chat_blue'))
          .fontColor('#FFFFFF')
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
                    .onClick(() => { this.avatarUri = ''; })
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
          .width('100%')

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
            Text(this.label('称呼与别名（逗号分隔，可选）', 'Aliases (optional)'))
              .fontSize(this.fs(13))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_secondary'))
            TextInput({ text: this.aliasesInput, placeholder: this.label('例如：阿澜, 沈师兄', 'Aliases') })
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
            Text(this.label('人物设定与性格', 'Persona & Personality'))
              .fontSize(this.fs(13))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_secondary'))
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
            Text(this.label('开场白（可选，首次进入单聊自动发出）', 'Opening Greeting (optional)'))
              .fontSize(this.fs(13))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_secondary'))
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
                Text(this.label('角色双轨记忆库', 'Dual-Track Character Memory'))
                  .fontSize(this.fs(14.5))
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.native_chat_primary'))
                Text(this.label('事件/偏好永久防磨损；状态/关系/秘密按槽位更新', 'Immutable events & slot-based mutable states'))
                  .fontSize(this.fs(11.5))
                  .fontColor($r('app.color.native_chat_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              if (this.canExtractFromActiveSession) {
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
                    .onClick(() => { this.newMemCategory = cat; })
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
                if (cid && this.onDeleteCharacter) {
                  if (!await this.onDeleteCharacter(cid)) return;
                  this.editing = false;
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
      if (this.editing) {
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

@Component
export struct NativeCreationProjectSheet {
  @Prop snapshot: CharacterStudioSnapshot = {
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
  onSaveGroup?: (group: CreationGroup) => Promise<boolean>;
  onDeleteGroup?: (groupId: string) => Promise<boolean>;
  onStartCreationSession?: (group: CreationGroup) => Promise<boolean>;
  onSaveWorldbook?: (entry: WorldbookEntry) => Promise<boolean>;
  onDeleteWorldbook?: (entryId: string) => Promise<boolean>;
  onExportProject?: (group: CreationGroup) => void;
  onImportProject?: (groupId: string) => void;
  onToast?: (msg: string) => void;
  onClose?: () => void;

  @State private activeTab: number = 0;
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

  private async commitSaveGroup(closeAfter: boolean): Promise<CreationGroup | undefined> {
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
    if (!this.onSaveGroup || !await this.onSaveGroup(grp)) return undefined;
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
      createdAt: now,
      updatedAt: now,
    };
    if (!this.onSaveWorldbook || !await this.onSaveWorldbook(entry)) return;
    this.loreEditorOpen = false;
    if (this.onToast) this.onToast(this.label('世界书词条已保存', 'Worldbook entry saved'));
  }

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
          Button(this.label('开启创作会话', 'New Session'), { type: ButtonType.Capsule })
            .height(38).layoutWeight(1).fontSize(this.fs(13.5))
            .backgroundColor($r('app.color.native_chat_blue')).fontColor('#FFFFFF')
            .onClick(async () => {
              const saved = await this.commitSaveGroup(false);
              if (saved && this.onStartCreationSession) {
                if (!await this.onStartCreationSession(saved)) return;
                if (this.onClose) this.onClose();
              }
            })
          Button(this.label('保存设置', 'Save'), { type: ButtonType.Capsule })
            .height(38).layoutWeight(1).fontSize(this.fs(13.5))
            .backgroundColor($r('app.color.native_chat_selected')).fontColor($r('app.color.native_chat_blue_text'))
            .onClick(() => { void this.commitSaveGroup(false); })
        }
        .width('100%')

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

  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text(this.existingGroup() ? (this.nameInput || this.label('创作项目', 'Creation Project')) : this.label('新建创作项目', 'New Project'))
          .fontSize(this.fs(17.5)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button(this.label('完成', 'Done'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32).fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          .onClick(() => { if (this.onClose) this.onClose(); })
      }
      .width('100%')

      Row({ space: 6 }) {
        Button(this.label('项目信息', 'Project'), { type: ButtonType.Capsule })
          .height(32).layoutWeight(1).fontSize(this.fs(12.5))
          .backgroundColor(this.activeTab === 0 ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
          .fontColor(this.activeTab === 0 ? '#FFFFFF' : $r('app.color.native_chat_primary'))
          .onClick(() => { this.activeTab = 0; })
        Button(this.label(`世界书 (${this.groupEntries().length})`, `Lore (${this.groupEntries().length})`), { type: ButtonType.Capsule })
          .height(32).layoutWeight(1).fontSize(this.fs(12.5))
          .backgroundColor(this.activeTab === 1 ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
          .fontColor(this.activeTab === 1 ? '#FFFFFF' : $r('app.color.native_chat_primary'))
          .onClick(() => { this.activeTab = 1; })
        Button(this.label('检索沙盒', 'Sandbox'), { type: ButtonType.Capsule })
          .height(32).layoutWeight(1).fontSize(this.fs(12.5))
          .backgroundColor(this.activeTab === 2 ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
          .fontColor(this.activeTab === 2 ? '#FFFFFF' : $r('app.color.native_chat_primary'))
          .onClick(() => { this.activeTab = 2; })
      }
      .width('100%')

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
