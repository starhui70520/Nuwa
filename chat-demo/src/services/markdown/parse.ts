/**
 * @fileoverview GFM + LaTeX 数学公式 Markdown AST 解析器、角标节点替换、安全行内 HTML 折叠与双阈值 LRU 缓存。
 *
 * 模块职责：
 * - 基于 `mdast-util-from-markdown`（启用 GFM 与单美元符公式扩展，禁用易误判缩进列表的 `codeIndented`）将文本解析为 `Root` 语法树；
 * - 将正文中的 `[citation:N]` 替换为绑定 `Source` 的自定义 `CitationNode`，将白名单安全行内 HTML 成对标签（`<u>`、`<sup>`、`<sub>`、`<mark>` 等）折叠为 `InlineHtmlSpanNode`；
 * - 按 `disableLink` 展平超链接，还原删除线原始波浪线定界符及未处理的引用定义文本，并对无动态引用且 `<= 24,000` 字符的静态消息提供容量受控（48 条 / 18 万字符）的 LRU AST 缓存。
 *
 * 调用链与依赖：
 * - 上游：Markdown 渲染组件、`../chat/sessionStore.ts`（低内存事件触发 `clearMdAstCache`）；
 * - 下游：`mdast-util-*`、`micromark-extension-*`、`../chat/view.js`（`Source`）。
 *
 * 核心约束：
 * - 含 `[citation:N]` 的正文因依赖本条回复专属 `sources` 对象引用而绝不写入全局 `astCache`，避免跨消息来源串用；
 * - 流式输出期间尚未闭合的安全行内 HTML 标签（如半截 `<u>文本`）自动包裹后续同级节点，防止原始标签在打字机过程中闪烁裸露。
 */
import type { Node as MdAstNode, Nodes, Parent, PhrasingContent, RootContent, Root, Text } from 'mdast'
import { findAndReplace } from 'mdast-util-find-and-replace'
import { fromMarkdown } from 'mdast-util-from-markdown'
import { gfmFromMarkdown } from 'mdast-util-gfm'
import { mathFromMarkdown } from 'mdast-util-math'
import { gfm } from 'micromark-extension-gfm'
import { math } from 'micromark-extension-llm-math'
import type { Source } from '../chat/view.js'

/** 正文里的 [citation:N]，已换成对应来源 */
export interface CitationNode extends MdAstNode {
  type: 'citation'
  source: Source
}

/** 允许在正文中折叠渲染为样式化行内元素的白名单安全 HTML 标签名。 */
export type SafeInlineHtmlTag =
  | 'u'
  | 'sup'
  | 'sub'
  | 'mark'
  | 'ins'
  | 'b'
  | 'strong'
  | 'i'
  | 'em'
  | 's'
  | 'del'

/** 安全行内 HTML 标签（如 <u>...</u>、<sup>...</sup>），避免原始标签直接裸露在正文里 */
export interface InlineHtmlSpanNode extends MdAstNode {
  type: 'inlineHtmlSpan'
  tag: SafeInlineHtmlTag
  children: PhrasingContent[]
}

declare module 'mdast' {
  interface RootContentMap {
    citation: CitationNode
    inlineHtmlSpan: InlineHtmlSpanNode
  }

  interface PhrasingContentMap {
    citation: CitationNode
    inlineHtmlSpan: InlineHtmlSpanNode
  }
}

const text = (value: string): Text => ({ type: 'text', value })

// 扩展表不含运行时状态，模块级复用避免每次解析都重新构造语法表。
const MARKDOWN_OPTIONS = {
  extensions: [
    // codeIndented 语法导致有前导空格的列表无法正常渲染
    { ...gfm(), disable: { null: ['codeIndented'] } },
    math({ singleDollarTextMath: true }),
  ],
  mdastExtensions: [gfmFromMarkdown(), mathFromMarkdown()],
}

const CITATION_MARKER = '[citation:'
const MAX_CACHEABLE_INPUT_CHARS = 24_000
const MAX_AST_CACHE_ENTRIES = 48
const MAX_AST_CACHE_CHARS = 180_000

