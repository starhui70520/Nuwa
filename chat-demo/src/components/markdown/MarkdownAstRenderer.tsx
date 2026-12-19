/**
 * @file MarkdownAstRenderer.tsx
 * @description Markdown AST（mdast）递归 React 视图渲染器（模块职责：将预解析的 `mdast.Root` 抽象语法树安全映射为语义化 HTML、GFM 表格/任务列表、数学公式、代码块及分组搜索引用角标）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Markdown.tsx`（传入节流并解析后的 `Root` AST）。
 * - 下游依赖：`CodeBlock`、`Link` / `ImageAsLink`、`InlineMath` / `MathBlock`（`MathFormula.tsx`）与 `CitationLink`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - XSS 防护：原始 `html` AST 节点仅白名单识别单个换行标签 `<br>`，其余原始 HTML 全部作为转义纯文本包裹在 `.ds-markdown-html` 中输出，杜绝恶意 HTML/Script 注入。
 * - 搜索角标聚合：`MarkdownPhrasingContent` 自动扫描连续相邻的 `citation` 节点并合并为 `groupSources`，使用户点击任一紧邻角标时可在侧边栏/抽屉同屏对照该句引用的全部来源。
 * - 布局同步：每当根级块子节点引用更新后，在 `useLayoutEffect` 中同步通知 `onUpdate`（即 `scrollToBottom`），保证流式追加段落时滚动贴底无滞后。
 */
import { createElement, memo, useLayoutEffect, useMemo, useRef, type ReactNode } from 'react'
import clsx from 'clsx'
import type {
  BlockContent,
  DefinitionContent,
  List as ListNode,
  PhrasingContent,
  Root,
  Table as TableNode,
} from 'mdast'
import { CitationLink } from '../search/CitationLink.js'
import { CodeBlock } from './CodeBlock.js'
import { ImageAsLink, Link } from './Link.js'
import { InlineMath, MathBlock } from './MathFormula.js'

/** 安全处理原始 HTML 片段：仅单标签 br 转为真实换行，其余按纯文本转义展示 */
const Html = memo(function Html({ value }: { value: string }) {
  if (/^<br\s*\/?>$/i.test(value)) {
    return <br />
  }
  return <span className="ds-markdown-html">{value}</span>
})

/** 有序/无序列表及 GFM 任务清单列表渲染组件 */
const List = memo(function List({ node, loading }: { node: ListNode; loading: boolean }) {
  const ListTag = node.ordered ? 'ol' : 'ul'
  return (
    <ListTag start={node.ordered ? node.start || undefined : undefined}>
      {node.children.map((child, index) => {
        // GFM: task item 的 checked 为 boolean；普通 listItem 为 null
        const checked = child.checked
        const isTaskItem = typeof checked === 'boolean'
        return (
          <li key={index} className={isTaskItem ? 'ds-markdown-task-list-item' : undefined}>
            {isTaskItem ? (
              // □ U+25A1 / ☑ U+2611
              <span className="ds-markdown-task-checkbox">{checked ? '☑  ' : '□  '}</span>
            ) : null}
            <MarkdownBlockContentOrDefinitionContent nodes={child.children} loading={loading} />
          </li>
        )
      })}
    </ListTag>
  )
})

/** GFM 表格渲染组件（自动包裹横向滚动容器并按表头列数补齐缺省单元格） */
const Table = memo(function Table({ node, loading }: { node: TableNode; loading: boolean }) {
  const columnCount = node.children[0]?.children.length
  return (
    <div className="markdown-table-wrapper">
      <table>
        {node.children[0] ? (
          <thead>
            <tr>
              {node.children[0].children.map((cell, cellIndex) => {
                return (
                  <th key={cellIndex}>
                    <MarkdownPhrasingContent nodes={cell.children} loading={loading} />
                  </th>
                )
              })}
            </tr>
          </thead>
        ) : null}
        {node.children[1] ? (
          <tbody>
            {node.children.slice(1).map((row, rowIndex) => {
              const curColumnCount = row.children.length || 0
              return (
                <tr key={rowIndex}>
                  {row.children.map((cell, cellIndex) => {
                    return (
                      <td key={cellIndex}>
                        <MarkdownPhrasingContent nodes={cell.children} loading={loading} />
                      </td>
                    )
                  })}
                  {/* 补齐到列数 */}
                  {Array.from({ length: columnCount - curColumnCount }).map((_, idx) => (
                    <td key={`ptd_${idx}`} />
                  ))}
                </tr>
              )
            })}
          </tbody>
        ) : null}
      </table>
    </div>
  )
})

/** 行内短语节点序列渲染器（负责连续相邻搜索引用角标的分组归并） */
const MarkdownPhrasingContent = memo(function MarkdownPhrasingContent({
  nodes,
  loading,
}: {
  nodes: PhrasingContent[]
  loading: boolean
}) {
  return (
    <>
      {nodes.map((node, index) => {
        if (node.type === 'citation') {
          // 相邻角标（如 2 8 / 5 7 10）归为一组，点击任意小标时抽屉同屏展示该处引用的全部网页
          let start = index
          while (start > 0 && nodes[start - 1]?.type === 'citation') {
            start -= 1
          }
          let end = index
          while (end + 1 < nodes.length && nodes[end + 1]?.type === 'citation') {
            end += 1
          }
          const groupSources = []
          for (let j = start; j <= end; j++) {
            const item = nodes[j]
            if (item?.type === 'citation') {
              groupSources.push(item.source)
            }
          }
          return (
            <CitationLink
              key={index}
              source={node.source}
              groupSources={groupSources.length > 1 ? groupSources : undefined}
            />
          )
        }
        return <MarkdownPhrasingContentItem key={index} node={node} loading={loading} />
      })}
    </>
  )
})

