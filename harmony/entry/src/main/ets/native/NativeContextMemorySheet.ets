import { pasteboard } from '@kit.BasicServicesKit';
import {
  assistantContextText,
  DISPLAY_CONTEXT_WINDOW_TOKENS,
  extractNativeContextRounds,
  formatNativeTokens,
  NativeCompactionProgress,
  NativeContextRound,
  NativeContextStats,
  nativeContextStatusColor,
  NativeResolvedCompaction,
} from './NativeContextCompaction';
import { NativeCompactionSpan, NativeConversation, NativeRecalledMemory } from './NativeConversation';
import {
  NATIVE_CARD_CLICK_EFFECT,
  NATIVE_ICON_CLICK_EFFECT,
  NATIVE_PILL_CLICK_EFFECT,
  nativeSpringCurve,
  triggerNativeHaptic,
} from './NativeImmersiveUI';
import { NativeLocale } from './NativeLocation';

/** Inline divider card rendered in the chat timeline right after a compacted span's end message. */
@Component
export struct NativeCompactionTimelineCard {
  @Prop spanTitle: string = '';
  @Prop coveredRounds: number = 0;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  onTap: () => void = () => {};

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  build() {
    Row({ space: 8 }) {
      Divider().layoutWeight(1).color($r('app.color.native_chat_stroke'))
      Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Row({ space: 6 }) {
          Circle().width(6).height(6).fill('#2563EB')
          Text(this.label(
            `已折叠为记忆 · ${this.spanTitle}（${this.coveredRounds} 轮）`,
            `Compacted · ${this.spanTitle} (${this.coveredRounds} rounds)`
          ))
            .fontSize(12 * this.fontScale)
            .fontColor($r('app.color.native_chat_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
        }
      }
      .constraintSize({ maxWidth: '86%' })
      .height(28)
      .padding({ left: 10, right: 10 })
      .borderRadius(999)
      .backgroundColor($r('app.color.native_chat_surface'))
      .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
      .clickEffect(NATIVE_PILL_CLICK_EFFECT)
      .onClick(() => {
        triggerNativeHaptic('selection');
        this.onTap();
      })
      Divider().layoutWeight(1).color($r('app.color.native_chat_stroke'))
    }
    .width('100%')
    .padding({ top: 6, bottom: 14 })
  }
}

/** Subtle badge rendered above an assistant reply when 0ms local IDF memory recall injected earlier snippets. */
@Component
export struct NativeRecalledMemoryPill {
  @Prop recalled: NativeRecalledMemory = { roundNumbers: [], spanTitles: [] };
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  onTap: () => void = () => {};

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private badgeText(): string {
    const nums = this.recalled.roundNumbers.join(', ');
    return this.label(`已回溯第 ${nums} 轮历史细节`, `Recalled Round ${nums} details`);
  }

