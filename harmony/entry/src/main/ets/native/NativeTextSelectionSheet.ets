/**
 * 模块职责：提供鸿蒙原生消息裁剪复制半模态面板（`NativeTextSelectionSheet`）与四端 1:1 统一的 16x16 文本取景框矢量图标（`NativeSelectTextOutlineIcon`）。
 * 调用链与依赖：上游由 `NativeChat.ets` 在用户/助手/角色单聊消息底部操作栏触发挂载；下游依赖 `NativeMessageSelectionHelper.ets`、`@kit.BasicServicesKit`（`pasteboard`）、`NativeIconTint.ets` 与 `NativeImmersiveUI.ets`。
 * 核心约束：
 * 1. 「自由选择」模式使用只读 `Text` 配合 `CopyOptions.LocalDevice`、`selection` 与 `onTextSelectionChange`（API 12+），绝不弹出软键盘且不回写选区状态造成拖拽抖动；
 * 2. 「按段选取」模式支持跨段多选并按原文顺序一键合并复制；卸载时强制清理延时选区定时器。
 */
import { pasteboard } from '@kit.BasicServicesKit';
import { nativeIconTint } from './NativeIconTint';
import { NATIVE_ICON_CLICK_EFFECT, NATIVE_PILL_CLICK_EFFECT, triggerNativeHaptic } from './NativeImmersiveUI';
import { NativeLocale } from './NativeLocation';
import {
  countDisplayChars,
  extractSelectedText,
  joinSelectedBlocks,
  SelectableTextBlocks,
  splitSelectableBlocks,
  toggleBlockIndex,
} from './NativeMessageSelectionHelper';

/**
 * 基于 `Canvas` 2D 矢量路径绘制的 16x16 文本取景框线框图标组件（四端 1:1 视觉统一）。
 */
@Component
export struct NativeSelectTextOutlineIcon {
  @Prop @Watch('redraw') iconColor: string = '#81858C';
  @Prop iconSize: number = 16;

  private readonly settings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private ready: boolean = false;

  private redraw(): void {
    if (!this.ready) {
      return;
    }
    const w = this.ctx.width;
    const h = this.ctx.height;
    if (w <= 0 || h <= 0) {
      return;
    }
    this.ctx.clearRect(0, 0, w, h);
    const sx = w / 16.0;
    const sy = h / 16.0;
    this.ctx.strokeStyle = this.iconColor;
    this.ctx.lineWidth = 1.35 * Math.min(sx, sy);
    this.ctx.lineCap = 'round';
    this.ctx.lineJoin = 'round';

    // Top-left bracket
    this.ctx.beginPath();
    this.ctx.moveTo(2.25 * sx, 5.25 * sy);
    this.ctx.lineTo(2.25 * sx, 3.25 * sy);
    this.ctx.quadraticCurveTo(2.25 * sx, 2.25 * sy, 3.25 * sx, 2.25 * sy);
    this.ctx.lineTo(5.25 * sx, 2.25 * sy);
    this.ctx.stroke();

    // Top-right bracket
    this.ctx.beginPath();
    this.ctx.moveTo(10.75 * sx, 2.25 * sy);
    this.ctx.lineTo(12.75 * sx, 2.25 * sy);
    this.ctx.quadraticCurveTo(13.75 * sx, 2.25 * sy, 13.75 * sx, 3.25 * sy);
    this.ctx.lineTo(13.75 * sx, 5.25 * sy);
    this.ctx.stroke();

    // Bottom-left bracket
    this.ctx.beginPath();
    this.ctx.moveTo(2.25 * sx, 10.75 * sy);
    this.ctx.lineTo(2.25 * sx, 12.75 * sy);
    this.ctx.quadraticCurveTo(2.25 * sx, 13.75 * sy, 3.25 * sx, 13.75 * sy);
    this.ctx.lineTo(5.25 * sx, 13.75 * sy);
    this.ctx.stroke();

    // Bottom-right bracket
    this.ctx.beginPath();
    this.ctx.moveTo(10.75 * sx, 13.75 * sy);
    this.ctx.lineTo(12.75 * sx, 13.75 * sy);
    this.ctx.quadraticCurveTo(13.75 * sx, 13.75 * sy, 13.75 * sx, 12.75 * sy);
    this.ctx.lineTo(13.75 * sx, 10.75 * sy);
    this.ctx.stroke();

    // Three inner text lines
    this.ctx.beginPath();
    this.ctx.moveTo(5.0 * sx, 5.75 * sy);
    this.ctx.lineTo(11.0 * sx, 5.75 * sy);
    this.ctx.moveTo(5.0 * sx, 8.0 * sy);
    this.ctx.lineTo(11.0 * sx, 8.0 * sy);
    this.ctx.moveTo(5.0 * sx, 10.25 * sy);
    this.ctx.lineTo(8.75 * sx, 10.25 * sy);
    this.ctx.stroke();
  }