/** 单个行内短语 AST 节点分发渲染组件 */
const MarkdownPhrasingContentItem = memo(function MarkdownPhrasingContentItem({
  node,
  loading,
}: {
  node: PhrasingContent
  loading: boolean
}) {
  switch (node.type) {
    case 'inlineMath':
      return <InlineMath value={node.value} loading={loading} />
    case 'break':
      return <br />
    case 'emphasis':
      return (
        <em>
          <MarkdownPhrasingContent nodes={node.children} loading={loading} />
        </em>
      )
    case 'image':
      return <ImageAsLink node={node} />
    case 'html':
      return <Html value={node.value} />
    case 'inlineHtmlSpan':
      return createElement(
        node.tag,
        null,
        <MarkdownPhrasingContent nodes={node.children} loading={loading} />
      )
    case 'inlineCode':
      return <code>{node.value}</code>
    case 'link':
      return (
        <Link node={node}>
          <MarkdownPhrasingContent nodes={node.children} loading={loading} />
        </Link>
      )
    case 'strong':
      return (
        <strong>
          <MarkdownPhrasingContent nodes={node.children} loading={loading} />
        </strong>
      )
    case 'text':
      return <TextContent>{node.value}</TextContent>
    case 'citation':
      return <CitationLink source={node.source} />
    default:
      // 删除线、脚注、引用式链接已在解析时换成文本
      return null
  }
})

// 按 \n 拆行插 <br>：源文每个换行（含软换行）都渲染为视觉换行；单行文本直出字符串，避免生成大量冗余 span 节点
/** 纯文本节点渲染组件：按换行符拆分为文本与 `<br />`，保留模型输出的所有软硬换行 */
const TextContent = memo(function TextContent({ children }: { children: string }) {
  if (!children.includes('\n') && !children.includes('\r')) {
    return children
  }
  const lines = children.split(/\r?\n/)
  const result: ReactNode[] = []
  for (let index = 0; index < lines.length; index++) {
    if (index > 0) {
      result.push(<br key={index} />)
    }
    if (lines[index]) {
      result.push(lines[index])
    }
  }
  return result
})

/** 块级与定义级 AST 节点列表递归分发渲染组件 */
const MarkdownBlockContentOrDefinitionContent = memo(
  function MarkdownBlockContentOrDefinitionContent({
    nodes,
    loading,
  }: {
    nodes: Array<BlockContent | DefinitionContent>
    loading: boolean
  }) {
    return nodes.map((node, index) => {
      switch (node.type) {
        case 'math':
          return <MathBlock key={index} value={node.value} loading={loading} />
        case 'thematicBreak':
          return <hr key={index} />
        case 'blockquote':
          return (
            <blockquote key={index}>
              <MarkdownBlockContentOrDefinitionContent nodes={node.children} loading={loading} />
            </blockquote>
          )
        case 'html':
          return <Html key={index} value={node.value} />
        case 'heading':
          return node.children.length === 0
            ? null
            : createElement(
                `h${node.depth}`,
                { key: index },
                <MarkdownPhrasingContent nodes={node.children} loading={loading} />
              )
        case 'paragraph':
          return (
            <p key={index} className="ds-markdown-paragraph">
              <MarkdownPhrasingContent nodes={node.children} loading={loading} />
            </p>
          )
        case 'code':
          return (
            <CodeBlock
              key={index}
              code={node.value}
              infostring={node.lang || 'text'}
              loading={loading}
            />
          )
        case 'table':
          return <Table node={node} key={index} loading={loading} />
        case 'list':
          return <List key={index} node={node} loading={loading} />
        default:
          // 脚注与定义已在解析时换成段落
          return null
      }
    })
  }
)

/** Markdown AST 根容器渲染组件（在布局提交后同步触发滚动跟随回调 `onUpdate`） */
export const MarkdownAstRenderer = memo(function MarkdownAstRenderer({
  ast,
  onUpdate,
  className,
  loading = false,
}: {
  ast: Root
  className?: string
  loading?: boolean
  /**
   * layoutEffect 之后触发 -> 进行页面滚动
   */
  onUpdate: () => void
}) {
  const onUpdateRef = useRef<() => void>(() => 0)
  onUpdateRef.current = onUpdate
  useLayoutEffect(() => {
    onUpdateRef.current()
  }, [ast.children])

  return useMemo(
    () => (
      <div className={clsx('ds-markdown', className)}>
        {/* 解析器在根节点下产出块级内容。 */}
        <MarkdownBlockContentOrDefinitionContent
          nodes={ast.children as Array<BlockContent | DefinitionContent>}
          loading={loading}
        />
      </div>
    ),
    [className, ast.children, loading]
  )
})
