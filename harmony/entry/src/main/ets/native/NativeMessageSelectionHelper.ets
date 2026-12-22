/**
 * 模块职责：提供鸿蒙原生消息自由裁剪复制的纯算法选区截取、Unicode 码点计数与段落拆分/合并工具。
 * 调用链与依赖：上游由 `NativeTextSelectionSheet.ets` 消费，并由 `harmony/scripts/` Node 单元测试直接导入回归验证；无 UI Kit 依赖。
 * 核心约束：严格遵循 ArkTS 静态类型约束（无 `any`/`unknown`、无对象展开）；截取区间自动规整反向/越界坐标并保护 UTF-16 代理对完整性。
 */

/** 按段裁剪拆分后的段落列表与原始语义连接符。 */
export interface SelectableTextBlocks {
  items: string[];
  separator: string;
}

/** 判断 UTF-16 码元是否位于高代理区（`0xD800–0xDBFF`）。 */
function isHighSurrogate(code: number): boolean {
  return code >= 0xd800 && code <= 0xdbff;
}

/** 判断 UTF-16 码元是否位于低代理区（`0xDC00–0xDFFF`）。 */
function isLowSurrogate(code: number): boolean {
  return code >= 0xdc00 && code <= 0xdfff;
}

/**
 * 按 `[start, end)` 安全截取文本子串：
 * - 自动规整反向选区（`start > end`）与越界索引；
 * - 若边界恰好落在 UTF-16 代理对中间，则向外取整包含完整字符，避免截出孤立代理码元。
 */
export function extractSelectedText(source: string, start: number, end: number): string {
  const len = source.length;
  if (len === 0) {
    return '';
  }
  const rawLo = start < end ? start : end;
  const rawHi = start < end ? end : start;
  let lo = rawLo < 0 ? 0 : (rawLo > len ? len : Math.floor(rawLo));
  let hi = rawHi < 0 ? 0 : (rawHi > len ? len : Math.floor(rawHi));
  if (lo >= hi) {
    return '';
  }
  if (lo > 0 && isLowSurrogate(source.charCodeAt(lo)) && isHighSurrogate(source.charCodeAt(lo - 1))) {
    lo -= 1;
  }
  if (hi < len && isLowSurrogate(source.charCodeAt(hi)) && isHighSurrogate(source.charCodeAt(hi - 1))) {
    hi += 1;
  }
  return source.slice(lo, hi);
}

/** 计算人类可读 Unicode 码点字数（单个 Emoji 代理对记为 1 字）。 */
export function countDisplayChars(text: string): number {
  let count = 0;
  const len = text.length;
  for (let i = 0; i < len; i++) {
    const code = text.charCodeAt(i);
    if (isHighSurrogate(code) && i + 1 < len && isLowSurrogate(text.charCodeAt(i + 1))) {
      i += 1;
    }
    count += 1;
  }
  return count;
}

/**
 * 将消息文本拆分为可点选的段落/行块：
 * - 优先按空行切分自然段（保留 `\n\n` 连接符）；
 * - 若无空行但包含多行非空内容，退化为按单行切分（保留 `\n` 连接符）。
 */
export function splitSelectableBlocks(source: string): SelectableTextBlocks {
  const normalized = source.replace(/\r\n/g, '\n').replace(/\r/g, '\n').trim();
  if (normalized.length === 0) {
    return { items: [], separator: '\n\n' };
  }
  const rawLines = normalized.split('\n');
  const paragraphs: string[] = [];
  let buffer: string[] = [];
  for (let i = 0; i < rawLines.length; i++) {
    const line = rawLines[i];
    if (line.trim().length === 0) {
      if (buffer.length > 0) {
        const joined = buffer.join('\n').trim();
        if (joined.length > 0) {
          paragraphs.push(joined);
        }
        buffer = [];
      }
    } else {
      buffer.push(line);
    }
  }
  if (buffer.length > 0) {
    const joined = buffer.join('\n').trim();
    if (joined.length > 0) {
      paragraphs.push(joined);
    }
  }
  if (paragraphs.length >= 2) {
    return { items: paragraphs, separator: '\n\n' };
  }
  const nonEmptyLines: string[] = [];
  for (let i = 0; i < rawLines.length; i++) {
    const trimmed = rawLines[i].trim();
    if (trimmed.length > 0) {
      nonEmptyLines.push(trimmed);
    }
  }
  if (nonEmptyLines.length >= 2) {
    return { items: nonEmptyLines, separator: '\n' };
  }
  return { items: [normalized], separator: '\n\n' };
}

/** 切换某个段落索引的选中态，始终返回去重且升序排列的新数组。 */
export function toggleBlockIndex(current: number[], index: number): number[] {
  const next: number[] = [];
  let existed = false;
  for (let i = 0; i < current.length; i++) {
    if (current[i] === index) {
      existed = true;
    } else {
      next.push(current[i]);
    }
  }
  if (!existed) {
    next.push(index);
  }
  next.sort((a: number, b: number): number => a - b);
  return next;
}

/** 按原文顺序拼接选中的段落索引，自动去重并忽略越界下标。 */
export function joinSelectedBlocks(blocks: SelectableTextBlocks, selectedIndices: number[]): string {
  if (blocks.items.length === 0 || selectedIndices.length === 0) {
    return '';
  }
  const valid: number[] = [];
  for (let i = 0; i < selectedIndices.length; i++) {
    const idx = selectedIndices[i];
    if (idx >= 0 && idx < blocks.items.length && !valid.includes(idx)) {
      valid.push(idx);
    }
  }
  valid.sort((a: number, b: number): number => a - b);
  const parts: string[] = [];
  for (let i = 0; i < valid.length; i++) {
    parts.push(blocks.items[valid[i]]);
  }
  return parts.join(blocks.separator);
}
