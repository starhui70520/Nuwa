/**
 * @file OnboardingScreen.tsx
 * @description 应用首次接入与多渠道鉴权引导全屏视图（模块职责：提供 RankChord 免费额度账号登录、DeepSeek 官方账号授权登录、DeepSeek 官方 API Key 及兼容 OpenAI/Anthropic/Gemini 协议的第三方自定义服务接入向导）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用根路由/门禁视图（当尚未配置有效鉴权凭据时替代主聊天界面全屏展示）。
 * - 下游依赖：`RankChordAuthForm`、`useApiKeyForm`、`startDeepSeekAccountLogin`（`dshAuth.js`）、`useSettings` / `setAuthMode` / `enableRankAIFreeAuth`、`isLegacyWebView`、`Select` 与 `Modal`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - Web 平台回退：当在不支持原生 DeepSeek 账号登录的浏览器环境抛出 `PlatformAuthUnavailableError` 时，自动新开官方 API Keys 页面并平滑切入 `deepseek-key` 填写子视图。
 * - 协议联动默认填充：在 `third-party` 子视图切换 `gemini` 与 `openai`/`anthropic` 协议时，自动将不匹配的官方默认 Base URL 与模型名联动替换为对应生态默认值，减少配置出错。
 * - 低版本内核隔离：`isLegacyWebView()` 为真且未缓存 DeepSeek 令牌时隐藏 DeepSeek 网页登录入口，规避老旧系统 WebView 兼容性崩溃；同时承载旧版免费额度升级登录通知弹窗。
 */
import clsx from 'clsx'
import { useState } from 'react'
import logoUrl from '../../assets/logo.png'
import { useTranslate } from '../../i18n/index.js'
import {
  PlatformAuthUnavailableError,
  startDeepSeekAccountLogin,
} from '../../services/api/dshAuth.js'
import { isLegacyWebView } from '../../services/nativeBridge.js'
import {
  dismissLegacyRankAIFreeNotice,
  enableRankAIFreeAuth,
  isRankChordSignedIn,
  setAuthMode,
  useSettings,
  type ApiProtocol,
} from '../../services/settings.js'
import { Button } from '../base/Button.js'
import { Modal } from '../base/Modal.js'
import { Select } from '../base/Select.js'
import { showToast } from '../base/toastState.js'
import { RankChordAuthForm } from '../settings/RankChordAuthForm.js'
import { useApiKeyForm } from '../settings/useApiKeyForm.js'
import styles from './OnboardingScreen.module.css'

/** 引导页内部子页面路由枚举：主入口 `home`、RankChord 登录、DeepSeek 官方 Key、第三方自定义接口 */
type OnboardingView = 'home' | 'rankchord-account' | 'deepseek-key' | 'third-party'

/** DeepSeek API 官方中文接入文档链接 */
const DOCS_URL = 'https://api-docs.deepseek.com/zh-cn/'
/** DeepSeek 开放平台 API Key 创建管理页链接 */
const PLATFORM_KEYS_URL = 'https://platform.deepseek.com/api_keys'

