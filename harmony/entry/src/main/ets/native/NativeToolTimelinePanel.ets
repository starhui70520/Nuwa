import { displaySync } from '@kit.ArkGraphics2D';
import { NativeChatCitation, NativeChatSource, safeNativeSourceUrl } from './NativeChatSources';
import { isHarmonyLowPerfDevice } from './NativeDevicePerf';
import { nativeIconTint } from './NativeIconTint';
import { NativeLocale } from './NativeLocation';
import { NativeMarkdown } from './NativeMarkdown';
import { NativeTheme } from './NativeSettings';
import { NativeSourceThumbnails } from './NativeSourceLogo';
import { NativeActivityShimmerText, NativeThinkingSparkles } from './NativeThinkingSparkles';
import {
  nativeDeepSearchKind, nativeImageSearchKind, NativeTimelinePage, NativeTimelinePattern,
  NativeToolTimelineStep, NativeToolTimelineView,
} from './NativeToolTimeline';

const TIMELINE_STEP_SPACING = 6;
const TIMELINE_SEARCH_ROW_HEIGHT = 34;
const TIMELINE_RAIL_TOP = 31;
const PREVIEW_MAX_HEIGHT = 152;
const THOUGHT_PARAGRAPH_SPLIT_REGEX = /\n{2,}/;

export type NativeThinkingDisplayMode = 'collapsed' | 'preview' | 'expanded';

function advanceThoughtSafeIndex(source: string, current: number, step: number): number {
  const rawNext = Math.min(source.length, current + step);
  if (rawNext > 0 && rawNext < source.length) {
    const code = source.charCodeAt(rawNext - 1);
    if (code >= 0xD800 && code <= 0xDBFF) {
      return Math.min(source.length, rawNext + 1);
    }
  }
  return rawNext;
}

function thoughtPacingSpeed(backlog: number): number {
  if (backlog <= 4) return 36;
  if (backlog <= 16) return 52 + (backlog - 4) * 4.5;
  if (backlog <= 60) return 106 + (backlog - 16) * 5.0;
  if (backlog <= 200) return 326 + (backlog - 60) * 6.5;
  return backlog * 6.5;
}

/**
 * Incremental O(1)-tail live thought paragraph renderer with 120fps smooth pacing:
 * - Caches completed paragraphs before the last `\n\n` so 5,000+ char thoughts never re-split from index 0.
 * - Uses lightweight native ArkUI `Text` paragraphs (zero full Markdown AST re-measure or vertical height oscillation).
 */
@Component
export struct NativeLiveThoughtParagraphs {
  @Prop @Watch('onSourceChange') content: string = '';
  @Prop @Watch('onSourceChange') active: boolean = false;
  @Prop fontScale: number = 1;
  onTextAdvance: () => void = () => {};

  @State private visibleText: string = '';
  private displayedLen: number = 0;
  private carry: number = 0;
  private lastMs: number = 0;
  private lastCommitMs: number = 0;
  private mounted: boolean = false;
  private sync?: displaySync.DisplaySync;
  private timer: number = -1;

  private cachedInput: string = '';
  private stableLen: number = 0;
  private stableTailSig: string = '';
  private stableParas: string[] = [];
  private cachedParagraphs: string[] = [];

  aboutToAppear(): void {
    this.mounted = true;
    if (this.active) {
      this.displayedLen = this.content.length > 64 ? this.content.length : 0;
      this.visibleText = this.displayedLen > 0 ? this.content.slice(0, this.displayedLen) : '';
      if (this.displayedLen < this.content.length) {
        this.startPacer();
      }
    } else {
      this.displayedLen = this.content.length;
      this.visibleText = this.content;
    }
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.stopPacer();
  }

  private onSourceChange(): void {
    if (!this.mounted) return;
    if (!this.active) {
      this.stopPacer();
      this.displayedLen = this.content.length;
      this.visibleText = this.content;
      this.onTextAdvance();
      return;
    }
    if (this.content.length < this.displayedLen) {
      this.displayedLen = this.content.length;
      this.visibleText = this.content;
      this.onTextAdvance();
      return;
    }
    if (this.displayedLen < this.content.length) {
      this.startPacer();
    }
  }

  private startPacer(): void {
    if (this.sync || this.timer >= 0) return;
    this.lastMs = Date.now();
    this.lastCommitMs = 0;
    const lowPerf = isHarmonyLowPerfDevice();
    try {
      const s = displaySync.create();
      s.setExpectedFrameRateRange({ expected: lowPerf ? 30 : 120, min: lowPerf ? 20 : 30, max: lowPerf ? 60 : 120 });
      s.on('frame', (_info: displaySync.IntervalInfo): void => {
        this.stepPacer();
      });
      s.start();
      this.sync = s;
      return;
    } catch {
      // Fallback to timer.
    }
    this.timer = setInterval((): void => {
      this.stepPacer();
    }, lowPerf ? 32 : 16);
  }

