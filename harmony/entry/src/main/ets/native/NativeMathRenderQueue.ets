/**
 * 模块职责：管理全局 KaTeX 数学公式光栅化请求的去重合并、FIFO 等待队列（上限 128）与按字符成本计量的内存 LRU 缓存（预算约 4 MiB）。
 * 调用链与依赖：上游由 `NativeMarkdown.ets` 调用 `requestNativeMathPicture` 提交渲染请求，并由 `NativeMathRenderSession.ets` 订阅消费队列与回填结果；低内存时经 `NativeDevicePerf` 清空公式位图缓存。
 * 核心约束：相同源码、显示模式、字号、颜色、像素密度与粗体属性的公式共享同一个在途 Promise 与缓存条目；无宿主订阅、队列满（`>= 128`）或公式超长（`> 2048`）时立即降级返回 `null`。
 */
import { onHarmonyLowMemory } from './NativeDevicePerf';

/** 单条数学公式光栅化请求参数（决定唯一缓存键）。 */
export interface NativeMathPictureRequest {
  source: string;
  display: boolean;
  fontSize: number;
  color: string;
  density: number;
  bold: boolean;
}

/** 离屏渲染器产出的公式 Base64 PNG Data URI 及逻辑像素宽、高与基线以下深度（`depth`）。 */
export interface NativeMathPicture {
  png: string;
  width: number;
  height: number;
  depth: number;
}

/** 队列中挂起的单个公式光栅化作业单元。 */
export interface NativeMathPictureJob {
  key: string;
  request: NativeMathPictureRequest;
  complete: (picture: NativeMathPicture | null) => void;
  promise: Promise<NativeMathPicture | null>;
}

interface CachedMathPicture {
  picture: NativeMathPicture | null;
  cost: number;
}

// Two million UTF-16 code units is a conservative four MiB payload budget.
const MAX_CACHE_COST = 2_000_000;
const MAX_QUEUED = 128;
const cache = new Map<string, CachedMathPicture>();
const pending = new Map<string, NativeMathPictureJob>();
let waiting: NativeMathPictureJob[] = [];
let cacheCost = 0;
let notifyHost: (() => void) | undefined;

onHarmonyLowMemory((): void => {
  cache.clear();
  cacheCost = 0;
});

/** 将公式请求的所有视觉与排版维度序列化为确定性的 JSON 数组缓存键。 */
export function nativeMathPictureKey(request: NativeMathPictureRequest): string {
  return JSON.stringify([request.source, request.display, request.fontSize, request.color, request.density, request.bold]);
}

function cacheResult(key: string, picture: NativeMathPicture | null): void {
  const old = cache.get(key);
  if (old) cacheCost -= old.cost;
  cache.delete(key);
  const cost = (picture?.png.length ?? 0) + key.length + 128;
  cache.set(key, { picture, cost });
  cacheCost += cost;
  while (cacheCost > MAX_CACHE_COST) {
    const oldest = cache.keys().next();
    if (oldest.done) break;
    cacheCost -= cache.get(oldest.value)?.cost ?? 0;
    cache.delete(oldest.value);
  }
}

/** 注册公式渲染宿主唤醒回调（队列中已有积压任务时立即触发一次唤醒），返回解绑并排空在途任务的函数。 */
export function subscribeNativeMathHost(notify: () => void): () => void {
  notifyHost = notify;
  if (waiting.length) notify();
  return (): void => {
    if (notifyHost !== notify) return;
    notifyHost = undefined;
    closeNativeMathJobs();
  };
}

/** 取消并清空所有在途与排队中的公式渲染任务（统一以 `null` 结算，不写入缓存）。 */
export function closeNativeMathJobs(): void {
  for (const job of pending.values()) job.complete(null);
  pending.clear();
  waiting = [];
}

/** 查询当前是否有等待渲染宿主拉取的排队公式任务。 */
export function hasWaitingNativeMathJobs(): boolean {
  return waiting.length > 0;
}

/** 弹出队首待执行的公式光栅化任务。 */
export function nextNativeMathJob(): NativeMathPictureJob | undefined {
  return waiting.shift();
}

/** 结算单个公式渲染任务，可选将结果（含确定性语法失败 `null`）写入 LRU 缓存。 */
export function completeNativeMathJob(job: NativeMathPictureJob, picture: NativeMathPicture | null, cacheable: boolean): void {
  if (pending.get(job.key) !== job) return;
  pending.delete(job.key);
  if (cacheable) cacheResult(job.key, picture);
  job.complete(picture);
}

/** 请求将指定 TeX 公式渲染为 PNG 图片；优先命中 LRU 缓存或复用同键在途任务。 */
export function requestNativeMathPicture(request: NativeMathPictureRequest): Promise<NativeMathPicture | null> {
  const key = nativeMathPictureKey(request);
  const cached = cache.get(key);
  if (cached) {
    cache.delete(key);
    cache.set(key, cached);
    return Promise.resolve(cached.picture);
  }
  const inflight = pending.get(key);
  if (inflight) return inflight.promise;
  if (!notifyHost || pending.size >= MAX_QUEUED || request.source.length > 2048) return Promise.resolve(null);
  let complete = (_picture: NativeMathPicture | null): void => {};
  const promise = new Promise<NativeMathPicture | null>((resolve): void => {
    complete = (picture: NativeMathPicture | null): void => { resolve(picture); };
  });
  const job: NativeMathPictureJob = { key, request, complete, promise };
  pending.set(key, job);
  waiting.push(job);
  notifyHost();
  return promise;
}
