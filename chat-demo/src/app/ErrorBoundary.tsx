/**
 * 模块职责：React 渲染树顶层异常捕获边界（ErrorBoundary），防止未捕获渲染错误导致整页白屏，并提供一键刷新、返回恢复及附带诊断日志的异常上报入口。
 * 调用链与依赖：由 `src/main.tsx` 包裹根组件 `App`；捕获异常时调用 `services/errorLog.ts` 的 `recordAppLog` 落盘，用户提交反馈时调用 `submitIssueReport` 上报并返回记录码。
 * 核心约束：
 * - 兜底界面完全使用内联样式与 CSS 变量默认值，不依赖外部业务组件库或 i18n Store，确保在状态仓库或样式模块损坏时依然可靠可交互；
 * - 提交日志期间禁用重复点击，成功后展示唯一 `reportCode` 供开发者排障。
 */
import { Component, type ErrorInfo, type ReactNode } from 'react'
import { recordAppLog, submitIssueReport } from '../services/errorLog.js'

/** 顶层错误边界组件属性。 */
type ErrorBoundaryProps = {
  children: ReactNode
}

/** 顶层错误边界内部状态（捕获的错误对象及日志上报表单状态）。 */
type ErrorBoundaryState = {
  error: Error | null
  showReportForm: boolean
  description: string
  submitting: boolean
  reportCode: string | null
  reportError: string | null
}

/**
 * 顶层 React 异常边界类组件：拦截子树渲染期同步抛错并展示自愈与日志上报面板。
 */
export class ErrorBoundary extends Component<ErrorBoundaryProps, ErrorBoundaryState> {
  override state: ErrorBoundaryState = {
    error: null,
    showReportForm: false,
    description: '',
    submitting: false,
    reportCode: null,
    reportError: null,
  }

  static getDerivedStateFromError(error: Error): Partial<ErrorBoundaryState> {
    return { error }
  }

  override componentDidCatch(error: Error, info: ErrorInfo): void {
    const detail = [error.stack, info.componentStack].filter(Boolean).join('\n')
    recordAppLog('error', 'ErrorBoundary', error.message || 'React render error', detail)
  }

  /** 提交用户补充说明与自动收集的应用错误日志至诊断服务。 */
  private handleSubmitReport = async () => {
    const { error, description } = this.state
    this.setState({ submitting: true, reportError: null })
    try {
      const result = await submitIssueReport({
        issueType: '页面白屏或闪退',
        description:
          description.trim() || `页面渲染异常：${error?.message || 'Unknown error'}`,
        includeLogs: true,
      })
      this.setState({ submitting: false, reportCode: result.code })
    } catch (err) {
      this.setState({
        submitting: false,
        reportError: err instanceof Error ? err.message : String(err),
      })
    }
  }

  override render(): ReactNode {
    if (!this.state.error) {
      return this.props.children
    }

    const { error, showReportForm, description, submitting, reportCode, reportError } = this.state
    const message = error.message || 'Unknown error'

    return (
      <div
        style={{
          minHeight: '100vh',
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'center',
          padding: '24px',
          boxSizing: 'border-box',
          backgroundColor: 'var(--dsw-alias-bg-base, #ffffff)',
          color: 'var(--dsw-alias-label-primary, #1f2329)',
          fontFamily: 'system-ui, -apple-system, sans-serif',
        }}
      >
        <div
          style={{
            width: '100%',
            maxWidth: '420px',
            padding: '24px',
            borderRadius: '16px',
            border: '1px solid rgba(128, 128, 128, 0.2)',
            backgroundColor: 'var(--dsw-alias-bg-layer-2, rgba(128, 128, 128, 0.08))',
          }}
        >
          <div style={{ fontSize: '17px', fontWeight: 600, marginBottom: '8px' }}>
            页面加载出现异常
          </div>
          <div
            style={{
              fontSize: '13px',
              lineHeight: '20px',
              opacity: 0.78,
              marginBottom: '16px',
              wordBreak: 'break-word',
            }}
          >
            {message}
          </div>

          {reportCode ? (
            <div
              style={{
                padding: '12px 14px',
                borderRadius: '12px',
                backgroundColor: 'rgba(77, 107, 254, 0.1)',
                marginBottom: '16px',
                fontSize: '13px',
                lineHeight: '20px',
              }}
            >
              <div style={{ fontWeight: 600, marginBottom: '4px' }}>日志已上报成功</div>
              <div>
                记录码：<strong style={{ fontFamily: 'monospace', fontSize: '15px' }}>{reportCode}</strong>
              </div>
              <div style={{ opacity: 0.75, marginTop: '4px' }}>
                请将此记录码发给开发者以便排查修复。
              </div>
            </div>
          ) : showReportForm ? (
            <div style={{ marginBottom: '16px' }}>
              <textarea
                rows={3}
                value={description}
                onChange={(e) => this.setState({ description: e.target.value })}
                placeholder="简要描述刚才的操作（选填，将自动附带报错日志与设备信息）"
                style={{
                  width: '100%',
                  boxSizing: 'border-box',
                  padding: '10px 12px',
                  borderRadius: '10px',
                  border: '1px solid rgba(128, 128, 128, 0.3)',
                  backgroundColor: 'var(--dsw-alias-bg-base, #ffffff)',
                  color: 'inherit',
                  fontSize: '13px',
                  marginBottom: '8px',
                  resize: 'vertical',
                }}
              />
              {reportError ? (
                <div style={{ color: '#e5484d', fontSize: '12px', marginBottom: '8px' }}>
                  {reportError}
                </div>
              ) : null}
              <button
                type="button"
                disabled={submitting}
                onClick={() => void this.handleSubmitReport()}
                style={{
                  padding: '8px 16px',
                  borderRadius: '999px',
                  border: 'none',
                  backgroundColor: '#18181b',
                  color: '#ffffff',
                  fontSize: '13px',
                  fontWeight: 500,
                  cursor: submitting ? 'default' : 'pointer',
                  opacity: submitting ? 0.6 : 1,
                }}
              >
                {submitting ? '正在提交…' : '确认提交日志'}
              </button>
            </div>
          ) : null}

          <div style={{ display: 'flex', gap: '10px', flexWrap: 'wrap' }}>
            <button
              type="button"
              onClick={() => window.location.reload()}
              style={{
                padding: '8px 16px',
                borderRadius: '999px',
                border: 'none',
                backgroundColor: '#4d6bfe',
                color: '#ffffff',
                fontSize: '14px',
                fontWeight: 500,
                cursor: 'pointer',
              }}
            >
              刷新重试
            </button>
            {!reportCode && !showReportForm ? (
              <button
                type="button"
                onClick={() => this.setState({ showReportForm: true })}
                style={{
                  padding: '8px 16px',
                  borderRadius: '999px',
                  border: '1px solid rgba(128, 128, 128, 0.3)',
                  backgroundColor: 'transparent',
                  color: 'inherit',
                  fontSize: '14px',
                  cursor: 'pointer',
                }}
              >
                上报错误日志
              </button>
            ) : null}
            <button
              type="button"
              onClick={() => {
                this.setState({ error: null, showReportForm: false, reportCode: null, reportError: null })
              }}
              style={{
                padding: '8px 16px',
                borderRadius: '999px',
                border: '1px solid rgba(128, 128, 128, 0.3)',
                backgroundColor: 'transparent',
                color: 'inherit',
                fontSize: '14px',
                cursor: 'pointer',
              }}
            >
              返回界面
            </button>
          </div>
        </div>
      </div>
    )
  }
}
