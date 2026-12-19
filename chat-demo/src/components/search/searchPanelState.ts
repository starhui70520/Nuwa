/**
 * @file searchPanelState.ts
 * @description 搜索结果详情面板全局 Zustand 状态管理模块（模块职责：记录当前激活面板的触发入口标识 `entry` 与待展示的网页来源数组 `sources`）。
 *
 * 调用链与组件层级：
 * - 上游写入方：`CitationLink`、`ReplyArea`、`AssistantMessage` 调用 `toggleSearchPanel`；`MessageList`（切换会话或新增末尾消息时）与 `SearchPanel` 关闭按钮调用 `closeSearchPanel`。
 * - 下游订阅方：`SearchPanel`（渲染面板列表）、`AssistantMessage` 与 `ReplyArea`（高亮当前激活的触发行）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 互斥与翻转语义：点击与当前 `state.entry` 相同的入口时收起面板并清空列表；点击不同入口时原地无缝替换为新入口的 `sources`，无需先关后开。
 */
import { create } from 'zustand'
import type { Source } from '../../services/chat/view.js'

/** 右侧「搜索结果」面板：同一入口再次点击收起，换入口时替换内容 */
type SearchPanelState = {
  /** 打开面板的入口，用于判断再次点击是否收起 */
  entry: string | null
  sources: Source[]
}

/** 搜索结果详情面板 Zustand Store 钩子 */
export const useSearchPanel = create<SearchPanelState>(() => ({ entry: null, sources: [] }))

/** 切换指定入口的搜索结果面板：同入口二次点击则关闭，跨入口点击则替换来源列表 */
export const toggleSearchPanel = (entry: string, sources: Source[]) =>
  useSearchPanel.setState((state) =>
    state.entry === entry ? { entry: null, sources: [] } : { entry, sources }
  )

/** 强制关闭搜索结果详情面板并清空来源列表 */
export const closeSearchPanel = () => useSearchPanel.setState({ entry: null, sources: [] })