const astCache = new Map<string, { ast: Root; chars: number }>()
let astCacheChars = 0

/** 释放 Markdown AST 缓存（内存紧张时调用） */
export function clearMdAstCache(): void {
  astCache.clear()
  astCacheChars = 0
}

const getCachedAst = (key: string): Root | undefined => {
  const entry = astCache.get(key)
  if (!entry) {
    return undefined
  }
  astCache.delete(key)
  astCache.set(key, entry)
  return entry.ast
}

const setCachedAst = (key: string, ast: Root, chars: number): void => {
  const existing = astCache.get(key)
  if (existing) {
    astCacheChars -= existing.chars
    astCache.delete(key)
  }
  astCache.set(key, { ast, chars })
  astCacheChars += chars
  while (astCache.size > MAX_AST_CACHE_ENTRIES || astCacheChars > MAX_AST_CACHE_CHARS) {
    const oldest = astCache.keys().next()
    if (oldest.done) {
      break
    }
    const removed = astCache.get(oldest.value)
    if (removed) {
      astCacheChars -= removed.chars
    }
    astCache.delete(oldest.value)
  }
}

const rawSlice = (node: Nodes, input: string): string =>
  input.slice(node.position?.start.offset, node.position?.end.offset)

const SAFE_INLINE_HTML_TAGS = new Set<SafeInlineHtmlTag>([
  'u',
  'sup',
  'sub',
  'mark',
  'ins',
  'b',
  'strong',
  'i',
  'em',
  's',
  'del',
])

const parseSafeInlineTag = (
  raw: string
): { tag: SafeInlineHtmlTag; closing: boolean } | null => {
  const match = /^<\s*(\/)?\s*([a-z]+)\s*>$/i.exec(raw.trim())
  if (!match) {
    return null
  }
  const tag = match[2].toLowerCase() as SafeInlineHtmlTag
  if (!SAFE_INLINE_HTML_TAGS.has(tag)) {
    return null
  }
  return { tag, closing: Boolean(match[1]) }
}

/**
 * 把同级 phrasing 节点中的安全行内成对 HTML 标签（如 <u>、</u>）折叠为 InlineHtmlSpanNode；
 * 流式输出尚未闭合时自动包住后续内容，避免正文闪出原始 <u> 标签，孤立闭合标签直接吞掉。
 */
const foldSafeInlineHtmlTags = (children: RootContent[]): RootContent[] | null => {
  let hasInlineTag = false
  for (let i = 0; i < children.length; i++) {
    const child = children[i]
    if (child.type === 'html' && parseSafeInlineTag(child.value)) {
      hasInlineTag = true
      break
    }
  }
  if (!hasInlineTag) {
    return null
  }
  const root: RootContent[] = []
  const stack: Array<{ tag: SafeInlineHtmlTag; items: PhrasingContent[] }> = []
  const pushToCurrent = (node: RootContent) => {
    const top = stack.at(-1)
    if (top) {
      top.items.push(node as PhrasingContent)
    } else {
      root.push(node)
    }
  }
  for (let i = 0; i < children.length; i++) {
    const child = children[i]
    if (child.type === 'html') {
      const parsed = parseSafeInlineTag(child.value)
      if (parsed) {
        if (!parsed.closing) {
          stack.push({ tag: parsed.tag, items: [] })
        } else {
          let matchIdx = -1
          for (let s = stack.length - 1; s >= 0; s--) {
            if (stack[s].tag === parsed.tag) {
              matchIdx = s
              break
            }
          }
          if (matchIdx >= 0) {
            while (stack.length > matchIdx) {
              const frame = stack.pop()
              if (frame) {
                pushToCurrent({
                  type: 'inlineHtmlSpan',
                  tag: frame.tag,
                  children: frame.items,
                })
              }
            }
          }
        }
        continue
      }
    }
    pushToCurrent(child)
  }
  while (stack.length > 0) {
    const frame = stack.pop()
    if (frame) {
      pushToCurrent({
        type: 'inlineHtmlSpan',
        tag: frame.tag,
        children: frame.items,
      })
    }
  }
  return root
}