  build() {
    if (this.recalled.roundNumbers.length > 0) {
      Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Row({ space: 5 }) {
          Circle().width(5).height(5).fill($r('app.color.native_chat_blue'))
          Text(this.badgeText())
            .fontSize(12 * this.fontScale)
            .fontColor($r('app.color.native_chat_blue_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
        }
      }
      .constraintSize({ maxWidth: '100%' })
      .height(26)
      .padding({ left: 9, right: 10 })
      .borderRadius(999)
      .backgroundColor($r('app.color.native_chat_selected'))
      .clickEffect(NATIVE_PILL_CLICK_EFFECT)
      .onClick(() => {
        triggerNativeHaptic('light');
        this.onTap();
      })
    }
  }
}

/** Dedicated free-text selection sheet working across all HarmonyOS 5.0–26+ versions. */
@Component
export struct NativeMessageTextSelectSheet {
  @Prop text: string = '';
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  onClose: () => void = () => {};
  onToast: (msg: string) => void = (_msg: string) => {};

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private copyAll(): void {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.text);
      void pasteboard.getSystemPasteboard().setData(data);
      triggerNativeHaptic('success');
      this.onToast(this.label('已复制全文', 'Copied full text'));
    } catch {
      this.onToast(this.label('复制失败', 'Unable to copy'));
    }
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: 10 }) {
        Button(this.label('复制全文', 'Copy All'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(34)
          .padding({ left: 12, right: 12 })
          .fontSize(13 * this.fontScale)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_blue_text'))
          .backgroundColor($r('app.color.native_chat_selected'))
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => { this.copyAll(); })
        Text(this.label('自由选择文本', 'Select Text'))
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .fontSize(16 * this.fontScale)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
        Button({ type: ButtonType.Circle }) {
          Text('✕').fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
        }
        .width(34).height(34).padding(0)
        .backgroundColor($r('app.color.native_chat_surface'))
        .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
        .clickEffect(NATIVE_ICON_CLICK_EFFECT)
        .accessibilityText(this.label('关闭', 'Close'))
        .onClick(() => {
          triggerNativeHaptic('light');
          this.onClose();
        })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 10 })
      .border({ width: { bottom: 0.75 }, color: $r('app.color.native_chat_stroke') })

      Text(this.label('长按下方文字即可自由拖动选区并复制', 'Long-press below to drag selection handles and copy'))
        .width('100%')
        .fontSize(12 * this.fontScale)
        .fontColor($r('app.color.native_chat_caption'))
        .padding({ left: 18, right: 18, top: 10, bottom: 6 })

      Scroll() {
        Column() {
          Text(this.text)
            .width('100%')
            .fontSize(15 * this.fontScale)
            .lineHeight(23 * this.fontScale)
            .fontColor($r('app.color.native_chat_primary'))
            .copyOption(CopyOptions.LocalDevice)
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 6, bottom: 32 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .clip(true)
      .nestedScroll({ scrollForward: NestedScrollMode.SELF_ONLY, scrollBackward: NestedScrollMode.SELF_ONLY })
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.native_chat_sidebar'))
  }
}

/** Unified 会话设置 (Chat Settings) sheet: Voice Readout, Context Pressure, Auto-Compact, Handoff, Selective Export & Memory Blocks. */
@Component
export struct NativeContextMemorySheet {
  @Prop session: NativeConversation | null = null;
  @Prop stats: NativeContextStats = {
    totalRounds: 0,
    activeCompactions: [],
    disabledCompactions: [],
    compactedRounds: 0,
    uncompactedCount: 0,
    effectiveTokens: 0,
    estimatedProjectedTokens: 0,
    pressure: 0,
    canManualCompact: false,
    shouldAutoCompact: false,
  };
  @Prop compactProgress: NativeCompactionProgress | null = null;
  @Prop ttsMuted: boolean = true;
  @Prop isReading: boolean = false;
  @Prop sessionAutoCompact: boolean = false;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop compact: boolean = false;

  onClose: () => void = () => {};
  onToggleTtsMuted: () => void = () => {};
  onStopReading: () => void = () => {};
  onToggleAutoCompact: (enabled: boolean) => void = (_enabled: boolean) => {};
  onManualCompact: () => void = () => {};
  onStopCompact: () => void = () => {};
  onCopyHandoff: () => void = () => {};
  onStartHandoffChat: () => void = () => {};
  onExportRounds: (roundIndices: number[], asMarkdown: boolean, viaShare: boolean) => void =
    (_indices: number[], _md: boolean, _share: boolean) => {};
  onUpdateSpanSummary: (spanId: string, summary: string) => void = (_id: string, _summary: string) => {};
  onDisableSpan: (spanId: string) => void = (_id: string) => {};
  onUndoDisableSpans: () => void = () => {};

  @State private subPage: 'main' | 'rounds' = 'main';
  @State private selectedRoundIndices: number[] = [];
  @State private expandedSpanIds: string[] = [];
  @State private editingSpanId: string = '';
  @State private editingSummaryText: string = '';

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private scaled(size: number): number {
    return size * this.fontScale;
  }

  private rounds(): NativeContextRound[] {
    return this.session ? extractNativeContextRounds(this.session) : [];
  }

