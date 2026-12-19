/**
 * @file MathFormula.tsx
 * @description LaTeX 数学公式按需加载与流式容错渲染组件（模块职责：基于懒加载的 KaTeX 引擎渲染块级 `MathBlock` 与行内 `InlineMath` 公式，并在流式半截语法或离线未加载时提供平滑回退）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MarkdownAstRenderer.tsx`（处理 `math` 块级节点与 `inlineMath` 行内节点）。
 * - 下游依赖：`currentKatex` / `ensureKatex`（`services/markdown/katex.js` 动态模块加载器）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 离线自愈：首次挂载若 KaTeX 分包因断网加载失败，会监听浏览器 `window` 的 `online` 事件自动重试加载并原地升级为排版公式。
 * - 流式防抖与表达式绑定：仅在 `loading` 流式阶段且当前输入为上一次成功表达式的增长前缀时才复用 `previousResultRef`，一旦 AST 节点偏移切换为其他公式或流式结束仍语法非法，立即清除过期缓存并回退展示原始 TeX 文本。
 */
import { memo, useEffect, useMemo, useRef, useState } from 'react'
import { currentKatex, ensureKatex, type Katex } from '../../services/markdown/katex.js'

/** renderToString 外层包裹的标签，组件自己渲染外层，这里切掉 */
const KATEX_WRAPPER = {
  inline: ['<span class="katex">', '</span>'],
  display: ['<span class="katex-display"><span class="katex">', '</span></span>'],
} as const

/** 公式渲染结果：包含内部 HTML（或回退原文）及当前生效的渲染模式 */
type MathHtmlResult = {
  html: string
  renderMode: 'katex' | 'fallback'
}

/** 绑定表达式前缀身份的上次成功渲染快照 */
type CachedMathSnapshot = {
  input: string
  isInline: boolean
  result: MathHtmlResult
}

/** KaTeX 渲染公式；流式半截语法出错时仅复用同一公式的前缀成功结果，流结束后语法错误直接回退原文 */
const useMathHtml = (input: string, isInline: boolean, loading: boolean): MathHtmlResult => {
  const previousResultRef = useRef<CachedMathSnapshot | null>(null)
  const [katex, setKatex] = useState<Katex | null>(currentKatex)

  useEffect(() => {
    if (katex) {
      return
    }
    let active = true
    const retry = () => {
      void Promise.resolve(ensureKatex())
        .then((value) => {
          if (active) {
            setKatex(value)
          }
        })
        .catch(() => {})
    }
    retry()
    window.addEventListener('online', retry)
    return () => {
      active = false
      window.removeEventListener('online', retry)
    }
  }, [katex, input])

  return useMemo((): MathHtmlResult => {
    if (!katex) {
      return { html: input, renderMode: 'fallback' }
    }
    try {
      const [prefix, suffix] = KATEX_WRAPPER[isInline ? 'inline' : 'display']
      const html = katex
        .renderToString(input, { throwOnError: true, strict: false, displayMode: !isInline })
        .slice(prefix.length, -suffix.length)
      const result: MathHtmlResult = { html, renderMode: 'katex' }
      previousResultRef.current = { input, isInline, result }
      return result
    } catch {
      const previous = previousResultRef.current
      if (
        loading &&
        previous &&
        previous.isInline === isInline &&
        previous.input.length > 0 &&
        input.startsWith(previous.input)
      ) {
        return previous.result
      }
      previousResultRef.current = null
      return { html: input, renderMode: 'fallback' }
    }
  }, [input, isInline, loading, katex])
}

/** 块级居中展示数学公式组件（`$$ ... $$` 或 `\[ ... \]`） */
export const MathBlock = memo(function MathBlock({
  value,
  loading = false,
}: {
  value: string
  loading?: boolean
}) {
  const { html, renderMode } = useMathHtml(value, false, loading)
  if (renderMode === 'fallback') {
    return <p className="ds-markdown-paragraph">{html}</p>
  }
  return (
    <span className="katex-display ds-markdown-math">
      <span className="katex" dangerouslySetInnerHTML={{ __html: html }}></span>
    </span>
  )
})

/** 行内数学公式组件（`$ ... $` 或 `\( ... \)`） */
export const InlineMath = memo(function InlineMath({
  value,
  loading = false,
}: {
  value: string
  loading?: boolean
}) {
  const { html, renderMode } = useMathHtml(value, true, loading)
  if (renderMode === 'fallback') {
    return html
  }
  return <span className="katex" dangerouslySetInnerHTML={{ __html: html }}></span>
})
