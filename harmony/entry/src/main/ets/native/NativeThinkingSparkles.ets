/**
 * 模块职责：提供 120fps 原生 Canvas 三星呼吸倾斜思考徽标组件（`NativeThinkingSparkles`）与低开销活动状态微光文本组件（`NativeActivityShimmerText`）。
 * 调用链与依赖：上游由聊天气泡思考等待行、`NativeToolTimelinePanel` 推理折叠头及活动状态栏挂载；下游依赖 `@kit.ArkGraphics2D`（`displaySync`）、`@kit.AbilityKit` 与 `./NativeDevicePerf`。
 * 核心约束：
 * 1. 采用全局墙钟取模相位（`44800ms` = 10 倍倾斜周期 = 20 倍呼吸周期），确保首 Token 到达前等待行与推理折叠面板接力切换时动画相位无缝衔接、无跳帧。
 * 2. 严格零空闲 CPU 占用：当 `animating` 变为 `false` 时，在 220ms 呼气收敛至静止权重（`activeWeight <= 0.0001`）后立即停止并注销 `DisplaySync` / 降级定时器；`NativeActivityShimmerText` 同样仅在 `shimmering === true` 期间挂载脉冲定时器。
 * 3. 低性能设备自动将期望帧率降至 30fps（`min: 20, max: 60`）并限制最小重绘间隔 28ms。
 */
import { displaySync } from '@kit.ArkGraphics2D';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { isHarmonyLowPerfDevice } from './NativeDevicePerf';

interface SparkleSpec {
  viewX: number;
  viewY: number;
  radius: number;
  useSubColor: boolean;
  breatheNegDelaySec: number;
  tiltNegDelaySec: number;
  tiltStartDeg: number;
  tiltMidDeg: number;
}

const VIEWBOX_MIN_X = 10;
const VIEWBOX_MIN_Y = 12;
const VIEWBOX_SIZE = 100;

const BREATHE_PERIOD_SEC = 2.24;
const TILT_PERIOD_SEC = 4.48;
const CLOCK_MODULO_MS = 44800; // 10x tilt = 20x breathe

const BREATHE_MIN_SCALE = 0.68;
const BREATHE_MAX_SCALE = 1.10;
const BREATHE_MIN_ALPHA = 0.45;
const BREATHE_MAX_ALPHA = 0.97;

const REST_SCALE = 0.95;
const REST_ALPHA = 0.92;

const SPARKLE_MAIN_LIGHT = '#3964FE';
const SPARKLE_MAIN_DARK = '#679EFE';
const SPARKLE_SUB_CYAN = '#38BDF8';
const SPARKLE_MUTED_LIGHT = '#8A9099';
const SPARKLE_MUTED_DARK = '#8A9099';

const SPARKLE_SPECS: SparkleSpec[] = [
  // 1. 主星（左下大星）
  {
    viewX: 49,
    viewY: 67,
    radius: 31,
    useSubColor: false,
    breatheNegDelaySec: 0,
    tiltNegDelaySec: 0,
    tiltStartDeg: -9,
    tiltMidDeg: 9,
  },
  // 2. 副星（右上中星）
  {
    viewX: 83,
    viewY: 41,
    radius: 18,
    useSubColor: true,
    breatheNegDelaySec: 1.60,
    tiltNegDelaySec: 1.28,
    tiltStartDeg: 12,
    tiltMidDeg: -12,
  },
  // 3. 伴星（右下小星）
  {
    viewX: 85,
    viewY: 81,
    radius: 12,
    useSubColor: false,
    breatheNegDelaySec: 0.99,
    tiltNegDelaySec: 2.50,
    tiltStartDeg: -14,
    tiltMidDeg: 14,
  },
];

function sampleCubicAxis(t: number, p1: number, p2: number): number {
  const u = 1 - t;
  return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t;
}

function sampleCubicDerivative(t: number, p1: number, p2: number): number {
  const u = 1 - t;
  return 3 * u * u * p1 + 6 * u * t * (p2 - p1) + 3 * t * t * (1 - p2);
}

function evalCubicBezier(x: number, x1: number, y1: number, x2: number, y2: number): number {
  if (x <= 0) return 0;
  if (x >= 1) return 1;
  let t = x;
  for (let i = 0; i < 6; i++) {
    const err = sampleCubicAxis(t, x1, x2) - x;
    const deriv = sampleCubicDerivative(t, x1, x2);
    if (Math.abs(err) < 1e-5 || Math.abs(deriv) < 1e-6) break;
    t = Math.max(0, Math.min(1, t - err / deriv));
  }
  return sampleCubicAxis(t, y1, y2);
}

function evalPingPong(elapsedSec: number, negDelaySec: number, periodSec: number,
  x1: number, y1: number, x2: number, y2: number): number {
  const raw = ((elapsedSec + negDelaySec) % periodSec + periodSec) % periodSec;
  const phase = raw / periodSec;
  if (phase <= 0.5) {
    return evalCubicBezier(phase * 2, x1, y1, x2, y2);
  }
  return 1 - evalCubicBezier((phase - 0.5) * 2, x1, y1, x2, y2);
}