  build() {
    Canvas(this.ctx)
      .width(this.iconSize)
      .height(this.iconSize)
      .onReady(() => {
        this.ready = true;
        this.redraw();
      })
  }
}

/**
 * 鸿蒙原生消息裁剪复制半模态面板组件：提供「自由选择」原生手柄拖选与「按段选取」多段点选合并复制。
 */
@Component
export struct NativeTextSelectionSheet {
  @Prop @Watch('onSourceChanged') text: string = '';
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1.0;
  @Prop dark: boolean = false;
  onCopied: () => void = () => {};
  onClose: () => void = () => {};

  @State private mode: string = 'free';
  @State private forcedStart: number = -1;
  @State private forcedEnd: number = -1;
  @State private liveStart: number = 0;
  @State private liveEnd: number = 0;
  @State private selectedBlockIndices: number[] = [];
  @State private blocks: SelectableTextBlocks = { items: [], separator: '\n\n' };

  private readonly textController: TextController = new TextController();
  private selectTimer: number = -1;

  aboutToAppear(): void {
    this.resetForSource();
  }

  aboutToDisappear(): void {
    if (this.selectTimer >= 0) {
      clearTimeout(this.selectTimer);
      this.selectTimer = -1;
    }
  }

  private onSourceChanged(): void {
    this.resetForSource();
  }

  private resetForSource(): void {
    this.blocks = splitSelectableBlocks(this.text);
    this.mode = 'free';
    this.forcedStart = -1;
    this.forcedEnd = -1;
    this.liveStart = 0;
    this.liveEnd = 0;
    this.selectedBlockIndices = [];
  }

  private isEn(): boolean {
    return this.locale === 'en-US';
  }

  private label(zh: string, en: string): string {
    return this.isEn() ? en : zh;
  }

  private supportsParagraphs(): boolean {
    return this.blocks.items.length >= 2;
  }

  private selectedFreeText(): string {
    return extractSelectedText(this.text, this.liveStart, this.liveEnd);
  }

  private selectedBlockText(): string {
    return joinSelectedBlocks(this.blocks, this.selectedBlockIndices);
  }

  private activeSelectedText(): string {
    return this.mode === 'free' ? this.selectedFreeText() : this.selectedBlockText();
  }

  private selectedCharCount(): number {
    return countDisplayChars(this.activeSelectedText());
  }

  private isAllFreeSelected(): boolean {
    return this.mode === 'free' && this.text.length > 0 && this.selectedFreeText().length >= this.text.length;
  }

  private statusHint(): string {
    const count = this.selectedCharCount();
    if (this.mode === 'free') {
      if (count > 0) {
        return this.isEn() ? `${count} chars selected` : `已选 ${count} 字`;
      }
      return this.label(
        '长按或拖动文字自由裁剪，点「全选」可从两端收缩',
        'Long-press and drag to crop, or tap Select All to trim ends',
      );
    }
    if (this.selectedBlockIndices.length > 0) {
      return this.isEn()
        ? `${this.selectedBlockIndices.length} selected · ${count} chars`
        : `已选 ${this.selectedBlockIndices.length} 段 · ${count} 字`;
    }
    return this.label(
      '点选需要的段落，按顺序合并复制',
      'Tap paragraphs to combine and copy in order',
    );
  }

  private secondaryLabel(): string {
    const shouldClear = this.mode === 'free'
      ? this.isAllFreeSelected()
      : this.selectedBlockIndices.length > 0;
    return shouldClear ? this.label('取消选择', 'Clear') : this.label('全选', 'Select All');
  }

