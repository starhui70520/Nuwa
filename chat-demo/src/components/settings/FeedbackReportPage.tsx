/**
 * @file FeedbackReportPage.tsx
 * @description 问题反馈与脱敏诊断日志上报子页面（模块职责：提供官方反馈 QQ 群一键跳转/群号复制、问题分类选择、问题描述与联系方式表单、可选设备信息及脱敏错误日志预览与上报，并在提交成功后生成可复制的定位记录码）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SettingsDialog.tsx`（当设置面板导航至 `page === 'feedback'` 子视图时挂载）。
 * - 下游依赖：`collectDeviceInfo` / `getAppLogs` / `submitIssueReport`（`services/errorLog.js`）、`DeepSeekMigration` / `isNativeAndroid`（原生拉起手机 QQ 群资料卡）与 `Button`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 隐私透明可控：默认勾选附带设备信息与脱敏日志（不含 API Key），并提供「预览附带信息」折叠区直接展示待发送 JSON 载荷；用户取消勾选后预览与实际上报均剥离设备及日志数据。
 * - 跨端加群与剪贴板降级：Android 原生优先通过桥接拉起手机 QQ，未安装或非 Android 环境自动使用 `mqqapi://` Scheme 并配合 `navigator.clipboard` + `execCommand('copy')` 双栈降级复制群号保底。
 */
import { useEffect, useRef, useState } from 'react'
import { useTranslate, type TranslationKey } from '../../i18n/index.js'
import {
  collectDeviceInfo,
  getAppLogs,
  ISSUE_TYPE_OPTIONS,
  submitIssueReport,
  type AppDeviceInfo,
  type AppLogEntry,
} from '../../services/errorLog.js'
import { DeepSeekMigration, isNativeAndroid } from '../../services/nativeBridge.js'
import { Button } from '../base/Button.js'

/** 问题分类原始标识到多语言翻译键的映射表（保持上报服务端字段值兼容的同时支持双语界面） */
const ISSUE_TYPE_LABEL_KEYS: Record<(typeof ISSUE_TYPE_OPTIONS)[number], TranslationKey> = {
  页面白屏或闪退: 'feedbackIssueCrash',
  '对话报错 / 无法回复': 'feedbackIssueReplyError',
  语音或朗读异常: 'feedbackIssueVoice',
  一键导入记录失败: 'feedbackIssueImport',
  '文件 / 图片上传失败': 'feedbackIssueUpload',
  界面显示或排版异常: 'feedbackIssueUi',
  其他问题: 'feedbackIssueOther',
}

/** 官方用户反馈交流 QQ 群号 */
const FEEDBACK_QQ_GROUP = '4502059'
/** 移动端拉起 QQ 群资料卡的原生 Deep Link URI */
const FEEDBACK_QQ_GROUP_URI =
  `mqqapi://card/show_pslcard?src_type=internal&version=1&uin=${FEEDBACK_QQ_GROUP}&card_type=group&source=qrcode`

/** 优先走异步 Clipboard API、失败时回退隐藏只读 textarea 选区复制的兼容写入辅助函数 */
const copyText = async (text: string): Promise<boolean> => {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text)
      return true
    }
  } catch {
    // 降级到传统选区复制，兼容旧版 Android WebView
  }
  try {
    const textarea = document.createElement('textarea')
    textarea.value = text
    textarea.setAttribute('readonly', '')
    textarea.style.position = 'fixed'
    textarea.style.opacity = '0'
    document.body.appendChild(textarea)
    textarea.select()
    const ok = document.execCommand('copy')
    document.body.removeChild(textarea)
    return ok
  } catch {
    return false
  }
}