// 原地/写时复制简化子节点，绝大多数无展开节点时零额外数组分配。
const simplifyChildren = (parent: Parent, input: string, disableLink: boolean): void => {
  const children = parent.children as RootContent[]
  let next: RootContent[] | null = null
  for (let i = 0; i < children.length; i++) {
    const child = children[i]
    if ('children' in child) {
      simplifyChildren(child as Parent, input, disableLink)
    }
    switch (child.type) {
      case 'link': {
        if (disableLink) {
          if (!next) {
            next = children.slice(0, i)
          }
          const inner = child.children as RootContent[]
          for (let j = 0; j < inner.length; j++) {
            next.push(inner[j])
          }
        } else if (next) {
          next.push(child)
        }
        break
      }
      case 'delete': {
        // 解析器保证首尾定界符等长
        const rawText = rawSlice(child, input)
        let tildeCount = 0
        while (tildeCount < rawText.length && rawText.charCodeAt(tildeCount) === 0x7e) {
          tildeCount++
        }
        const delimiter = tildeCount > 0 ? rawText.slice(0, tildeCount) : ''
        if (!next) {
          next = children.slice(0, i)
        }
        next.push(text(delimiter) as unknown as RootContent)
        const inner = child.children as RootContent[]
        for (let j = 0; j < inner.length; j++) {
          next.push(inner[j])
        }
        next.push(text(delimiter) as unknown as RootContent)
        break
      }
      case 'footnoteReference':
      case 'imageReference':
      case 'linkReference': {
        const replacement = text(rawSlice(child, input)) as unknown as RootContent
        if (next) {
          next.push(replacement)
        } else {
          children[i] = replacement
        }
        break
      }
      case 'footnoteDefinition':
      case 'definition': {
        const replacement: RootContent = {
          type: 'paragraph',
          children: [text(rawSlice(child, input))],
        }
        if (next) {
          next.push(replacement)
        } else {
          children[i] = replacement
        }
        break
      }
      default:
        if (next) {
          next.push(child)
        }
        break
    }
  }
  if (next) {
    parent.children = next
  }
  if (parent.type !== 'root' && parent.type !== 'blockquote' && parent.type !== 'list' && parent.type !== 'listItem') {
    const folded = foldSafeInlineHtmlTags(parent.children as RootContent[])
    if (folded) {
      parent.children = folded
    }
  }
}

/**
 * 解析正文，并把渲染器不单独处理的节点提前换掉，渲染时无需再读原文：
 * - 传入 sources 时，[citation:N] 换成角标节点，找不到来源的直接去掉
 * - disableLink 时链接只保留文字
 * - 删除线保留原样的 ~ 定界符，脚注、引用式链接与定义显示原文
 */
export function toMdAst(
  input: string,
  { sources, disableLink }: { sources: Source[] | undefined; disableLink: boolean }
): Root {
  const hasCitation = sources !== undefined && input.includes(CITATION_MARKER)
  const cacheable = !hasCitation && input.length <= MAX_CACHEABLE_INPUT_CHARS
  const cacheKey = cacheable ? `${disableLink ? '1' : '0'}:${input}` : ''
  if (cacheable) {
    const cached = getCachedAst(cacheKey)
    if (cached) {
      return cached
    }
  }
  const ast = fromMarkdown(input, MARKDOWN_OPTIONS)
  if (hasCitation) {
    const sourcesByIndex = new Map<number, Source>()
    for (let i = 0; i < sources.length; i++) {
      sourcesByIndex.set(sources[i].index, sources[i])
    }
    findAndReplace(
      ast,
      [
        /\[citation:(\d+)\]/g,
        (_: string, index: string): CitationNode | '' => {
          const source = sourcesByIndex.get(Number(index))
          return source ? { type: 'citation', source } : ''
        },
      ],
      { ignore: ['linkReference'] }
    )
  }
  simplifyChildren(ast, input, disableLink)
  if (cacheable) {
    setCachedAst(cacheKey, ast, input.length)
  }
  return ast
}
