/**
 * 模块职责：基于北京时间（UTC+8）工作日/节假日高峰与空闲分时费率，计算单条助手回复的本轮预估 Token 成本（区分缓存命中、缓存未命中与输出），并提供矢量硬币图标与明细半模态面板组件。
 * 调用链与依赖：
 * - 上游由消息底部用量徽章（调用 `estimateNativeReplyBilling` 并渲染 `NativeCoinsOutlineIcon`）及点击弹出的 `NativeReplyBillingSheet` 调用，流式回复落库前通过 `resolveNativeBillingSource` 记录计费来源；
 * - 下游依赖 `NativeConversation.ets`、`NativeRequestUsage.ets`、`NativeLocation.ets` 与 `NativeSettings.ets`。
 * 核心约束：
 * 1. 历史计费源固化：仅当消息自身持久化的 `billingSource` 明确属于 `rankai`、`rankai-free` 或 `deepseek` 且模型具备已知 DeepSeek 费率档位时才展示预估金额，绝不拿当前切换后的服务商去反推旧消息价格。
 * 2. 分时计价对齐：北京时间周一至周五（扣除法定节假日，含调休补班日）09:00-12:00 与 14:00-18:00 为 `peak` 高峰费率，其余时段统一按 `off_peak` 半价空闲费率估算。
 */
import type { NativeConversationMessage } from './NativeConversation';
import type { NativeMessageUsage } from './NativeRequestUsage';
import { NativeLocale } from './NativeLocation';
import type { NativeSettings } from './NativeSettings';

/** 北京时间分时计费时段类型：高峰时段（`peak`）或空闲优惠时段（`off_peak`）。 */
export type NativeBillingPeriod = 'peak' | 'off_peak';
/** DeepSeek 系列模型计费档位：`flash`（含 chat/reasoner/v4.1-flash）或 `pro`（v4-pro）。 */
export type NativeBillingTier = 'flash' | 'pro';
/** 中国法定节假日/调休工作日日历判定结果。 */
export type NativeCalendarDayType = 'holiday' | 'workday' | null;
/** 根据北京时间 `YYYY-MM-DD` 键查询是否为法定节假日或调休补班日的外部解析回调。 */
export type NativeChinaCalendarResolver = (beijingDateKey: string) => NativeCalendarDayType;

/** 每百万 Token 的人民币单价表（输入缓存命中、输入缓存未命中、输出）。 */
export interface NativeTierPriceRates {
  cacheHit: number;
  cacheMiss: number;
  output: number;
}

/** 单条助手回复的分项 Token 用量、费率与预估人民币金额计算结果。 */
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
const BILLING_SOURCE_RANKAI_FREE: string = 'rankai-free';
export const BILLING_SOURCE_DEEPSEEK: string = 'deepseek';

const CONTEXT_WINDOW_TOKENS: number = 1_000_000;
const BEIJING_OFFSET_MS: number = 8 * 3600 * 1000;

const PEAK_FLASH_RATES: NativeTierPriceRates = { cacheHit: 0.04, cacheMiss: 2.0, output: 8.0 };
const PEAK_PRO_RATES: NativeTierPriceRates = { cacheHit: 0.3, cacheMiss: 9.0, output: 27.0 };
const OFF_PEAK_FLASH_RATES: NativeTierPriceRates = { cacheHit: 0.02, cacheMiss: 1.0, output: 4.0 };
const OFF_PEAK_PRO_RATES: NativeTierPriceRates = { cacheHit: 0.15, cacheMiss: 4.5, output: 13.5 };

// 北京时间，左闭右开。测试同时覆盖默认周末和调休日历。
const PEAK_MORNING_START_HOUR = 9;
const PEAK_MORNING_END_HOUR = 12;
const PEAK_AFTERNOON_START_HOUR = 14;
const PEAK_AFTERNOON_END_HOUR = 18;

let chinaCalendarResolver: NativeChinaCalendarResolver | null = null;

/** 注入中国法定节假日与调休补班日历解析器（未注入时默认按常规周末判定空闲时段）。 */
export function setNativeChinaCalendarResolver(resolver: NativeChinaCalendarResolver | null): void {
  chinaCalendarResolver = resolver;
}

function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

