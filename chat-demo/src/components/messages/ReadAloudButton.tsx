/**
 * @file ReadAloudButton.tsx
 * @description 助手回复语音朗读（TTS）开关按钮组件（模块职责：订阅全局单通道朗读状态，为当前回复切换播放图标与动态声波竖条，并触发开始/停止朗读及错误轻提示）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`AssistantMessage.tsx` 底部操作栏（仅当有可朗读正文且非拒答消息时渲染）。
 * - 下游依赖：`useReadAloud` / `toggleReadAloud` / `describeReadAloudError`（`services/speech/readAloud.js`）、`ReadingBars`、`IconButton` 与 `showToast`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 精准状态隔离：选择器仅对比 `state.messageId === messageId`，确保其他消息不会因某一条消息开始朗读而发生无谓重渲染。
 * - 提示文案随 `idle` 与 `loading` / `playing` 态自动切换 `ttsPlay` / `ttsStop`，同步更新按钮 `aria-label`。
 */
import { useTranslate } from '../../i18n/index.js'
import {
  describeReadAloudError,
  toggleReadAloud,
  useReadAloud,
} from '../../services/speech/readAloud.js'
import { IconPlayMediaOutline16 } from '../base/icons.js'
import { IconButton } from '../base/IconButton.js'
import { showToast } from '../base/toastState.js'
import { ReadingBars } from './ReadingBars.js'

/** 朗读按钮：未朗读时点击开始，加载中或朗读中点击停止；正文原样提交，由服务端过滤 markdown */
export const ReadAloudButton = ({ messageId, text }: { messageId: string; text: string }) => {
  const t = useTranslate()
  const status = useReadAloud((state) => (state.messageId === messageId ? state.status : 'idle'))
  return (
    <IconButton
      icon={status === 'idle' ? <IconPlayMediaOutline16 /> : <ReadingBars mode={status} />}
      tooltip={status === 'idle' ? t('ttsPlay') : t('ttsStop')}
      tooltipPlacement="bottom"
      onClick={() =>
        toggleReadAloud(messageId, text, (error) => showToast(describeReadAloudError(error)))
      }
    />
  )
}
