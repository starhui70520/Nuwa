/**
 * @file CopyButton.tsx
 * @description 消息文本一键复制图标按钮组件（模块职责：调用跨端剪贴板写入接口复制指定文本，并在成功后的 1 秒冷却期内切换为对勾反馈图标）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`UserMessage.tsx`（复制用户提问原文）与 `AssistantMessage.tsx`（复制助手回复或错误说明文本）。
 * - 下游依赖：`copyText`（`utils/clipboard.js`）、`IconButton`、`showToast` 与 `useTranslate`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 节流与防泄漏：`copied === true` 期间忽略重复点击；组件卸载时通过 `useEffect` 清理 `timerRef` 定时器句柄。
 * - 剪贴板权限受阻或写入失败时弹出 `copyFailed` 全局轻提示告知用户。
 */
import { useEffect, useRef, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import { IconCheckOutline16, IconCopyOutline16 } from '../base/icons.js'
import { IconButton } from '../base/IconButton.js'
import { showToast } from '../base/toastState.js'
import { copyText } from '../../utils/clipboard.js'

/** 复制成功后图标换成对勾 1 秒，期间再次点击不重复复制 */
export const CopyButton = ({ text }: { text: string }) => {
  const t = useTranslate()
  const [copied, setCopied] = useState(false)
  const timerRef = useRef<ReturnType<typeof setTimeout>>(undefined)
  useEffect(() => () => clearTimeout(timerRef.current), [])

  return (
    <IconButton
      icon={copied ? <IconCheckOutline16 /> : <IconCopyOutline16 />}
      tooltip={t('copy')}
      tooltipPlacement="bottom"
      onClick={async () => {
        if (copied) {
          return
        }
        if (!(await copyText(text))) {
          showToast({ key: 'copyFailed' })
          return
        }
        setCopied(true)
        timerRef.current = setTimeout(() => setCopied(false), 1000)
      }}
    />
  )
}
