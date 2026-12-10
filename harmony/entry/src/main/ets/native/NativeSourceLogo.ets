import { NativeChatSource, safeNativeSourceUrl } from './NativeChatSources';
import { nativeIconTint } from './NativeIconTint';

@Component
export struct NativeSourceLogo {
  @Prop @Watch('updateIcon') iconUrl: string | null = null;
  @Prop @Watch('updateIcon') pageUrl: string = '';
  @Prop diameter: number = 18;
  @State private source: string = '';
  @State private fallbackQueue: string[] = [];
  @State private fallbackIndex: number = 0;
  @State private loadedUrl: string = '';
  @State private failedUrl: string = '';

  aboutToAppear(): void {
    this.updateIcon();
  }

  private extractHost(rawUrl: string): string {
    const safe = safeNativeSourceUrl(rawUrl);
    if (!safe) return '';
    const match = /^https?:\/\/([^/?#:]+)/i.exec(safe);
    return match && match[1] ? match[1].toLowerCase() : '';
  }

  private updateIcon(): void {
    const candidates: string[] = [];
    const pushUnique = (candidate: string): void => {
      if (candidate && !candidates.includes(candidate)) {
        candidates.push(candidate);
      }
    };
    const primary = safeNativeSourceUrl(this.iconUrl);
    if (primary) {
      if (primary.startsWith('http://')) {
        pushUnique('https://' + primary.slice(7));
      }
      pushUnique(primary);
    }
    const host = this.extractHost(this.pageUrl) || this.extractHost(primary);
    if (host) {
      pushUnique(`https://${host}/favicon.ico`);
      pushUnique(`https://favicon.im/${host}`);
    }
    const nextSource = candidates.length > 0 ? candidates[0] : '';
    const nextRest = candidates.slice(1);
    if (this.source === nextSource && this.fallbackQueue.length === nextRest.length && this.fallbackIndex === 0) return;
    this.source = nextSource;
    this.fallbackQueue = nextRest;
    this.fallbackIndex = 0;
    this.loadedUrl = '';
    this.failedUrl = '';
  }

  private markLoaded(source: string): void {
    if (this.source === source) {
      this.loadedUrl = source;
      this.failedUrl = '';
    }
  }

  private markFailed(source: string): void {
    if (this.source !== source) return;
    if (this.fallbackIndex < this.fallbackQueue.length) {
      const next = this.fallbackQueue[this.fallbackIndex];
      this.fallbackIndex += 1;
      this.source = next;
      this.loadedUrl = '';
      this.failedUrl = '';
      return;
    }
    this.loadedUrl = '';
    this.failedUrl = source;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      ForEach(this.source && this.failedUrl !== this.source ? [this.source] : [], (source: string) => {
        Image(source).width(this.diameter).height(this.diameter).objectFit(ImageFit.Cover).autoResize(true)
          .draggable(false).opacity(this.loadedUrl === source ? 1 : 0)
          .onComplete((): void => { this.markLoaded(source); })
          .onError((): void => { this.markFailed(source); })
      }, (source: string): string => source)
      if (!this.source || this.failedUrl === this.source) {
        Image($r('app.media.native_source_link')).width(this.diameter * 0.7).height(this.diameter * 0.7)
          .objectFit(ImageFit.Contain).colorFilter(nativeIconTint($r('app.color.native_chat_caption')))
          .draggable(false)
      }
    }
    .width(this.diameter).height(this.diameter).borderRadius(this.diameter / 2).clip(true)
    .backgroundColor($r('app.color.native_chat_citation_bg'))
    .accessibilityLevel('no-hide-descendants').hitTestBehavior(HitTestMode.None)
  }
}

@Component
export struct NativeSourceThumbnails {
  @Prop sources: NativeChatSource[] = [];
  @Prop borderTint: ResourceColor = $r('app.color.native_chat_bg');

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      ForEach(this.sources.slice(0, 4), (source: NativeChatSource, index: number) => {
        Stack({ alignContent: Alignment.Center }) {
          NativeSourceLogo({ iconUrl: source.siteIcon, pageUrl: source.url, diameter: 16 })
          Row().width(16).height(16).borderRadius(8).border({ width: 1, color: this.borderTint })
            .hitTestBehavior(HitTestMode.None)
        }
        .width(16).height(16).position({ x: index * 12, y: 0 })
      }, (source: NativeChatSource, index: number): string => source.url + ':' + index.toString())
    }
    .width(this.sources.length ? Math.min(this.sources.length, 4) * 12 + 4 : 0).height(16)
    .accessibilityLevel('no-hide-descendants').hitTestBehavior(HitTestMode.None)
  }
}
