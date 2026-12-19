/**
 * 模块职责：驱动 `NativeMathRendererHost` WebView 生命周期与单步公式 JS 光栅化轮询会话（`NativeMathRenderSession`）。
 * 调用链与依赖：上游由 `NativeMathRendererHost.ets` 构造并转发页面加载/错误事件；下游消费 `NativeMathRenderQueue.ets` 队列并通过注入的 `evaluate` 调用 `window.NuwaMath.begin/take`。
 * 核心约束：
 * 1. 世代隔离与超时自愈：每次挂载分配单调递增的 `epoch`；宿主页面加载限时 8000ms（`HOST_TIMEOUT`），单条公式渲染限时 4000ms（`FORMULA_TIMEOUT`）。卡死的 `runJavaScript` 回调因 `epoch` 失配被自动丢弃，不会阻塞下一代 WebView 继续消费队列。
 * 2. 连续崩溃熔断：同一批队列若连续发生 2 次宿主崩溃/超时（`failures >= 2`），立即调用 `closeNativeMathJobs()` 快速失败排空，避免无限重启 WebView。
 */
import { util } from '@kit.ArkTS';
import {
  closeNativeMathJobs, completeNativeMathJob, NativeMathPicture, NativeMathPictureJob, nextNativeMathJob,
  hasWaitingNativeMathJobs, subscribeNativeMathHost,
} from './NativeMathRenderQueue';

const HOST_TIMEOUT = 8000;
const FORMULA_TIMEOUT = 4000;

interface FormulaPoll {
  pending: boolean;
  picture: NativeMathPicture | null;
}

function scriptString(result: string): string {
  const text = result.trim();
  return text.startsWith('"') ? JSON.parse(text) as string : text;
}

function readPicture(result: string): FormulaPoll {
  const value = scriptString(result);
  if (value === 'pending') return { pending: true, picture: null };
  if (value === 'invalid') return { pending: false, picture: null };
  const picture = JSON.parse(value) as NativeMathPicture;
  if (!picture || typeof picture.png !== 'string' || picture.png.length > 260000 ||
    !/^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(picture.png) ||
    !Number.isInteger(picture.width) || picture.width <= 0 || picture.width > 2800 ||
    !Number.isInteger(picture.height) || picture.height <= 0 || picture.height > 1000 ||
    !Number.isFinite(picture.depth) || picture.depth < 0 || picture.depth > picture.height) {
    return { pending: false, picture: null };
  }
  return { pending: false, picture };
}


/**
 * 离线数学公式 WebView 渲染会话状态机。
 */
// The WebView can be reclaimed independently of the chat page. Each callback and
// Promise continuation belongs to one mount. A wedged runJavaScript must not
// prevent the next mount from draining the remaining queue.
export class NativeMathRenderSession {
  private readonly mount: (epoch: number) => void;
  private readonly evaluate: (script: string) => Promise<string>;
  private unsubscribe?: () => void;
  private epoch: number = 0;
  private mounted: boolean = false;
  private ready: boolean = false;
  private active?: NativeMathPictureJob;
  private failures: number = 0;
  private timer: number = -1;
  private idleTimer: number = -1;

  constructor(mount: (epoch: number) => void, evaluate: (script: string) => Promise<string>) {
    this.mount = mount;
    this.evaluate = evaluate;
  }

  start(): void {
    if (this.unsubscribe) return;
    this.failures = 0;
    this.unsubscribe = subscribeNativeMathHost(() => { this.wake(); });
  }

  stop(): void {
    this.unsubscribe?.();
    this.unsubscribe = undefined;
    this.reset();
  }

  private reset(): void {
    clearTimeout(this.timer);
    if (this.idleTimer >= 0) clearTimeout(this.idleTimer);
    this.idleTimer = -1;
    this.epoch++;
    this.mounted = false;
    this.ready = false;
    this.active = undefined;
    this.mount(-1);
  }

  canLoad(epoch: number): boolean {
    return this.mounted && this.epoch === epoch && !this.ready;
  }

  loaded(epoch: number): void {
    if (!this.canLoad(epoch)) return;
    clearTimeout(this.timer);
    this.ready = true;
    this.wake();
  }

  failed(epoch: number): void {
    if (!this.mounted || epoch !== this.epoch) return;
    if (this.active) completeNativeMathJob(this.active, null, false);
    this.reset();
    if (!hasWaitingNativeMathJobs()) {
      this.failures = 0;
    } else if (++this.failures >= 2) {
      this.failures = 0;
      closeNativeMathJobs();
    } else {
      this.wake();
    }
  }

  private armIdleRelease(): void {
    if (this.idleTimer >= 0) clearTimeout(this.idleTimer);
    this.idleTimer = setTimeout((): void => {
      this.idleTimer = -1;
      if (!hasWaitingNativeMathJobs() && !this.active) this.reset();
    }, 8000);
  }

  private wake(): void {
    if (this.idleTimer >= 0) {
      clearTimeout(this.idleTimer);
      this.idleTimer = -1;
    }
    if (!hasWaitingNativeMathJobs()) {
      if (this.mounted && !this.active) this.armIdleRelease();
      return;
    }
    if (!this.mounted) {
      const epoch = ++this.epoch;
      this.mounted = true;
      this.timer = setTimeout(() => { this.failed(epoch); }, HOST_TIMEOUT);
      try {
        this.mount(epoch);
      } catch {
        this.failed(epoch);
      }
      return;
    }
    if (!this.ready || this.active) return;
    const job = nextNativeMathJob();
    if (!job) return;
    this.active = job;
    void this.run(job, this.epoch);
  }

  private async run(job: NativeMathPictureJob, epoch: number): Promise<void> {
    this.timer = setTimeout(() => { this.failed(epoch); }, FORMULA_TIMEOUT);
    try {
      const picture = await this.render(job, epoch);
      if (this.epoch !== epoch || this.active !== job) return;
      clearTimeout(this.timer);
      completeNativeMathJob(job, picture, true);
      this.active = undefined;
      this.failures = 0;
      this.wake();
    } catch {
      this.failed(epoch);
    }
  }

  private async render(job: NativeMathPictureJob, epoch: number): Promise<NativeMathPicture | null> {
    const source = new util.TextEncoder().encodeInto(JSON.stringify(job.request));
    const payload = new util.Base64Helper().encodeToStringSync(source);
    // Same bound as math/render.js. A single rejected input is deterministic.
    if (payload.length > 12000) return null;
    const started = await this.evaluate(
      'window.NuwaMath && window.NuwaMath.begin(' + JSON.stringify(payload) + ') ? 1 : 0');
    if (Number(scriptString(started)) !== 1) throw new Error('Math renderer unavailable');
    while (this.epoch === epoch && this.ready) {
      const result = await this.evaluate('window.NuwaMath.take()');
      const next = readPicture(result);
      if (!next.pending) return next.picture;
      await new Promise<void>((resolve): void => { setTimeout(() => { resolve(); }, 35); });
    }
    return null;
  }
}
