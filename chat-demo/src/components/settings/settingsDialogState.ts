/**
 * @file settingsDialogState.ts
 * @description 全局设置弹窗开关与目标分栏路由 Zustand 状态模块（模块职责：提供跨组件命令式打开指定设置分栏、关闭设置弹窗及发送前校验有效鉴权凭据的统一门禁函数）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Sider`（底部头像打开 `'general'`、余额徽标打开 `'balance'`）、`AssistantMessage`（401 错误提示打开 `'account'`）、`ChatInput` / `UserMessage`（发送/上传前调用 `ensureApiKey` 门禁）。
 * - 下游依赖：`hasActiveCredential` / `useSettings`（`services/settings.js`）与 `SettingsDialog.tsx` 订阅方。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 登出自动复位：模块加载时订阅 `useSettings`，一旦检测到账号从「有可用凭据」变为「无可用凭据」（例如用户在设置页内点击退出登录回到引导屏），立即自动重置 `open: false, section: 'general'`，防止下次新账号登录进聊天页时残留上一次打开的设置弹窗。
 */
import { create } from 'zustand'
import { hasActiveCredential, useSettings } from '../../services/settings.js'

/** 设置弹窗初始入口：通用 / 账号管理 / 余额与套餐 / 数据管理 */
export type SettingsSection = 'general' | 'account' | 'balance' | 'data'

/** 设置弹窗：侧边栏底部、没有可用凭据时的操作与 401 提示都可以打开 */
export const useSettingsDialog = create(() => ({
  open: false,
  section: 'general' as SettingsSection,
  requestId: 0,
}))

/** 打开全局设置弹窗并定位至指定功能分栏 */
export const openSettings = (section: SettingsSection) =>
  useSettingsDialog.setState((state) => ({
    open: true,
    section,
    requestId: state.requestId + 1,
  }))

/** 关闭全局设置弹窗 */
export const closeSettings = () => useSettingsDialog.setState({ open: false })

// The dialog store outlives the chat screen. A new selection should open the chat
// directly, even if the previous account signed out from inside its settings.
useSettings.subscribe((current, previous) => {
  if (hasActiveCredential(previous) && !hasActiveCredential(current)) {
    useSettingsDialog.setState({ open: false, section: 'general' })
  }
})

/** 没有可用凭据时打开设置并选中「账号管理」，返回是否已有可用凭据 */
export const ensureApiKey = () => {
  if (hasActiveCredential()) {
    return true
  }
  openSettings('account')
  return false
}