  private stopPacer(): void {
    if (this.sync) {
      try {
        this.sync.stop();
        this.sync.off('frame');
      } catch {
        // Ignore teardown errors.
      }
      this.sync = undefined;
    }
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    this.carry = 0;
  }

  private stepPacer(): void {
    if (!this.mounted) {
      this.stopPacer();
      return;
    }
    const now = Date.now();
    if (isHarmonyLowPerfDevice() && this.active && this.lastCommitMs > 0 && (now - this.lastCommitMs) < 28) {
      return;
    }
    const dtSec = Math.max(0.004, Math.min(0.08, (now - this.lastMs) / 1000));
    this.lastMs = now;
    this.lastCommitMs = now;
    if (!this.active) {
      this.displayedLen = this.content.length;
      this.visibleText = this.content;
      this.stopPacer();
      this.onTextAdvance();
      return;
    }
    const targetLen = this.content.length;
    if (this.displayedLen >= targetLen) {
      this.displayedLen = targetLen;
      this.visibleText = this.content;
      this.stopPacer();
      return;
    }
    const backlog = targetLen - this.displayedLen;
    this.carry += thoughtPacingSpeed(backlog) * dtSec;
    const step = Math.floor(this.carry);
    if (step >= 1) {
      this.carry -= step;
      this.displayedLen = advanceThoughtSafeIndex(this.content, this.displayedLen, step);
      this.visibleText = this.displayedLen < targetLen
        ? this.content.slice(0, this.displayedLen)
        : this.content;
      this.onTextAdvance();
    }
  }

  private paragraphs(): string[] {
    const raw = this.active ? this.visibleText : this.content;
    if (raw === this.cachedInput) return this.cachedParagraphs;
    this.cachedInput = raw;
    const clean = raw.replace(/[\r\n]+$/, '');
    if (!clean) {
      this.stableLen = 0;
      this.stableTailSig = '';
      this.stableParas = [];
      this.cachedParagraphs = [];
      return this.cachedParagraphs;
    }
    const splitIdx = clean.lastIndexOf('\n\n');
    if (splitIdx < 0) {
      this.stableLen = 0;
      this.stableTailSig = '';
      this.stableParas = [];
      this.cachedParagraphs = [clean.replace(/\r\n/g, '\n').replace(/\r/g, '\n')];
      return this.cachedParagraphs;
    }
    const stableEnd = splitIdx + 2;
    const tail = clean.slice(stableEnd).replace(/\r\n/g, '\n').replace(/\r/g, '\n').replace(/^\n+|\n+$/g, '');
    const matchesPrev = this.stableLen > 0 &&
      stableEnd >= this.stableLen &&
      this.stableTailSig.length > 0 &&
      clean.slice(this.stableLen - this.stableTailSig.length, this.stableLen) === this.stableTailSig;
    if (matchesPrev && stableEnd > this.stableLen) {
      const delta = clean.slice(this.stableLen, stableEnd).replace(/\r\n/g, '\n').replace(/\r/g, '\n');
      const added = delta.split(THOUGHT_PARAGRAPH_SPLIT_REGEX)
        .map((item: string): string => item.replace(/^\n+|\n+$/g, ''))
        .filter((item: string): boolean => item.length > 0);
      if (added.length > 0) {
        this.stableParas = this.stableParas.concat(added);
      }
      this.stableLen = stableEnd;
      this.stableTailSig = clean.slice(Math.max(0, stableEnd - 32), stableEnd);
    } else if (!matchesPrev) {
      const prefix = clean.slice(0, stableEnd).replace(/\r\n/g, '\n').replace(/\r/g, '\n');
      this.stableParas = prefix.split(THOUGHT_PARAGRAPH_SPLIT_REGEX)
        .map((item: string): string => item.replace(/^\n+|\n+$/g, ''))
        .filter((item: string): boolean => item.length > 0);
      this.stableLen = stableEnd;
      this.stableTailSig = clean.slice(Math.max(0, stableEnd - 32), stableEnd);
    }
    this.cachedParagraphs = tail ? this.stableParas.concat([tail]) : this.stableParas;
    return this.cachedParagraphs;
  }

