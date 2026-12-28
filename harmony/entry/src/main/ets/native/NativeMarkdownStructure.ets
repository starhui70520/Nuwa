/**
 * 模块职责：将底层 `NativeMarkdownAst` 语法树投影为 ArkUI 友好的扁平化块级/行内视图模型（`NativeMarkdownBlock` / `NativeMarkdownPart`），并提供 FNV-1a 稳定渲染键计算、块级 LRU 缓存及流式增量安全切分点探测。
 * 调用链与依赖：
 * - 上游由 `NativeMarkdown.ets` 及系统低内存清理回调（`clearNativeMarkdownBlockCache`）调用；
 * - 下游依赖 `./markdown/NativeMarkdownAst`（JS mdast 解析桥接）、`NativeMarkdownMath.ets`（行内公式预解析）与 `@kit.ArkTS` `url`。
 * 核心约束：
 * 1. 链接协议过滤：`linkTarget` 仅放行无账号密码的 `http:` / `https:` 链接（无协议前缀自动补全 `https://`），拒绝 `#` 锚点、`mailto:`、`javascript:` 等非网页跳转目标（保留可读文本标签）。
 * 2. 有界块缓存：仅缓存不含动态 `[citation:` 角标且长度 <= 24000 字符的输入，全局上限 64 条且总字符数 <= 180,000，解析异常时兜底回退为单段纯文本块。
 */
import { url } from '@kit.ArkTS';
import {
  clearNativeMarkdownAstCache, NativeMarkdownAstNode, toNativeMarkdownAst,
} from './markdown/NativeMarkdownAst';
import { NativeMathSpan, nativeMathSpans, parseNativeMath } from './NativeMarkdownMath';

/** 行内富文本渲染原子片段（承载加粗、斜体、行内代码、安全链接目标、引用角标编号及行内数学公式）。 */
export interface NativeMarkdownPart {
  text: string;
  strong: boolean;
  italic: boolean;
  code?: boolean;
  target?: string;
  citation?: number;
  math?: NativeMathSpan[];
  formula?: string;
}

/** 块级 Markdown 视图节点（涵盖段落、标题、列表/列表项、引用、表格、分割线、代码块与块级公式，附带内容哈希 `key`）。 */
export interface NativeMarkdownBlock {
  kind: string;
  key: string;
  text?: string;
  level?: number;
  marker?: string;
  children?: NativeMarkdownBlock[];
  parts?: NativeMarkdownPart[];
  rows?: NativeMarkdownPart[][][];
  lang?: string;
  hasDiagram?: boolean;
}

function linkTarget(value: string): string | undefined {
  if (!value || value.startsWith('#') || value.startsWith('mailto:')) return undefined;
  try {
    const address = /^[a-z]+:\/\//i.test(value) ? value : 'https://' + value;
    const parsed = url.URL.parseURL(address);
    if ((parsed.protocol === 'https:' || parsed.protocol === 'http:') && parsed.hostname &&
      !parsed.username && !parsed.password) {
      return parsed.href;
    }
  } catch {
    // An invalid URL may still have a readable link label.
  }
  return undefined;
}

function appendInline(parts: NativeMarkdownPart[], nodes: NativeMarkdownAstNode[], strong: boolean,
  italic: boolean, target?: string): void {
  for (const node of nodes) {
    const value = node.value ?? '';
    switch (node.type) {
      case 'strong':
      case 'emphasis':
        appendInline(parts, node.children ?? [], strong || node.type === 'strong',
          italic || node.type === 'emphasis', target);
        break;
      case 'link':
        appendInline(parts, node.children ?? [], strong, italic, linkTarget(node.url ?? ''));
        break;
      case 'image': {
        const imageUrl = linkTarget(node.url ?? '');
        if (imageUrl) parts.push({ text: imageUrl, target: imageUrl, strong, italic });
        break;
      }
      case 'citation': {
        const index = node.source?.index;
        if (index !== undefined) parts.push({ text: index.toString(), citation: index, strong, italic });
        break;
      }
      case 'inlineMath': {
        const expression = parseNativeMath(value);
        parts.push({ text: value, formula: value, math: expression ? nativeMathSpans(expression) : undefined,
          target, strong, italic });
        break;
      }
      case 'html':
        parts.push({ text: /^<br\s*\/?>$/i.test(value) ? '\n' : value, strong, italic, target });
        break;
      case 'break':
        parts.push({ text: '\n', strong, italic, target });
        break;
      case 'text':
      case 'inlineCode':
        parts.push({ text: value, strong, italic, code: node.type === 'inlineCode', target });
        break;
    }
  }
}

