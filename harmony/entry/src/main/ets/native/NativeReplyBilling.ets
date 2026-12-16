import type { NativeConversationMessage } from './NativeConversation';
import type { NativeMessageUsage } from './NativeRequestUsage';
import { NativeLocale } from './NativeLocation';
import { NativeSettings, RANKAI_MODEL } from './NativeSettings';

export type NativeBillingPeriod = 'peak' | 'off_peak';
export type NativeBillingTier = 'flash' | 'pro';
export type NativeCalendarDayType = 'holiday' | 'workday' | null;
export type NativeChinaCalendarResolver = (beijingDateKey: string) => NativeCalendarDayType;

export interface NativeTierPriceRates {
  cacheHit: number;
  cacheMiss: number;
  output: number;
}

export interface NativeBillingEstimate {
  tier: NativeBillingTier;
  period: NativeBillingPeriod;
  isFree: boolean;
  rates: NativeTierPriceRates;
  cacheHitTokens: number;
  cacheMissTokens: number;
  outputTokens: number;
  cacheHitCost: number;
  cacheMissCost: number;
  outputCost: number;
  totalCost: number;
  totalContextTokens: number;
  contextPercent: number;
}

export const BILLING_SOURCE_RANKAI: string = 'rankai';
export const BILLING_SOURCE_DEEPSEEK: string = 'deepseek';

const CONTEXT_WINDOW_TOKENS: number = 1_000_000;
const BEIJING_OFFSET_MS: number = 8 * 3600 * 1000;

const PEAK_FLASH_RATES: NativeTierPriceRates = { cacheHit: 0.04, cacheMiss: 2.0, output: 8.0 };
const PEAK_PRO_RATES: NativeTierPriceRates = { cacheHit: 0.3, cacheMiss: 9.0, output: 27.0 };
const OFF_PEAK_FLASH_RATES: NativeTierPriceRates = { cacheHit: 0.02, cacheMiss: 1.0, output: 4.0 };
const OFF_PEAK_PRO_RATES: NativeTierPriceRates = { cacheHit: 0.15, cacheMiss: 4.5, output: 13.5 };

let chinaCalendarResolver: NativeChinaCalendarResolver | null = null;

export function setNativeChinaCalendarResolver(resolver: NativeChinaCalendarResolver | null): void {
  chinaCalendarResolver = resolver;
}

function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

/**
 * Beijing time (UTC+8):
 * Mon-Fri (excluding China holidays) 09:00-12:00 and 14:00-18:00 -> 'peak';
 * all other times (nights, weekends, China holidays) -> 'off_peak'.
 */
export function getNativeBillingPeriod(timestampMs: number): NativeBillingPeriod {
  const bjt = new Date(timestampMs + BEIJING_OFFSET_MS);
  const year = bjt.getUTCFullYear();
  const month = bjt.getUTCMonth() + 1;
  const day = bjt.getUTCDate();
  const dateKey = `${year}-${pad2(month)}-${pad2(day)}`;

  const calendarDay: NativeCalendarDayType = chinaCalendarResolver ? chinaCalendarResolver(dateKey) : null;
  if (calendarDay === 'holiday') {
    return 'off_peak';
  }

  const dayOfWeek = bjt.getUTCDay(); // 0 = Sun, 6 = Sat
  const isWeekend = dayOfWeek === 0 || dayOfWeek === 6;
  if (isWeekend && calendarDay !== 'workday') {
    return 'off_peak';
  }

  const hour = bjt.getUTCHours();
  const isPeakHour = (hour >= 9 && hour < 12) || (hour >= 14 && hour < 18);
  return isPeakHour ? 'peak' : 'off_peak';
}

export function resolveNativeBillingTier(model: string | undefined): NativeBillingTier {
  const normalized = (model ?? '').trim().toLowerCase();
  return normalized.includes('pro') ? 'pro' : 'flash';
}

export function isNativeBillingSupported(
  settings: NativeSettings,
  usingRankAIFree: boolean,
  usingDeepSeekAccount: boolean
): boolean {
  if (usingDeepSeekAccount || usingRankAIFree) {
    return true;
  }
  if (settings.protocol === 'gemini') {
    return false;
  }
  const baseUrl = settings.baseUrl.trim().toLowerCase();
  return baseUrl.length === 0 || baseUrl.includes('deepseek.com');
}

export function resolveNativeBillingSource(
  settings: NativeSettings,
  usingRankAIFree: boolean,
  usingDeepSeekAccount: boolean
): string | undefined {
  if (usingRankAIFree) {
    return BILLING_SOURCE_RANKAI;
  }
  if (isNativeBillingSupported(settings, usingRankAIFree, usingDeepSeekAccount)) {
    return BILLING_SOURCE_DEEPSEEK;
  }
  return undefined;
}

