/**
 * 模块职责：HarmonyOS 原生高性能流式 Markdown 富文本渲染组件，支持 120Hz DisplaySync 动态字符步进（Liquid Pacer）、增量稳定前缀分块（O(tail) 解析）、尾段渐显波（Stream Fade）、KaTeX 离屏公式图片与原生降级公式混合排版、Mermaid 图表预览切换、自适应列宽表格及桌面/平板悬停角标卡片预览。
 * 调用链与依赖：
 * - 上游由 `NativeMessageList.ets`（渲染助手正文、深度思考推理文本等）及各类富文本预览卡片挂载；
 * - 下游依赖 `NativeMarkdownStructure.ets`、`NativeMarkdownMath.ets`、`NativeMathEquation.ets`、`NativeMathRenderQueue.ets`、`NativeMathPictureFiles.ets`、`NativeHighlightedCode.ets`、`NativeMermaidPreview.ets`、`NativeMessageCopyButton.ets`、`NativeMessageSelection.ets`、`NativeChatSources.ets` 与 `NativeDevicePerf.ets`。
 * 核心约束：
 * 1. 流式帧率与增量解析：通过 `DisplaySync`（低配机自动降频节流至 21-33Hz）按积压字数平滑推进 `visibleContent`（严格规避 UTF-16 高代理项截断），仅重解析 `stablePrefixLen` 之后的尾部活跃段落，避免万字长文每帧全量重解析。
 * 2. 公式沙箱生命周期：无 `$` / `\(` / `\[` 定界符的普通文本零开销跳过公式扫描；单组件每次仅保持 1 个在途公式图片请求防止挤占全局渲染器，卸载时立即调用 `NativeMathPictureFiles.dispose()` 清理沙箱临时 PNG。
 * 3. 组件稳定性：对包含 Mermaid 图表的块使用稳定的 `diagram-<kind>:<index>` 渲染键，避免流式增长期间反复销毁重建内嵌 WebView。
 */
import { LengthMetrics } from '@kit.ArkUI';
import { displaySync } from '@kit.ArkGraphics2D';
import { deviceInfo } from '@kit.BasicServicesKit';
import { text } from '@kit.ArkGraphics2D';
import { NativeChatSource, safeNativeSourceUrl } from './NativeChatSources';
import { isHarmonyLowPerfDevice } from './NativeDevicePerf';
import { NativeHighlightedCode } from './NativeHighlightedCode';
import { NativeLocale } from './NativeLocation';
import { NativeMathEquation } from './NativeMathEquation';
import { NativeMathPictureFiles, NativeStoredMathPicture } from './NativeMathPictureFiles';
import { NativeMessageCopyButton } from './NativeMessageCopyButton';
import { NativeMessageSelection, nativePinSelectionMenu } from './NativeMessageSelection';
import {
  NativeMathPictureRequest, nativeMathPictureKey, requestNativeMathPicture,
} from './NativeMathRenderQueue';
import { NativeMermaidPreview } from './NativeMermaidPreview';
import { NativeSourceLogo } from './NativeSourceLogo';
import { NativeMathSpan, parseNativeMath } from './NativeMarkdownMath';
import {
  findStreamingMarkdownSplitOffset, nativeMarkdownBlocks, NativeMarkdownBlock, NativeMarkdownPart,
} from './NativeMarkdownStructure';
import { NativeTheme } from './NativeSettings';

const MATH_PICTURE_PAINT_BATCH = 6;
const STREAM_FADE_DURATION_MS = 210;

interface StreamFadeWave {
  start: number;
  end: number;
  bornMs: number;
}

interface StreamFadeSegment {
  text: string;
  alpha: number;
}

function advanceSafeCharIndex(source: string, current: number, step: number): number {
  const rawNext = Math.min(source.length, current + step);
  if (rawNext > 0 && rawNext < source.length) {
    const code = source.charCodeAt(rawNext - 1);
    if (code >= 0xD800 && code <= 0xDBFF) {
      return Math.min(source.length, rawNext + 1);
    }
  }
  return rawNext;
}

function pacingSpeedForBacklog(backlog: number): number {
  if (backlog <= 4) return 36;
  if (backlog <= 16) return 52 + (backlog - 4) * 4.5;
  if (backlog <= 60) return 106 + (backlog - 16) * 5.0;
  if (backlog <= 200) return 326 + (backlog - 60) * 6.5;
  return backlog * 6.5;
}

interface NativeCitationAnchor {
  paragraph: string;
  source: NativeChatSource;
  x: number;
  y: number;
  width: number;
  height: number;
}

/**
 * 原生流式 Markdown 富文本核心渲染组件。
 */
@Component
export struct NativeMarkdown {
  @Prop @Watch('onContentChanged') content: string = '';
  @Prop @Watch('scheduleMathPictures') fontScale: number = 1;
  @Prop viewportWidth: number = 0;
  @Prop @Watch('scheduleMathPictures') muted: boolean = false;
  @Prop @Watch('onRenderOptionsChanged') disableLinks: boolean = false;
  @Prop @Watch('onRenderOptionsChanged') hasCitations: boolean = false;
  @Prop @Watch('onRenderOptionsChanged') citationSources: NativeChatSource[] = [];
  @Prop @Watch('dismissCitationPreview') citationHoverEnabled: boolean = false;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop @Watch('scheduleMathPictures') theme: NativeTheme = 'system';
  @Prop @Watch('onContentChanged') loading: boolean = false;
  onCitation: (number: number) => void = () => {};
  onOpenLink: (target: string) => void = (_target: string) => {};
  onStreamTick: () => void = () => {};
  onPinMemory?: () => void;
  @Prop editableReply: boolean = false;
  onEditReply?: () => void;
  @State private mermaidCodeBlocks: string[] = [];
  @State private mathPictures: Map<string, NativeStoredMathPicture> = new Map<string, NativeStoredMathPicture>();
  @State private contentWidth: number = 0;
  @State private citationAnchor: NativeCitationAnchor | undefined = undefined;
  @State private citationPreviewVisible: boolean = false;
  @State private stableBlockList: NativeMarkdownBlock[] = [];
  @State private tailBlockList: NativeMarkdownBlock[] = [];
  @State private fadeTickMs: number = 0;
  private visibleContent: string = '';
  private cachedSourceIndices: string | undefined = undefined;
  private cachedLinkMode: boolean = false;
  private cachedLoading: boolean = false;
  private cachedContent: string = '';
  private cachedBlocks: NativeMarkdownBlock[] = [];
  private stablePrefixLen: number = 0;
  private stablePrefixTailSig: string = '';
  private stableBlocks: NativeMarkdownBlock[] = [];
  private displayedLen: number = 0;
  private pacerCarry: number = 0;
  private pacerLastMs: number = 0;
  private pacerSync?: displaySync.DisplaySync;
  private pacerTimer: number = -1;
  private lastStreamTickNotifyMs: number = 0;
  private lastPacerCommitMs: number = 0;
  private tailWaves: StreamFadeWave[] = [];
  private lastTailTextLen: number = 0;
  private tailBlockPath: string = '';
  private mathMounted: boolean = false;
  private mathPictureFiles?: NativeMathPictureFiles;
  private mathTimer: number = -1;
  private mathDraining: boolean = false;
  private mathRequests: Map<string, NativeMathPictureRequest> = new Map<string, NativeMathPictureRequest>();
  private mathMisses: Set<string> = new Set<string>();
  private displayMathKeys: Map<string, string> = new Map<string, string>();
  private displayMathFallbacks: Map<string, string> = new Map<string, string>();
  private displayMathStyle: string = '';
  private mathColor: string = '#0F1115';
  private mathDensity: number = 1;
  private mathFontRatio: number = 1;
  private citationControllers: Map<string, TextController> = new Map<string, TextController>();
  private citationTimer: number = -1;