/**
 * 根据消息时间戳判定其对应的北京时间计费时段：法定工作日（排除节假日、包含调休补班周末）的 09:00-12:00 与 14:00-18:00 为 `'peak'`，其余时段为 `'off_peak'`。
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
  const isPeakHour = (hour >= PEAK_MORNING_START_HOUR && hour < PEAK_MORNING_END_HOUR) ||
    (hour >= PEAK_AFTERNOON_START_HOUR && hour < PEAK_AFTERNOON_END_HOUR);
  return isPeakHour ? 'peak' : 'off_peak';
}

function hasKnownDeepSeekPrice(model: string | undefined): boolean {
  return /^deepseek-(?:(?:v4(?:\.1)?-)?(?:flash|pro)|chat|reasoner)$/.test((model ?? '').trim().toLowerCase());
}

/** 根据模型标识解析对应的计费档位（`-pro` 模型为 `'pro'`，其余已知模型为 `'flash'`）。 */
export function resolveNativeBillingTier(model: string | undefined): NativeBillingTier {
  return hasKnownDeepSeekPrice(model) && (model ?? '').trim().toLowerCase().endsWith('-pro') ? 'pro' : 'flash';
}

/** 在发起请求时解析应持久化到助手消息上的计费渠道标识（不支持精确估算的第三方或 Gemini 渠道返回 `undefined`）。 */
export function resolveNativeBillingSource(
  settings: NativeSettings,
  usingRankAIFree: boolean,
  usingDeepSeekAccount: boolean,
  quotaMode?: string
): string | undefined {
  if (usingRankAIFree) {
    return quotaMode === 'unlimited' ? BILLING_SOURCE_RANKAI_FREE : BILLING_SOURCE_RANKAI;
  }
  if (usingDeepSeekAccount) return BILLING_SOURCE_DEEPSEEK;
  if (settings.protocol === 'gemini' || !hasKnownDeepSeekPrice(settings.model)) return undefined;
  const base = settings.baseUrl.trim().toLowerCase();
  if (/^https:\/\/api\.rankai\.rankchord\.com(?::443)?(?:\/|$)/.test(base)) return BILLING_SOURCE_RANKAI;
  if (/^https:\/\/api\.deepseek\.com(?::443)?(?:\/|$)/.test(base)) return BILLING_SOURCE_DEEPSEEK;
  return undefined;
}

/** 将人民币预估金额格式化为最多 8 位小数并剥离末尾冗余零的字符串。 */
export function formatBillingCny(amount: number): string {
  if (!Number.isFinite(amount) || amount <= 0) {
    return '0';
  }
  const fixed = amount.toFixed(8);
  const trimmed = fixed.replace(/\.?0+$/, '');
  return trimmed.length === 0 || trimmed === '-0' ? '0' : trimmed;
}

/** 将百万 Token 单价格式化为剥离尾零的可读字符串。 */
export function formatBillingUnitPrice(price: number): string {
  if (!Number.isFinite(price) || price === 0) {
    return '0';
  }
  const fixed = price.toFixed(6);
  const trimmed = fixed.replace(/\.?0+$/, '');
  return trimmed.length === 0 || trimmed === '-0' ? '0' : trimmed;
}

/** 将非负整数 Token 数量格式化为带千分位逗号（如 `12,345`）的字符串。 */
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

/** 按给定 Token 用量、模型名称、消息时间戳与免费标记计算详细的分项预估账单。 */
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

/** 为历史助手消息生成本轮费用预估快照（仅对记录了受支持 `billingSource` 与 `usage` 的消息生效，否则返回 `null`）。 */
// Never infer historical prices from the currently selected provider. Older RankAI
// records did not distinguish an unlimited session from a metered one.
export function estimateNativeReplyBilling(message: NativeConversationMessage): NativeBillingEstimate | null {
  if (!message.usage || !hasKnownDeepSeekPrice(message.model)) return null;
  const isFree = message.billingSource === BILLING_SOURCE_RANKAI_FREE;
  if (!isFree && message.billingSource !== BILLING_SOURCE_RANKAI &&
      message.billingSource !== BILLING_SOURCE_DEEPSEEK) return null;
  return calculateNativeReplyBilling(message.usage, message.model, message.createdAt, isFree);
}

/**
 * 基于 `Canvas` 2D 矢量路径绘制的三枚叠放硬币线框图标组件（1:1 还原 `IconCoinsOutline16`）。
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

/**
 * 单轮回复预估额度与缓存命中/未命中/输出分项计费明细半模态面板组件。
 */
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
            Text(this.isEn() ? 'Estimated Cost' : '本轮预估额度')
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