function currentSparkleClockSec(nowMs: number): number {
  return (((nowMs % CLOCK_MODULO_MS) + CLOCK_MODULO_MS) % CLOCK_MODULO_MS) / 1000;
}

/**
 * 原生 120fps 三星 AI 思考徽标组件（1:1 移植自 `NuwaThinkingSparkles`）：
 * - 基于墙钟取模相位（44.8s = 10x 倾斜 / 20x 呼吸）实现等待行与思考折叠头之间的无感动画接力；
 * - `animating` 置为 `false` 后经 220ms 平滑收敛即刻退出 `DisplaySync` / 定时器循环，静止态零 CPU 消耗。
 */
@Component
export struct NativeThinkingSparkles {
  @Prop @Watch('onAnimatingChange') animating: boolean = false;
  @Prop iconSize: number = 20;
  @Prop @Watch('onAppearanceChange') muted: boolean = false;
  @Prop @Watch('onAppearanceChange') dark: boolean = false;
  @Prop mainColor: string = '';
  @Prop subColor: string = '';

  private readonly ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private ready: boolean = false;
  private mounted: boolean = false;
  private activeWeight: number = 0;
  private lastFrameMs: number = 0;
  private lastDrawMs: number = 0;
  private vsync?: displaySync.DisplaySync;
  private fallbackTimer: number = -1;
  private resolvedDark: boolean = false;

  aboutToAppear(): void {
    this.mounted = true;
    this.activeWeight = this.animating ? 1 : 0;
    this.detectColorMode();
    if (this.animating) {
      this.startLoop();
    }
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.ready = false;
    this.stopLoop();
  }

