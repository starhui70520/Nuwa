/**
 * 模块职责：实现 HarmonyOS 原生“数据与历史管理”设置面板及 DeepSeek 一键迁移方式选择自定义弹窗。
 * 调用链与依赖：
 * - 上游由设置页面挂载 `NativeDataSettings`，以及在检测到已有迁移登录态时弹出 `NativeMigrationChoices`；
 * - 下游依赖 `NativeLocation.ets`（双语区域标识）与 `NativeMigrationStrategy.ets`（`NativeMigrationIntent` 迁移意图模型）。
 * 核心约束：
 * 1. 互斥忙态锁：当 `busy === true`（正在导入、导出、迁移或全量删除）时禁用所有高危操作按钮与记忆开关，防止并发写冲突。
 * 2. 未加载会话计数约定：`activeCompactionCount < 0` 表示存在尚未加载进内存的 `unloaded` 会话，仍允许点击“停用全部压缩记忆”并在存储事务中逐条流式检查。
 */
import { NativeLocale } from './NativeLocation';
import { NativeMigrationIntent } from './NativeMigrationStrategy';

/**
 * 原生数据设置列表组件：涵盖 DeepSeek 网页一键迁移、分享/导出链接导入、本地 ZIP 增量导入、全量对话 ZIP 导出、角色工作室 JSON 备份、默认自动压缩开关及删除所有对话入口。
 */
@Component
export struct NativeDataSettings {
  @Prop fontScale: number = 1;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop busy: boolean = false;
  @Prop sessionCount: number = 0;
  @Prop historyImportProgress: string = '';
  @Prop historyImportResult: string = '';
  @Prop historyImportFailed: boolean = false;
  @Prop autoCompactEnabled: boolean = false;
  @Prop showAutomaticMemory: boolean = false;
  @Prop automaticMemoryEnabled: boolean = false;
  onToggleAutomaticMemory: (enabled: boolean) => void = (_enabled: boolean) => {};
  @Prop activeCompactionCount: number = 0;

  onImport: () => void = () => {};
  onExport: () => void = () => {};
  onExportStudio: () => void = () => {};
  onDeleteAll: () => void = () => {};
  onShareImport: () => void = () => {};
  onMigration: () => void = () => {};
  onToggleAutoCompact: (enabled: boolean) => void = (_enabled: boolean) => {};
  onDisableAllCompactions: () => void = () => {};

  private text(chinese: string, english: string): string {
    return this.locale === 'zh-CN' ? chinese : english;
  }

  @Builder
  private actionButton(label: () => string, variant: string, enabled: () => boolean, action: () => void) {
    Button(label(), { type: ButtonType.Capsule })
      .height(36)
      .padding({ left: 14, right: 14 })
      .fontSize(14 * this.fontScale)
      .fontWeight(FontWeight.Medium)
      .fontColor(variant === 'primary' ? Color.White :
        (variant === 'danger' ? $r('app.color.native_chat_error') : $r('app.color.native_chat_primary')))
      .backgroundColor(variant === 'primary' ? $r('app.color.native_chat_blue') :
        (variant === 'danger' ? Color.Transparent : $r('app.color.native_chat_bg')))
      .border({ width: variant === 'primary' ? 0 : 1,
        color: variant === 'primary' ? $r('app.color.native_chat_blue') :
          (variant === 'danger' ? $r('app.color.native_chat_error') : $r('app.color.native_chat_stroke')) })
      .enabled(enabled())
      .opacity(enabled() ? 1 : 0.45)
      .onClick(action)
  }