/** 问题反馈与脱敏错误日志上报设置子页面组件 */
export const FeedbackReportPage = () => {
  const t = useTranslate()
  const [issueType, setIssueType] = useState<string>(ISSUE_TYPE_OPTIONS[0])
  const [description, setDescription] = useState('')
  const [contact, setContact] = useState('')
  const [includeLogs, setIncludeLogs] = useState(true)
  const [showPreview, setShowPreview] = useState(false)
  const [logs, setLogs] = useState<AppLogEntry[]>(() => getAppLogs())
  const [deviceInfo, setDeviceInfo] = useState<AppDeviceInfo | null>(null)
  const [submitting, setSubmitting] = useState(false)
  const [submitError, setSubmitError] = useState<string | null>(null)
  const [reportCode, setReportCode] = useState<string | null>(null)
  const [copied, setCopied] = useState(false)
  const [qqCopied, setQqCopied] = useState(false)
  const [qqHint, setQqHint] = useState<string | null>(null)
  const qqHintTimerRef = useRef<number | null>(null)

  useEffect(() => {
    setLogs(getAppLogs())
    void collectDeviceInfo().then(setDeviceInfo)
    return () => {
      if (qqHintTimerRef.current !== null) {
        window.clearTimeout(qqHintTimerRef.current)
      }
    }
  }, [])

  const showQqNotice = (message: string, markCopied = false) => {
    if (qqHintTimerRef.current !== null) {
      window.clearTimeout(qqHintTimerRef.current)
    }
    setQqHint(message)
    if (markCopied) {
      setQqCopied(true)
    }
    qqHintTimerRef.current = window.setTimeout(() => {
      setQqHint(null)
      setQqCopied(false)
      qqHintTimerRef.current = null
    }, 3200)
  }

  const handleCopyQqGroup = async () => {
    const ok = await copyText(FEEDBACK_QQ_GROUP)
    if (ok) {
      showQqNotice(t('feedbackQqCopiedNotice', { group: FEEDBACK_QQ_GROUP }), true)
    }
  }

  const handleOpenQqGroup = async () => {
    if (isNativeAndroid()) {
      try {
        const res = await DeepSeekMigration.openQQGroup({ groupNumber: FEEDBACK_QQ_GROUP })
        if (res?.opened) {
          return
        }
      } catch {
        // 降级复制群号
      }
      const ok = await copyText(FEEDBACK_QQ_GROUP)
      showQqNotice(
        ok
          ? t('feedbackQqMissingCopiedNotice', { group: FEEDBACK_QQ_GROUP })
          : t('feedbackQqMissingManualNotice', { group: FEEDBACK_QQ_GROUP }),
        ok
      )
      return
    }
    const ok = await copyText(FEEDBACK_QQ_GROUP)
    window.location.href = FEEDBACK_QQ_GROUP_URI
    showQqNotice(
      ok
        ? t('feedbackQqLaunchingCopiedNotice', { group: FEEDBACK_QQ_GROUP })
        : t('feedbackQqLaunchingNotice', { group: FEEDBACK_QQ_GROUP }),
      ok
    )
  }

  const renderQqGroupCard = () => (
    <div
      style={{
        padding: '14px 16px',
        borderRadius: '16px',
        backgroundColor: 'var(--dsw-alias-bg-layer-2, rgba(128,128,128,0.08))',
        display: 'flex',
        flexDirection: 'column',
        gap: '10px',
        textAlign: 'left',
      }}
    >
      <div
        style={{
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'space-between',
          gap: '12px',
          flexWrap: 'wrap',
        }}
      >
        <div style={{ minWidth: 0, flex: '1 1 180px' }}>
          <div style={{ fontSize: '14px', fontWeight: 600, marginBottom: '2px' }}>
            {t('feedbackQqCardTitle')}
          </div>
          <div
            style={{
              fontSize: '12px',
              color: 'var(--dsw-alias-label-secondary, #666)',
              lineHeight: '18px',
            }}
          >
            {t('feedbackQqGroupPrefix')}
            <span style={{ fontFamily: 'monospace', fontWeight: 600 }}>{FEEDBACK_QQ_GROUP}</span>
            {reportCode ? t('feedbackQqGroupSendCodeHint') : t('feedbackQqGroupWelcomeHint')}
          </div>
        </div>
        <div style={{ display: 'flex', gap: '8px', flexWrap: 'wrap' }}>
          <Button variant="primary" size="s" onClick={() => void handleOpenQqGroup()}>
            {t('feedbackQqOpenBtn')}
          </Button>
          <Button variant="outlined" size="s" onClick={() => void handleCopyQqGroup()}>
            {qqCopied ? t('feedbackQqCopiedBtn') : t('feedbackQqCopyBtn')}
          </Button>
        </div>
      </div>
      {qqHint ? (
        <div style={{ fontSize: '12px', color: '#4d6bfe', lineHeight: '18px' }}>{qqHint}</div>
      ) : null}
    </div>
  )

  const handleSubmit = async () => {
    if (!description.trim()) {
      setSubmitError(t('feedbackDescRequired'))
      return
    }
    setSubmitting(true)
    setSubmitError(null)
    try {
      const result = await submitIssueReport({
        issueType,
        description,
        contact,
        includeLogs,
      })
      setReportCode(result.code)
      setCopied(false)
    } catch (err) {
      setSubmitError(err instanceof Error ? err.message : String(err))
    } finally {
      setSubmitting(false)
    }
  }

  const handleCopyCode = async () => {
    if (!reportCode) {
      return
    }
    const ok = await copyText(reportCode)
    setCopied(ok)
    if (ok) {
      window.setTimeout(() => setCopied(false), 2000)
    }
  }

  if (reportCode) {
    return (
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        <div
          style={{
            padding: '20px',
            borderRadius: '16px',
            backgroundColor: 'var(--dsw-alias-bg-layer-2, rgba(128,128,128,0.08))',
            textAlign: 'center',
          }}
        >
          <div style={{ fontSize: '16px', fontWeight: 600, marginBottom: '8px' }}>
            {t('feedbackSuccessTitle')}
          </div>
          <div
            style={{
              fontSize: '13px',
              color: 'var(--dsw-alias-label-secondary, #666)',
              marginBottom: '16px',
              lineHeight: '20px',
            }}
          >
            {t('feedbackSuccessDesc')}
          </div>
          <div
            style={{
              padding: '14px 16px',
              borderRadius: '12px',
              backgroundColor: 'var(--dsw-alias-bg-base, #fff)',
              border: '1px solid var(--dsw-alias-border-l1, rgba(128,128,128,0.2))',
              fontFamily: 'monospace',
              fontSize: '22px',
              fontWeight: 700,
              letterSpacing: '1.5px',
              marginBottom: '16px',
              userSelect: 'all',
            }}
          >
            {reportCode}
          </div>
          <div style={{ display: 'flex', gap: '10px', justifyContent: 'center', flexWrap: 'wrap' }}>
            <Button variant="primary" size="m" onClick={() => void handleCopyCode()}>
              {copied ? t('feedbackCodeCopiedBtn') : t('feedbackCodeCopyBtn')}
            </Button>
            <Button
              variant="outlined"
              size="m"
              onClick={() => {
                setReportCode(null)
                setDescription('')
                setSubmitError(null)
                setLogs(getAppLogs())
              }}
            >
              {t('feedbackSubmitAnotherBtn')}
            </Button>
          </div>
        </div>
        {renderQqGroupCard()}
      </div>
    )
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
      {renderQqGroupCard()}
      <div
        style={{
          padding: '16px',
          borderRadius: '16px',
          backgroundColor: 'var(--dsw-alias-bg-layer-2, rgba(128,128,128,0.08))',
          display: 'flex',
          flexDirection: 'column',
          gap: '14px',
        }}
      >
        <div>
          <label
            style={{
              display: 'block',
              fontSize: '13px',
              fontWeight: 500,
              marginBottom: '8px',
            }}
          >
            {t('feedbackIssueTypeLabel')}
          </label>
          <div style={{ display: 'flex', flexWrap: 'wrap', gap: '8px' }}>
            {ISSUE_TYPE_OPTIONS.map((opt) => {
              const active = issueType === opt
              return (
                <button
                  key={opt}
                  type="button"
                  onClick={() => setIssueType(opt)}
                  style={{
                    padding: '6px 12px',
                    borderRadius: '999px',
                    fontSize: '12px',
                    cursor: 'pointer',
                    border: active
                      ? '1px solid #4d6bfe'
                      : '1px solid var(--dsw-alias-border-l1, rgba(128,128,128,0.25))',
                    backgroundColor: active
                      ? 'rgba(77, 107, 254, 0.14)'
                      : 'var(--dsw-alias-bg-base, transparent)',
                    color: active ? '#4d6bfe' : 'inherit',
                    fontWeight: active ? 600 : 400,
                  }}
                >
                  {t(ISSUE_TYPE_LABEL_KEYS[opt])}
                </button>
              )
            })}
          </div>
        </div>

        <div>
          <label
            htmlFor="nuwa-feedback-desc"
            style={{
              display: 'block',
              fontSize: '13px',
              fontWeight: 500,
              marginBottom: '6px',
            }}
          >
            {t('feedbackDescLabel')}
          </label>
          <textarea
            id="nuwa-feedback-desc"
            rows={4}
            value={description}
            onChange={(e) => {
              setDescription(e.target.value)
              if (submitError) {
                setSubmitError(null)
              }
            }}
            placeholder={t('feedbackDescPlaceholder')}
            style={{
              width: '100%',
              boxSizing: 'border-box',
              padding: '10px 12px',
              borderRadius: '12px',
              border: '1px solid var(--dsw-alias-border-l1, rgba(128,128,128,0.25))',
              backgroundColor: 'var(--dsw-alias-bg-base, #ffffff)',
              color: 'inherit',
              fontSize: '13px',
              lineHeight: '20px',
              resize: 'vertical',
              outline: 'none',
            }}
          />
        </div>

        <div>
          <label
            htmlFor="nuwa-feedback-contact"
            style={{
              display: 'block',
              fontSize: '13px',
              fontWeight: 500,
              marginBottom: '6px',
            }}
          >
            {t('feedbackContactLabel')}
          </label>
          <input
            id="nuwa-feedback-contact"
            type="text"
            value={contact}
            onChange={(e) => setContact(e.target.value)}
            placeholder={t('feedbackContactPlaceholder')}
            style={{
              width: '100%',
              boxSizing: 'border-box',
              height: '38px',
              padding: '0 12px',
              borderRadius: '10px',
              border: '1px solid var(--dsw-alias-border-l1, rgba(128,128,128,0.25))',
              backgroundColor: 'var(--dsw-alias-bg-base, #ffffff)',
              color: 'inherit',
              fontSize: '13px',
              outline: 'none',
            }}
          />
        </div>

        <div
          style={{
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            gap: '8px',
            flexWrap: 'wrap',
            fontSize: '12px',
            color: 'var(--dsw-alias-label-secondary, #666)',
          }}
        >
          <label style={{ display: 'inline-flex', alignItems: 'center', gap: '6px', cursor: 'pointer' }}>
            <input
              type="checkbox"
              checked={includeLogs}
              onChange={(e) => setIncludeLogs(e.target.checked)}
            />
            <span>{t('feedbackIncludeLogsLabel', { count: logs.length })}</span>
          </label>
          <button
            type="button"
            onClick={() => setShowPreview((v) => !v)}
            style={{
              border: 'none',
              background: 'none',
              color: '#4d6bfe',
              fontSize: '12px',
              cursor: 'pointer',
              padding: 0,
            }}
          >
            {showPreview ? t('feedbackHidePreview') : t('feedbackShowPreview')}
          </button>
        </div>

        {showPreview ? (
          <pre
            style={{
              margin: 0,
              padding: '10px 12px',
              borderRadius: '10px',
              backgroundColor: 'var(--dsw-alias-bg-base, rgba(0,0,0,0.04))',
              border: '1px solid var(--dsw-alias-border-l1, rgba(128,128,128,0.2))',
              fontSize: '11px',
              lineHeight: '16px',
              maxHeight: '160px',
              overflow: 'auto',
              whiteSpace: 'pre-wrap',
              wordBreak: 'break-all',
            }}
          >
            {JSON.stringify(
              {
                deviceInfo: includeLogs ? deviceInfo : null,
                recentLogs: includeLogs ? logs.slice(-8) : [],
              },
              null,
              2
            )}
          </pre>
        ) : null}

        {submitError ? (
          <div style={{ fontSize: '12px', color: '#e5484d' }}>{submitError}</div>
        ) : null}

        <Button
          variant="primary"
          size="m"
          disabled={submitting}
          onClick={() => void handleSubmit()}
        >
          {submitting ? t('feedbackSubmittingBtn') : t('feedbackSubmitBtn')}
        </Button>
      </div>
    </div>
  )
}