  build() {
    Column({ space: Math.round(12 * Math.max(0.85, this.fontScale)) }) {
      ForEach(this.paragraphs(), (para: string, idx: number) => {
        Text(para)
          .fontSize(14 * this.fontScale)
          .lineHeight(22 * this.fontScale)
          .fontColor($r('app.color.native_chat_secondary'))
          .width('100%')
      }, (_para: string, idx: number): string => 'tp:' + idx.toString())
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/**
 * DeepSeek-style 3-state thinking disclosure for standalone reasoning models (non-toolTimeline).
 */
@Component
export struct NativeStandaloneThinkingPanel {
  @Prop reasoning: string = '';
  @Prop @Watch('onStateChanged') thinking: boolean = false;
  @Prop @Watch('onStateChanged') hasResponse: boolean = false;
  @Prop stopped: boolean = false;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop theme: NativeTheme = 'system';
  @Prop alwaysExpandThinking: boolean = false;
  @Prop classicUi: boolean = false;

  @State private modeOverride: NativeThinkingDisplayMode | undefined = undefined;
  @State private previewScrollY: number = 0;
  @State private previewOverflow: boolean = false;
  private readonly previewScroller: Scroller = new Scroller();
  private scrollTimer: number = -1;

  aboutToDisappear(): void {
    if (this.scrollTimer >= 0) {
      clearTimeout(this.scrollTimer);
      this.scrollTimer = -1;
    }
  }

  private onStateChanged(): void {
    if (this.hasResponse && !this.alwaysExpandThinking && !this.classicUi && this.modeOverride !== 'expanded') {
      this.modeOverride = 'collapsed';
    }
  }

  private isProcessing(): boolean {
    return this.thinking && !this.hasResponse;
  }

  private effectiveMode(): NativeThinkingDisplayMode {
    if (this.modeOverride === 'expanded') return 'expanded';
    if (this.modeOverride === 'collapsed') return 'collapsed';
    if (this.alwaysExpandThinking || this.classicUi) return 'expanded';
    return this.isProcessing() ? 'preview' : 'collapsed';
  }

  private toggleMode(): void {
    const mode = this.effectiveMode();
    if (mode === 'collapsed' || mode === 'preview') {
      this.modeOverride = 'expanded';
    } else {
      this.modeOverride = this.isProcessing() && !this.alwaysExpandThinking && !this.classicUi ? 'preview' : 'collapsed';
    }
  }

  private chevronAngle(): number {
    const mode = this.effectiveMode();
    if (mode === 'preview') return 90;
    if (mode === 'expanded') return -90;
    return 0;
  }

  private queuePreviewScrollToBottom(): void {
    if (this.effectiveMode() !== 'preview' || this.scrollTimer >= 0) return;
    this.scrollTimer = setTimeout((): void => {
      this.scrollTimer = -1;
      try {
        this.previewScroller.scrollEdge(Edge.Bottom);
        const y = this.previewScroller.currentOffset()?.yOffset ?? 0;
        if (y > this.previewScrollY) {
          this.previewScrollY = y;
        }
        if (y > 2) this.previewOverflow = true;
      } catch {
        // Ignore while unmounted.
      }
    }, 32);
  }

  private text(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private heading(): string {
    if (this.isProcessing()) return this.text('正在思考', 'Thinking');
    if (this.stopped && !this.hasResponse) return this.text('已停止', 'Stopped');
    return this.text('已思考', 'Thought');
  }

  build() {
    Column({ space: 6 }) {
      Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Row({ space: 6 }) {
          if (this.classicUi) {
            Image($r('app.media.native_think'))
              .width(15).height(15).draggable(false).accessibilityLevel('no')
              .colorFilter(nativeIconTint(this.isProcessing() ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_secondary')))
          } else {
            NativeThinkingSparkles({
              animating: this.isProcessing(),
              iconSize: 20,
              muted: !this.isProcessing() && !this.hasResponse,
              dark: this.theme === 'dark',
            })
          }
          NativeActivityShimmerText({
            text: this.heading(),
            shimmering: this.isProcessing(),
            fontSize: 15 * this.fontScale,
          })
          Image($r('app.media.native_chevron_right'))
            .width(12).height(12)
            .colorFilter(nativeIconTint($r('app.color.native_chat_caption')))
            .rotate({ angle: this.chevronAngle() })
            .animation({ duration: 180, curve: Curve.EaseInOut })
        }
      }
      .height(34)
      .padding({ left: 2, right: 6 })
      .borderRadius(10)
      .backgroundColor(Color.Transparent)
      .onClick((): void => { this.toggleMode(); })

      if (this.effectiveMode() === 'preview' && this.reasoning) {
        Stack({ alignContent: Alignment.Top }) {
          Scroll(this.previewScroller) {
            Column() {
              NativeLiveThoughtParagraphs({
                content: this.reasoning,
                active: this.isProcessing(),
                fontScale: this.fontScale,
                onTextAdvance: (): void => { this.queuePreviewScrollToBottom(); },
              })
            }
            .width('100%')
            .padding({ left: 12, top: 4, bottom: 14 })
            .border({ width: { left: 2 }, color: $r('app.color.native_chat_stroke') })
            .alignItems(HorizontalAlign.Start)
            .onAreaChange((_old: Area, current: Area): void => {
              if (Number(current.height) > PREVIEW_MAX_HEIGHT - 6) {
                this.previewOverflow = true;
                this.queuePreviewScrollToBottom();
              }
            })
          }
          .width('100%')
          .constraintSize({ maxHeight: PREVIEW_MAX_HEIGHT })
          .scrollBar(BarState.Off)
          .enableScrollInteraction(false)
          .onDidScroll((): void => {
            const y = this.previewScroller.currentOffset()?.yOffset ?? 0;
            this.previewScrollY = Math.max(0, y);
            if (y > 2) this.previewOverflow = true;
          })

          // Soft top fade mask
          Column()
            .width('100%')
            .height(28)
            .opacity(Math.min(1, this.previewScrollY / 28))
            .linearGradient({
              direction: GradientDirection.Bottom,
              colors: [
                [$r('app.color.native_chat_bg'), 0.0],
                [$r('app.color.native_chat_bg_clear'), 1.0],
              ],
            })
            .hitTestBehavior(HitTestMode.None)

          // Soft bottom fade mask
          Column()
            .width('100%')
            .height(22)
            .position({ bottom: 0, left: 0, right: 0 })
            .opacity(this.previewOverflow ? 1 : 0)
            .linearGradient({
              direction: GradientDirection.Top,
              colors: [
                [$r('app.color.native_chat_bg'), 0.0],
                [$r('app.color.native_chat_bg_clear'), 1.0],
              ],
            })
            .hitTestBehavior(HitTestMode.None)
        }
        .width('100%')
        .constraintSize({ maxHeight: PREVIEW_MAX_HEIGHT })
        .clip(true)
        .onClick((): void => { this.modeOverride = 'expanded'; })
      } else if (this.effectiveMode() === 'expanded' && this.reasoning) {
        Column() {
          if (this.isProcessing()) {
            NativeLiveThoughtParagraphs({
              content: this.reasoning,
              active: true,
              fontScale: this.fontScale,
            })
          } else {
            NativeMarkdown({
              content: this.reasoning,
              fontScale: this.fontScale,
              locale: this.locale,
              theme: this.theme,
              muted: true,
              disableLinks: true,
              loading: false,
              classicUi: this.classicUi,
            })
          }
        }
        .width('100%')
        .padding({ left: 12 })
        .border({ width: { left: 2 }, color: $r('app.color.native_chat_stroke') })
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

@Component
struct NativeTimelineRow {
  @Prop last: boolean = false;
  @Prop textStep: boolean = false;
  @BuilderParam content: () => void = this.empty;
  @State private rowHeight: number = 0;

  @Builder
  private empty() {}

  private railHeight(): number {
    return Math.max(0, this.rowHeight - (this.last ? 32 : 24 - TIMELINE_STEP_SPACING));
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      this.content()
      if ((!this.last || this.textStep) && this.railHeight() > 0) {
        Rect().width(1).height(this.railHeight()).fill($r('app.color.native_chat_stroke'))
          .position({ x: 7.5, y: TIMELINE_RAIL_TOP })
          .hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
      }
    }
    .width('100%')
    .onAreaChange((_old: Area, current: Area) => { this.rowHeight = Number(current.height); })
  }
}

@Component
export struct NativeToolTimelinePanel {
  @Prop view: NativeToolTimelineView = { steps: [], answer: '', answerOffset: 0 };
  @Prop sources: NativeChatSource[] = [];
  @Prop citations: NativeChatCitation[] = [];
  @Prop @Watch('updateTicker') streaming: boolean = false;
  @Prop thinking: boolean | undefined = undefined;
  @Prop stopped: boolean = false;
  @Prop @Watch('onResponseChanged') hasResponse: boolean | undefined = undefined;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop theme: NativeTheme = 'system';
  @Prop alwaysExpandThinking: boolean = false;
  @Prop classicUi: boolean = false;
  @Prop rtl: boolean = false;
  @Prop textOffset: number = 0;
  @Prop messageId: string = '';
  @Prop activeSourceEntry: string = '';
  @Prop citationHoverEnabled: boolean = false;
  onSources: (entry: string, sources: NativeChatSource[]) => void =
    (_entry: string, _sources: NativeChatSource[]) => {};
  onOpenLink: (target: string) => void = (_target: string) => {};

  @State private modeOverride: NativeThinkingDisplayMode | undefined = undefined;
  @State private tick: number = 0;
  @State private previewScrollY: number = 0;
  @State private previewOverflow: boolean = false;
  private ticker: number = -1;
  private autoCollapsedForResponse: boolean = false;
  private readonly previewScroller: Scroller = new Scroller();
  private previewScrollTimer: number = -1;

  aboutToAppear(): void {
    if (!this.streaming && !this.alwaysExpandThinking && !this.classicUi && (this.hasResponse === true || !!this.view.answer)) {
      this.modeOverride = 'collapsed';
      this.autoCollapsedForResponse = true;
    }
    this.updateTicker();
  }

  private onResponseChanged(): void {
    if (this.hasResponse === true && !this.autoCollapsedForResponse) {
      this.autoCollapsedForResponse = true;
      // Preserve explicit user expansion, classic UI, or global alwaysExpandThinking; collapse automatic preview once final answer begins.
      if (!this.alwaysExpandThinking && !this.classicUi && this.modeOverride !== 'expanded') {
        this.modeOverride = 'collapsed';
      }
    }
  }

  aboutToDisappear(): void {
    this.stopTicker();
    if (this.previewScrollTimer >= 0) {
      clearTimeout(this.previewScrollTimer);
      this.previewScrollTimer = -1;
    }
  }

  private stopTicker(): void {
    if (this.ticker !== -1) {
      clearInterval(this.ticker);
      this.ticker = -1;
    }
  }

  private updateTicker(): void {
    if (this.streaming && this.ticker === -1) {
      this.ticker = setInterval((): void => { this.tick++; }, 2_000);
    } else if (!this.streaming) {
      this.stopTicker();
      this.tick = 0;
    }
  }

  private isProcessing(): boolean {
    return this.streaming && !(this.hasResponse ?? !!this.view.answer);
  }

  private effectiveMode(): NativeThinkingDisplayMode {
    if (!this.hasThinking()) return 'expanded';
    if (this.modeOverride === 'expanded') return 'expanded';
    if (this.modeOverride === 'collapsed') return 'collapsed';
    if (this.alwaysExpandThinking || this.classicUi) return 'expanded';
    return this.isProcessing() ? 'preview' : 'collapsed';
  }

  private toggleMode(): void {
    const mode = this.effectiveMode();
    if (mode === 'collapsed' || mode === 'preview') {
      this.modeOverride = 'expanded';
    } else {
      this.modeOverride = this.isProcessing() && !this.alwaysExpandThinking && !this.classicUi ? 'preview' : 'collapsed';
    }
  }

  private chevronAngle(): number {
    const mode = this.effectiveMode();
    if (mode === 'preview') return 90;
    if (mode === 'expanded') return -90;
    return this.rtl ? 180 : 0;
  }

  private queuePreviewScrollToBottom(): void {
    if (this.effectiveMode() !== 'preview' || this.previewScrollTimer >= 0) return;
    this.previewScrollTimer = setTimeout((): void => {
      this.previewScrollTimer = -1;
      try {
        this.previewScroller.scrollEdge(Edge.Bottom);
        const y = this.previewScroller.currentOffset()?.yOffset ?? 0;
        if (y > this.previewScrollY) this.previewScrollY = y;
        if (y > 2) this.previewOverflow = true;
      } catch {
        // Ignore while unmounted.
      }
    }, 32);
  }

  private text(chinese: string, english: string): string {
    return this.locale === 'zh-CN' ? chinese : english;
  }

  private hasThinking(): boolean {
    return this.thinking ?? this.view.steps.some((step: NativeToolTimelineStep): boolean => step.type === 'thinking');
  }

  private heading(): string {
    if (this.hasResponse ?? !!this.view.answer) {
      const count = this.view.thinkingSeconds;
      return count === undefined ? this.text('深度思考', 'Deep thinking') :
        this.text('已思考（用时 ' + count.toString() + ' 秒）',
          'Thought for ' + count.toString() + (count === 1 ? ' second' : ' seconds'));
    }
    if (!this.streaming) {
      return this.text('已停止', 'Stopped');
    }
    const last = this.view.steps[this.view.steps.length - 1];
    if (last?.type === 'search' && last.status === 'wip') {
      return nativeImageSearchKind(last.kind) ? this.text('图像搜索中...', 'Searching by image...') :
        this.text('正在搜索', 'Searching the web');
    }
    if ((last?.type === 'open' && last.pages?.some((page: NativeTimelinePage): boolean => page.status === 'wip')) ||
      (last?.type === 'find' && last.patterns?.some((item: NativeTimelinePattern): boolean => item.status === 'wip'))) {
      return this.text('正在浏览网页', 'Browsing the web');
    }
    if (last?.type === 'read_link') {
      return this.text('正在阅读', 'Reading');
    }
    return this.text('正在思考', 'Thinking');
  }

  private searchLabel(step: NativeToolTimelineStep, count: number): string {
    const queries = step.queries ?? [];
    if (step.status === 'wip') {
      if (queries.length > 0) {
        return this.text('搜索 ', 'Searching for ') + queries[this.tick % queries.length];
      }
      return nativeImageSearchKind(step.kind) ? this.text('图像搜索中...', 'Searching by image...') :
        this.text('搜索中...', 'Searching...');
    }
    if (step.status === 'failed') {
      return !this.streaming && this.stopped ? this.text('搜索已停止', 'Search stopped') :
        this.text('联网搜索暂不可用', 'Search currently unavailable');
    }
    if (count === 0) {
      return nativeDeepSearchKind(step.kind) ? this.text('未搜索到合适内容', 'No suitable results found') :
        this.text('未搜索到相关内容', 'No relevant results found');
    }
    const pages = count.toString() + (count === 1 ? ' web page' : ' web pages');
    return nativeDeepSearchKind(step.kind) ? this.text('搜索到 ' + count.toString() + ' 个网页', 'Found ' + pages) :
      this.text('已阅读 ' + count.toString() + ' 个网页', 'Read ' + pages);
  }

  private searchSources(addresses: string[]): NativeChatSource[] {
    const matches: NativeChatSource[] = [];
    for (const address of addresses) {
      const source = this.sources.find((item: NativeChatSource): boolean => item.url === address);
      if (source && !matches.some((item: NativeChatSource): boolean => item.index === source.index)) {
        matches.push(source);
      }
    }
    return matches;
  }

  private sourceEntry(step: NativeToolTimelineStep): string {
    return this.messageId + ':' + step.type + ':' + step.key;
  }

  private showSources(step: NativeToolTimelineStep, addresses: string[]): void {
    const matches = this.searchSources(addresses);
    if (matches.length > 0) {
      this.onSources(this.sourceEntry(step), matches);
    }
  }

  private openLink(value: string): void {
    const target = safeNativeSourceUrl(value);
    if (target) this.onOpenLink(target);
  }

  private openCitation(index: number): void {
    const source = this.sources.find((item: NativeChatSource): boolean => item.index === index);
    if (source) {
      this.openLink(source.url);
    }
  }

  private sourceText(step: NativeToolTimelineStep): string {
    const body = step.text ?? '';
    const first = (step.startOffset ?? 0) + this.textOffset;
    const sorted = this.citations.slice().sort((a: NativeChatCitation, b: NativeChatCitation): number =>
      a.offset - b.offset);
    let cursor = 0;
    let output = '';
    for (const citation of sorted) {
      const target = citation.offset - first;
      if (target < 0 || target > body.length) {
        continue;
      }
      output += body.slice(cursor, target) + '[citation:' + citation.sourceIndex.toString() + ']';
      cursor = target;
    }
    return output + body.slice(cursor);
  }

  private allPagesFailed(step: NativeToolTimelineStep): boolean {
    return step.pages?.every((page: NativeTimelinePage): boolean => page.status === 'failed') ?? true;
  }

  private allPatternsFailed(step: NativeToolTimelineStep): boolean {
    return step.patterns?.every((item: NativeTimelinePattern): boolean => item.status === 'failed') ?? true;
  }

  private openSummary(count: number): string {
    return this.text('浏览 ' + count.toString() + ' 个页面',
      'Read ' + count.toString() + (count === 1 ? ' page' : ' pages'));
  }

  private stepKey(step: NativeToolTimelineStep): string {
    return step.type === 'text' || step.type === 'thinking' ? step.type + ':' + step.key : JSON.stringify(step);
  }

  private currentTextStep(initial: NativeToolTimelineStep, index: number): NativeToolTimelineStep {
    const steps = this.view.steps;
    const current = steps[index];
    if (current?.type === initial.type && current.key === initial.key) return current;
    // An earlier tool row can disappear while the same Markdown row remains mounted.
    return steps.find((step: NativeToolTimelineStep): boolean => step.type === initial.type && step.key === initial.key) ?? initial;
  }

  @Builder
  private marker(step: NativeToolTimelineStep, index: number) {
    if (step.type === 'text' || step.type === 'thinking') {
      Circle().width(5).height(5).fill(this.currentTextStep(step, index).active ? $r('app.color.native_chat_blue') :
        $r('app.color.native_chat_caption')).margin({ top: 10 })
    } else {
      Image($r('app.media.native_web_search')).width(15).height(15).margin({ top: 4 })
        .colorFilter(nativeIconTint($r('app.color.native_chat_secondary')))
    }
  }

  @Builder
  private searchRowContent(step: NativeToolTimelineStep, matches: NativeChatSource[]) {
    Row({ space: 6 }) {
      Row() {
        Image(step.status === 'failed' ? $r('app.media.native_search_warning') : $r('app.media.native_search'))
          .width(14).height(14).draggable(false).accessibilityLevel('no')
          .colorFilter(nativeIconTint($r('app.color.native_chat_secondary')))
      }
      .width(16).flexShrink(0).justifyContent(FlexAlign.Center)
      Text(this.searchLabel(step, matches.length)).fontSize(13 * this.fontScale)
        .fontColor($r('app.color.native_chat_secondary')).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.Start).flexShrink(1)
      if (step.status !== 'wip' && step.status !== 'failed' && matches.length > 0) {
        NativeSourceThumbnails({
          sources: matches,
          borderTint: this.activeSourceEntry === this.sourceEntry(step) ?
            $r('app.color.native_chat_field') : $r('app.color.native_chat_bg'),
        })
      }
    }
    .height(TIMELINE_SEARCH_ROW_HEIGHT)
  }

  @Builder
  private searchRow(step: NativeToolTimelineStep, matches: NativeChatSource[]) {
    if (step.status !== 'wip' && matches.length > 0) {
      Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        this.searchRowContent(step, matches)
      }
      .padding(0).height(TIMELINE_SEARCH_ROW_HEIGHT).constraintSize({ maxWidth: '100%' })
      .backgroundColor(this.activeSourceEntry === this.sourceEntry(step) ? $r('app.color.native_chat_field') :
        Color.Transparent)
      .accessibilityText(this.searchLabel(step, matches.length))
      .accessibilitySelected(this.activeSourceEntry === this.sourceEntry(step))
      .onClick((): void => { this.onSources(this.sourceEntry(step), matches); })
    } else {
      this.searchRowContent(step, matches)
    }
  }

  @Builder
  private pageLink(page: NativeTimelinePage) {
    Text((page.title || this.text('网页', 'Web page')) + (page.status === 'failed' || !page.url ? '' : ' ↗'))
      .fontSize(13 * this.fontScale).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      .fontColor(page.status === 'failed' ? $r('app.color.native_chat_caption') : $r('app.color.native_chat_secondary'))
      .decoration({
        type: page.status === 'failed' || !page.url ? TextDecorationType.None : TextDecorationType.Underline,
      })
      .constraintSize({ maxWidth: '100%' }).textAlign(TextAlign.Start)
      .accessibilityText(page.status === 'failed' ? (page.title + ' ' + this.text('浏览失败', 'Read failed')) : page.title)
      .onClick((): void => {
        if (page.status !== 'failed' && page.url) {
          this.openLink(page.url);
        }
      })
  }

  @Builder
  private pageRow(step: NativeToolTimelineStep) {
    if (step.type === 'open' && this.allPagesFailed(step)) {
      Text(this.text('浏览页面失败', 'Read failed')).fontSize(13 * this.fontScale)
        .fontColor($r('app.color.native_chat_secondary')).padding({ top: 3 })
    } else {
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        Text(step.type === 'read_link' ? this.text('正在阅读', 'Reading') : this.openSummary(step.pages?.length ?? 0))
          .fontSize(13 * this.fontScale).fontColor($r('app.color.native_chat_secondary')).padding(3)
        ForEach((step.pages ?? []).slice(0, step.type === 'read_link' ? 256 : 5), (page: NativeTimelinePage) => {
          Row() { this.pageLink(page) }.padding(3)
        }, (page: NativeTimelinePage): string => JSON.stringify(page))
        if (step.type === 'open' && (step.pages?.length ?? 0) > 5) {
          Text(this.text('查看全部', 'View All')).fontSize(12 * this.fontScale)
            .fontColor($r('app.color.native_chat_secondary'))
            .backgroundColor(this.activeSourceEntry === this.sourceEntry(step) ? $r('app.color.native_chat_selected') :
              $r('app.color.native_chat_field'))
            .padding(4).borderRadius(6)
            .onClick((): void => {
              this.showSources(step, (step.pages ?? []).map((page: NativeTimelinePage): string => page.url));
            })
        }
      }
      .width('100%')
    }
  }

  @Builder
  private findRow(step: NativeToolTimelineStep) {
    if (this.allPatternsFailed(step)) {
      Text(this.text('查找失败', 'Find failed')).fontSize(13 * this.fontScale)
        .fontColor($r('app.color.native_chat_secondary')).padding({ top: 3 })
    } else {
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        Text(this.text('查找关键词', 'Find keyword')).fontSize(13 * this.fontScale)
          .fontColor($r('app.color.native_chat_secondary')).padding(3)
        ForEach(step.patterns ?? [], (item: NativeTimelinePattern) => {
          Text((item.status === 'done' ? '✓ ' : item.status === 'failed' ? '× ' : '') + item.pattern)
            .fontSize(12 * this.fontScale).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor(item.status === 'failed' ? $r('app.color.native_chat_caption') : $r('app.color.native_chat_secondary'))
            .padding(4).margin(2).borderRadius(6).backgroundColor($r('app.color.native_chat_field'))
            .constraintSize({ maxWidth: '100%' })
            .accessibilityText(item.status === 'failed' ?
              (item.pattern + ' ' + this.text('未查找到相关内容', 'No related content found')) : item.pattern)
        }, (item: NativeTimelinePattern): string => item.id + item.status + item.pattern)
      }
      .width('100%')
    }
  }

  @Builder
  private detailRow(step: NativeToolTimelineStep, index: number, useMonotonicLiveText: boolean) {
    Row({ space: 7 }) {
      Column() { this.marker(step, index) }.width(16).alignItems(HorizontalAlign.Center)
      Column() {
        if (step.type === 'open' || step.type === 'read_link') {
          this.pageRow(step)
        } else if (step.type === 'find') {
          this.findRow(step)
        } else if (step.type === 'text') {
          if (useMonotonicLiveText || (this.isProcessing() && index === this.view.steps.length - 1)) {
            NativeLiveThoughtParagraphs({
              content: this.currentTextStep(step, index).text ?? '',
              active: this.isProcessing() && index === this.view.steps.length - 1,
              fontScale: this.fontScale,
              onTextAdvance: (): void => { this.queuePreviewScrollToBottom(); },
            })
          } else {
            NativeMarkdown({
              content: this.sourceText(this.currentTextStep(step, index)), fontScale: this.fontScale * 0.85,
              locale: this.locale, theme: this.theme, citationSources: this.sources, citationHoverEnabled: this.citationHoverEnabled,
              hasCitations: true, loading: this.streaming && step.key === this.view.steps[this.view.steps.length - 1]?.key,
              classicUi: this.classicUi,
              onCitation: (citationIndex: number): void => { this.openCitation(citationIndex); },
              onOpenLink: (target: string): void => { this.openLink(target); },
            })
          }
        } else if (step.type === 'thinking' && this.currentTextStep(step, index).text) {
          if (useMonotonicLiveText || (this.isProcessing() && this.currentTextStep(step, index).active === true)) {
            NativeLiveThoughtParagraphs({
              content: this.currentTextStep(step, index).text ?? '',
              active: this.isProcessing() && this.currentTextStep(step, index).active === true,
              fontScale: this.fontScale,
              onTextAdvance: (): void => { this.queuePreviewScrollToBottom(); },
            })
          } else {
            NativeMarkdown({
              content: this.currentTextStep(step, index).text ?? '', fontScale: this.fontScale, locale: this.locale,
              theme: this.theme, muted: true, disableLinks: true, loading: false, classicUi: this.classicUi,
            })
          }
        }
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)
    }
    .width('100%').alignItems(VerticalAlign.Top)
  }

  @Builder
  private stepsList(useMonotonicLiveText: boolean) {
    Column({ space: TIMELINE_STEP_SPACING }) {
      ForEach(this.view.steps, (step: NativeToolTimelineStep, index: number) => {
        NativeTimelineRow({
          last: index === this.view.steps.length - 1,
          textStep: step.type === 'text' || step.type === 'thinking',
          content: () => {
            if (step.type === 'search') {
              this.searchRow(step, this.searchSources(step.resultUrls ?? []))
            } else {
              this.detailRow(step, index, useMonotonicLiveText)
            }
          },
        })
      }, (step: NativeToolTimelineStep, _index: number): string => this.stepKey(step))
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    if (this.view.steps.length > 0 || (this.hasThinking() && this.streaming)) {
      Column({ space: TIMELINE_STEP_SPACING }) {
        if (this.hasThinking()) {
          Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
            Row({ space: 6 }) {
              if (this.classicUi) {
                Image($r('app.media.native_think'))
                  .width(15).height(15).draggable(false).accessibilityLevel('no')
                  .colorFilter(nativeIconTint(this.isProcessing() ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_secondary')))
              } else {
                NativeThinkingSparkles({
                  animating: this.isProcessing(),
                  iconSize: 20,
                  muted: !this.isProcessing() && !(this.hasResponse ?? !!this.view.answer),
                  dark: this.theme === 'dark',
                })
              }
              NativeActivityShimmerText({
                text: this.heading(),
                shimmering: this.isProcessing(),
                fontSize: 15 * this.fontScale,
              })
              Image($r('app.media.native_chevron_right'))
                .width(12).height(12)
                .colorFilter(nativeIconTint($r('app.color.native_chat_caption')))
                .rotate({ angle: this.chevronAngle() })
                .animation({ duration: 180, curve: Curve.EaseInOut })
            }
          }
          .padding({ left: 2, right: 6 }).height(34).borderRadius(10)
          .onClick((): void => { this.toggleMode(); })
        }

        if (this.view.steps.length > 0 && this.effectiveMode() === 'preview') {
          Stack({ alignContent: Alignment.Top }) {
            Scroll(this.previewScroller) {
              Column() {
                this.stepsList(true)
              }
              .width('100%')
              .padding({ top: 4, bottom: 14 })
              .alignItems(HorizontalAlign.Start)
              .onAreaChange((_old: Area, current: Area): void => {
                if (Number(current.height) > PREVIEW_MAX_HEIGHT - 6) {
                  this.previewOverflow = true;
                  this.queuePreviewScrollToBottom();
                }
              })
            }
            .width('100%')
            .constraintSize({ maxHeight: PREVIEW_MAX_HEIGHT })
            .scrollBar(BarState.Off)
            .enableScrollInteraction(false)
            .onDidScroll((): void => {
              const y = this.previewScroller.currentOffset()?.yOffset ?? 0;
              this.previewScrollY = Math.max(0, y);
              if (y > 2) this.previewOverflow = true;
            })

            // Soft top fade mask
            Column()
              .width('100%')
              .height(28)
              .opacity(Math.min(1, this.previewScrollY / 28))
              .linearGradient({
                direction: GradientDirection.Bottom,
                colors: [
                  [$r('app.color.native_chat_bg'), 0.0],
                  [$r('app.color.native_chat_bg_clear'), 1.0],
                ],
              })
              .hitTestBehavior(HitTestMode.None)

            // Soft bottom fade mask
            Column()
              .width('100%')
              .height(22)
              .position({ bottom: 0, left: 0, right: 0 })
              .opacity(this.previewOverflow ? 1 : 0)
              .linearGradient({
                direction: GradientDirection.Top,
                colors: [
                  [$r('app.color.native_chat_bg'), 0.0],
                  [$r('app.color.native_chat_bg_clear'), 1.0],
                ],
              })
              .hitTestBehavior(HitTestMode.None)
          }
          .width('100%')
          .constraintSize({ maxHeight: PREVIEW_MAX_HEIGHT })
          .clip(true)
          .onClick((): void => { this.modeOverride = 'expanded'; })
        } else if (this.view.steps.length > 0 && this.effectiveMode() === 'expanded') {
          this.stepsList(false)
        }
      }
      .width('100%').direction(this.rtl ? Direction.Rtl : Direction.Auto).alignItems(HorizontalAlign.Start)
    }
  }
}
