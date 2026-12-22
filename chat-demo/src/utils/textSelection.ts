/**
 * @file textSelection.ts
 * @description 消息文本裁剪复制纯函数工具集（模块职责：提供 UTF-16 代理对安全的选区子串截取、可读 Unicode 码点字数统计及按空行/换行拆段与有序合并能力）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SelectCopyButton.tsx`（消息自由选择与按段裁剪复制弹窗）与 `tests/text-selection.test.mjs`。
 * - 下游依赖：无外部运行时依赖（纯字符串算法）。
 *
 * 核心约束：
 * - 严格规整反向选区（`start > end`）与越界索引，并在 UTF-16 代理对中间向外取整，避免把 Emoji 或扩展汉字截成孤立代理码元。
 */

/** 按段裁剪拆分后的文本块集合与语义连接符 */
export interface SelectableTextBlocks {
  items: string[]
  separator: '\n\n' | '\n'
}

const isHighSurrogate = (code: number): boolean => code >= 0xd800 && code <= 0xdbff
const isLowSurrogate = (code: number): boolean => code >= 0xdc00 && code <= 0xdfff

/**
 * 按 `[start, end)` 安全截取文本片段：
 * - 自动规整反向坐标与越界索引；
 * - 若切分边界落在 UTF-16 代理对内部则向外取整包含完整字符。
 */
export const extractSelectedText = (source: string, start: number, end: number): string => {
  const len = source.length
  if (len === 0) {
    return ''
  }
  const rawLo = Math.min(start, end)
  const rawHi = Math.max(start, end)
  let lo = Math.max(0, Math.min(len, Math.floor(rawLo)))
  let hi = Math.max(0, Math.min(len, Math.floor(rawHi)))
  if (lo >= hi) {
    return ''
  }
  if (lo > 0 && isLowSurrogate(source.charCodeAt(lo)) && isHighSurrogate(source.charCodeAt(lo - 1))) {
    lo -= 1
  }
  if (hi < len && isLowSurrogate(source.charCodeAt(hi)) && isHighSurrogate(source.charCodeAt(hi - 1))) {
    hi += 1
  }
  return source.slice(lo, hi)
}

/** 计算人类可读 Unicode 码点字数（单个 Emoji 代理对计为 1 字） */
export const countDisplayChars = (text: string): number => {
  let count = 0
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i)
    if (isHighSurrogate(code) && i + 1 < text.length && isLowSurrogate(text.charCodeAt(i + 1))) {
      i += 1
    }
    count += 1
  }
  return count
}

/**
 * 将消息拆分为可点选的段落/行块：
 * - 优先按空行（`\n\n`）拆分为自然段；
 * - 若无空行但含多行非空内容，退化为按单行拆分并保留 `\n` 连接符。
 */
export const splitSelectableBlocks = (source: string): SelectableTextBlocks => {
  const normalized = source.replace(/\r\n/g, '\n').replace(/\r/g, '\n').trim()
  if (!normalized) {
    return { items: [], separator: '\n\n' }
  }
  const rawLines = normalized.split('\n')
  const paragraphs: string[] = []
  let buffer: string[] = []
  for (const line of rawLines) {
    if (line.trim() === '') {
      if (buffer.length > 0) {
        const joined = buffer.join('\n').trim()
        if (joined) {
          paragraphs.push(joined)
        }
        buffer = []
      }
    } else {
      buffer.push(line)
    }
  }
  if (buffer.length > 0) {
    const joined = buffer.join('\n').trim()
    if (joined) {
      paragraphs.push(joined)
    }
  }
  if (paragraphs.length >= 2) {
    return { items: paragraphs, separator: '\n\n' }
  }
  const nonEmptyLines = rawLines.map((line) => line.trim()).filter(Boolean)
  if (nonEmptyLines.length >= 2) {
    return { items: nonEmptyLines, separator: '\n' }
  }
  return { items: [normalized], separator: '\n\n' }
}

/** 切换某段落下标选中态，返回去重且升序的新数组 */
export const toggleBlockIndex = (current: number[], index: number): number[] => {
  const exists = current.includes(index)
  const next = exists ? current.filter((item) => item !== index) : [...current, index]
  return [...new Set(next)].sort((a, b) => a - b)
}

/** 按原文出现顺序拼接用户选中的段落，自动忽略越界下标 */
export const joinSelectedBlocks = (
  blocks: SelectableTextBlocks,
  selectedIndices: number[]
): string => {
  if (blocks.items.length === 0 || selectedIndices.length === 0) {
    return ''
  }
  const valid = [...new Set(selectedIndices)]
    .filter((idx) => idx >= 0 && idx < blocks.items.length)
    .sort((a, b) => a - b)
  return valid.map((idx) => blocks.items[idx]).join(blocks.separator)
}