  @Builder
  private settingRow(label: () => string, description: () => string, buttonLabel: () => string,
    variant: string, enabled: () => boolean, action: () => void, error: () => boolean = () => false,
    showDeepSeekLogo: boolean = false) {
    Row({ space: 8 }) {
      Column({ space: 4 }) {
        Row({ space: 7 }) {
          if (showDeepSeekLogo) {
            Image($r('app.media.native_deepseek_logo'))
              .width(22)
              .height(22)
              .borderRadius(6)
              .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
              .objectFit(ImageFit.Cover)
              .draggable(false)
              .accessibilityLevel('no')
          }
          Text(label())
            .fontSize(14 * this.fontScale)
            .lineHeight(22 * this.fontScale)
            .fontColor($r('app.color.native_chat_primary'))
        }
        .alignItems(VerticalAlign.Center)
        if (description()) {
          Text(description())
            .fontSize(12 * this.fontScale)
            .lineHeight(18 * this.fontScale)
            .fontColor(error() ? $r('app.color.native_chat_error') : $r('app.color.native_chat_secondary'))
            .maxLines(error() ? 8 : 3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      this.actionButton(buttonLabel, variant, enabled, action)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      .border({ width: { bottom: 1 }, color: $r('app.color.native_chat_stroke') })
  }

  build() {
    Column({ space: 12 }) {
      Column({ space: 0 }) {
        this.settingRow(
          () => this.text('一键迁移 DeepSeek 历史', 'One-Click DeepSeek Migration'),
          () => this.text('登录官方网页端自动触发导出并合并到本机',
            'Sign in to DeepSeek web to export and merge chats locally.'),
          () => this.busy ? this.text('处理中…', 'Working…') : this.text('一键导入', 'Import'),
          'primary',
          () => !this.busy,
          this.onMigration,
          () => false,
          true,
        )
        this.settingRow(
          () => this.text('通过链接导入', 'Import from link'),
          () => this.text('粘贴 DeepSeek 分享链接或官方数据导出 ZIP 下载链接，直接导入对话',
            'Paste a DeepSeek share link or official export ZIP download link to import chats directly.'),
          () => this.text('导入链接', 'Import link'),
          'outlined',
          () => !this.busy,
          this.onShareImport,
        )
        this.settingRow(
          () => this.text('导入历史对话', 'Import chat history'),
          () => this.historyImportProgress || this.historyImportResult ||
            this.text('按会话 ID 增量合并导入，保留已有本地对话与附件，支持 DeepSeek 导出的 ZIP 文件。',
            'Merge chats by session ID while keeping existing local chats and attachments. Supports DeepSeek ZIP exports.'),
          () => this.historyImportProgress ? this.text('导入中…', 'Importing…') : this.text('导入', 'Import'),
          'outlined',
          () => !this.busy,
          this.onImport,
          () => this.historyImportFailed && !this.historyImportProgress,
        )
        this.settingRow(
          () => this.text('导出所有历史对话', 'Export all chat history'),
          () => this.text('包含全部对话、已编辑回复的原文、摘要、固定记忆和本机可用的图片与文档。缺失的附件仅保留文件信息。请妥善保管备份。',
            'Includes chats, original replies before edits, summaries, pinned memories and available images and documents. Missing files keep metadata only. Keep this backup private.'),
          () => this.busy ? this.text('处理中…', 'Working…') : this.text('导出', 'Export'),
          'outlined',
          () => !this.busy && this.sessionCount > 0,
          this.onExport,
        )
        this.settingRow(
          () => this.text('导出全部角色与项目备份', 'Export Studio backup'),
          () => this.text('JSON 包含角色卡、头像、记忆、项目、世界书和会话关联（上限 64 MiB）。历史对话请另存 ZIP，两份备份可按任意顺序导入。',
            'JSON includes cards, avatars, memories, projects, worldbooks and chat links (64 MiB max). Save chats separately as ZIP. Import in either order.'),
          () => this.busy ? this.text('处理中…', 'Working…') : this.text('备份', 'Backup'),
          'outlined',
          () => !this.busy,
          this.onExportStudio,
        )
      }
      .width('100%')
      .borderRadius(16)
      .clip(true)
      .backgroundColor($r('app.color.native_chat_surface'))

      Column({ space: 0 }) {
        Row({ space: 8 }) {
          Column({ space: 4 }) {
            Text(this.text('新对话默认自动上下文压缩', 'Default Auto Context Compaction'))
              .fontSize(14 * this.fontScale)
              .lineHeight(22 * this.fontScale)
              .fontColor($r('app.color.native_chat_primary'))
            Text(this.text(
              '允许已开启的对话和新对话在超过 20 轮或 28k Tokens 后自动将早期对话、摘要及附件文本发送给 RankAI 压缩。费用由平台承担，切换渠道后需重新授权。',
              'Allow enabled and new chats to send older turns, summaries and attachment text to RankAI after 20 rounds or 28k tokens. The platform pays. Changing providers resets permission.'
            ))
              .fontSize(12 * this.fontScale)
              .lineHeight(18 * this.fontScale)
              .fontColor($r('app.color.native_chat_secondary'))
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Toggle({ type: ToggleType.Switch, isOn: this.autoCompactEnabled })
            .selectedColor($r('app.color.native_chat_blue'))
            .enabled(!this.busy)
            .onChange((isOn: boolean) => {
              if (isOn === this.autoCompactEnabled) return;
              this.onToggleAutoCompact(isOn);
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .border({ width: { bottom: 1 }, color: $r('app.color.native_chat_stroke') })

        if (this.showAutomaticMemory) {
          Row({ space: 8 }) {
            Column({ space: 4 }) {
              Text(this.text('自动提炼角色记忆', 'Extract Character Memories Automatically'))
                .fontSize(14 * this.fontScale)
                .fontColor($r('app.color.native_chat_primary'))
              Text(this.text(
                '每轮角色单聊结束后，将最近对话与角色资料发送到当前自备 API 渠道，可能产生费用。切换渠道后需重新开启。',
                'Send recent turns and character details to this API after each character reply. Charges may apply. Changing provider resets permission.'
              )).fontSize(12 * this.fontScale).fontColor($r('app.color.native_chat_secondary'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Toggle({ type: ToggleType.Switch, isOn: this.automaticMemoryEnabled })
              .selectedColor($r('app.color.native_chat_blue'))
              .enabled(!this.busy)
              .onChange((enabled: boolean) => {
                if (enabled !== this.automaticMemoryEnabled) this.onToggleAutomaticMemory(enabled);
              })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .border({ width: { bottom: 1 }, color: $r('app.color.native_chat_stroke') })
        }

        this.settingRow(
          () => this.text('停用全部压缩记忆', 'Restore All Compacted Chats'),
          () => this.activeCompactionCount < 0
            ? this.text('部分会话尚未读取。停用时将逐条检查，确认写盘后生效。',
              'Some chats are not loaded. Each chat will be checked before the change is saved.')
            : this.activeCompactionCount > 0
            ? this.text(`当前共有 ${this.activeCompactionCount} 段生效记忆，停用后将恢复完整原文上下文`,
              `${this.activeCompactionCount} active memory blocks across chats. Disabling restores full verbatim turns.`)
            : this.text('当前没有生效的阶段压缩记忆', 'No active compacted memory blocks across local chats.'),
          () => this.text('恢复原文', 'Restore'),
          'outlined',
          () => !this.busy && this.activeCompactionCount !== 0,
          this.onDisableAllCompactions,
        )
      }
      .width('100%')
      .borderRadius(16)
      .clip(true)
      .backgroundColor($r('app.color.native_chat_surface'))

      Column({ space: 0 }) {
        this.settingRow(
          () => this.text('删除所有对话', 'Delete all chats'),
          () => '',
          () => this.text('删除', 'Delete'),
          'danger',
          () => !this.busy,
          this.onDeleteAll,
        )
      }
      .width('100%')
      .borderRadius(16)
      .clip(true)
      .backgroundColor($r('app.color.native_chat_surface'))
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/** 一键迁移方式选择弹窗的响应式尺寸、紧凑态与区域视图模型。 */
export interface NativeMigrationChoiceModel {
  locale: NativeLocale;
  fontScale: number;
  compact: boolean;
  width: number;
  maxHeight: number;
}

/**
 * DeepSeek 历史迁移模式选择弹窗：供用户在“当前账号重新导出并更新”、“直接下载上次导出”与“切换其他账号”三种策略间做显式选择。
 */
@CustomDialog
export struct NativeMigrationChoices {
  controller?: CustomDialogController;
  @Link model: NativeMigrationChoiceModel | null;
  onChoose: (intent: NativeMigrationIntent) => void = (_intent: NativeMigrationIntent) => {};

  private label(chinese: string, english: string): string {
    return this.model?.locale === 'en-US' ? english : chinese;
  }

  private scaled(size: number): number {
    return size * (this.model?.fontScale ?? 1);
  }

  @Builder
  private choice(title: string, primary: boolean, intent: NativeMigrationIntent) {
    Button({ type: ButtonType.Capsule }) {
      Text(title)
        .fontSize(this.scaled(14))
        .fontWeight(FontWeight.Medium)
        .textAlign(TextAlign.Center)
        .fontColor(primary ? Color.White : $r('app.color.native_chat_primary'))
    }
    .width('100%')
    .constraintSize({ minHeight: 40 })
    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
    .backgroundColor(primary ? $r('app.color.native_chat_blue') : Color.Transparent)
    .border({ width: primary ? 0 : 1, color: $r('app.color.native_chat_stroke') })
    .onClick(() => { this.onChoose(intent); })
  }

  build() {
    if (this.model) {
      Scroll() {
        Column({ space: this.model.compact ? 8 : 12 }) {
          Text(this.label('选择导入方式', 'Choose Import Mode')).width('100%')
            .fontSize(this.scaled(this.model.compact ? 14 : 16))
            .lineHeight(this.scaled(this.model.compact ? 20 : 24))
            .fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          Text(this.label(
            '如果当前账号在 DeepSeek 又有新对话，请选择「重新导出并更新」；如需导入其他账号记录，请选择「切换其他账号」。',
            'Choose "Re-export & Update" if you have new chats in DeepSeek on this account, or switch to another DeepSeek account.'))
            .width('100%')
            .fontSize(this.scaled(this.model.compact ? 13 : 14))
            .lineHeight(this.scaled(this.model.compact ? 18 : 22))
            .fontColor($r('app.color.native_chat_secondary'))
          Column({ space: 8 }) {
            this.choice(this.label('重新导出并更新（当前账号）', 'Re-export & Update (Current Account)'), true,
              { clearSession: false, forceReExport: true })
            this.choice(this.label('直接下载上次导出（当前账号）', 'Download Previous Export (Current Account)'), false,
              { clearSession: false, forceReExport: false })
            this.choice(this.label('切换其他账号', 'Switch Account'), false,
              { clearSession: true, forceReExport: false })
          }
          .width('100%')
        }
        .width('100%')
        .padding({
          left: this.model.compact ? 14 : 24, right: this.model.compact ? 14 : 24,
          top: this.model.compact ? 12 : 22, bottom: this.model.compact ? 12 : 22,
        })
      }
      .width(this.model.width).constraintSize({ maxHeight: this.model.maxHeight })
      .scrollBar(BarState.Auto).borderRadius(this.model.compact ? 16 : 24)
      .backgroundColor($r('app.color.native_chat_surface')).backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
      .shadow({ radius: 22, color: '#26000000', offsetY: 9 })
    }
  }
}
