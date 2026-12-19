/**
 * @file VoiceButton.tsx
 * @description 语音输入状态触发按钮组件（模块职责：根据 `idle` / `recording` / `transcribing` 三态切换声波入口图标、双层呼吸光圈麦克风动效与转写加载态，并在录音中同步渲染计时读秒）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ChatInput.tsx`（输入框右下角操作区或紧凑手表栏）。
 * - 下游依赖：`Tooltip`、`useTranslate`、`icons` 及 `VoiceInputStatus` 类型。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 非安全上下文（`disabled === true`）时保留按钮挂载并使用 `aria-disabled` 配合 `Tooltip` 提示用户「语音输入需要 HTTPS」，而非原生 `disabled` 吞掉鼠标悬停事件导致无法看到禁用原因。
 * - 动态同步 `aria-label`（开始语音/停止录音/取消转写/HTTPS 提示）与 `aria-pressed={recording}`，确保屏幕阅读器准确感知当前录音开关状态。
 */
import clsx from 'clsx'
import { useTranslate } from '../../i18n/index.js'
import { IconMicFill16, IconMicOutline16, IconVoiceWaveCircle22 } from '../base/icons.js'
import { Tooltip } from '../base/Tooltip.js'
import type { VoiceInputStatus } from './useVoiceInput.js'
import styles from './VoiceButton.module.css'

/**
 * 语音输入按钮。
 * 录音中为两层圆：外层半透明光圈 + 内层实心品牌色；
 * 外层先展开、内层随后放大，之后外层按固定节奏呼吸，与音量无关。
 * 按钮左侧显示「录音中 Ns」，窄屏不展示读秒。
 */
export const VoiceButton = ({
  status,
  disabled = false,
  seconds,
  onClick,
}: {
  status: VoiceInputStatus
  /** 非安全上下文中按钮置灰，tooltip 提示录音需要 HTTPS */
  disabled?: boolean
  /** 本次录音已录秒数，录音中显示在按钮左侧 */
  seconds: number
  onClick: () => void
}) => {
  const t = useTranslate()
  const recording = status === 'recording'

  const label = disabled
    ? t('voiceInputRequiresHttps')
    : recording
      ? t('voiceInputStop')
      : status === 'transcribing'
        ? t('voiceInputCancel')
        : t('voiceInput')

  return (
    <>
      {recording ? <span className={styles.timer}>{t('voiceInputTimer', { seconds })}</span> : null}
      <Tooltip content={label}>
        <button
          type="button"
          className={clsx(
            styles.button,
            recording && styles.recording,
            disabled && styles.disabled
          )}
          aria-label={label}
          aria-pressed={recording}
          aria-disabled={disabled}
          onClick={() => {
            if (!disabled) {
              onClick()
            }
          }}
        >
          {recording ? (
            <span className={styles.active}>
              <span className={styles.halo} />
              <span className={styles.core} />
              <span className={styles.outline}>
                <IconMicOutline16 />
              </span>
              <span className={styles.glyph}>
                <IconMicFill16 />
              </span>
            </span>
          ) : status === 'transcribing' ? (
            <span className={styles.loading} />
          ) : (
            <IconVoiceWaveCircle22 />
          )}
        </button>
      </Tooltip>
    </>
  )
}