/** 初始鉴权与模型服务接入引导屏组件 */
export const OnboardingScreen = () => {
  const t = useTranslate()
  const [view, setView] = useState<OnboardingView>('home')
  const [authorizing, setAuthorizing] = useState(false)
  const hasRankChord = useSettings(isRankChordSignedIn)
  const hasDeepSeek = useSettings((state) => Boolean(state.dshToken?.trim()))
  const savedApiHost = useSettings((state) => {
    if (!state.apiKey?.trim()) {return ''}
    try {
      return new URL(state.apiBaseUrl).host
    } catch {
      return ''
    }
  })
  const legacyFreeNotice = useSettings((state) => state.legacyRankAIFreeNotice)
  const form = useApiKeyForm()
  const { apiProtocol, apiBaseUrl, apiModel, setApiProtocol, setApiBaseUrl, setApiModel } = form
  const legacyWebView = isLegacyWebView()

  const enterDeepSeekKeyView = () => {
    setApiProtocol('anthropic')
    setApiBaseUrl('https://api.deepseek.com')
    setApiModel('deepseek-flash')
    setView('deepseek-key')
  }

  const onDeepSeekAccountClick = async () => {
    if (authorizing) {
      return
    }
    setAuthorizing(true)
    try {
      await startDeepSeekAccountLogin()
    } catch (error) {
      if (error instanceof PlatformAuthUnavailableError) {
        window.open(PLATFORM_KEYS_URL, '_blank', 'noopener,noreferrer')
        enterDeepSeekKeyView()
        showToast({ key: 'onboardingWebFallbackHint' })
      } else {
        showToast({
          key: 'apiKeyVerificationFailed',
          params: { message: error instanceof Error ? error.message : String(error) },
          type: 'error',
        })
      }
    } finally {
      setAuthorizing(false)
    }
  }

  return (
    <div className={styles.screen}>
      <div className={styles.topBar}>
        {view === 'home' ? (
          <span />
        ) : (
          <button type="button" className={styles.topAction} onClick={() => { form.reset(); setView('home') }}>
            ← {t('dshBack')}
          </button>
        )}
        <a
          className={styles.topAction}
          href={DOCS_URL}
          target="_blank"
          rel="noopener noreferrer"
        >
          {t('dshHelp')}
        </a>
      </div>

      <div className={styles.hero}>
        <img src={logoUrl} alt="Nuwa" className={styles.heroLogo} />
        <div className={styles.heroTitle}>{t('appName')}</div>
      </div>

      <div className={styles.bottom}>
        {view === 'home' ? (
          <>
            <button
              type="button"
              className={clsx(styles.pillButton, styles.pillPrimary)}
              onClick={() => hasRankChord ? enableRankAIFreeAuth() : setView('rankchord-account')}
            >
              {t(hasRankChord ? 'onboardingSavedRankChord' : 'onboardingLoginRankChordAccount')}
            </button>
            {hasDeepSeek || !legacyWebView ? (
              <button
                type="button"
                className={styles.pillButton}
                disabled={authorizing}
                onClick={() => hasDeepSeek ? setAuthMode('deepseek-account') : void onDeepSeekAccountClick()}
              >
                {t(hasDeepSeek ? 'onboardingSavedDeepSeek' : 'onboardingLoginDeepSeekAccount')}
              </button>
            ) : null}
            {savedApiHost ? (
              <button type="button" className={styles.pillButton} onClick={() => setAuthMode('api-key')}>
                <span className={styles.savedProvider}>{t('onboardingSavedApiKey', { host: savedApiHost })}</span>
              </button>
            ) : null}
            <button
              type="button"
              className={styles.pillButton}
              onClick={enterDeepSeekKeyView}
            >
              {t('onboardingUseDeepSeekKey')}
            </button>
            <button
              type="button"
              className={styles.pillButton}
              onClick={() => setView('third-party')}
            >
              {t('onboardingUseThirdParty')}
            </button>
          </>
        ) : view === 'rankchord-account' ? (
          <RankChordAuthForm activate />
        ) : (
          <div className={styles.formGroup}>
            {view === 'third-party' ? (
              <>
                <div className={styles.rowBetween}>
                  <span className={styles.fieldLabel}>{t('apiProtocolLabel')}</span>
                  <Select
                    ariaLabel={t('apiProtocolLabel')}
                    value={apiProtocol}
                    options={[
                      { value: 'openai', label: t('apiProtocolOpenAI') },
                      { value: 'anthropic', label: t('apiProtocolAnthropic') },
                      { value: 'gemini', label: t('apiProtocolGemini') },
                    ]}
                    onChange={(value) => {
                      const nextProtocol = value as ApiProtocol
                      setApiProtocol(nextProtocol)
                      const base = apiBaseUrl.trim().toLowerCase()
                      const model = apiModel.trim()
                      if (nextProtocol === 'gemini') {
                        if (
                          !base ||
                          base.includes('api.deepseek.com') ||
                          base.includes('api.openai.com') ||
                          base.includes('api.anthropic.com')
                        ) {
                          setApiBaseUrl('https://generativelanguage.googleapis.com')
                        }
                        if (!model || /^(?:deepseek|gpt|claude)-/i.test(model)) {
                          setApiModel('gemini-flash-latest')
                        }
                      } else if (base.includes('generativelanguage.googleapis.com')) {
                        setApiBaseUrl('https://api.deepseek.com')
                        if (/^gemini-/i.test(model)) {
                          setApiModel(nextProtocol === 'anthropic' ? 'deepseek-flash' : 'deepseek-chat')
                        }
                      }
                    }}
                  />
                </div>
                <div className={styles.field}>
                  <div className={styles.fieldLabel}>{t('apiBaseUrlLabel')}</div>
                  <div className={styles.inputPill}>
                    <input
                      type="url"
                      placeholder={t('apiBaseUrlPlaceholder')}
                      autoComplete="off"
                      spellCheck={false}
                      value={apiBaseUrl}
                      onChange={(event) => setApiBaseUrl(event.target.value)}
                    />
                  </div>
                </div>
                <div className={styles.field}>
                  <div className={styles.fieldLabel}>{t('apiModelLabel')}</div>
                  <div className={styles.inputPill}>
                    <input
                      type="text"
                      placeholder={t('apiModelPlaceholder')}
                      autoComplete="off"
                      spellCheck={false}
                      value={apiModel}
                      onChange={(event) => setApiModel(event.target.value)}
                    />
                  </div>
                </div>
              </>
            ) : null}

            <div className={styles.field}>
              <div className={styles.fieldLabel}>API Key</div>
              <div className={styles.inputPill}>
                <input
                  type="password"
                  placeholder={t('apiKeyPlaceholder')}
                  autoComplete="off"
                  spellCheck={false}
                  value={form.value}
                  disabled={form.verifying}
                  onChange={(event) => form.setValue(event.target.value)}
                  onKeyDown={(event) => {
                    if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
                      void form.submit()
                    }
                  }}
                />
              </div>
            </div>

            {form.error ? <div className={styles.errorText}>{form.error}</div> : null}

            <button
              type="button"
              className={clsx(styles.pillButton, styles.pillPrimary)}
              disabled={form.verifying || !form.value.trim()}
              onClick={() => void form.submit()}
            >
              {form.verifying ? t('apiKeyVerifying') : t('onboardingVerifyAndContinue')}
            </button>

            {view === 'deepseek-key' ? (
              <a
                className={styles.helperLink}
                href={PLATFORM_KEYS_URL}
                target="_blank"
                rel="noopener noreferrer"
              >
                {t('onboardingGetKeyLink')}
              </a>
            ) : null}
          </div>
        )}
        <div className={styles.footerNote}>{t('onboardingFooterNote')}</div>
      </div>
      {legacyFreeNotice ? (
        <Modal
          title={t('legacyFreeUpgradeTitle')}
          onClose={dismissLegacyRankAIFreeNotice}
          footer={
            <>
              <Button variant="outlined" onClick={dismissLegacyRankAIFreeNotice}>
                {t('legacyFreeUpgradeLater')}
              </Button>
              <Button
                variant="primary"
                onClick={() => {
                  dismissLegacyRankAIFreeNotice()
                  setView('rankchord-account')
                }}
              >
                {t('legacyFreeUpgradeLogin')}
              </Button>
            </>
          }
        >
          {t('legacyFreeUpgradeDesc')}
        </Modal>
      ) : null}
    </div>
  )
}
