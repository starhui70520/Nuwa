/**
 * @file mobileSiderState.ts
 * @description 移动端侧边栏推拉抽屉全局 Zustand 状态模块（模块职责：管理移动端会话列表抽屉的展开/收起布尔态 `open` 以及手指边缘滑动过程中的跟手归一化进度 `dragProgress`）。
 *
 * 调用链与组件层级：
 * - 上游写入方：`MobileHeader` 菜单按钮调用 `openMobileSider`；`Sider` / `SessionItem` 切换或新建会话后调用 `closeMobileSider`；主布局触摸手势层调用 `setMobileSiderDrag`。
 * - 下游订阅方：`MobileSider`（`Sider.tsx`）与 `Sider`（在抽屉打开时刷新账户余额、关闭时重置批量多选态）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - `dragProgress` 为 `0~1` 浮点数时接管无过渡跟手位移与透明度，手势结束归位后重置为 `null` 交还 CSS 过渡动画控制。
 */
import { create } from 'zustand'

/** 移动端侧边栏抽屉：顶栏菜单按钮或右滑打开，左滑、点遮罩、切换会话或开启新对话后关闭 */
export const useMobileSider = create<{ open: boolean; dragProgress: number | null }>(() => ({
  open: false,
  dragProgress: null,
}))

/** 打开移动端侧边栏抽屉并清除跟手拖拽临时进度 */
export const openMobileSider = () => useMobileSider.setState({ open: true, dragProgress: null })

/** 关闭移动端侧边栏抽屉并清除跟手拖拽临时进度 */
export const closeMobileSider = () => useMobileSider.setState({ open: false, dragProgress: null })

/** 更新移动端侧边栏边缘推拉手势的实时归一化进度（`0~1`，手势结束传 `null`） */
export const setMobileSiderDrag = (dragProgress: number | null) =>
  useMobileSider.setState({ dragProgress })