  aboutToAppear(): void {
    // Chat List mounts only the displayed rows and its small render cache.
    this.mathMounted = true;
    this.prepareMathPresentation();
    if (this.loading) {
      this.displayedLen = this.content.length > 64 ? this.content.length : 0;
      this.visibleContent = this.displayedLen > 0 ? this.content.slice(0, this.displayedLen) : '';
      if (this.displayedLen < this.content.length) {
        this.startPacer();
      }
    } else {
      this.displayedLen = this.content.length;
      this.visibleContent = this.content;
    }
    this.refreshParsedBlocks();
    this.scheduleMathPictures();
  }

  aboutToDisappear(): void {
    this.mathMounted = false;
    clearTimeout(this.mathTimer);
    this.mathTimer = -1;
    this.clearMathPictures();
    this.stopPacer();
    this.tailWaves = [];
    this.dismissCitationPreview();
    this.citationControllers.clear();
  }

  private bodySize(): number {
    return this.muted ? 14 : 16;
  }

  private bodyColor(): Resource {
    return this.muted ? $r('app.color.native_chat_secondary') : $r('app.color.native_chat_primary');
  }

  private headingSize(level: number): number {
    if (this.muted) return this.bodySize();
    return level === 1 ? 24 : level === 2 ? 22 : level === 3 ? 20 : 16;
  }

  private headingLineHeight(level: number): number {
    if (this.muted) return 24;
    return level === 1 ? 34 : level === 2 ? 32 : level === 3 ? 30 : 28;
  }

  private prepareMathPresentation(): void {
    const context = this.getUIContext();
    const density = context.vp2px(1);
    this.mathDensity = Math.round(Math.min(3.5, Math.max(1, density)) * 100) / 100;
    this.mathFontRatio = context.fp2px(16) / context.vp2px(16);
    if (this.theme === 'dark' || this.theme === 'light') {
      this.mathColor = this.muted ? (this.theme === 'dark' ? '#CFD3D6' : '#61666B') :
        (this.theme === 'dark' ? '#F9FAFB' : '#0F1115');
      return;
    }
    const fallback = this.muted ? 0x61666B : 0x0F1115;
    try {
      const color = context.getHostContext()?.resourceManager.getColorSync(this.bodyColor().id);
      this.mathColor = '#' + ((color ?? fallback) & 0xFFFFFF).toString(16).padStart(6, '0');
    } catch {
      this.mathColor = '#' + fallback.toString(16).padStart(6, '0');
    }
  }

  private mathRequest(source: string, size: number, display: boolean, bold: boolean = false): NativeMathPictureRequest {
    return {
      source, fontSize: Math.round(size * this.fontScale * this.mathFontRatio * 100) / 100,
      display, color: this.mathColor, density: this.mathDensity, bold,
    };
  }

  private collectInlinePictures(entries: Map<string, NativeMathPictureRequest>, parts: NativeMarkdownPart[], size: number): void {
    for (const part of parts) {
      if (part.formula) {
        const request = this.mathRequest(part.formula, size, false, part.strong);
        entries.set(nativeMathPictureKey(request), request);
      }
    }
  }

  private collectMathRequests(entries: Map<string, NativeMathPictureRequest>, displayKeys: Map<string, string>,
    blocks: NativeMarkdownBlock[], parent: string): void {
    for (let position = 0; position < blocks.length; position++) {
      const block = blocks[position];
      const path = parent + ':' + position.toString();
      if (block.kind === 'math') {
        const request = this.mathRequest(block.text ?? '', this.bodySize(), true);
        const key = nativeMathPictureKey(request);
        entries.set(key, request);
        displayKeys.set(path, key);
      } else if (block.rows) {
        for (let index = 0; index < block.rows.length; index++) {
          for (const cell of block.rows[index]) {
            this.collectInlinePictures(entries, cell, this.tableFontSize());
          }
        }
      } else if (block.parts) {
        const size = block.kind === 'heading' ? this.headingSize(block.level ?? 1) : this.bodySize();
        this.collectInlinePictures(entries, block.parts, size);
      }
      if (block.children) this.collectMathRequests(entries, displayKeys, block.children, path);
    }
  }

  private maybeHasMath(value: string): boolean {
    return value.includes('$') || value.includes('\\(') || value.includes('\\[');
  }

  private scheduleMathPictures(): void {
    if (!this.mathMounted) return;
    const text = this.loading ? this.visibleContent : this.content;
    // 无数学定界符的普通消息直接跳过定时器与 AST 遍历，避免 90%+ 消息的无效公式扫描。
    if (!this.maybeHasMath(text)) {
      if (this.mathTimer >= 0) {
        clearTimeout(this.mathTimer);
        this.mathTimer = -1;
      }
      if (this.mathPictures.size > 0 || this.mathRequests.size > 0 || this.mathPictureFiles) {
        this.clearMathPictures();
      }
      return;
    }
    if (this.mathTimer >= 0) return;
    this.mathTimer = setTimeout(() => {
      this.mathTimer = -1;
      this.updateMathRequests();
    }, 40);
  }

  private clearMathPictures(): void {
    if (this.mathPictures.size) this.mathPictures.clear();
    this.mathRequests.clear();
    this.mathMisses.clear();
    this.displayMathKeys.clear();
    this.displayMathFallbacks.clear();
    const files = this.mathPictureFiles;
    this.mathPictureFiles = undefined;
    if (files) void files.dispose();
  }

  private updateMathRequests(): void {
    this.prepareMathPresentation();
    const requests = new Map<string, NativeMathPictureRequest>();
    const displayKeys = new Map<string, string>();
    this.collectMathRequests(requests, displayKeys, this.blocks(), 'markdown');
    if (!requests.size) {
      this.clearMathPictures();
      return;
    }
    const context = this.getUIContext().getHostContext();
    const directory = context?.tempDir || context?.cacheDir;
    if (!directory) return;
    const files = this.mathPictureFiles ?? new NativeMathPictureFiles(directory);
    this.mathPictureFiles = files;
    // An open display block can be valid, temporarily invalid, and valid again as
    // tokens arrive. Preserve its last successful picture at the same AST position.
    const style = nativeMathPictureKey(this.mathRequest('', this.bodySize(), true));
    const fallbacks = new Map<string, string>();
    if (style === this.displayMathStyle) {
      displayKeys.forEach((key: string, path: string): void => {
        const old = this.displayMathKeys.get(path);
        const previous = old && this.mathPictures.has(old) ? old : this.displayMathFallbacks.get(path);
        if (previous && previous !== key && !this.mathPictures.has(key)) fallbacks.set(path, previous);
      });
    }
    this.displayMathStyle = style;
    this.displayMathKeys = displayKeys;
    this.displayMathFallbacks = fallbacks;
    if (requests.size !== this.mathRequests.size ||
      Array.from(requests.keys()).some((key: string): boolean => !this.mathRequests.has(key))) {
      this.mathRequests = requests;
      this.mathMisses.forEach((key: string): void => {
        if (!requests.has(key)) this.mathMisses.delete(key);
      });
    }
    this.retainMathPictures(this.mathPictures, files);
    this.startMathWork();
  }