  private primaryLabel(): string {
    const selected = this.activeSelectedText();
    if (selected.length === 0) {
      return this.label('复制全文', 'Copy All');
    }
    const count = countDisplayChars(selected);
    return this.isEn() ? `Copy Selection (${count})` : `复制所选（${count} 字）`;
  }

  private triggerSelectAllFree(): void {
    if (this.selectTimer >= 0) {
      clearTimeout(this.selectTimer);
      this.selectTimer = -1;
    }
    const total = this.text.length;
    if (this.forcedStart === 0 && this.forcedEnd === total) {
      this.forcedStart = -1;
      this.forcedEnd = -1;
      this.selectTimer = setTimeout((): void => {
        this.selectTimer = -1;
        this.forcedStart = 0;
        this.forcedEnd = total;
        this.liveStart = 0;
        this.liveEnd = total;
      }, 16);
      return;
    }
    this.forcedStart = 0;
    this.forcedEnd = total;
    this.liveStart = 0;
    this.liveEnd = total;
  }

  private clearFreeSelection(): void {
    if (this.selectTimer >= 0) {
      clearTimeout(this.selectTimer);
      this.selectTimer = -1;
    }
    this.forcedStart = -1;
    this.forcedEnd = -1;
    this.liveStart = 0;
    this.liveEnd = 0;
    this.textController.closeSelectionMenu();
  }

  private handleSecondaryClick(): void {
    triggerNativeHaptic('selection');
    if (this.mode === 'free') {
      if (this.isAllFreeSelected()) {
        this.clearFreeSelection();
      } else {
        this.triggerSelectAllFree();
      }
      return;
    }
    if (this.selectedBlockIndices.length > 0) {
      this.selectedBlockIndices = [];
    } else {
      const all: number[] = [];
      for (let i = 0; i < this.blocks.items.length; i++) {
        all.push(i);
      }
      this.selectedBlockIndices = all;
    }
  }