export function formatBillingCny(amount: number): string {
  if (!Number.isFinite(amount) || amount <= 0) {
    return '0';
  }
  const fixed = amount.toFixed(8);
  const trimmed = fixed.replace(/\.?0+$/, '');
  return trimmed.length === 0 || trimmed === '-0' ? '0' : trimmed;
}

export function formatBillingUnitPrice(price: number): string {
  if (!Number.isFinite(price) || price === 0) {
    return '0';
  }
  const fixed = price.toFixed(6);
  const trimmed = fixed.replace(/\.?0+$/, '');
  return trimmed.length === 0 || trimmed === '-0' ? '0' : trimmed;
}

export function formatBillingTokenCount(tokens: number): string {
  const safe = Math.max(0, Math.round(tokens));
  const raw = `${safe}`;
  let out = '';
  let count = 0;
  for (let i = raw.length - 1; i >= 0; i--) {
    if (count > 0 && count % 3 === 0) {
      out = `,${out}`;
    }
    out = `${raw.charAt(i)}${out}`;
    count++;
  }
  return out;
}

export function calculateNativeReplyBilling(
  usage: NativeMessageUsage,
  model: string | undefined,
  timestampMs: number,
  isFree: boolean
): NativeBillingEstimate {
  const tier = resolveNativeBillingTier(model);
  const period = getNativeBillingPeriod(timestampMs);
  const rates: NativeTierPriceRates = period === 'peak'
    ? (tier === 'pro' ? PEAK_PRO_RATES : PEAK_FLASH_RATES)
    : (tier === 'pro' ? OFF_PEAK_PRO_RATES : OFF_PEAK_FLASH_RATES);

  const cacheHitTokens = Math.max(0, usage.cachedInputTokens ?? 0);
  const totalInputTokens = Math.max(0, Math.max(usage.inputTokens ?? 0, cacheHitTokens));
  const cacheMissTokens = Math.max(0, totalInputTokens - cacheHitTokens);
  const outputTokens = Math.max(0, usage.outputTokens ?? 0);

  const cacheHitCost = (cacheHitTokens / 1_000_000) * rates.cacheHit;
  const cacheMissCost = (cacheMissTokens / 1_000_000) * rates.cacheMiss;
  const outputCost = (outputTokens / 1_000_000) * rates.output;
  const totalCost = cacheHitCost + cacheMissCost + outputCost;

  const totalContextTokens = (usage.lastRequestInputTokens ?? totalInputTokens) +
    (usage.lastRequestOutputTokens ?? outputTokens);
  const contextPercent = Math.max(0, Math.min(100, Math.round((totalContextTokens / CONTEXT_WINDOW_TOKENS) * 100)));

  return {
    tier,
    period,
    isFree,
    rates,
    cacheHitTokens,
    cacheMissTokens,
    outputTokens,
    cacheHitCost,
    cacheMissCost,
    outputCost,
    totalCost,
    totalContextTokens,
    contextPercent,
  };
}

export function estimateNativeReplyBilling(
  message: NativeConversationMessage,
  settings: NativeSettings,
  usingRankAIFree: boolean,
  usingDeepSeekAccount: boolean
): NativeBillingEstimate | null {
  const usage = message.usage;
  if (!usage) {
    return null;
  }
  const supported = message.billingSource === BILLING_SOURCE_RANKAI ||
    message.billingSource === BILLING_SOURCE_DEEPSEEK ||
    isNativeBillingSupported(settings, usingRankAIFree, usingDeepSeekAccount);
  if (!supported) {
    return null;
  }
  const isFree = message.billingSource === BILLING_SOURCE_RANKAI;
  const fallbackModel = usingDeepSeekAccount
    ? 'deepseek-flash'
    : (usingRankAIFree ? RANKAI_MODEL : settings.model);
  const resolvedModel = message.model && message.model.trim().length > 0 ? message.model : fallbackModel;
  return calculateNativeReplyBilling(usage, resolvedModel, message.createdAt, isFree);
}

/**
 * Exact 1:1 vector rendition of `IconCoinsOutline16` (16x16 stacked 3-coin cylinder outline).
 */
@Component
export struct NativeCoinsOutlineIcon {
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

    // Top ellipse: cx=8, cy=4, rx=5.25, ry=2.1
    this.ctx.beginPath();
    this.ctx.ellipse(8.0 * sx, 4.0 * sy, 5.25 * sx, 2.1 * sy, 0, 0, Math.PI * 2);
    this.ctx.stroke();

