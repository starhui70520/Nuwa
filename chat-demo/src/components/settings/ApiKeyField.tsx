/**
 * @file ApiKeyField.tsx
 * @description API Key 掩码展示、原地编辑与多端确认提交组件（模块职责：协调 API Key 的星号脱敏只读态、一键切换启用 `api-key` 鉴权模式、密码输入框编辑态，以及桌面端行内「确定」与移动端独立底部通栏「确定」按钮）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SettingsDialog.tsx`（「账号管理」子页调用 `useApiKeyEditor` 并分别挂载 `ApiKeyField` 与移动端 `ApiKeyConfirm`）。
 * - 下游依赖：`useApiKeyForm`（草稿隔离与在线校验）、`useSettings` / `setAuthMode`、`useIsMobile`、`Button` 与 `IconButton`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 焦点保持与自动收起：点击「确定」按钮在 `onMouseDown` 中调用 `event.preventDefault()` 阻止输入框失焦，避免先触发 `onBlur` 退出编辑态而吞掉点击提交；若已有保存 Key 且未输入新内容直接失焦，则自动退回掩码只读态。
 * - 绑定变更强提示：当用户修改了 API 协议或 Base URL（`form.bindingChanged === true`）时强制切入重输态并提示重新输入目标服务对应的 API Key，防止旧密钥误发往新端点。
 */
import { useState } from 'react'
import { IconEditOutline16 } from '../base/icons.js'
import { setAuthMode, useSettings } from '../../services/settings.js'
import { useIsMobile } from '../../app/viewport.js'
import { Button } from '../base/Button.js'
import { IconButton } from '../base/IconButton.js'
import { useApiKeyForm } from './useApiKeyForm.js'
import { useTranslate } from '../../i18n/index.js'
import styles from './Settings.module.css'

/** API Key 的编辑状态：输入框与移动端底部的「确定」按钮共用 */
export const useApiKeyEditor = () => {
  const apiKey = useSettings((state) => state.apiKey)
  const [editing, setEditing] = useState(false)
  const form = useApiKeyForm(() => setEditing(false))
  return { apiKey, editing, setEditing, form, showInput: !apiKey || editing || form.bindingChanged }
}

type ApiKeyEditor = ReturnType<typeof useApiKeyEditor>

/** API Key：保存后只显示掩码，点编辑按钮才能重新输入 */
export const ApiKeyField = ({ editor }: { editor: ApiKeyEditor }) => {
  const t = useTranslate()
  const isMobile = useIsMobile()
  const authMode = useSettings((state) => state.authMode)
  const { apiKey, editing, setEditing, form, showInput } = editor

  return (
    <div className={styles.cell}>
      <div className={styles.apiKey}>
        <div className={styles.label}>{t('apiKeyStart')}</div>
        {!showInput && apiKey ? (
          <div className={styles.apiKeySaved}>
            <span className={styles.apiKeyMask}>{'*'.repeat(apiKey.length)}</span>
            <span className={styles.apiKeyActions}>
              {authMode !== 'api-key' ? (
                <Button variant="outlined" size="s" onClick={() => setAuthMode('api-key')}>
                  {t('apiKeyEnableButton')}
                </Button>
              ) : null}
              <IconButton
                tone="primary"
                icon={<IconEditOutline16 />}
                tooltip={t('apiKeyEdit')}
                onClick={() => setEditing(true)}
              />
            </span>
          </div>
        ) : (
          <div className={styles.apiKeyInput}>
            <input
              type="password"
              placeholder={t('apiKeyPlaceholder')}
              autoComplete="off"
              spellCheck={false}
              // 移动端打开设置时不弹键盘，点编辑后才聚焦
              autoFocus={!isMobile || editing}
              value={form.value}
              disabled={form.verifying}
              onChange={(event) => form.setValue(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
                  void form.submit()
                }
              }}
              onBlur={() => {
                // 修改时没输入就离开，回到已保存的状态
                if (apiKey && !form.value.trim()) {
                  setEditing(false)
                }
              }}
            />
            {!isMobile && form.value.trim() ? (
              <>
                <span className={styles.divider} />
                <button
                  type="button"
                  className={styles.confirm}
                  disabled={form.verifying}
                  // 保持输入框焦点
                  onMouseDown={(event) => event.preventDefault()}
                  onClick={() => void form.submit()}
                >
                  {form.verifying ? t('apiKeyVerifying') : t('confirm')}
                </button>
              </>
            ) : null}
          </div>
        )}
        {apiKey && form.bindingChanged ? (
          <div className={styles.description}>{t('apiProviderReenterKey')}</div>
        ) : null}
        {showInput && form.error ? <div className={styles.error}>{form.error}</div> : null}
      </div>
    </div>
  )
}

/** 移动端：输入 API Key 时在选项下方显示整行「确定」 */
export const ApiKeyConfirm = ({ editor: { showInput, form } }: { editor: ApiKeyEditor }) => {
  const t = useTranslate()
  return showInput && form.value.trim() ? (
    <button
      type="button"
      className={styles.mobileConfirm}
      disabled={form.verifying}
      onMouseDown={(event) => event.preventDefault()}
      onClick={() => void form.submit()}
    >
      {form.verifying ? t('apiKeyVerifying') : t('confirm')}
    </button>
  ) : null
}
