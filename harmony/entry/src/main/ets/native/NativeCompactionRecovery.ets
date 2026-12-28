/**
 * 模块职责：定义上下文压缩（Context Compaction）分块摘要的失败分类、拒绝异常、错误恢复决策树及未覆盖轮次区间的 UI 格式化。
 * 调用链与依赖：上游由 `NativeContextCompaction.ets` 与 `NativeContextMemorySheet.ets` 调用；下游依赖 `NativeChatClient.ets` 中的 `NativeModelError` 区分网关/传输错误与显式上下文超限。
 * 核心约束：
 * 1. 计费安全红线：一旦模型流已收到任何事件或正文（`receivedContent || receivedEvent`），或仅发生网关/网络错误，绝不将其误判为 `resize`（缩小分块重试），而是返回 `pause`，避免对已计费请求触发昂贵的级联重试。
 * 2. 仅 HTTP 413，或带有明确长度超限标识（`inputLimit` 或匹配超限正则）的 HTTP 400/422 才允许触发 `resize`。
 */
import { NativeModelError } from './NativeChatClient';

/** 上下文压缩分块处理或模型摘要请求的失败原因枚举。 */
export type NativeCompactionFailure = 'truncated' | 'incomplete' | 'invalid' | 'no_savings' | 'changed' | 'failed' |
  'rate_limit' | 'timeout' | 'service' | 'network' | 'too_large';

/** 单个历史对话分块压缩执行结果的统计记录（起止轮次、原始/摘要 Token 数及状态）。 */
export interface NativeCompactionBlockResult {
  start: number;
  end: number;
  original: number;
  summary: number;
  result: NativeCompactionFailure | 'accepted' | 'aborted' | 'skipped';
}

/** 压缩校验不通过（如摘要未节省 Token、会话已变更、输出截断等）时抛出的业务拒绝异常。 */
export class NativeCompactionRejection extends Error {
  readonly reason: NativeCompactionFailure;
  readonly tokens: number;
  constructor(reason: NativeCompactionFailure, tokens: number = 0) {
    super(reason);
    this.reason = reason;
    this.tokens = tokens;
  }
}

/** 压缩异常恢复策略：`resize` 缩小分块重试、`pause` 暂停保留已完成进度、`fail` 终止当前分块。 */
export interface NativeCompactionDecision {
  action: 'resize' | 'pause' | 'fail';
  reason: NativeCompactionFailure;
}

/**
 * 根据压缩请求抛出的错误对象判定下一步恢复动作（缩小分块、暂停或标记失败）。
 * 注意：传输中断可能发生在服务端已计费之后，严禁从普通网关或 SSE 中断推断出 `resize`。
 */
// A transport failure may follow a billable request. Never infer a size rejection from a gateway or SSE error.
export function nativeCompactionRecovery(error: Error): NativeCompactionDecision {
  if (error instanceof NativeCompactionRejection) {
    const pause = error.reason === 'incomplete' || error.reason === 'changed';
    return { action: pause ? 'pause' : 'fail', reason: error.reason };
  }
  if (!(error instanceof NativeModelError)) return { action: 'pause', reason: 'failed' };
  if (error.replayUnsafe || error.receivedContent || error.receivedEvent) return { action: 'pause', reason: 'incomplete' };
  if (error.kind === 'network') return { action: 'pause', reason: 'network' };
  if (error.kind !== 'http') return { action: 'pause', reason: 'incomplete' };
  const status = error.status;
  if (status === 429) return { action: 'pause', reason: 'rate_limit' };
  if (status === 408) return { action: 'pause', reason: 'timeout' };
  if (status >= 500 && status < 600) return { action: 'pause', reason: 'service' };
  if (status === 401 || status === 402) return { action: 'pause', reason: 'failed' };
  if (status === 413) return { action: 'resize', reason: 'too_large' };
  if (status === 400 || status === 422) {
    const explicitLength = /context_length_exceeded|maximum context length|too many tokens|context.{0,40}(?:too long|exceed(?:ed|s)?|limit reached)|(?:input|prompt|request).{0,40}(?:too (?:large|long)|exceeds?.{0,20}token)|(?:输入|上下文).{0,20}(?:过长|超限|超过)/i;
    if (error.inputLimit || explicitLength.test(error.message)) return { action: 'resize', reason: 'too_large' };
  }
  return { action: 'fail', reason: 'failed' };
}

/**
 * 将压缩结果中未被成功接受（`result !== 'accepted'`）的对话轮次合并为紧凑的连续区间文本（最多展示前 3 段，超出追加省略号），供 UI 提示使用。
 */
// Keep the complete per-block list in the outcome and format contiguous retained rounds together for the UI.
export function nativeUncoveredRoundRanges(blocks: NativeCompactionBlockResult[]): string {
  const sorted = blocks.slice().sort((a: NativeCompactionBlockResult, b: NativeCompactionBlockResult): number =>
    a.start - b.start);
  const ranges: string[] = [];
  let start = 0;
  let end = 0;
  for (const block of sorted) {
    if (block.result === 'accepted') continue;
    if (start && block.start > end + 1) {
      ranges.push(start === end ? String(start) : `${start}–${end}`);
      start = 0;
    }
    if (!start) start = block.start;
    end = Math.max(end, block.end);
  }
  if (start) ranges.push(start === end ? String(start) : `${start}–${end}`);
  return ranges.length <= 3 ? ranges.join(', ') : ranges.slice(0, 3).join(', ') + ' …';
}