    // Middle coin wall
    this.ctx.beginPath();
    this.ctx.moveTo(2.75 * sx, 4.0 * sy);
    this.ctx.lineTo(2.75 * sx, 8.0 * sy);
    this.ctx.bezierCurveTo(2.75 * sx, 9.16 * sy, 5.1 * sx, 10.1 * sy, 8.0 * sx, 10.1 * sy);
    this.ctx.bezierCurveTo(10.9 * sx, 10.1 * sy, 13.25 * sx, 9.16 * sy, 13.25 * sx, 8.0 * sy);
    this.ctx.lineTo(13.25 * sx, 4.0 * sy);
    this.ctx.stroke();

    // Bottom coin wall
    this.ctx.beginPath();
    this.ctx.moveTo(2.75 * sx, 8.0 * sy);
    this.ctx.lineTo(2.75 * sx, 12.0 * sy);
    this.ctx.bezierCurveTo(2.75 * sx, 13.16 * sy, 5.1 * sx, 14.1 * sy, 8.0 * sx, 14.1 * sy);
    this.ctx.bezierCurveTo(10.9 * sx, 14.1 * sy, 13.25 * sx, 13.16 * sy, 13.25 * sx, 12.0 * sy);
    this.ctx.lineTo(13.25 * sx, 8.0 * sy);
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

const DEFAULT_BILLING_ESTIMATE: NativeBillingEstimate = {
  tier: 'flash',
  period: 'peak',
  isFree: false,
  rates: PEAK_FLASH_RATES,
  cacheHitTokens: 0,
  cacheMissTokens: 0,
  outputTokens: 0,
  cacheHitCost: 0,
  cacheMissCost: 0,
  outputCost: 0,
  totalCost: 0,
  totalContextTokens: 0,
  contextPercent: 0,
};

@Component
export struct NativeReplyBillingSheet {
  @Prop @Watch('drawContextRing') estimate: NativeBillingEstimate = DEFAULT_BILLING_ESTIMATE;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1.0;
  @Prop @Watch('drawContextRing') dark: boolean = false;
  onClose: () => void = () => {};

  private readonly ringSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly ringCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.ringSettings);
  private ringReady: boolean = false;

  private isEn(): boolean {
    return this.locale === 'en-US';
  }

  private fs(base: number): number {
    return base * Math.max(0.75, Math.min(1.5, this.fontScale));
  }

  private drawContextRing(): void {
    if (!this.ringReady) {
      return;
    }
    const w = this.ringCtx.width;
    const h = this.ringCtx.height;
    if (w <= 0 || h <= 0) {
      return;
    }
    this.ringCtx.clearRect(0, 0, w, h);
    const strokeW = 1.6;
    const cx = w / 2.0;
    const cy = h / 2.0;
    const radius = Math.max(2, Math.min(w, h) / 2.0 - strokeW);

    this.ringCtx.beginPath();
    this.ringCtx.arc(cx, cy, radius, 0, Math.PI * 2);
    this.ringCtx.strokeStyle = this.dark ? '#33FFFFFF' : '#170F172A';
    this.ringCtx.lineWidth = strokeW;
    this.ringCtx.stroke();

    const fraction = Math.max(0.02, Math.min(1.0, this.estimate.contextPercent / 100.0));
    this.ringCtx.beginPath();
    this.ringCtx.arc(cx, cy, radius, -Math.PI / 2, -Math.PI / 2 + Math.PI * 2 * fraction);
    this.ringCtx.strokeStyle = this.dark ? '#5686FE' : '#3964FE';
    this.ringCtx.lineWidth = strokeW;
    this.ringCtx.lineCap = 'round';
    this.ringCtx.stroke();
  }

