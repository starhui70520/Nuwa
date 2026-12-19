/**
 * @fileoverview 会话索引文件（`chat_session_index.json`）低内存流式 JSON 扫描器。
 *
 * 模块职责：
 * - 在不将整份超大索引文件（可达数十万条记录）一次性解码为长字符串或大数组的前提下，按 UTF-8 分块流式扫描顶层 JSON 数组；
 * - 逐个切分顶层对象文本并交由 `JSON.parse` 与 `readSessionIndexEntry` 校验，边读边回调业务侧核对会话条数与消息数。
 *
 * 调用链与依赖：
 * - 上游：`./importArchive.ts`（`importArchive` 校验索引条目与已导入会话的一致性）；
 * - 下游：`./errors.js`（`fail`）、`./schema.js`（`readSessionIndexEntry`）、`./zipReader.js`（`ArchiveEntry`）。
 *
 * 核心约束：
 * - 使用 `TextDecoder('utf-8', { fatal: true })` 流式解码，遇到非法 UTF-8 字节序列立即报错；
 * - 外层有限状态机（`start -> first -> object -> comma -> end`）严格约束单一完整 JSON 数组边界，拒绝尾随垃圾数据或截断数组。
 */
import { fail } from './errors.js'
import type { SessionIndexEntry } from './format.js'
import { readSessionIndexEntry } from './schema.js'
import type { ArchiveEntry } from './zipReader.js'

/**
 * 流式扫描 `chat_session_index.json` 条目并逐行触发 `visit` 回调。
 * 将字符串拼接范围严格限制在当前单个顶层对象跨块前缀内，显著降低大归档导入时的 GC 峰值。
 */
export const visitIndex = async (entry: ArchiveEntry, visit: (row: SessionIndexEntry) => void) => {
  const decoder = new TextDecoder('utf-8', { fatal: true })
  const invalid = () => fail('backupInvalidJson')
  let state: 'start' | 'first' | 'object' | 'comma' | 'end' = 'start'
  let depth = 0
  let quoted = false
  let escaped = false
  let prefix = ''
  const scan = (chunk: string) => {
    let from = 0
    for (let i = 0; i < chunk.length; i++) {
      const c = chunk[i]
      if (depth) {
        if (quoted) {
          if (escaped) {
            escaped = false
          } else if (c === '\\') {
            escaped = true
          } else if (c === '"') {
            quoted = false
          }
        } else if (c === '"') {
          quoted = true
        } else if (c === '{') {
          depth++
        } else if (c === '}' && --depth === 0) {
          let parsed: unknown
          try {
            parsed = JSON.parse(prefix + chunk.slice(from, i + 1))
          } catch {
            return invalid()
          }
          prefix = ''
          visit(readSessionIndexEntry(parsed))
          state = 'comma'
        }
        continue
      }
      if (c === ' ' || c === '\t' || c === '\r' || c === '\n') {
        continue
      }
      if (state === 'start' && c === '[') {
        state = 'first'
      } else if ((state === 'first' || state === 'comma') && c === ']') {
        state = 'end'
      } else if (state === 'comma' && c === ',') {
        state = 'object'
      } else if ((state === 'first' || state === 'object') && c === '{') {
        from = i
        depth = 1
      } else {
        return invalid()
      }
    }
    if (depth) {
      prefix += chunk.slice(from)
    }
  }

  for await (const chunk of entry.stream) {
    scan(decoder.decode(chunk, { stream: true }))
  }
  scan(decoder.decode())
  // TS cannot narrow a primitive mutated inside scan.
  const complete = () => state === 'end' && depth === 0
  if (!complete()) {
    invalid()
  }
}