function inlineParts(nodes: NativeMarkdownAstNode[], strong: boolean = false): NativeMarkdownPart[] {
  const parts: NativeMarkdownPart[] = [];
  appendInline(parts, nodes, strong, false);
  return parts;
}

function tableRows(node: NativeMarkdownAstNode): NativeMarkdownPart[][][] {
  const rows = node.children ?? [];
  const columns = rows[0]?.children?.length ?? 0;
  return rows.map<NativeMarkdownPart[][]>((row: NativeMarkdownAstNode): NativeMarkdownPart[][] => {
    const cells = row.children ?? [];
    const projected: NativeMarkdownPart[][] = [];
    for (let cell = 0; cell < Math.max(columns, cells.length); cell++) {
      projected.push(inlineParts(cells[cell]?.children ?? []));
    }
    return projected;
  });
}

function blockHash(hash: number, value: string): number {
  for (let index = 0; index < value.length; index++) {
    hash = Math.imul(hash ^ value.charCodeAt(index), 16777619);
  }
  return hash;
}

// A retry can replace a bubble with another string of the same length.
// Keep the rendered identity independent of the message contents themselves.
export function nativeBubbleRenderKey(value: string): string {
  return value.length.toString() + '-' + (blockHash(2166136261, value) >>> 0).toString(36);
}

function hashSep(hash: number, code: number): number {
  return Math.imul(hash ^ code, 16777619);
}

function partsHash(hash: number, parts: NativeMarkdownPart[]): number {
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i];
    hash = blockHash(hash, part.text);
    hash = hashSep(hash, 0);
    if (part.target) hash = blockHash(hash, part.target);
    hash = hashSep(hash, 0);
    if (part.formula) hash = blockHash(hash, part.formula);
    hash = hashSep(hash, 0);
    if (part.citation !== undefined) hash = hashSep(hash, part.citation);
    hash = hashSep(hash, (part.strong ? 1 : 0) | (part.italic ? 2 : 0) | (part.code ? 4 : 0));
  }
  return hash;
}

function withKey(block: NativeMarkdownBlock): NativeMarkdownBlock {
  let hash = blockHash(2166136261, block.kind);
  hash = hashSep(hash, 0);
  if (block.marker) hash = blockHash(hash, block.marker);
  hash = hashSep(hash, 0);
  if (block.lang) hash = blockHash(hash, block.lang);
  hash = hashSep(hash, 0);
  if (block.text) hash = blockHash(hash, block.text);
  hash = hashSep(hash, block.level ?? 0);
  if (block.parts) hash = partsHash(hash, block.parts);
  const rows = block.rows;
  if (rows) {
    for (let r = 0; r < rows.length; r++) {
      hash = hashSep(hash, 1);
      const row = rows[r];
      for (let c = 0; c < row.length; c++) {
        hash = partsHash(hashSep(hash, 2), row[c]);
      }
    }
  }
  const children = block.children;
  if (children) {
    for (let i = 0; i < children.length; i++) {
      hash = blockHash(hash, children[i].key);
    }
  }
  block.key = (hash >>> 0).toString(36);
  let hasDiagram = block.lang !== undefined && block.lang.toLowerCase() === 'mermaid';
  if (!hasDiagram && children) {
    for (let i = 0; i < children.length; i++) {
      if (children[i].hasDiagram === true) {
        hasDiagram = true;
        break;
      }
    }
  }
  block.hasDiagram = hasDiagram;
  return block;
}

function orderedTaskMark(blocks: NativeMarkdownBlock[], complete: boolean): void {
  const mark: NativeMarkdownPart = { text: complete ? '☑  ' : '□  ', strong: false, italic: false };
  const first = blocks[0];
  if (first?.kind === 'paragraph') {
    first.parts = [mark, ...(first.parts ?? [])];
    withKey(first);
  } else {
    blocks.unshift(withKey({ kind: 'paragraph', key: '', parts: [mark] }));
  }
}