  private retainMathPictures(pictures: Map<string, NativeStoredMathPicture>, files: NativeMathPictureFiles): void {
    const fallbackKeys = new Set<string>();
    this.displayMathFallbacks.forEach((previous: string, path: string): void => {
      const key = this.displayMathKeys.get(path);
      if (key && !pictures.has(key)) fallbackKeys.add(previous);
      else this.displayMathFallbacks.delete(path);
    });
    const retained = new Map<string, NativeStoredMathPicture>();
    pictures.forEach((picture: NativeStoredMathPicture, key: string): void => {
      if (this.mathRequests.has(key) || fallbackKeys.has(key)) {
        retained.set(key, picture);
      } else {
        void files.release(picture.source);
      }
    });
    if (pictures !== this.mathPictures || retained.size !== pictures.size) this.mathPictures = retained;
  }

  private startMathWork(): void {
    const files = this.mathPictureFiles;
    if (!files || this.mathDraining) return;
    this.mathDraining = true;
    void this.drainMathPictures(files).catch(() => {}).finally(() => {
      this.mathDraining = false;
      if (this.mathPictureFiles !== files) this.startMathWork();
    });
  }

  private publishMathPictures(additions: Map<string, NativeStoredMathPicture>, files: NativeMathPictureFiles): void {
    if (!additions.size || this.mathPictureFiles !== files) return;
    const next = new Map<string, NativeStoredMathPicture>(this.mathPictures);
    additions.forEach((picture: NativeStoredMathPicture, key: string): void => {
      if (this.mathRequests.has(key)) next.set(key, picture);
      else void files.release(picture.source);
    });
    additions.clear();
    this.retainMathPictures(next, files);
  }

  private async drainMathPictures(files: NativeMathPictureFiles): Promise<void> {
    const additions = new Map<string, NativeStoredMathPicture>();
    try {
      // The shared renderer handles one formula at a time. Keep only one request
      // in flight from this message so long replies cannot fill its queue.
      while (this.mathPictureFiles === files) {
        const requests = this.mathRequests;
        for (const entry of requests.entries()) {
          if (this.mathPictureFiles !== files || this.mathRequests !== requests) break;
          const key = entry[0];
          if (this.mathPictures.has(key) || additions.has(key) || this.mathMisses.has(key)) continue;
          const picture = await requestNativeMathPicture(entry[1]);
          if (this.mathPictureFiles !== files || !this.mathRequests.has(key)) continue;
          const stored = picture ? await files.store(picture) : null;
          if (this.mathPictureFiles !== files || !this.mathRequests.has(key)) {
            if (stored) void files.release(stored.source);
          } else if (!stored) {
            this.mathMisses.add(key);
          } else {
            additions.set(key, stored);
          }
          if (additions.size >= MATH_PICTURE_PAINT_BATCH || (additions.size > 0 && !this.mathPictures.size)) {
            this.publishMathPictures(additions, files);
          }
        }
        this.publishMathPictures(additions, files);
        if (this.mathRequests === requests) break;
      }
    } finally {
      additions.forEach((picture: NativeStoredMathPicture): void => { void files.release(picture.source); });
    }
  }

  private mathPicture(source: string, size: number, display: boolean,
    bold: boolean = false): NativeStoredMathPicture | null {
    if (!this.mathPictures.size) return null;
    const key = nativeMathPictureKey(this.mathRequest(source, size, display, bold));
    return this.mathPictures.get(key) ?? null;
  }

  private displayMathPicture(source: string, path: string): NativeStoredMathPicture | null {
    const picture = this.mathPicture(source, this.bodySize(), true);
    const currentKey = nativeMathPictureKey(this.mathRequest(source, this.bodySize(), true));
    const last = this.displayMathKeys.get(path) === currentKey ?
      this.displayMathFallbacks.get(path) : this.displayMathKeys.get(path);
    return picture ?? (last ? this.mathPictures.get(last) ?? null : null);
  }

  private inlinePictureScale(picture: NativeStoredMathPicture, maxWidth: number): number {
    const available = maxWidth > 0 ? maxWidth : this.contentWidth || 320;
    return Math.min(1, available / picture.width);
  }

  private inlineWidth(source: string, size: number, bold: boolean, maxWidth: number): number {
    const picture = this.mathPicture(source, size, false, bold);
    return picture ? picture.width * this.inlinePictureScale(picture, maxWidth) : 0;
  }

  private inlineHeight(source: string, size: number, bold: boolean, maxWidth: number): number {
    const picture = this.mathPicture(source, size, false, bold);
    return picture ? picture.height * this.inlinePictureScale(picture, maxWidth) : 0;
  }

  private inlineDepth(source: string, size: number, bold: boolean, maxWidth: number): number {
    const picture = this.mathPicture(source, size, false, bold);
    return picture ? picture.depth * this.inlinePictureScale(picture, maxWidth) : 0;
  }

  private inlineAccessibilityText(parts: NativeMarkdownPart[]): string {
    if (!this.mathPictures.size || !parts.some((part: NativeMarkdownPart): boolean => !!part.formula) ||
      parts.some((part: NativeMarkdownPart): boolean => !!part.target || part.citation !== undefined)) return '';
    return parts.map<string>((part: NativeMarkdownPart): string => part.formula ?? part.text).join('');
  }

  private label(chinese: string, english: string): string {
    return this.locale === 'en-US' ? english : chinese;
  }

  private isMermaid(block: NativeMarkdownBlock): boolean {
    return block.lang?.toLowerCase() === 'mermaid';
  }

  private renderKey(block: NativeMarkdownBlock, index: number): string {
    // Preserve the mounted WebView and its last valid graph as the source grows.
    return (block.hasDiagram ? 'diagram-' + block.kind : block.key) + ':' + index;
  }

  private currentBlock(original: NativeMarkdownBlock, path: string): NativeMarkdownBlock {
    if (!original.hasDiagram) return original;
    let children = this.blocks();
    let block = original;
    for (const index of path.split(':').slice(1)) {
      const next = children[Number(index)];
      if (!next) return original;
      block = next;
      children = next.children ?? [];
    }
    return block.kind === original.kind ? block : original;
  }

  private setMermaidMode(path: string, code: boolean): void {
    if (code && !this.mermaidCodeBlocks.includes(path)) {
      this.mermaidCodeBlocks = [...this.mermaidCodeBlocks, path];
    } else if (!code) {
      this.mermaidCodeBlocks = this.mermaidCodeBlocks.filter((item: string): boolean => item !== path);
    }
  }

  private startPacer(): void {
    if (this.pacerSync || this.pacerTimer >= 0) return;
    this.pacerLastMs = Date.now();
    this.lastPacerCommitMs = 0;
    const lowPerf = isHarmonyLowPerfDevice();
    try {
      const sync = displaySync.create();
      sync.setExpectedFrameRateRange({ expected: lowPerf ? 36 : 120, min: lowPerf ? 24 : 30, max: lowPerf ? 60 : 120 });
      sync.on('frame', (_info: displaySync.IntervalInfo): void => {
        this.stepPacer();
      });
      sync.start();
      this.pacerSync = sync;
      return;
    } catch {
      // Fallback to timer if DisplaySync is unavailable.
    }
    this.pacerTimer = setInterval((): void => {
      this.stepPacer();
    }, lowPerf ? 32 : 16);
  }

  private stopPacer(): void {
    if (this.pacerSync) {
      try {
        this.pacerSync.stop();
        this.pacerSync.off('frame');
      } catch {
        // Ignore teardown errors.
      }
      this.pacerSync = undefined;
    }
    if (this.pacerTimer >= 0) {
      clearInterval(this.pacerTimer);
      this.pacerTimer = -1;
    }
    this.pacerCarry = 0;
  }