  private detectColorMode(): void {
    if (this.dark) {
      this.resolvedDark = true;
      return;
    }
    try {
      const host = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
      this.resolvedDark = host?.config?.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch {
      this.resolvedDark = false;
    }
  }

  private onAppearanceChange(): void {
    if (!this.mounted) return;
    this.detectColorMode();
    this.drawFrame(Date.now());
  }

  private onAnimatingChange(): void {
    if (!this.mounted) return;
    if (this.animating) {
      this.startLoop();
    } else if (this.activeWeight > 0) {
      // Keep running until the 220ms exhale finishes, then stopLoop() automatically.
      this.startLoop();
    } else {
      this.stopLoop();
      this.drawFrame(Date.now());
    }
  }

  private startLoop(): void {
    if (this.vsync || this.fallbackTimer >= 0) return;
    this.lastFrameMs = Date.now();
    this.lastDrawMs = 0;
    const lowPerf = isHarmonyLowPerfDevice();
    try {
      const sync = displaySync.create();
      sync.setExpectedFrameRateRange({ expected: lowPerf ? 30 : 120, min: lowPerf ? 20 : 30, max: lowPerf ? 60 : 120 });
      sync.on('frame', (_info: displaySync.IntervalInfo): void => {
        this.stepFrame();
      });
      sync.start();
      this.vsync = sync;
      return;
    } catch {
      // Fallback to timer on restricted hosts / previewers.
    }
    this.fallbackTimer = setInterval((): void => {
      this.stepFrame();
    }, lowPerf ? 33 : 16);
  }

  private stopLoop(): void {
    if (this.vsync) {
      try {
        this.vsync.stop();
        this.vsync.off('frame');
      } catch {
        // Ignore teardown errors.
      }
      this.vsync = undefined;
    }
    if (this.fallbackTimer >= 0) {
      clearInterval(this.fallbackTimer);
      this.fallbackTimer = -1;
    }
  }

  private stepFrame(): void {
    if (!this.mounted) {
      this.stopLoop();
      return;
    }
    const now = Date.now();
    if (isHarmonyLowPerfDevice() && this.lastDrawMs > 0 && (now - this.lastDrawMs) < 28 &&
      (this.animating || this.activeWeight > 0.05)) {
      return;
    }
    const dtSec = Math.max(0.004, Math.min(0.08, (now - this.lastFrameMs) / 1000));
    this.lastFrameMs = now;
    this.lastDrawMs = now;

    if (this.animating) {
      if (this.activeWeight < 1) {
        this.activeWeight = Math.min(1, this.activeWeight + dtSec / 0.18);
      }
    } else {
      this.activeWeight = Math.max(0, this.activeWeight - dtSec / 0.22);
    }

    this.drawFrame(now);

    if (!this.animating && this.activeWeight <= 0.0001) {
      this.activeWeight = 0;
      this.stopLoop();
    }
  }

  private resolvedMainColor(): string {
    if (this.muted) return this.resolvedDark ? SPARKLE_MUTED_DARK : SPARKLE_MUTED_LIGHT;
    if (this.mainColor) return this.mainColor;
    return this.resolvedDark ? SPARKLE_MAIN_DARK : SPARKLE_MAIN_LIGHT;
  }

  private resolvedSubColor(): string {
    if (this.muted) return this.resolvedDark ? SPARKLE_MUTED_DARK : SPARKLE_MUTED_LIGHT;
    if (this.subColor) return this.subColor;
    return SPARKLE_SUB_CYAN;
  }

  private drawFrame(nowMs: number): void {
    if (!this.ready) return;
    const size = this.iconSize;
    const ctx = this.ctx;
    ctx.clearRect(0, 0, size, size);

    const viewScale = size / VIEWBOX_SIZE;
    const t = currentSparkleClockSec(nowMs);
    const aw = this.activeWeight;
    const w = aw * aw * (3 - 2 * aw);
    const mainFill = this.resolvedMainColor();
    const subFill = this.resolvedSubColor();

    for (let i = 0; i < SPARKLE_SPECS.length; i++) {
      const spec = SPARKLE_SPECS[i];
      let scaleFactor = REST_SCALE;
      let alpha = REST_ALPHA;
      let degrees = 0;
      if (w > 0.0001) {
        const breathe = evalPingPong(t, spec.breatheNegDelaySec, BREATHE_PERIOD_SEC, 0.45, 0, 0.55, 1);
        const tilt = evalPingPong(t, spec.tiltNegDelaySec, TILT_PERIOD_SEC, 0.42, 0, 0.58, 1);
        const animScale = BREATHE_MIN_SCALE + (BREATHE_MAX_SCALE - BREATHE_MIN_SCALE) * breathe;
        const animAlpha = BREATHE_MIN_ALPHA + (BREATHE_MAX_ALPHA - BREATHE_MIN_ALPHA) * breathe;
        const animDeg = spec.tiltStartDeg + (spec.tiltMidDeg - spec.tiltStartDeg) * tilt;
        scaleFactor = REST_SCALE + (animScale - REST_SCALE) * w;
        alpha = REST_ALPHA + (animAlpha - REST_ALPHA) * w;
        degrees = animDeg * w;
      }

      if (this.muted && spec.useSubColor) {
        alpha *= 0.78;
      }

      const cx = (spec.viewX - VIEWBOX_MIN_X) * viewScale;
      const cy = (spec.viewY - VIEWBOX_MIN_Y) * viewScale;
      const r = spec.radius * scaleFactor * viewScale;
      const k = r * 0.21;

      ctx.save();
      ctx.globalAlpha = Math.max(0, Math.min(1, alpha));
      ctx.translate(cx, cy);
      if (degrees !== 0) {
        ctx.rotate((degrees * Math.PI) / 180);
      }
      ctx.beginPath();
      ctx.moveTo(0, -r);
      ctx.quadraticCurveTo(k, -k, r, 0);
      ctx.quadraticCurveTo(k, k, 0, r);
      ctx.quadraticCurveTo(-k, k, -r, 0);
      ctx.quadraticCurveTo(-k, -k, 0, -r);
      ctx.closePath();
      ctx.fillStyle = spec.useSubColor ? subFill : mainFill;
      ctx.fill();
      ctx.restore();
    }
  }

  build() {
    Canvas(this.ctx)
      .width(this.iconSize)
      .height(this.iconSize)
      .hitTestBehavior(HitTestMode.None)
      .accessibilityLevel('no')
      .onReady((): void => {
        this.ready = true;
        this.detectColorMode();
        this.drawFrame(Date.now());
      })
  }
}

/**
 * 面向“正在思考”/“正在搜索”/“正在浏览网页”等状态提示的轻量级呼吸微光文本组件。
 * 仅在 `shimmering === true` 时运行透明度脉冲定时器，静止态无任何后台计时开销。
 */
@Component
export struct NativeActivityShimmerText {
  @Prop text: string = '';
  @Prop @Watch('onShimmerChange') shimmering: boolean = false;
  @Prop fontSize: number = 15;
  @Prop fontWeight: FontWeight = FontWeight.Medium;
  @State private pulseBright: boolean = false;
  private pulseTimer: number = -1;

  aboutToAppear(): void {
    this.syncPulse();
  }

  aboutToDisappear(): void {
    this.stopPulse();
  }

  private onShimmerChange(): void {
    this.syncPulse();
  }

  private syncPulse(): void {
    if (this.shimmering) {
      if (this.pulseTimer < 0) {
        this.pulseBright = true;
        this.pulseTimer = setInterval((): void => {
          this.pulseBright = !this.pulseBright;
        }, 720);
      }
    } else {
      this.stopPulse();
      this.pulseBright = false;
    }
  }

  private stopPulse(): void {
    if (this.pulseTimer >= 0) {
      clearInterval(this.pulseTimer);
      this.pulseTimer = -1;
    }
  }

  build() {
    Text(this.text)
      .fontSize(this.fontSize)
      .fontWeight(this.fontWeight)
      .fontColor($r('app.color.native_chat_secondary'))
      .opacity(this.shimmering ? (this.pulseBright ? 1.0 : 0.56) : 1.0)
      .animation({ duration: 680, curve: Curve.EaseInOut })
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
  }
}
