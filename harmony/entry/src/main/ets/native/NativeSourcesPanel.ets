/**
 * 模块职责：展示助手回复或搜索时间线关联的联网参考资料列表面板（`NativeSourcesPanel`），支持中英双语、字体缩放与安全外链打开。
 * 调用链与依赖：上游由 `NativeChat` 半模态抽屉或侧边引用详情面板挂载；下游依赖 `./NativeChatSources`、`./NativeLocation` 及 `./NativeSourceLogo`。
 * 核心约束：
 * 1. 点击任意来源卡片前必须通过 `safeNativeSourceUrl` 校验 URL 协议合法性，严禁透传非 HTTP(S) 伪协议链接。
 * 2. 内部 `List` 配置 `NestedScrollMode.SELF_ONLY` 与非强制弹簧边界，防止在半模态弹窗中向上滚动触发宿主面板误收起。
 */
import { NativeChatSource, safeNativeSourceUrl } from './NativeChatSources';
import { NativeLocale } from './NativeLocation';
import { NativeSourceLogo } from './NativeSourceLogo';

/** 将来源发布时间字符串格式化为 `YYYY/MM/DD`；若无法解析为有效时间戳则保留原字符串。 */
function sourceDate(value: string | null): string {
  if (!value) {
    return '';
  }
  const date = new Date(value);
  if (!Number.isFinite(date.getTime())) {
    return value;
  }
  return date.getFullYear().toString() + '/' + (date.getMonth() + 1).toString().padStart(2, '0') + '/' +
    date.getDate().toString().padStart(2, '0');
}

/** 联网搜索参考资料卡片列表面板组件。 */
@Component
export struct NativeSourcesPanel {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop sources: NativeChatSource[] = [];
  @Prop title: string = '参考资料';
  onClose: () => void = () => {};
  onOpenLink: (target: string) => void = (_target: string) => {};

  private text(chinese: string, english: string): string {
    return this.locale === 'zh-CN' ? chinese : english;
  }

  private openSource(source: NativeChatSource): void {
    const href = safeNativeSourceUrl(source.url);
    if (href) this.onOpenLink(href);
  }

  @Builder
  private card(source: NativeChatSource) {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 6 }) {
        Row({ space: 6 }) {
          NativeSourceLogo({ iconUrl: source.siteIcon, pageUrl: source.url, diameter: 18 })
          if (source.siteName) {
            Text(source.siteName).fontSize(13 * this.fontScale).lineHeight(17 * this.fontScale)
              .fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_caption'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '65%' })
          }
          if (source.siteName && source.publishedAt) {
            Divider().vertical(true).strokeWidth(1).color($r('app.color.native_chat_stroke'))
              .width(1).height(12).margin({ left: 3, right: 3 })
          }
          if (source.publishedAt) {
            Text(sourceDate(source.publishedAt)).fontSize(13 * this.fontScale).lineHeight(17 * this.fontScale)
              .fontWeight(FontWeight.Regular).fontColor($r('app.color.native_chat_caption'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .width('100%').alignItems(VerticalAlign.Center)
        Column({ space: 6 }) {
          Text(source.title).fontSize(14 * this.fontScale).lineHeight(22 * this.fontScale)
            .fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary')).maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (source.snippet) {
            Text(source.snippet).fontSize(13 * this.fontScale).lineHeight(20 * this.fontScale)
              .fontColor($r('app.color.native_chat_caption')).maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .width('100%').alignItems(HorizontalAlign.Start)
      }
      .width('100%').alignItems(HorizontalAlign.Start)
    }
    .width('100%').padding(12).borderRadius(12)
    .backgroundColor($r('app.color.native_chat_surface'))
    .onClick(() => { this.openSource(source); })
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Text(this.title === '参考资料' ? this.text('参考资料', 'Sources') : this.title)
          .layoutWeight(1).fontSize(14 * this.fontScale).lineHeight(22).fontWeight(FontWeight.Medium)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontColor($r('app.color.native_chat_primary'))
        Button('×', { type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }).width(38).height(36)
          .fontSize(24).fontColor($r('app.color.native_chat_secondary')).padding(0)
          .accessibilityText(this.text('关闭', 'Close')).onClick(() => { this.onClose(); })
      }
      .width('100%').padding({ left: 2 })
      List({ space: 6 }) {
        ForEach(this.sources, (source: NativeChatSource) => {
          ListItem() { this.card(source) }
        }, (source: NativeChatSource): string =>
          source.url + source.index.toString() + source.title + source.siteName +
          (source.snippet ?? '') + (source.publishedAt ?? ''))
      }
      .width('100%').layoutWeight(1).edgeEffect(EdgeEffect.Spring, { alwaysEnabled: false })
      .nestedScroll({ scrollForward: NestedScrollMode.SELF_ONLY, scrollBackward: NestedScrollMode.SELF_ONLY })
      .scrollBar(BarState.Auto)
    }
    .width('100%').height('100%')
    .padding({ left: 8, right: 8, top: 12, bottom: 16 })
  }
}
