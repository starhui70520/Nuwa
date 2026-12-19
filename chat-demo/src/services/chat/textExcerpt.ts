/**
 * @fileoverview UTF-16 代理对安全的首尾比例文本摘录截断工具。
 *
 * 模块职责：
 * - 在给定字符预算 `limit` 内保留长文本前 70% 与后 30% 的关键上下文，中间插入省略标记，防止单纯前缀截断丢失文末结论或规则。
 *
 * 调用链与依赖：
 * - 上游：`./compaction.ts`（压缩提示词构建与大附件文本摘录）；
 * - 下游：无外部依赖。
 *
 * 核心约束：
 * - 切分边界自动避开 UTF-16 高低代理项（`\uD800-\uDBFF` / `\uDC00-\uDFFF`）中间位置，保证输出绝不产生孤立代理字符导致 JSON 序列化或网关 UTF-8 解码失败。
 */

/** 字符预算必须同时约束文件片段、整段提示词，避免再次只截前半部分。 */
export const headAndTail = (text: string, limit: number): string => {
  const budget = Math.max(0, Math.floor(limit))
  if (!budget || text.length <= budget) {
    return text.slice(0, budget)
  }
  const marker = budget > 25 ? '\n…（中间省略）…\n' : '…'
  const content = budget - marker.length
  let head = Math.floor(content * 0.7)
  let tail = text.length - (content - head)
  if (head > 0 && /[\uD800-\uDBFF]/.test(text[head - 1])) {
    head--
  }
  if (tail < text.length && /[\uDC00-\uDFFF]/.test(text[tail])) {
    tail++
  }
  return text.slice(0, head) + marker + text.slice(tail)
}
