/**
 * 模块职责：按给定 UTF-16 字符预算对长文档内容做保留首尾（60% 头部 + 省略标记 + 40% 尾部）且不破坏 UTF-16 代理对（Surrogate Pair）的安全截断。
 * 调用链与依赖：上游由 `NativeContextCompaction.ets`（提取待压缩附件摘要文本）等文档预处理模块调用；无外部运行时依赖。
 * 核心约束：预算上限 `maxChars` 以 UTF-16 代码单元计，预先扣除中间省略标记长度后再切分首尾，并自动避开高低代理项边界以防产生乱码字符（孤立代理项导致 JSON/UTF-8 编码异常）。
 */

/**
 * 在 `maxChars`（UTF-16 长度）上限内生成保留首尾上下文且代理对安全的文本摘录。
 */
// The final limit is in UTF-16 units, not bytes. Reserve the marker and both
// ends before slicing so a second (batch-level) limit cannot remove the tail.
export function boundedNativeExcerpt(value: string, maxChars: number): string {
  const limit = Math.floor(maxChars);
  if (!Number.isSafeInteger(limit) || limit <= 0) return '';
  if (value.length <= limit) return value;
  const mark = limit > 32 ? '\n…[中间部分已省略]…\n' : '…';
  const budget = limit - mark.length;
  let split = Math.ceil(budget * 0.6);
  let tail = value.length - (budget - split);
  if (split > 0 && /[\uD800-\uDBFF]/.test(value.charAt(split - 1))) split--;
  if (tail < value.length && /[\uDC00-\uDFFF]/.test(value.charAt(tail))) tail++;
  return value.slice(0, split) + mark + value.slice(tail);
}