function projectBlocks(nodes: NativeMarkdownAstNode[], listDepth: number = 0): NativeMarkdownBlock[] {
  const blocks: NativeMarkdownBlock[] = [];
  for (const node of nodes) {
    const children = node.children ?? [];
    let block: NativeMarkdownBlock | undefined;
    switch (node.type) {
      case 'heading':
        if (children.length) {
          block = { kind: 'heading', key: '', level: node.depth ?? 1, parts: inlineParts(children, true) };
        }
        break;
      case 'paragraph':
        block = { kind: 'paragraph', key: '', parts: inlineParts(children) };
        break;
      case 'html':
        block = { kind: 'paragraph', key: '', parts: inlineParts([node]) };
        break;
      case 'blockquote':
        block = { kind: 'quote', key: '', children: projectBlocks(children, listDepth) };
        break;
      case 'list': {
        const start = node.start ?? 1;
        const bullet = listDepth === 0 ? '•' : listDepth === 1 ? '◦' : '▪';
        block = {
          kind: 'list', key: '', children: children.map<NativeMarkdownBlock>((item: NativeMarkdownAstNode,
            index: number): NativeMarkdownBlock => {
            const marker = typeof item.checked === 'boolean' && !node.ordered ? (item.checked ? '☑' : '□') :
              node.ordered ? (start + index).toString() + '.' : bullet;
            const itemBlocks = projectBlocks(item.children ?? [], listDepth + 1);
            if (node.ordered && typeof item.checked === 'boolean') orderedTaskMark(itemBlocks, item.checked);
            return withKey({ kind: 'item', key: '', marker, children: itemBlocks });
          }),
        };
        break;
      }
      case 'table':
        block = { kind: 'table', key: '', rows: tableRows(node) };
        break;
      case 'thematicBreak':
        block = { kind: 'hr', key: '' };
        break;
      case 'code':
        block = { kind: 'code', key: '', text: node.value ?? '', lang: node.lang ?? 'text' };
        break;
      case 'math':
        block = { kind: 'math', key: '', text: node.value ?? '' };
        break;
    }
    if (block) blocks.push(withKey(block));
  }
  return blocks;
}

interface CachedMarkdownBlocks {
  blocks: NativeMarkdownBlock[];
  chars: number;
}

const MAX_BLOCK_CACHE_INPUT_CHARS = 24_000;
const MAX_BLOCK_CACHE_ENTRIES = 64;
const MAX_BLOCK_CACHE_CHARS = 180_000;
const blockCache = new Map<string, CachedMarkdownBlocks>();
let blockCacheChars = 0;

/** 释放 Markdown 结构块与底层 AST 缓存（内存告警时调用）。 */
export function clearNativeMarkdownBlockCache(): void {
  blockCache.clear();
  blockCacheChars = 0;
  clearNativeMarkdownAstCache();
}

function getCachedBlocks(key: string): NativeMarkdownBlock[] | undefined {
  const entry = blockCache.get(key);
  if (!entry) return undefined;
  blockCache.delete(key);
  blockCache.set(key, entry);
  return entry.blocks;
}

function setCachedBlocks(key: string, blocks: NativeMarkdownBlock[], chars: number): void {
  const existing = blockCache.get(key);
  if (existing) {
    blockCacheChars -= existing.chars;
    blockCache.delete(key);
  }
  blockCache.set(key, { blocks, chars });
  blockCacheChars += chars;
  while (blockCache.size > MAX_BLOCK_CACHE_ENTRIES || blockCacheChars > MAX_BLOCK_CACHE_CHARS) {
    const oldest = blockCache.keys().next();
    if (oldest.done) break;
    const removed = blockCache.get(oldest.value);
    if (removed) blockCacheChars -= removed.chars;
    blockCache.delete(oldest.value);
  }
}

/** 流式 Markdown 切分结果：前面已闭合稳定的前缀文本与末尾仍在增长的活跃片段。 */
export interface NativeStreamingMarkdownSplit {
  stablePrefix: string;
  activeTail: string;
}

/**
 * 从 `startOffset` 起向后扫描流式 Markdown 文本，寻找不处于未闭合代码围栏、块级数学公式或表格行之前的最近顶层空行切分偏移量（增量传入上次偏移可保持 O(tail) 复杂度）。
 */
