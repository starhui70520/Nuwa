/**
 * @file CodeBlock.tsx
 * @description Markdown 围栏代码块与 Mermaid 图表容器组件（模块职责：提供按需懒加载的 Prism 语法高亮、一键复制代码顶栏、以及 `mermaid` 代码块的图表/源码双视图切换）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MarkdownAstRenderer.tsx`（处理 `node.type === 'code'` 块级 AST 节点）。
 * - 下游依赖：`services/markdown/highlight.js`（Prism 语言包动态加载器）、`MermaidDiagram`、`copyText` 剪贴板工具、`isLowPerfDevice` 设备性能分级与 `showToast`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 性能保护阈值：流式生成阶段（`loading === true`）超过 6000 字符（低性能设备 1200 字符），或静止态超过 65536 字符（低性能设备 32768 字符）时跳过同步 `Prism.highlight`，退化为纯文本 `<pre>` 直出以防主线程卡顿，流式结束后在上限内自动补齐高亮。
 * - Mermaid 切换按钮组采用 `aria-pressed` 暴露当前激活视图（图表或源码）。
 */
import { useTranslate } from '../../i18n/index.js'
import { memo, useEffect, useMemo, useReducer, useState } from 'react'
import Prism from 'prismjs'
import { isLowPerfDevice } from '../../app/devicePerf.js'
import {
  getHighlightLang,
  isHighlightLoaded,
  loadHighlight,
} from '../../services/markdown/highlight.js'
import { IconCheckOutline16, IconCopyOutline16 } from '../base/icons.js'
import { showToast } from '../base/toastState.js'
import { copyText } from '../../utils/clipboard.js'
import { MermaidDiagram } from './MermaidDiagram.js'
import styles from './CodeBlock.module.css'

/** 代码块标题栏：左侧语言名，右侧复制 */
const CodeInfoRow = ({
  code,
  infostring,
  showDiagram,
  onToggleDiagram,
}: {
  code: string
  infostring: string
  showDiagram: boolean
  onToggleDiagram?: () => void
}) => {
  const t = useTranslate()
  const [copied, setCopied] = useState(false)
  return (
    <div className={styles.container}>
      {onToggleDiagram ? (
        <div className="md-code-block-switch" aria-label={t('mermaidSwitchLabel')}>
          <button
            type="button"
            className={styles.button}
            aria-pressed={showDiagram}
            onClick={() => !showDiagram && onToggleDiagram()}
          >
            {t('mermaidDiagram')}
          </button>
          <button
            type="button"
            className={styles.button}
            aria-pressed={!showDiagram}
            onClick={() => showDiagram && onToggleDiagram()}
          >
            {t('mermaidCode')}
          </button>
        </div>
      ) : (
        <span className={styles.name}>{infostring}</span>
      )}
      <button
        type="button"
        className={styles.button}
        onClick={async () => {
          if (!(await copyText(code))) {
            showToast({ key: 'copyFailed' })
            return
          }
          setCopied(true)
          setTimeout(() => setCopied(false), 1500)
        }}
      >
        {copied ? <IconCheckOutline16 /> : <IconCopyOutline16 />}
        <span>{t(copied ? 'copied' : 'copy')}</span>
      </button>
    </div>
  )
}

/** 低性能设备在流式输出期间启用实时语法高亮的最大字符数上限 */
const STREAMING_HIGHLIGHT_LIMIT_LOW = 1200
/** 常规设备在流式输出期间启用实时语法高亮的最大字符数上限 */
const STREAMING_HIGHLIGHT_LIMIT_NORMAL = 6000
/** 低性能设备静态代码块允许执行语法高亮的绝对字符数上限 */
const MAX_HIGHLIGHT_CHARS_LOW = 32_768
/** 常规设备静态代码块允许执行语法高亮的绝对字符数上限 */
const MAX_HIGHLIGHT_CHARS_NORMAL = 65_536

/** 代码块：语言包按需加载，不支持、尚未加载或流式超大代码块按纯文本直出，结束后再高亮 */
export const CodeBlock = memo(function CodeBlock({
  code,
  infostring,
  loading = false,
}: {
  code: string
  infostring: string
  loading?: boolean
}) {
  const isMermaid = infostring.toLowerCase() === 'mermaid'
  const [showDiagram, setShowDiagram] = useState(true)
  // 语言包注册在全局 Prism 上，每次渲染直接判断；加载完成后触发一次重渲染
  const rerender = useReducer((n: number) => n + 1, 0)[1]
  const lang = getHighlightLang(infostring)
  const loaded = lang !== null && isHighlightLoaded(lang)
  const lowPerf = isLowPerfDevice()
  const maxHighlightChars = lowPerf ? MAX_HIGHLIGHT_CHARS_LOW : MAX_HIGHLIGHT_CHARS_NORMAL
  const streamingLimit = lowPerf ? STREAMING_HIGHLIGHT_LIMIT_LOW : STREAMING_HIGHLIGHT_LIMIT_NORMAL
  const deferHighlight =
    code.length > maxHighlightChars || (loading && code.length > streamingLimit)
  useEffect(() => {
    if (lang === null || loaded || code.length > maxHighlightChars) {
      return
    }
    let unmounted = false
    void loadHighlight(lang).then(() => {
      if (!unmounted) {
        rerender()
      }
    }).catch(() => {
      // 语言包加载失败时保留代码原文，之后挂载时可重新加载。
    })
    return () => {
      unmounted = true
    }
  }, [lang, loaded, rerender, code.length, maxHighlightChars])
  const renderedHtml = useMemo(() => {
    if (lang === null || !loaded || deferHighlight) {
      return null
    }
    return Prism.highlight(code, Prism.languages[lang], lang)
  }, [code, lang, loaded, deferHighlight])
  return (
    <div className="md-code-block">
      <div className="md-code-block-banner">
        <CodeInfoRow
          code={code}
          infostring={infostring}
          showDiagram={showDiagram}
          onToggleDiagram={isMermaid ? () => setShowDiagram((show) => !show) : undefined}
        />
      </div>
      {isMermaid && showDiagram ? (
        <MermaidDiagram code={code} loading={loading} />
      ) : renderedHtml !== null ? (
        <pre dangerouslySetInnerHTML={{ __html: renderedHtml }}></pre>
      ) : (
        <pre>{code}</pre>
      )}
    </div>
  )
})