  private stepPacer(): void {
    if (!this.mathMounted) {
      this.stopPacer();
      return;
    }
    const now = Date.now();
    const lowPerf = isHarmonyLowPerfDevice();
    if (lowPerf && this.loading && this.lastPacerCommitMs > 0) {
      // On entry/low-perf SoCs (e.g. Kirin 8000A), keep smooth 21–33Hz liquid pacing while avoiding
      // re-measuring 100+ block Markdown columns on every 16ms VSync!
      const minIntervalMs = this.stableBlockList.length >= 20 ? 46 : 30;
      if ((now - this.lastPacerCommitMs) < minIntervalMs) {
        return;
      }
    }
    const dtSec = Math.max(0.004, Math.min(0.08, (now - this.pacerLastMs) / 1000));
    this.pacerLastMs = now;
    this.lastPacerCommitMs = now;

    if (!this.loading) {
      this.tailWaves = [];
      this.displayedLen = this.content.length;
      if (this.visibleContent !== this.content || this.cachedLoading) {
        this.visibleContent = this.content;
        this.refreshParsedBlocks();
        this.scheduleMathPictures();
      }
      this.stopPacer();
      return;
    }

    let advanced = false;
    const targetLen = this.content.length;
    if (this.displayedLen > targetLen) {
      this.displayedLen = targetLen;
      this.pacerCarry = 0;
      advanced = true;
    } else if (this.displayedLen < targetLen) {
      const backlog = targetLen - this.displayedLen;
      this.pacerCarry += pacingSpeedForBacklog(backlog) * dtSec;
      const step = Math.floor(this.pacerCarry);
      if (step >= 1) {
        this.pacerCarry -= step;
        this.displayedLen = advanceSafeCharIndex(this.content, this.displayedLen, step);
        advanced = true;
      }
    }

    if (this.tailWaves.length > 0) {
      this.tailWaves = this.tailWaves.filter((wave: StreamFadeWave): boolean =>
        (now - wave.bornMs) < STREAM_FADE_DURATION_MS);
    }

    if (advanced) {
      this.visibleContent = this.displayedLen < targetLen
        ? this.content.slice(0, this.displayedLen)
        : this.content;
      this.refreshParsedBlocks();
      if (!lowPerf && this.tailWaves.length > 0) {
        this.fadeTickMs = now;
      }
      this.scheduleMathPictures();
      const tickInterval = lowPerf ? 72 : 32;
      if (now - this.lastStreamTickNotifyMs >= tickInterval) {
        this.lastStreamTickNotifyMs = now;
        this.onStreamTick();
      }
    } else if (!lowPerf && this.tailWaves.length > 0) {
      this.fadeTickMs = now;
    }

    if (this.displayedLen >= targetLen && this.tailWaves.length === 0) {
      this.stopPacer();
    }
  }

  private onRenderOptionsChanged(): void {
    this.refreshParsedBlocks();
    this.scheduleMathPictures();
  }

  private refreshParsedBlocks(): void {
    const content = this.loading ? this.visibleContent : this.content;
    const sources = this.hasCitations ?
      (this.citationSources.length > 0 ?
        this.citationSources.map<number>((source: NativeChatSource): number => source.index) : []) :
      undefined;
    const indexKey = sources?.join(',');
    const styleChanged = indexKey !== this.cachedSourceIndices || this.disableLinks !== this.cachedLinkMode;
    if (content === this.cachedContent && !styleChanged && this.loading === this.cachedLoading) {
      return;
    }
    this.cachedContent = content;
    this.cachedSourceIndices = indexKey;
    this.cachedLinkMode = this.disableLinks;
    this.cachedLoading = this.loading;

    if (this.loading) {
      let stableUpdated = false;
      if (styleChanged) {
        this.stablePrefixLen = 0;
        this.stablePrefixTailSig = '';
        this.stableBlocks = [];
        stableUpdated = true;
      }
      // Verify whether the cached stable prefix still matches verbatim so we scan ONLY O(tail) chars
      // instead of re-scanning and slicing all 12,000+ chars on every 120fps frame!
      const prefixValid = this.stablePrefixLen > 0 &&
        content.length >= this.stablePrefixLen &&
        this.stablePrefixTailSig.length > 0 &&
        content.slice(this.stablePrefixLen - this.stablePrefixTailSig.length, this.stablePrefixLen) ===
          this.stablePrefixTailSig;
      const scanFrom = prefixValid ? this.stablePrefixLen : 0;
      const splitOffset = findStreamingMarkdownSplitOffset(content, scanFrom);
      if (splitOffset !== this.stablePrefixLen || !prefixValid) {
        if (prefixValid && splitOffset > this.stablePrefixLen) {
          const delta = content.slice(this.stablePrefixLen, splitOffset);
          const deltaBlocks = delta.trim() ? nativeMarkdownBlocks(delta, sources, this.disableLinks) : [];
          if (deltaBlocks.length > 0) {
            this.stableBlocks = this.stableBlocks.concat(deltaBlocks);
            stableUpdated = true;
          }
        } else if (splitOffset > 0) {
          this.stableBlocks = nativeMarkdownBlocks(content.slice(0, splitOffset), sources, this.disableLinks);
          stableUpdated = true;
        } else if (this.stableBlocks.length > 0) {
          this.stableBlocks = [];
          stableUpdated = true;
        }
        this.stablePrefixLen = splitOffset;
        this.stablePrefixTailSig = splitOffset > 0
          ? content.slice(Math.max(0, splitOffset - 48), splitOffset)
          : '';
      }
      const tail = splitOffset > 0 ? content.slice(splitOffset) : content;
      const tailBlocks = tail ? nativeMarkdownBlocks(tail, sources, this.disableLinks) : [];
      if (stableUpdated) {
        this.stableBlockList = this.stableBlocks;
      }
      this.tailBlockList = tailBlocks;
      this.cachedBlocks = this.stableBlocks.length > 0
        ? this.stableBlocks.concat(tailBlocks)
        : tailBlocks;
    } else {
      // Reuse already-parsed stable blocks on stream completion so finishing a 12K+ char chapter
      // never triggers a synchronous full-document re-parse or tears down mounted stable nodes!
      const canReuseStable = !styleChanged &&
        this.stablePrefixLen > 0 &&
        content.length >= this.stablePrefixLen &&
        this.stablePrefixTailSig.length > 0 &&
        content.slice(this.stablePrefixLen - this.stablePrefixTailSig.length, this.stablePrefixLen) ===
          this.stablePrefixTailSig;
      let finalBlocks: NativeMarkdownBlock[];
      if (canReuseStable) {
        const remainder = content.slice(this.stablePrefixLen);
        const remainderBlocks = remainder.trim() ? nativeMarkdownBlocks(remainder, sources, this.disableLinks) : [];
        finalBlocks = this.stableBlocks.length > 0
          ? this.stableBlocks.concat(remainderBlocks)
          : remainderBlocks;
      } else {
        finalBlocks = nativeMarkdownBlocks(content, sources, this.disableLinks);
      }
      this.stablePrefixLen = 0;
      this.stablePrefixTailSig = '';
      this.stableBlocks = [];
      this.cachedBlocks = finalBlocks;
      this.stableBlockList = finalBlocks;
      if (this.tailBlockList.length > 0) {
        this.tailBlockList = [];
      }
    }
  }

  private blocks(): NativeMarkdownBlock[] {
    return this.cachedBlocks;
  }