  @Builder
  private metricRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(this.fs(13))
        .fontColor($r('app.color.native_chat_action'))
      Blank().layoutWeight(1)
      Text(value)
        .fontSize(this.fs(13))
        .fontColor($r('app.color.native_chat_primary'))
        .textAlign(TextAlign.End)
        .margin({ left: 10 })
    }
    .width('100%')
  }

  @Builder
  private breakdownSection(
    title: string,
    subtitle: string,
    unitPrice: string,
    tokenCount: string,
    costText: string
  ) {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text(title)
          .fontSize(this.fs(14))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
        if (subtitle.length > 0) {
          Text(subtitle)
            .fontSize(this.fs(12))
            .fontColor($r('app.color.native_chat_action'))
        }
      }
      .constraintSize({ minWidth: 72 })
      .alignItems(HorizontalAlign.Start)

      Column({ space: 6 }) {
        this.metricRow(this.isEn() ? 'Rate' : '单价', unitPrice)
        this.metricRow(this.isEn() ? 'Usage' : '用量', tokenCount)
        this.metricRow(this.isEn() ? 'Cost' : '金额', costText)
      }
      .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding({ top: 12, bottom: 12 })
  }

  build() {
    Scroll() {
      Column() {
        // Drag handle pill
        Row() {
          Column()
            .width(36)
            .height(4)
            .borderRadius(2)
            .backgroundColor($r('app.color.native_chat_stroke'))
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .padding({ top: 10, bottom: 14 })

        // Header row: coins icon + title + optional Free badge | total cost
        Row({ space: 8 }) {
          Row({ space: 6 }) {
            NativeCoinsOutlineIcon({
              iconColor: this.dark ? '#F9FAFB' : '#0F1115',
              iconSize: 16,
            })
            Text(this.isEn() ? 'Reply Cost' : '本轮消耗额度')
              .fontSize(this.fs(15))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_primary'))
            if (this.estimate.isFree) {
              Text(this.isEn() ? 'Free' : '免费')
                .fontSize(this.fs(11))
                .fontWeight(FontWeight.Medium)
                .fontColor(this.dark ? '#34D399' : '#059669')
                .backgroundColor(this.dark ? '#2E34D399' : '#2410B981')
                .borderRadius(5)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            }
          }
          .alignItems(VerticalAlign.Center)

          Blank().layoutWeight(1)

          Text(`${formatBillingCny(this.estimate.totalCost)} ${this.isEn() ? 'CNY' : '元'}`)
            .fontSize(this.fs(17))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary'))
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        // Period + tier subtitle
        Text(this.isEn()
          ? `Estimated at ${this.estimate.period === 'peak' ? 'Peak' : 'Off-peak'} rate · ${this.estimate.tier === 'pro' ? 'deepseek-v4-pro' : 'deepseek-v4.1-flash'}`
          : `按「${this.estimate.period === 'peak' ? '高峰时段' : '空闲时段'}」价格估算 · ${this.estimate.tier === 'pro' ? 'deepseek-v4-pro' : 'deepseek-v4.1-flash'}`)
          .width('100%')
          .fontSize(this.fs(12))
          .fontColor($r('app.color.native_chat_action'))
          .margin({ top: 6 })

        // 3-section breakdown card
        Column() {
          this.breakdownSection(
            this.isEn() ? 'Total input' : '累计输入',
            this.isEn() ? 'Cache hit' : '缓存命中',
            `${formatBillingUnitPrice(this.estimate.rates.cacheHit)} ${this.isEn() ? 'CNY / 1M tokens' : '元 / 百万 tokens'}`,
            `${formatBillingTokenCount(this.estimate.cacheHitTokens)} tokens`,
            `${formatBillingCny(this.estimate.cacheHitCost)} ${this.isEn() ? 'CNY' : '元'}`
          )
          Divider().color($r('app.color.native_chat_stroke')).strokeWidth(0.75)
          this.breakdownSection(
            this.isEn() ? 'Total input' : '累计输入',
            this.isEn() ? 'Cache miss' : '缓存未命中',
            `${formatBillingUnitPrice(this.estimate.rates.cacheMiss)} ${this.isEn() ? 'CNY / 1M tokens' : '元 / 百万 tokens'}`,
            `${formatBillingTokenCount(this.estimate.cacheMissTokens)} tokens`,
            `${formatBillingCny(this.estimate.cacheMissCost)} ${this.isEn() ? 'CNY' : '元'}`
          )
          Divider().color($r('app.color.native_chat_stroke')).strokeWidth(0.75)
          this.breakdownSection(
            this.isEn() ? 'Total output' : '累计输出',
            '',
            `${formatBillingUnitPrice(this.estimate.rates.output)} ${this.isEn() ? 'CNY / 1M tokens' : '元 / 百万 tokens'}`,
            `${formatBillingTokenCount(this.estimate.outputTokens)} tokens`,
            `${formatBillingCny(this.estimate.outputCost)} ${this.isEn() ? 'CNY' : '元'}`
          )
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 6, bottom: 6 })
        .margin({ top: 16 })
        .borderRadius(14)
        .backgroundColor(this.dark ? $r('app.color.native_chat_surface') : '#07000000')
        .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })

        // Context window progress footer
        Row({ space: 6 }) {
          Canvas(this.ringCtx)
            .width(14)
            .height(14)
            .onReady(() => {
              this.ringReady = true;
              this.drawContextRing();
            })
          Text(this.isEn()
            ? (this.estimate.totalContextTokens > 0 ? `Last reported main request · ${this.estimate.contextPercent}%` : 'Main request usage unavailable')
            : (this.estimate.totalContextTokens > 0 ? `最近一次主请求输入及输出占用 ${this.estimate.contextPercent}%` : '主请求未报告用量'))
            .fontSize(this.fs(12))
            .fontColor($r('app.color.native_chat_action'))
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .margin({ top: 16, bottom: 20 })
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 16 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
  }
}