  private openRoundsPicker(): void {
    const list = this.rounds();
    const all: number[] = [];
    for (let i = 0; i < list.length; i++) {
      all.push(i);
    }
    this.selectedRoundIndices = all;
    this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.88) }, () => {
      this.subPage = 'rounds';
    });
  }

  private toggleRoundSelection(idx: number): void {
    if (this.selectedRoundIndices.includes(idx)) {
      this.selectedRoundIndices = this.selectedRoundIndices.filter((item: number): boolean => item !== idx);
    } else {
      this.selectedRoundIndices = [...this.selectedRoundIndices, idx].sort((a: number, b: number): number => a - b);
    }
  }

  private toggleSpanExpanded(id: string): void {
    if (this.expandedSpanIds.includes(id)) {
      this.expandedSpanIds = this.expandedSpanIds.filter((item: string): boolean => item !== id);
    } else {
      this.expandedSpanIds = [...this.expandedSpanIds, id];
    }
  }

  private beginEditSpan(span: NativeCompactionSpan): void {
    this.editingSpanId = span.id;
    this.editingSummaryText = span.summary;
    if (!this.expandedSpanIds.includes(span.id)) {
      this.expandedSpanIds = [...this.expandedSpanIds, span.id];
    }
  }

  private promptExportMode(asMarkdown: boolean): void {
    if (this.selectedRoundIndices.length === 0) return;
    void this.getUIContext().getPromptAction().showDialog({
      title: asMarkdown
        ? this.label('导出 Markdown (.md)', 'Export Markdown (.md)')
        : this.label('导出归档 (.zip)', 'Export Archive (.zip)'),
      message: this.label(
        `已选 ${this.selectedRoundIndices.length} 轮对话，请选择调用系统分享面板或保存到文件目录。`,
        `${this.selectedRoundIndices.length} rounds selected. Share via system sheet or save to Files.`
      ),
      buttons: [
        { text: this.label('取消', 'Cancel'), color: '#61666B' },
        { text: this.label('保存到文件', 'Save to Files'), color: '#2563EB' },
        { text: this.label('系统分享', 'Share'), color: '#2563EB' },
      ],
    }).then((res) => {
      if (res.index === 1) {
        this.onExportRounds(this.selectedRoundIndices.slice(), asMarkdown, false);
      } else if (res.index === 2) {
        this.onExportRounds(this.selectedRoundIndices.slice(), asMarkdown, true);
      }
    }).catch(() => {});
  }

  @Builder
  private headerBar() {
    Row({ space: 10 }) {
      if (this.subPage === 'rounds') {
        Button({ type: ButtonType.Circle }) {
          Text('‹').fontSize(20).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
        }
        .width(34).height(34).padding(0)
        .backgroundColor($r('app.color.native_chat_surface'))
        .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
        .clickEffect(NATIVE_ICON_CLICK_EFFECT)
        .accessibilityText(this.label('返回', 'Back'))
        .onClick(() => {
          triggerNativeHaptic('light');
          this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.88) }, () => {
            this.subPage = 'main';
          });
        })
      } else {
        Blank().width(34).height(34)
      }

      Text(this.subPage === 'rounds'
        ? this.label('自选轮次导出', 'Export Selected Rounds')
        : this.label('会话设置', 'Chat Settings'))
        .layoutWeight(1)
        .textAlign(TextAlign.Center)
        .fontSize(this.scaled(16))
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.native_chat_primary'))

      Button({ type: ButtonType.Circle }) {
        Text('✕').fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
      }
      .width(34).height(34).padding(0)
      .backgroundColor($r('app.color.native_chat_surface'))
      .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
      .clickEffect(NATIVE_ICON_CLICK_EFFECT)
      .accessibilityText(this.label('关闭', 'Close'))
      .onClick(() => {
        triggerNativeHaptic('light');
        this.onClose();
      })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 10 })
  }

  @Builder
  private voiceReadoutCard() {
    Column({ space: 8 }) {
      Row({ space: 12 }) {
        Column({ space: 3 }) {
          Text(this.label('回复自动语音朗读', 'Auto Voice Readout'))
            .fontSize(this.scaled(15))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
          Text(!this.ttsMuted
            ? this.label('已开启，新回复生成后自动播报', 'Enabled — new replies read aloud automatically')
            : this.label('已静音自动朗读，仍可单条点击朗读', 'Muted — tap speaker on any reply to read aloud'))
            .fontSize(this.scaled(12))
            .fontColor($r('app.color.native_chat_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        if (this.isReading) {
          Button(this.label('停止朗读', 'Stop'), { type: ButtonType.Capsule })
            .height(30)
            .padding({ left: 12, right: 12 })
            .fontSize(this.scaled(12))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_error'))
            .backgroundColor('#1AEF4444')
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              triggerNativeHaptic('light');
              this.onStopReading();
            })
        }

        Toggle({ type: ToggleType.Switch, isOn: !this.ttsMuted })
          .selectedColor($r('app.color.native_chat_blue'))
          .accessibilityText(this.label('回复自动语音朗读', 'Auto Voice Readout'))
          .onChange((isOn: boolean) => {
            if (isOn === !this.ttsMuted) return;
            triggerNativeHaptic('selection');
            this.onToggleTtsMuted();
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  @Builder
  private contextPressureCard() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Circle()
          .width(9)
          .height(9)
          .fill(nativeContextStatusColor(this.stats.pressure, this.sessionAutoCompact))
        Text(this.label('上下文容量', 'Context Usage'))
          .fontSize(this.scaled(15))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
          .layoutWeight(1)
        Text(`${formatNativeTokens(this.stats.effectiveTokens)} / ${formatNativeTokens(DISPLAY_CONTEXT_WINDOW_TOKENS)}`)
          .fontSize(this.scaled(13))
          .fontWeight(FontWeight.Medium)
          .fontFeature('"tnum" 1')
          .fontColor($r('app.color.native_chat_secondary'))
      }
      .width('100%')

      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(7)
          .borderRadius(999)
          .backgroundColor($r('app.color.native_chat_field'))
        Row()
          .width(`${Math.max(this.stats.effectiveTokens > 0 ? 2 : 0, Math.min(100, this.stats.pressure * 100)).toFixed(1)}%`)
          .height(7)
          .borderRadius(999)
          .backgroundColor(nativeContextStatusColor(this.stats.pressure, this.sessionAutoCompact))
      }
      .width('100%')

      Text(this.stats.totalRounds === 0
        ? this.label('当前为空对话，发送消息后自动统计轮次与上下文容量', 'Empty chat — rounds and context usage appear once you start chatting')
        : this.label(
          `共 ${this.stats.totalRounds} 轮 · 已折叠 ${this.stats.compactedRounds} 轮（${this.stats.activeCompactions.length} 段记忆） · 保留原文 ${this.stats.uncompactedCount} 轮`,
          `${this.stats.totalRounds} rounds · ${this.stats.compactedRounds} compacted (${this.stats.activeCompactions.length} blocks) · ${this.stats.uncompactedCount} verbatim`
        ))
        .width('100%')
        .fontSize(this.scaled(12))
        .lineHeight(this.scaled(18))
        .fontColor($r('app.color.native_chat_secondary'))
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  @Builder
  private autoCompactCard() {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(this.label('此对话自动上下文压缩', 'Auto-Compact This Chat'))
          .fontSize(this.scaled(15))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
        Text(this.label(
          '长对话超过 20 轮或 28k Tokens 时自动折叠早期轮次并保护近期 8 轮原文，本地原文无损随时可恢复',
          'Automatically folds earlier turns beyond 20 rounds or 28k tokens while keeping recent 8 turns verbatim and restorable'
        ))
          .fontSize(this.scaled(12))
          .lineHeight(this.scaled(17))
          .fontColor($r('app.color.native_chat_secondary'))
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Toggle({ type: ToggleType.Switch, isOn: this.sessionAutoCompact })
        .selectedColor($r('app.color.native_chat_blue'))
        .accessibilityText(this.label('此对话自动上下文压缩', 'Auto-Compact This Chat'))
        .onChange((isOn: boolean) => {
          if (isOn === this.sessionAutoCompact) return;
          triggerNativeHaptic('selection');
          this.onToggleAutoCompact(isOn);
        })
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  @Builder
  private sessionActionsCard() {
    Column({ space: 0 }) {
      Column({ space: 10 }) {
        Column({ space: 3 }) {
          Text(this.label('带记忆开新对话', 'Handoff to New Chat'))
            .fontSize(this.scaled(14))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
          Text(this.label('汇总阶段记忆与近期原文衔接，平滑接力新窗口', 'Carry compacted memories & recent turns into a fresh chat'))
            .fontSize(this.scaled(12))
            .lineHeight(this.scaled(17))
            .fontColor($r('app.color.native_chat_secondary'))
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        Row({ space: 8 }) {
          Button(this.label('复制记忆', 'Copy'), { type: ButtonType.Capsule })
            .height(32)
            .padding({ left: 13, right: 13 })
            .fontSize(this.scaled(12))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
            .backgroundColor($r('app.color.native_chat_field'))
            .enabled(this.stats.totalRounds > 0 || this.stats.activeCompactions.length > 0)
            .opacity(this.stats.totalRounds > 0 || this.stats.activeCompactions.length > 0 ? 1 : 0.4)
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              triggerNativeHaptic('light');
              this.onCopyHandoff();
            })

          Button(this.label('开新对话', 'New Chat'), { type: ButtonType.Capsule })
            .height(32)
            .padding({ left: 14, right: 14 })
            .fontSize(this.scaled(12))
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.native_chat_blue'))
            .enabled(this.stats.totalRounds > 0 || this.stats.activeCompactions.length > 0)
            .opacity(this.stats.totalRounds > 0 || this.stats.activeCompactions.length > 0 ? 1 : 0.4)
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              triggerNativeHaptic('light');
              this.onStartHandoffChat();
            })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .padding(14)

      Divider().color($r('app.color.native_chat_stroke'))

      Row({ space: 10 }) {
        Column({ space: 3 }) {
          Text(this.label('自选轮次导出', 'Export Selected Rounds'))
            .fontSize(this.scaled(14))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
          Text(this.label('勾选指定对话轮次，导出为 Markdown (.md) 或归档 (.zip)', 'Pick specific rounds to export as .md or .zip'))
            .fontSize(this.scaled(12))
            .fontColor($r('app.color.native_chat_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Button(this.label('选择轮次', 'Select'), { type: ButtonType.Capsule })
          .height(32)
          .padding({ left: 13, right: 13 })
          .fontSize(this.scaled(12))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_blue_text'))
          .backgroundColor($r('app.color.native_chat_selected'))
          .enabled(this.stats.totalRounds > 0)
          .opacity(this.stats.totalRounds > 0 ? 1 : 0.4)
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('selection');
            this.openRoundsPicker();
          })
      }
      .width('100%')
      .padding(14)
    }
    .width('100%')
    .borderRadius(16)
    .clip(true)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  @Builder
  private undoDisabledBanner() {
    if (this.stats.disabledCompactions.length > 0) {
      Row({ space: 10 }) {
        Text(this.label(
          `已恢复 ${this.stats.disabledCompactions.length} 段压缩记忆为原文`,
          `${this.stats.disabledCompactions.length} memory blocks restored to verbatim`
        ))
          .layoutWeight(1)
          .fontSize(this.scaled(13))
          .fontColor($r('app.color.native_chat_primary'))

        Button(this.label('撤销恢复', 'Undo'), { type: ButtonType.Capsule })
          .height(30)
          .padding({ left: 12, right: 12 })
          .fontSize(this.scaled(12))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_blue_text'))
          .backgroundColor($r('app.color.native_chat_selected'))
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('selection');
            this.onUndoDisableSpans();
          })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .borderRadius(14)
      .backgroundColor($r('app.color.native_chat_surface'))
      .border({ width: 1, color: $r('app.color.native_chat_blue') })
    }
  }

  @Builder
  private memoryBlocksSection() {
    if (this.stats.activeCompactions.length > 0) {
      Column({ space: 8 }) {
        Text(this.label(
          `生效阶段记忆（${this.stats.activeCompactions.length}）`,
          `Active Memory Blocks (${this.stats.activeCompactions.length})`
        ))
          .width('100%')
          .fontSize(this.scaled(13))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_secondary'))
          .padding({ left: 4, top: 4 })

        ForEach(this.stats.activeCompactions, (item: NativeResolvedCompaction) => {
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Column({ space: 2 }) {
                Text(item.span.title)
                  .fontSize(this.scaled(14))
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.native_chat_primary'))
                Text(this.label(
                  `覆盖 ${item.span.coveredRounds} 轮 · ${formatNativeTokens(item.span.originalTokensEstimate)} → ${formatNativeTokens(item.span.summaryTokensEstimate)} Tokens`,
                  `${item.span.coveredRounds} rounds · ${formatNativeTokens(item.span.originalTokensEstimate)} → ${formatNativeTokens(item.span.summaryTokensEstimate)} tokens`
                ))
                  .fontSize(this.scaled(11))
                  .fontColor($r('app.color.native_chat_caption'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Text(this.expandedSpanIds.includes(item.span.id)
                ? this.label('收起', 'Hide')
                : this.label('展开', 'View'))
                .fontSize(this.scaled(12))
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.native_chat_blue_text'))
            }
            .width('100%')
            .onClick(() => {
              triggerNativeHaptic('selection');
              this.toggleSpanExpanded(item.span.id);
            })

            if (this.expandedSpanIds.includes(item.span.id)) {
              if (this.editingSpanId === item.span.id) {
                TextArea({ text: this.editingSummaryText })
                  .width('100%')
                  .constraintSize({ minHeight: 110, maxHeight: 220 })
                  .fontSize(this.scaled(13))
                  .lineHeight(this.scaled(20))
                  .fontColor($r('app.color.native_chat_primary'))
                  .backgroundColor($r('app.color.native_chat_field'))
                  .borderRadius(12)
                  .padding(10)
                  .onChange((val: string) => { this.editingSummaryText = val; })

                Row({ space: 8 }) {
                  Blank().layoutWeight(1)
                  Button(this.label('取消', 'Cancel'), { type: ButtonType.Capsule })
                    .height(30)
                    .fontSize(this.scaled(12))
                    .fontColor($r('app.color.native_chat_secondary'))
                    .backgroundColor($r('app.color.native_chat_field'))
                    .onClick(() => {
                      this.editingSpanId = '';
                      this.editingSummaryText = '';
                    })
                  Button(this.label('保存记忆', 'Save'), { type: ButtonType.Capsule })
                    .height(30)
                    .fontSize(this.scaled(12))
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Color.White)
                    .backgroundColor($r('app.color.native_chat_blue'))
                    .enabled(this.editingSummaryText.trim().length > 0)
                    .onClick(() => {
                      triggerNativeHaptic('success');
                      const updated = this.editingSummaryText.trim();
                      this.editingSpanId = '';
                      this.editingSummaryText = '';
                      this.onUpdateSpanSummary(item.span.id, updated);
                    })
                }
                .width('100%')
              } else {
                Text(item.span.summary)
                  .width('100%')
                  .fontSize(this.scaled(13))
                  .lineHeight(this.scaled(20))
                  .fontColor($r('app.color.native_chat_primary'))
                  .copyOption(CopyOptions.LocalDevice)
                  .padding(10)
                  .borderRadius(12)
                  .backgroundColor($r('app.color.native_chat_field'))

                Row({ space: 8 }) {
                  Button(this.label('编辑记忆', 'Edit'), { type: ButtonType.Capsule })
                    .height(30)
                    .padding({ left: 12, right: 12 })
                    .fontSize(this.scaled(12))
                    .fontColor($r('app.color.native_chat_primary'))
                    .backgroundColor($r('app.color.native_chat_field'))
                    .clickEffect(NATIVE_PILL_CLICK_EFFECT)
                    .onClick(() => {
                      triggerNativeHaptic('light');
                      this.beginEditSpan(item.span);
                    })
                  Button(this.label('恢复原文', 'Restore Verbatim'), { type: ButtonType.Capsule })
                    .height(30)
                    .padding({ left: 12, right: 12 })
                    .fontSize(this.scaled(12))
                    .fontColor($r('app.color.native_chat_error'))
                    .backgroundColor('#14EF4444')
                    .clickEffect(NATIVE_PILL_CLICK_EFFECT)
                    .onClick(() => {
                      triggerNativeHaptic('warning');
                      this.onDisableSpan(item.span.id);
                    })
                }
                .width('100%')
              }
            }
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor($r('app.color.native_chat_surface'))
        }, (item: NativeResolvedCompaction): string => `${item.span.id}:${item.span.updatedAt}`)
      }
      .width('100%')
    }
  }

  @Builder
  private stickyCompactFooter() {
    Column() {
      if (this.compactProgress !== null) {
        Row({ space: 10 }) {
          LoadingProgress().width(18).height(18).color($r('app.color.native_chat_blue'))
          Text(this.label(
            `正在整理记忆 (${this.compactProgress.done}/${this.compactProgress.total})…`,
            `Compacting memory (${this.compactProgress.done}/${this.compactProgress.total})…`
          ))
            .layoutWeight(1)
            .fontSize(this.scaled(13))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
          Button(this.label('停止', 'Stop'), { type: ButtonType.Capsule })
            .height(34)
            .padding({ left: 14, right: 14 })
            .fontSize(this.scaled(13))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_error'))
            .backgroundColor('#1AEF4444')
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              triggerNativeHaptic('medium');
              this.onStopCompact();
            })
        }
        .width('100%')
      } else {
        Button(this.stats.canManualCompact
          ? this.label('立即压缩早期对话', 'Compact Earlier Rounds Now')
          : this.label('当前轮次无需压缩（至少保留近期原文）', 'Nothing to Compact Yet'),
          { type: ButtonType.Capsule })
          .width('100%')
          .height(42)
          .fontSize(this.scaled(14))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.stats.canManualCompact ? Color.White : $r('app.color.native_chat_secondary'))
          .backgroundColor(this.stats.canManualCompact
            ? $r('app.color.native_chat_blue')
            : $r('app.color.native_chat_field'))
          .enabled(this.stats.canManualCompact)
          .opacity(this.stats.canManualCompact ? 1 : 0.65)
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('light');
            this.onManualCompact();
          })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: this.compact ? 14 : 22 })
    .border({ width: { top: 0.75 }, color: $r('app.color.native_chat_stroke') })
    .backgroundColor($r('app.color.native_chat_sidebar'))
  }

  @Builder
  private selectiveRoundsPage() {
    Column({ space: 0 }) {
      Row({ space: 10 }) {
        Text(this.label(
          `已选择 ${this.selectedRoundIndices.length} / ${this.rounds().length} 轮`,
          `Selected ${this.selectedRoundIndices.length} / ${this.rounds().length} rounds`
        ))
          .layoutWeight(1)
          .fontSize(this.scaled(13))
          .fontColor($r('app.color.native_chat_secondary'))

        Button(this.selectedRoundIndices.length === this.rounds().length
          ? this.label('取消全选', 'Deselect All')
          : this.label('全选', 'Select All'),
          { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(30)
          .padding({ left: 10, right: 10 })
          .fontSize(this.scaled(13))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_blue_text'))
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('selection');
            const total = this.rounds().length;
            if (this.selectedRoundIndices.length === total) {
              this.selectedRoundIndices = [];
            } else {
              const all: number[] = [];
              for (let i = 0; i < total; i++) all.push(i);
              this.selectedRoundIndices = all;
            }
          })
      }
      .width('100%')
      .padding({ left: 18, right: 16, top: 4, bottom: 8 })

      Scroll() {
        Column({ space: 8 }) {
          ForEach(this.rounds(), (round: NativeContextRound, idx: number) => {
            Row({ space: 10 }) {
              Checkbox({ name: `round-${idx}` })
                .select(this.selectedRoundIndices.includes(idx))
                .shape(CheckBoxShape.CIRCLE)
                .selectedColor($r('app.color.native_chat_blue'))
                .width(20)
                .height(20)
                .hitTestBehavior(HitTestMode.None)

              Column({ space: 4 }) {
                Text(this.label(`第 ${idx + 1} 轮`, `Round ${idx + 1}`))
                  .fontSize(this.scaled(12))
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.native_chat_blue_text'))
                Text(round.question.content.trim() || this.label('（附件消息）', '(Attachment)'))
                  .fontSize(this.scaled(14))
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.native_chat_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(assistantContextText(round.reply).trim().replace(/\s+/g, ' '))
                  .fontSize(this.scaled(12))
                  .fontColor($r('app.color.native_chat_secondary'))
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')
            .padding(12)
            .borderRadius(14)
            .backgroundColor(this.selectedRoundIndices.includes(idx)
              ? $r('app.color.native_chat_selected')
              : $r('app.color.native_chat_surface'))
            .clickEffect(NATIVE_CARD_CLICK_EFFECT)
            .onClick(() => {
              triggerNativeHaptic('selection');
              this.toggleRoundSelection(idx);
            })
          }, (round: NativeContextRound): string => round.question.id)
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 16 })
      }
      .width('100%')
      .layoutWeight(1)
      .clip(true)
      .nestedScroll({ scrollForward: NestedScrollMode.SELF_ONLY, scrollBackward: NestedScrollMode.SELF_ONLY })
      .scrollBar(BarState.Auto)

      Row({ space: 10 }) {
        Button(this.label('导出 Markdown (.md)', 'Export .md'), { type: ButtonType.Capsule })
          .layoutWeight(1)
          .height(42)
          .fontSize(this.scaled(13))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
          .backgroundColor($r('app.color.native_chat_surface'))
          .border({ width: 1, color: $r('app.color.native_chat_stroke') })
          .enabled(this.selectedRoundIndices.length > 0)
          .opacity(this.selectedRoundIndices.length > 0 ? 1 : 0.45)
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('light');
            this.promptExportMode(true);
          })

        Button(this.label('导出归档 (.zip)', 'Export .zip'), { type: ButtonType.Capsule })
          .layoutWeight(1)
          .height(42)
          .fontSize(this.scaled(13))
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.native_chat_blue'))
          .enabled(this.selectedRoundIndices.length > 0)
          .opacity(this.selectedRoundIndices.length > 0 ? 1 : 0.45)
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('light');
            this.promptExportMode(false);
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: this.compact ? 14 : 22 })
      .border({ width: { top: 0.75 }, color: $r('app.color.native_chat_stroke') })
      .backgroundColor($r('app.color.native_chat_sidebar'))
    }
    .width('100%')
    .layoutWeight(1)
  }

  build() {
    Column({ space: 0 }) {
      this.headerBar()
      if (this.subPage === 'rounds') {
        this.selectiveRoundsPage()
      } else {
        Scroll() {
          Column({ space: 10 }) {
            this.voiceReadoutCard()
            this.contextPressureCard()
            this.autoCompactCard()
            this.sessionActionsCard()
            this.undoDisabledBanner()
            this.memoryBlocksSection()
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 4, bottom: 20 })
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .layoutWeight(1)
        .clip(true)
        .nestedScroll({ scrollForward: NestedScrollMode.SELF_ONLY, scrollBackward: NestedScrollMode.SELF_ONLY })
        .scrollBar(BarState.Off)

        this.stickyCompactFooter()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.native_chat_sidebar'))
  }
}