  private onContentChanged(): void {
    if (!this.mathMounted) return;
    if (!this.loading) {
      this.stopPacer();
      this.tailWaves = [];
      this.displayedLen = this.content.length;
      this.visibleContent = this.content;
      this.refreshParsedBlocks();
      this.scheduleMathPictures();
      return;
    }
    if (this.content.length < this.displayedLen) {
      this.displayedLen = this.content.length;
      this.visibleContent = this.content;
      this.tailWaves = [];
      this.refreshParsedBlocks();
      this.scheduleMathPictures();
      return;
    }
    if (this.displayedLen < this.content.length) {
      this.startPacer();
    } else {
      this.refreshParsedBlocks();
    }
  }

  private alphaTintedBodyColor(alpha: number): string {
    const clamped = Math.max(0.08, Math.min(1, alpha));
    const byte = Math.round(clamped * 255).toString(16).padStart(2, '0');
    const hex = this.mathColor.startsWith('#') && this.mathColor.length === 7
      ? this.mathColor.slice(1)
      : (this.muted ? '61666B' : '0F1115');
    return '#' + byte + hex;
  }

  private isPlainTextTailPart(part: NativeMarkdownPart): boolean {
    return part.citation === undefined && !part.formula && !part.math && !part.target && !part.code;
  }

  private trackTailFade(paragraphPath: string, totalLen: number): void {
    const now = Date.now();
    if (this.tailBlockPath !== paragraphPath) {
      this.tailBlockPath = paragraphPath;
      this.tailWaves = [];
      if (totalLen > 0 && totalLen <= 48) {
        this.tailWaves.push({ start: 0, end: totalLen, bornMs: now });
        this.startPacer();
      }
      this.lastTailTextLen = totalLen;
      return;
    }
    if (totalLen > this.lastTailTextLen) {
      this.tailWaves.push({ start: this.lastTailTextLen, end: totalLen, bornMs: now });
      if (this.tailWaves.length > 12) {
        this.tailWaves.splice(0, this.tailWaves.length - 12);
      }
      this.lastTailTextLen = totalLen;
      this.startPacer();
    } else if (totalLen < this.lastTailTextLen) {
      this.lastTailTextLen = totalLen;
      this.tailWaves = this.tailWaves.filter((wave: StreamFadeWave): boolean => wave.start < totalLen);
    }
  }

  private tailWaveSplit(textValue: string, baseOffset: number, nowMs: number): StreamFadeSegment[] {
    const len = textValue.length;
    if (len === 0 || this.tailWaves.length === 0) return [{ text: textValue, alpha: 1 }];
    const partEnd = baseOffset + len;
    const cuts: number[] = [baseOffset, partEnd];
    for (let i = 0; i < this.tailWaves.length; i++) {
      const w = this.tailWaves[i];
      if (w.end <= baseOffset || w.start >= partEnd) continue;
      if (w.start > baseOffset && w.start < partEnd) cuts.push(w.start);
      if (w.end > baseOffset && w.end < partEnd) cuts.push(w.end);
    }
    if (cuts.length === 2) {
      let minAlpha = 1;
      for (let i = 0; i < this.tailWaves.length; i++) {
        const w = this.tailWaves[i];
        if (w.start <= baseOffset && w.end >= partEnd) {
          const p = Math.max(0, Math.min(1, (nowMs - w.bornMs) / STREAM_FADE_DURATION_MS));
          const eased = 1 - (1 - p) * (1 - p);
          minAlpha = Math.min(minAlpha, 0.08 + 0.92 * eased);
        }
      }
      return [{ text: textValue, alpha: minAlpha }];
    }
    cuts.sort((a: number, b: number): number => a - b);
    const out: StreamFadeSegment[] = [];
    for (let c = 0; c < cuts.length - 1; c++) {
      const s = cuts[c];
      const e = cuts[c + 1];
      if (e <= s) continue;
      let alpha = 1;
      for (let i = 0; i < this.tailWaves.length; i++) {
        const w = this.tailWaves[i];
        if (w.start <= s && w.end >= e) {
          const p = Math.max(0, Math.min(1, (nowMs - w.bornMs) / STREAM_FADE_DURATION_MS));
          const eased = 1 - (1 - p) * (1 - p);
          alpha = Math.min(alpha, 0.08 + 0.92 * eased);
        }
      }
      out.push({ text: textValue.slice(s - baseOffset, e - baseOffset), alpha });
    }
    return out;
  }

  private prepareTailFadeAndHasWaves(paragraphPath: string, parts: NativeMarkdownPart[]): boolean {
    const totalLen = this.totalPartsTextLength(parts);
    this.trackTailFade(paragraphPath, totalLen);
    return this.tailWaves.length > 0;
  }

  private isActiveStreamingTail(path: string): boolean {
    if (!this.loading || this.tailBlockList.length === 0 || isHarmonyLowPerfDevice()) return false;
    const lastIndex = this.stableBlockList.length + this.tailBlockList.length - 1;
    return path === 'markdown:' + lastIndex.toString();
  }

  private partStartOffset(parts: NativeMarkdownPart[], targetIndex: number): number {
    let offset = 0;
    for (let i = 0; i < targetIndex; i++) {
      offset += parts[i].text.length;
    }
    return offset;
  }

  private totalPartsTextLength(parts: NativeMarkdownPart[]): number {
    let total = 0;
    for (let i = 0; i < parts.length; i++) {
      total += parts[i].text.length;
    }
    return total;
  }

