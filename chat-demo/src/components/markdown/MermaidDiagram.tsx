/**
 * @file MermaidDiagram.tsx
 * @description Mermaid 流程图/时序图流式增量渲染组件（模块职责：跟随当前亮暗主题异步编译 Mermaid 源码为 SVG 图像，并在流式生成期间通过前缀回退保持图形连续展示）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`CodeBlock.tsx`（当围栏代码块语言标识为 `mermaid` 且处于「图表」视图时挂载）。
 * - 下游依赖：`renderMermaid`（`services/markdown/mermaid.js`）、`useTheme` 主题钩子与 `useTranslate`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 流式合并与前缀降级：流式阶段通过 `latestCodeRef` + 100ms 定时轮询合并高频 token，避免每次 props 变更重启 `useEffect`；若末行半截语法导致编译失败，自动裁掉未完成末行尝试渲染前置完整行，仅在流式彻底结束（`loading === false`）且仍失败时才展示错误状态（`role="status"`）。
 * - 安全沙箱隔离：编译产出的 SVG 编码为 `data:image/svg+xml;charset=utf-8,...` 并通过 `<img src=...>` 承载，利用浏览器对 `<img>` 内嵌 SVG 的脚本执行禁令彻底隔绝 SVG XSS 风险。
 */
import { useTranslate } from '../../i18n/index.js'
import { memo, useEffect, useRef, useState } from 'react'
import { useTheme } from '../../app/theme.js'
import { renderMermaid } from '../../services/markdown/mermaid.js'

/** 流式绘制最新内容、保留上次有效图；回答结束后才显示渲染错误。 */
export const MermaidDiagram = memo(function MermaidDiagram({
  code,
  loading,
}: {
  code: string
  loading: boolean
}) {
  const t = useTranslate()
  const dark = useTheme() === 'dark'
  const [result, setResult] = useState({ svg: '', failedCode: null as string | null })
  const latestCodeRef = useRef(code)
  latestCodeRef.current = code
  // 流式阶段从 ref 取最新文本，避免每个片段都取消绘制；结束后立即绘制完整内容。
  const finalCode = loading ? null : code

  useEffect(() => {
    let cancelled = false
    let timer: ReturnType<typeof setTimeout> | undefined
    let previousCode: string | undefined
    let displayedCode: string | undefined

    const draw = async (input: string) => {
      if (input === displayedCode || cancelled) {
        return
      }
      const svg = await renderMermaid(input, dark, () => cancelled)
      if (svg && !cancelled) {
        displayedCode = input
        setResult({ svg, failedCode: null })
      }
    }

    const renderLatest = async () => {
      const input = latestCodeRef.current
      if (input !== previousCode) {
        previousCode = input
        try {
          await draw(input)
        } catch {
          if (!cancelled) {
            if (loading) {
              // 流式片段的末行可能包含未完成的节点，仅绘制前面的完整行。
              const text = input.trimEnd()
              const lineEnd = Math.max(text.lastIndexOf('\n'), text.lastIndexOf('\r'))
              const prefix = text.slice(0, Math.max(0, lineEnd))
              // 已显示的内容覆盖当前前缀时保持图形。
              if (prefix && !displayedCode?.startsWith(prefix)) {
                try {
                  await draw(prefix)
                } catch {
                  // 前缀也可能尚未构成完整语法，保留已有图。
                }
              }
            } else {
              setResult({ svg: '', failedCode: input })
            }
          }
        }
      }
      // 当前帧结束后绘制最新片段，连续输入合并为一次绘制。
      if (!cancelled && loading) {
        timer = setTimeout(renderLatest, 100)
      }
    }

    void renderLatest()
    return () => {
      cancelled = true
      clearTimeout(timer)
    }
  }, [dark, loading, finalCode])

  if (!code.trim() || !result.svg) {
    return (
      <div className="md-mermaid-status" role="status">
        {!loading && !code.trim()
          ? t('mermaidEmpty')
          : !loading && result.failedCode === code
            ? t('mermaidRenderFail')
            : t('mermaidLoading')}
      </div>
    )
  }

  return (
    <div className="md-mermaid-diagram">
      <img
        alt={t('mermaidDiagram')}
        src={'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(result.svg)}
      />
    </div>
  )
})