  private async handleCopyClick(): Promise<void> {
    const selected = this.activeSelectedText();
    const payload = selected.length > 0 ? selected : this.text;
    if (payload.length === 0) {
      this.onClose();
      return;
    }
    try {
      await pasteboard.getSystemPasteboard().setData(
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, payload),
      );
      triggerNativeHaptic('success');
      this.onCopied();
      this.onClose();
    } catch {
      this.getUIContext().getPromptAction().showToast({
        message: this.label('复制失败', 'Copy failed'),
      });
    }
  }

  @Builder
  private modeTabButton(title: string, targetMode: string) {
    Button(title, { type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL })
      .layoutWeight(1)
      .height(32)
      .fontSize(13.5 * this.fontScale)
      .fontWeight(this.mode === targetMode ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.mode === targetMode ? $r('app.color.native_chat_primary') : $r('app.color.native_chat_secondary'))
      .borderRadius(9)
      .backgroundColor(this.mode === targetMode ? $r('app.color.native_chat_surface') : Color.Transparent)
      .border({
        width: this.mode === targetMode ? 0.6 : 0,
        color: $r('app.color.native_chat_stroke'),
      })
      .onClick(() => {
        if (this.mode !== targetMode) {
          triggerNativeHaptic('selection');
          this.mode = targetMode;
        }
      })
  }

  build() {
    Column({ space: 12 }) {
      // Header
      Row() {
        Row({ space: 8 }) {
          NativeSelectTextOutlineIcon({
            iconColor: this.dark ? '#F9FAFB' : '#0F1115',
            iconSize: 18,
          })
          Text(this.label('选择文本', 'Select Text'))
            .fontSize(16 * this.fontScale)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
        }
        Blank()
        Button({ type: ButtonType.Circle }) {
          Image($r('app.media.native_close'))
            .width(14)
            .height(14)
            .draggable(false)
            .colorFilter(nativeIconTint($r('app.color.native_chat_secondary')))
        }
        .width(30)
        .height(30)
        .padding(0)
        .backgroundColor($r('app.color.native_chat_field'))
        .clickEffect(NATIVE_ICON_CLICK_EFFECT)
        .accessibilityText(this.label('关闭', 'Close'))
        .onClick(() => { this.onClose(); })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Optional Free / Paragraphs mode toggle
      if (this.supportsParagraphs()) {
        Row({ space: 4 }) {
          this.modeTabButton(this.label('自由选择', 'Free Select'), 'free')
          this.modeTabButton(this.label('按段选取', 'Paragraphs'), 'paragraphs')
        }
        .width('100%')
        .padding(3)
        .borderRadius(12)
        .backgroundColor($r('app.color.native_chat_field'))
      }

      // Live hint / selection counter
      Text(this.statusHint())
        .width('100%')
        .fontSize(12.5 * this.fontScale)
        .fontColor(this.selectedCharCount() > 0 ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_caption'))
        .maxLines(2)

      // Scrollable text / paragraph canvas
      Column() {
        if (this.mode === 'free' || !this.supportsParagraphs()) {
          Scroll() {
            Column() {
              Text(this.text, { controller: this.textController })
                .width('100%')
                .fontSize(15.5 * this.fontScale)
                .lineHeight(25 * this.fontScale)
                .fontColor($r('app.color.native_chat_primary'))
                .copyOption(CopyOptions.LocalDevice)
                .selection(this.forcedStart, this.forcedEnd)
                .onTextSelectionChange((selectionStart: number, selectionEnd: number) => {
                  this.liveStart = selectionStart;
                  this.liveEnd = selectionEnd;
                })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 20 })
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Auto)
          .align(Alignment.TopStart)
        } else {
          Scroll() {
            Column({ space: 8 }) {
              ForEach(
                this.blocks.items,
                (paragraph: string, idx: number) => {
                  Row({ space: 10 }) {
                    Stack() {
                      Circle()
                        .width(18)
                        .height(18)
                        .fill(this.selectedBlockIndices.includes(idx) ? $r('app.color.native_chat_blue') : Color.Transparent)
                        .stroke(this.selectedBlockIndices.includes(idx) ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_caption'))
                        .strokeWidth(1.25)
                      if (this.selectedBlockIndices.includes(idx)) {
                        Image($r('app.media.native_copy_done'))
                          .width(10)
                          .height(10)
                          .draggable(false)
                          .colorFilter(nativeIconTint(Color.White))
                      }
                    }
                    .margin({ top: 3 })

                    Text(paragraph)
                      .layoutWeight(1)
                      .fontSize(14.5 * this.fontScale)
                      .lineHeight(22.5 * this.fontScale)
                      .fontColor($r('app.color.native_chat_primary'))
                      .copyOption(CopyOptions.None)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Top)
                  .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                  .borderRadius(12)
                  .backgroundColor(this.selectedBlockIndices.includes(idx)
                    ? $r('app.color.native_chat_selected')
                    : $r('app.color.native_chat_sidebar'))
                  .border({
                    width: this.selectedBlockIndices.includes(idx) ? 1 : 0.6,
                    color: this.selectedBlockIndices.includes(idx)
                      ? $r('app.color.native_chat_blue')
                      : $r('app.color.native_chat_stroke'),
                  })
                  .onClick(() => {
                    triggerNativeHaptic('selection');
                    this.selectedBlockIndices = toggleBlockIndex(this.selectedBlockIndices, idx);
                  })
                },
                (paragraph: string, idx: number): string => `${idx}_${paragraph.length}_${this.selectedBlockIndices.includes(idx) ? 1 : 0}`,
              )
            }
            .width('100%')
            .padding(12)
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Auto)
          .align(Alignment.TopStart)
        }
      }
      .width('100%')
      .layoutWeight(1)
      .borderRadius(16)
      .backgroundColor($r('app.color.native_chat_surface'))
      .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
      .clip(true)

      // Footer buttons
      Row({ space: 10 }) {
        Button(this.secondaryLabel(), { type: ButtonType.Capsule })
          .layoutWeight(2)
          .height(42)
          .fontSize(14.5 * this.fontScale)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
          .backgroundColor($r('app.color.native_chat_field'))
          .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => { this.handleSecondaryClick(); })

        Button(this.primaryLabel(), { type: ButtonType.Capsule })
          .layoutWeight(3)
          .height(42)
          .fontSize(14.5 * this.fontScale)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.native_chat_blue'))
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => { void this.handleCopyClick(); })
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding({ left: 18, right: 18, top: 18, bottom: 20 })
    .alignItems(HorizontalAlign.Start)
  }
}