  @Builder
  private displayedFormula(picture: NativeStoredMathPicture, source: string) {
    Scroll() {
      Image(picture.source)
        .width(picture.width)
        .height(picture.height)
        .objectFit(ImageFit.Contain)
        .accessibilityText(source)
        .draggable(false)
    }
    .width('100%')
    .align(Alignment.Center)
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Auto)
    .padding(4)
  }

  @Builder
  private inlineText(paragraph: string, parts: NativeMarkdownPart[], size: number, maxWidth: number = 0,
    lineHeight?: number, fontWeight: number = 400) {
    if (this.previewCitations(parts)) {
      Stack({ alignContent: Alignment.TopStart }) {
        this.paragraphText(paragraph, parts, size, maxWidth, lineHeight, fontWeight, this.citationController(paragraph))
        if (this.citationAnchor?.paragraph === paragraph) {
          Row() {}
            .position({ x: this.citationAnchor?.x ?? 0, y: this.citationAnchor?.y ?? 0 })
            .width(this.citationAnchor?.width ?? 0).height(this.citationAnchor?.height ?? 0)
            .hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
            .bindPopup(this.citationPreviewVisible, {
              builder: this.citationPreviewCard,
              placement: Placement.Bottom, targetSpace: 6, enableArrow: false, mask: false,
              autoCancel: false, focusable: false, popupColor: $r('app.color.native_chat_surface'),
              backgroundBlurStyle: BlurStyle.NONE,
            })
        }
      }
      .width('100%')
      .onAreaChange((oldArea: Area, area: Area) => {
        if (this.citationAnchor?.paragraph === paragraph &&
          (oldArea.width !== area.width || oldArea.height !== area.height)) {
          this.dismissCitationPreview();
        }
      })
    } else {
      this.paragraphText(paragraph, parts, size, maxWidth, lineHeight, fontWeight)
    }
  }

  @Builder
  private paragraphText(paragraph: string, parts: NativeMarkdownPart[], size: number, maxWidth: number,
    lineHeight: number | undefined, fontWeight: number, controller?: TextController) {
    Text(undefined, { controller: controller }) {
      ForEach(parts, (part: NativeMarkdownPart, index: number) => {
        if (part.citation !== undefined && controller) {
          Span(part.text).fontSize(9 * this.fontScale).fontWeight(FontWeight.Medium)
            .fontFamily('monospace').baselineOffset(LengthMetrics.fp(5 * this.fontScale))
            .fontColor($r('app.color.native_chat_citation_text'))
            .textBackgroundStyle({ color: $r('app.color.native_chat_citation_bg'), radius: 6 })
            .onClick(() => { this.activateCitation(part.citation ?? 0); })
            .onHover((inside: boolean, event: HoverEvent) => {
              this.hoverCitation(inside, event, paragraph, parts, index, size);
            })
        } else if (part.citation !== undefined) {
          Span(part.text).fontSize(9 * this.fontScale).fontWeight(FontWeight.Medium)
            .fontFamily('monospace').baselineOffset(LengthMetrics.fp(5 * this.fontScale))
            .fontColor($r('app.color.native_chat_citation_text'))
            .textBackgroundStyle({ color: $r('app.color.native_chat_citation_bg'), radius: 6 })
            .onClick(() => { this.activateCitation(part.citation ?? 0); })
        } else if (part.formula && this.mathPicture(part.formula, size, false, part.strong)) {
          ImageSpan(this.mathPicture(part.formula, size, false, part.strong)?.source ?? '')
            .width(this.inlineWidth(part.formula, size, part.strong, maxWidth))
            .height(this.inlineHeight(part.formula, size, part.strong, maxWidth))
            .objectFit(ImageFit.Contain)
            .verticalAlign(ImageSpanAlignment.BASELINE)
            .baselineOffset(LengthMetrics.vp(-this.inlineDepth(part.formula, size, part.strong, maxWidth)))
            .onClick(() => { if (part.target) this.onOpenLink(part.target); })
        } else if (part.math) {
          ForEach(part.math, (span: NativeMathSpan) => {
            Span(span.text)
              .fontFamily('serif')
              .fontSize(size * this.fontScale * span.scale)
              .baselineOffset(LengthMetrics.fp(size * this.fontScale * span.offset))
              .fontColor(part.target ? $r('app.color.native_chat_blue_text') : this.bodyColor())
              .fontStyle(span.italic || part.italic ? FontStyle.Italic : FontStyle.Normal)
              .fontWeight(span.bold || part.strong ? FontWeight.Bold : FontWeight.Regular)
              .onClick(() => { if (part.target) this.onOpenLink(part.target); })
          }, (_span: NativeMathSpan, index: number): string => index.toString())
        } else if (this.isActiveStreamingTail(paragraph) && this.isPlainTextTailPart(part) &&
          this.prepareTailFadeAndHasWaves(paragraph, parts)) {
          ForEach(
            this.tailWaveSplit(part.text, this.partStartOffset(parts, index), Math.max(this.fadeTickMs, Date.now())),
            (seg: StreamFadeSegment) => {
              Span(seg.text)
                .fontWeight(part.strong ? Math.max(600, fontWeight) : fontWeight)
                .fontStyle(part.italic ? FontStyle.Italic : FontStyle.Normal)
                .fontColor(seg.alpha < 0.99 ? this.alphaTintedBodyColor(seg.alpha) : this.bodyColor())
                .fontSize(size * this.fontScale)
            },
            (seg: StreamFadeSegment, segIdx: number): string =>
              `${index}:${segIdx}:${seg.text}:${Math.round(seg.alpha * 20)}`
          )
        } else {
          Span(part.text)
            .fontWeight(part.strong ? Math.max(600, fontWeight) : fontWeight)
            .fontStyle(part.italic ? FontStyle.Italic : FontStyle.Normal)
            .fontColor(part.target ? $r('app.color.native_chat_blue_text') : this.bodyColor())
            .fontFamily(part.code ? 'monospace' : undefined)
            .fontSize((part.code ? (maxWidth ? 13 : size * 0.875) : size) * this.fontScale)
            .textBackgroundStyle({ color: part.code ? $r('app.color.native_chat_inline_code') : Color.Transparent,
              radius: part.code ? 6 : 0 })
            .onClick(() => { if (part.target) this.onOpenLink(part.target); })
        }
      }, (part: NativeMarkdownPart, index: number): string => `${index}:${part.text}:${part.target ?? ''}:${part.citation ?? 0}`)
    }
    .fontSize(size * this.fontScale)
    .lineHeight((lineHeight ?? size * (this.muted ? 24 / 14 : 1.75)) * this.fontScale)
    .width('100%')
    .accessibilityText(this.inlineAccessibilityText(parts))
    .copyOption(CopyOptions.LocalDevice)
    .editMenuOptions(nativePinSelectionMenu(this.locale === 'en-US' ? 'Pin message' : '必须记住',
      this.loading ? undefined : this.onPinMemory, this.locale === 'en-US' ? 'Edit reply' : '编辑回复',
      this.loading || !this.editableReply ? undefined : this.onEditReply))
  }

  private previewCitations(parts: NativeMarkdownPart[]): boolean {
    return this.citationHoverEnabled && this.hasCitations && deviceInfo.sdkApiVersion >= 15 &&
      parts.some((part: NativeMarkdownPart): boolean => part.citation !== undefined);
  }

  private citationController(paragraph: string): TextController {
    const existing = this.citationControllers.get(paragraph);
    if (existing) {
      return existing;
    }
    const controller = new TextController();
    this.citationControllers.set(paragraph, controller);
    return controller;
  }

  private renderedPartLength(part: NativeMarkdownPart, size: number): number {
    if (part.formula && this.mathPicture(part.formula, size, false, part.strong)) {
      return 1; // ImageSpan contributes one placeholder to the paragraph.
    }
    return part.math ? part.math.reduce((length: number, span: NativeMathSpan): number => length + span.text.length, 0) :
      part.text.length;
  }

  private hoverCitation(inside: boolean, event: HoverEvent, paragraph: string, parts: NativeMarkdownPart[],
    index: number, size: number): void {
    const controller = this.citationControllers.get(paragraph);
    if (!this.citationHoverEnabled || !controller) {
      return;
    }
    if (!inside) {
      this.scheduleCitationDismiss();
      return;
    }
    const part = parts[index];
    const source = this.citationSources.find((item: NativeChatSource): boolean => item.index === part?.citation);
    if (!source || !safeNativeSourceUrl(source.url)) {
      this.scheduleCitationDismiss();
      return;
    }
    let start = 0;
    for (let previous = 0; previous < index; previous++) {
      start += this.renderedPartLength(parts[previous], size);
    }
    try {
      const boxes = controller.getLayoutManager().getRectsForRange({ start: start, end: start + part.text.length },
        text.RectWidthStyle.TIGHT, text.RectHeightStyle.TIGHT);
      const ui = this.getUIContext();
      const x = ui.vp2px(event.x ?? -1);
      const y = ui.vp2px(event.y ?? -1);
      const box = boxes.find((candidate: TextBox): boolean =>
        x >= candidate.rect.left && x <= candidate.rect.right && y >= candidate.rect.top && y <= candidate.rect.bottom);
      const rect = (box ?? (boxes.length === 1 ? boxes[0] : undefined))?.rect;
      if (!rect || rect.right <= rect.left || rect.bottom <= rect.top) {
        return;
      }
      this.dismissCitationPreview();
      this.citationAnchor = {
        paragraph: paragraph, source: source, x: ui.px2vp(rect.left), y: ui.px2vp(rect.top),
        width: ui.px2vp(rect.right - rect.left), height: ui.px2vp(rect.bottom - rect.top),
      };
      this.citationTimer = setTimeout(() => { this.citationPreviewVisible = true; }, 300);
    } catch {
      // The paragraph can disappear or reflow during the hover event.
      this.dismissCitationPreview();
    }
  }

  private dismissCitationPreview(): void {
    clearTimeout(this.citationTimer);
    this.citationPreviewVisible = false;
    this.citationAnchor = undefined;
  }

  private scheduleCitationDismiss(): void {
    clearTimeout(this.citationTimer);
    this.citationTimer = setTimeout(() => { this.dismissCitationPreview(); }, 100);
  }

  private activateCitation(index: number): void {
    this.dismissCitationPreview();
    this.onCitation(index);
  }

  private citationSourceDate(value: string | null): string {
    if (!value) return '';
    const date = new Date(value);
    return Number.isFinite(date.getTime()) ? date.getFullYear().toString() + '/' +
      (date.getMonth() + 1).toString().padStart(2, '0') + '/' + date.getDate().toString().padStart(2, '0') : value;
  }

  @Builder
  private citationPreviewCard() {
    if (this.citationAnchor) {
      Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Column({ space: 5 }) {
          Row({ space: 6 }) {
            NativeSourceLogo({
              iconUrl: this.citationAnchor.source.siteIcon,
              pageUrl: this.citationAnchor.source.url,
              diameter: 16,
            })
            Text(this.citationAnchor.source.siteName).fontSize(12 * this.fontScale).fontColor($r('app.color.native_chat_secondary'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '62%' })
            if (this.citationAnchor.source.publishedAt) {
              Text(this.citationSourceDate(this.citationAnchor.source.publishedAt)).fontSize(12 * this.fontScale)
                .fontColor($r('app.color.native_chat_caption')).maxLines(1)
            }
          }
          Text(this.citationAnchor.source.title).fontSize(15 * this.fontScale).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.citationAnchor.source.snippet) {
            Text(this.citationAnchor.source.snippet).fontSize(13 * this.fontScale).fontColor($r('app.color.native_chat_secondary'))
              .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start).width('100%')
      }
      .width(355).padding(16).borderRadius(12)
      .border({ width: 1, color: $r('app.color.native_chat_stroke') })
      .onClick(() => { this.activateCitation(this.citationAnchor?.source.index ?? 0); })
      .onHover((inside: boolean) => {
        if (inside) {
          clearTimeout(this.citationTimer);
        } else {
          this.scheduleCitationDismiss();
        }
      })
    }
  }

  @Builder
  private mermaidModeButton(path: string, label: string, code: boolean) {
    Button(label, { type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL })
      .height(28)
      .padding({ left: 9, right: 9 })
      .borderRadius(7)
      .fontSize(13 * this.fontScale)
      .fontColor($r('app.color.native_chat_primary'))
      .backgroundColor(this.mermaidCodeBlocks.includes(path) === code ?
        $r('app.color.native_chat_code_surface') : Color.Transparent)
      .accessibilitySelected(this.mermaidCodeBlocks.includes(path) === code)
      .onClick(() => { this.setMermaidMode(path, code); })
  }

  @Builder
  private codeBlock(block: NativeMarkdownBlock, path: string) {
    Column() {
      Row() {
        if (this.isMermaid(block)) {
          Row({ space: 4 }) {
            this.mermaidModeButton(path, this.label('图表', 'Diagram'), false)
            this.mermaidModeButton(path, this.label('代码', 'Code'), true)
          }
          .accessibilityDescription(this.label('Mermaid 图表与代码切换', 'Toggle between Mermaid diagram and code'))
          Blank().layoutWeight(1)
        } else {
          Text(block.lang || 'text')
            .fontSize(12 * this.fontScale)
            .lineHeight(18 * this.fontScale)
            .fontFamily('monospace')
            .fontColor($r('app.color.native_chat_primary'))
            .margin({ left: 8 })
            .layoutWeight(1)
        }
        NativeMessageCopyButton({ text: this.currentBlock(block, path).text ?? '', locale: this.locale,
          codeBlock: true, fontScale: this.fontScale })
      }
      .width('100%')
      .padding(6)
      .backgroundColor($r('app.color.native_chat_code_banner'))
      if (this.isMermaid(block) && !this.mermaidCodeBlocks.includes(path)) {
        NativeMermaidPreview({ source: this.currentBlock(block, path).text ?? '', loading: this.loading,
          locale: this.locale, theme: this.theme, fontScale: this.fontScale })
      } else {
        NativeHighlightedCode({ language: block.lang || 'text', source: this.currentBlock(block, path).text ?? '',
          loading: this.loading, theme: this.theme, fontScale: this.fontScale })
      }
    }
    .width('100%')
    .borderRadius(12)
    .clip(true)
    .backgroundColor($r('app.color.native_chat_code_surface'))
  }

  private blockGap(block: NativeMarkdownBlock, previous: NativeMarkdownBlock | undefined, insideList: boolean): number {
    if (!previous) return 0;
    const scale = Math.max(0.85, this.fontScale);
    if (block.kind === 'quote') return Math.round((this.muted ? 12 : 16) * scale);
    if (insideList && block.kind === 'list') return this.muted ? 2 : 4;
    if (block.kind === 'heading' && !this.muted) return Math.round(((block.level ?? 1) <= 3 ? 28 : 16) * scale);
    if (block.kind === 'list') {
      return previous.kind === 'heading' && (previous.level ?? 1) >= 4 ? Math.round(8 * scale) : Math.round(16 * scale);
    }
    if (block.kind === 'code' || previous.kind === 'code' || previous.kind === 'list' || previous.kind === 'heading') {
      return Math.round(16 * scale);
    }
    return Math.round((this.muted ? 12 : 15) * scale);
  }

  private tableFontSize(): number {
    return this.muted ? 14 : 15;
  }

  private tableTextWidth(cell: NativeMarkdownPart[], size: number, weight: number): number {
    const context = this.getUIContext();
    const measure = context.getMeasureUtils();
    let maximum = 0;
    let line = 0;
    for (const part of cell) {
      const segments = part.text.split(/\r\n|\n|\r/);
      for (let index = 0; index < segments.length; index++) {
        if (index) {
          maximum = Math.max(maximum, line);
          line = 0;
        }
        if (!segments[index]) continue;
        const formula = part.formula ? this.mathPicture(part.formula, size, false, part.strong) : null;
        if (formula) {
          line += formula.width;
        } else {
          line += context.px2vp(measure.measureText({
            textContent: segments[index],
            fontSize: (part.citation !== undefined ? 9 : part.code ? 13 : size) * this.fontScale,
            fontWeight: part.strong ? Math.max(600, weight) : weight,
            fontStyle: part.italic ? FontStyle.Italic : FontStyle.Normal,
          }));
        }
      }
    }
    return Math.max(maximum, line);
  }

  private tableAvailableWidth(): number {
    if (this.contentWidth > 0) return Math.max(200, this.contentWidth);
    if (this.viewportWidth > 0) return Math.max(200, this.viewportWidth - 40);
    return 320;
  }

  private tableCellPad(): number {
    return this.tableAvailableWidth() < 440 ? 10 : 14;
  }

  private tableWidths(rows: NativeMarkdownPart[][][]): number[] {
    const widths: number[] = [];
    const available = this.tableAvailableWidth();
    const limit = Math.max(96, Math.min(320, available * 0.44));
    for (let row = 0; row < rows.length; row++) {
      for (let column = 0; column < rows[row].length; column++) {
        const measure = this.tableTextWidth(rows[row][column], this.tableFontSize(), row === 0 ? 500 : 400);
        widths[column] = Math.max(widths[column] ?? 48, Math.min(limit, Math.ceil(measure + 2)));
      }
    }
    const cols = widths.length;
    if (cols >= 2 && cols <= 4) {
      const cellPad = this.tableCellPad();
      const totalPad = (cols - 1) * cellPad * 2;
      const budget = Math.max(160, available - totalPad);
      let sum = 0;
      for (let i = 0; i < cols; i++) sum += widths[i];
      if (sum > budget) {
        const minCol = Math.max(44, Math.floor((budget / cols) * 0.58));
        const excess = sum - budget;
        let shrinkable = 0;
        for (let i = 0; i < cols; i++) shrinkable += Math.max(0, widths[i] - minCol);
        if (shrinkable > 0) {
          for (let i = 0; i < cols; i++) {
            const room = Math.max(0, widths[i] - minCol);
            const cut = Math.min(room, Math.ceil((room / shrinkable) * excess));
            widths[i] = Math.max(minCol, widths[i] - cut);
          }
        }
        // Final exact rounding pass so total never overflows by 1–2vp on narrow screens
        let finalSum = 0;
        for (let i = 0; i < cols; i++) finalSum += widths[i];
        let diff = finalSum - budget;
        while (diff > 0) {
          let widest = 0;
          for (let i = 1; i < cols; i++) {
            if (widths[i] > widths[widest]) widest = i;
          }
          if (widths[widest] <= minCol) break;
          widths[widest] -= 1;
          diff -= 1;
        }
      }
    }
    return widths;
  }

  @Builder
  private renderBlock(block: NativeMarkdownBlock, path: string) {
    if (block.kind === 'code') {
      this.codeBlock(block, path)
    } else if (block.kind === 'math') {
      if (this.displayMathPicture(block.text ?? '', path)) {
        this.displayedFormula(this.displayMathPicture(block.text ?? '', path)!, block.text ?? '')
      } else {
        NativeMathEquation({ expression: parseNativeMath(block.text ?? ''), source: block.text ?? '',
          formulaFontSize: (this.bodySize() + 1) * this.fontScale })
      }
    } else if (block.kind === 'heading') {
      this.inlineText(path, block.parts ?? [], this.headingSize(block.level ?? 1),
        0, this.headingLineHeight(block.level ?? 1), 700)
    } else if (block.kind === 'list') {
      Column({ space: this.muted ? 2 : 6 }) {
        ForEach(this.currentBlock(block, path).children ?? [], (item: NativeMarkdownBlock, index: number) => {
          Row({ space: 8 }) {
            Text(this.currentBlock(item, path + ':' + index).marker).fontSize(this.bodySize() * this.fontScale)
              .lineHeight(this.bodySize() * this.fontScale * (this.muted ? 24 / 14 : 1.75))
              .constraintSize({ minWidth: 10 })
              .fontColor($r('app.color.native_chat_secondary'))
            Column() {
              this.renderBlocks(() => this.currentBlock(item, path + ':' + index).children ?? [], path + ':' + index, true)
            }
            .layoutWeight(1).alignItems(HorizontalAlign.Start)
          }
          .width('100%').alignItems(VerticalAlign.Top)
        }, (item: NativeMarkdownBlock, index: number): string => this.renderKey(item, index))
      }
      .width('100%').alignItems(HorizontalAlign.Start)
    } else if (block.kind === 'hr') {
      Divider()
        .strokeWidth(1).color($r('app.color.native_chat_stroke'))
        .width('100%').margin({ top: 16, bottom: 16 })
    } else if (block.kind === 'quote') {
      Column() {
        this.renderBlocks(() => this.currentBlock(block, path).children ?? [], path)
      }
      .width('100%').alignItems(HorizontalAlign.Start).padding({ left: 14 })
      .border({ width: { left: 2 }, color: $r('app.color.native_chat_caption') })
    } else if (block.kind === 'table') {
      this.renderTable(block.rows ?? [], this.tableWidths(block.rows ?? []), path)
    } else {
      this.inlineText(path, block.parts ?? [], this.bodySize())
    }
  }

  @Builder
  private renderTable(rows: NativeMarkdownPart[][][], widths: number[], path: string) {
    Scroll() {
      Column() {
        ForEach(rows, (row: NativeMarkdownPart[][], rowIndex: number) => {
          Row() {
            ForEach(row, (cell: NativeMarkdownPart[], cellIndex: number) => {
              Column() {
                this.inlineText(path + ':' + rowIndex + ':' + cellIndex, cell,
                  this.tableFontSize(), widths[cellIndex], this.muted ? 24 : 25, rowIndex === 0 ? 500 : 400)
              }
              .width(widths[cellIndex] + (cellIndex === 0 ? 0 : this.tableCellPad()) +
                (cellIndex === widths.length - 1 ? 0 : this.tableCellPad()))
              .padding({ left: cellIndex === 0 ? 0 : this.tableCellPad(),
                right: cellIndex === widths.length - 1 ? 0 : this.tableCellPad(),
                top: 10, bottom: 10 })
            }, (_cell: NativeMarkdownPart[], cellIndex: number): string => cellIndex.toString())
          }
          .alignItems(VerticalAlign.Center)
          .border({ width: { bottom: 1 }, color: rowIndex === 0 ?
            $r('app.color.native_chat_table_header_border') : $r('app.color.native_chat_stroke') })
        }, (_row: NativeMarkdownPart[][], rowIndex: number): string => rowIndex.toString())
      }
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%').align(Alignment.Start)
    .scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
  }

  @Builder
  private renderBlocks(blocks: () => NativeMarkdownBlock[], path: string, insideList: boolean = false) {
    ForEach(blocks(), (block: NativeMarkdownBlock, index: number) => {
      Column() {
        this.renderBlock(block, path + ':' + index)
      }
      .width('100%').alignItems(HorizontalAlign.Start).margin({ top: this.blockGap(block, blocks()[index - 1], insideList) })
    }, (block: NativeMarkdownBlock, index: number): string => this.renderKey(block, index))
  }

  @Builder
  private markdownBody() {
    Column() {
      ForEach(this.stableBlockList, (block: NativeMarkdownBlock, index: number) => {
        Column() {
          this.renderBlock(block, 'markdown:' + index)
        }
        .width('100%').alignItems(HorizontalAlign.Start)
        .margin({ top: this.blockGap(block, index > 0 ? this.stableBlockList[index - 1] : undefined, false) })
      }, (block: NativeMarkdownBlock, index: number): string => this.renderKey(block, index))
      if (this.tailBlockList.length > 0) {
        ForEach(this.tailBlockList, (block: NativeMarkdownBlock, tIndex: number) => {
          Column() {
            this.renderBlock(block, 'markdown:' + (this.stableBlockList.length + tIndex))
          }
          .width('100%').alignItems(HorizontalAlign.Start)
          .margin({
            top: this.blockGap(
              block,
              tIndex > 0 ? this.tailBlockList[tIndex - 1]
                : (this.stableBlockList.length > 0 ? this.stableBlockList[this.stableBlockList.length - 1] : undefined),
              false,
            ),
          })
        }, (block: NativeMarkdownBlock, tIndex: number): string =>
          this.renderKey(block, this.stableBlockList.length + tIndex))
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .onAreaChange((_old: Area, area: Area) => {
      const width = Number(area.width);
      if (width > 0 && width !== this.contentWidth) this.contentWidth = width;
    })
  }

  build() {
    NativeMessageSelection({ streaming: this.loading, pinLabel: this.locale === 'en-US' ? 'Pin message' : '必须记住',
      onPinMemory: this.onPinMemory, onEditReply: this.onEditReply,
      editLabel: this.editableReply ? (this.locale === 'en-US' ? 'Edit reply' : '编辑回复') : '',
      content: () => { this.markdownBody() } })
  }
}