export function findStreamingMarkdownSplitOffset(raw: string, startOffset: number = 0): number {
  if (!raw) return 0;
  const n = raw.length;
  const safeStart = startOffset > 0 && startOffset < n ? startOffset : 0;
  let i = safeStart;
  let inCode = false;
  let fenceChar = '';
  let fenceLen = 0;
  let inDisplayMath = false;
  let lastSafeSplit = safeStart;

  while (i < n) {
    const lineStart = i;
    while (i < n && raw.charCodeAt(i) !== 10) i += 1;
    const lineEnd = i > lineStart && raw.charCodeAt(i - 1) === 13 ? i - 1 : i;
    const nextLineStart = i < n && raw.charCodeAt(i) === 10 ? i + 1 : i;

    let s = lineStart;
    while (s < lineEnd && (raw.charCodeAt(s) === 32 || raw.charCodeAt(s) === 9)) s += 1;
    let e = lineEnd;
    while (e > s && (raw.charCodeAt(e - 1) === 32 || raw.charCodeAt(e - 1) === 9)) e -= 1;

    if (s === e) {
      if (!inCode && !inDisplayMath && nextLineStart < n) {
        let ns = nextLineStart;
        while (ns < n && (raw.charCodeAt(ns) === 32 || raw.charCodeAt(ns) === 9)) ns += 1;
        // 缩进行可能承接上一行的列表层级；切开后会从四空格起始被重新解析成代码块，因此只在零缩进边界提交稳定前缀。
        const indented = raw.charCodeAt(nextLineStart) === 32 || raw.charCodeAt(nextLineStart) === 9;
        if (!indented && ns < n && raw.charCodeAt(ns) !== 124) { // '|'
          lastSafeSplit = nextLineStart;
        }
      }
      i = nextLineStart;
      continue;
    }

    const firstCh = raw.charAt(s);
    if (!inCode && !inDisplayMath && (firstCh === '`' || firstCh === '~')) {
      let count = 0;
      while (s + count < e && raw.charAt(s + count) === firstCh) count += 1;
      if (count >= 3) {
        const after = raw.slice(s + count, e);
        const token = firstCh.repeat(count);
        const isSingleLineClosed = after.endsWith(token) && after.length > count;
        if (!isSingleLineClosed && (firstCh === '~' || !after.includes('`'))) {
          inCode = true;
          fenceChar = firstCh;
          fenceLen = count;
        }
        i = nextLineStart;
        continue;
      }
    } else if (inCode && firstCh === fenceChar) {
      let count = 0;
      while (s + count < e && raw.charAt(s + count) === fenceChar) count += 1;
      if (count >= fenceLen && s + count === e) {
        inCode = false;
        fenceLen = 0;
      }
      i = nextLineStart;
      continue;
    }

    if (!inCode) {
      const trimmedLen = e - s;
      if (!inDisplayMath) {
        if (trimmedLen >= 2 && raw.charAt(s) === '$' && raw.charAt(s + 1) === '$') {
          const closesSameLine = trimmedLen >= 4 && raw.charAt(e - 2) === '$' && raw.charAt(e - 1) === '$';
          if (!closesSameLine) inDisplayMath = true;
        } else if (trimmedLen >= 2 && raw.charAt(s) === '\\' && raw.charAt(s + 1) === '[') {
          const closesSameLine = trimmedLen >= 4 && raw.charAt(e - 2) === '\\' && raw.charAt(e - 1) === ']';
          if (!closesSameLine) inDisplayMath = true;
        }
      } else {
        if ((trimmedLen >= 2 && raw.charAt(e - 2) === '$' && raw.charAt(e - 1) === '$') ||
          (trimmedLen >= 2 && raw.charAt(e - 2) === '\\' && raw.charAt(e - 1) === ']')) {
          inDisplayMath = false;
        }
      }
    }

    i = nextLineStart;
  }

  return lastSafeSplit >= 1 && lastSafeSplit < n ? lastSafeSplit : 0;
}

/** 按安全顶层边界将流式 Markdown 拆分为稳定前缀与活跃尾部两段字符串。 */
export function splitStreamingMarkdownPrefix(raw: string): NativeStreamingMarkdownSplit {
  if (!raw) return { stablePrefix: '', activeTail: '' };
  const split = findStreamingMarkdownSplitOffset(raw, 0);
  if (split >= 1 && split < raw.length) {
    return {
      stablePrefix: raw.slice(0, split),
      activeTail: raw.slice(split),
    };
  }
  return { stablePrefix: '', activeTail: raw };
}

/**
 * 将输入 Markdown 文本解析并投影为 `NativeMarkdownBlock` 数组（命中 LRU 缓存时直接复用，底层解析抛错时降级为纯文本段落）。
 */
export function nativeMarkdownBlocks(input: string, sourceIndices: number[] | undefined,
  disableLink: boolean): NativeMarkdownBlock[] {
  if (!input) return [];
  const hasCitation = sourceIndices !== undefined && input.includes('[citation:');
  const cacheable = !hasCitation && input.length <= MAX_BLOCK_CACHE_INPUT_CHARS;
  const cacheKey = cacheable ? (disableLink ? '1:' : '0:') + input : '';
  if (cacheable) {
    const cached = getCachedBlocks(cacheKey);
    if (cached) return cached;
  }
  try {
    const ast = toNativeMarkdownAst(input, sourceIndices, disableLink);
    const blocks = projectBlocks(ast.children ?? []);
    if (cacheable) {
      setCachedBlocks(cacheKey, blocks, input.length);
    }
    return blocks;
  } catch {
    return [withKey({ kind: 'paragraph', key: '', parts: [{ text: input, strong: false, italic: false }] })];
  }
}
