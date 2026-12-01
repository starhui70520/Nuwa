import clsx from 'clsx'
import { useEffect, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import {
  loginRankChordPassword,
  RankChordApiError,
  sendRankChordEmailOtp,
  sendRankChordMfaEmailOtp,
  verifyRankChordEmailOtp,
  verifyRankChordMfa,
} from '../../services/api/rankchordAccount.js'
import { handleExternalAnchorClick } from '../../services/externalLink.js'
import { RANKCHORD_ACCOUNT_ORIGIN } from '../../services/settings.js'
import { showToast } from '../base/toastState.js'
import styles from './RankChordAuthForm.module.css'

const TERMS_URL = `${RANKCHORD_ACCOUNT_ORIGIN}/terms`
const PRIVACY_URL = `${RANKCHORD_ACCOUNT_ORIGIN}/privacy`

type LoginTab = 'email' | 'password'

type MfaChallenge = {
  mfaToken: string
  methods: Array<'totp' | 'email'>
  maskedEmail: string
}

export const RankChordAuthForm = ({
  activate = true,
  onSuccess,
}: {
  activate?: boolean
  onSuccess?: () => void
}) => {
  const t = useTranslate()
  const [tab, setTab] = useState<LoginTab>('email')
  const [email, setEmail] = useState('')
  const [otpCode, setOtpCode] = useState('')
  const [identifier, setIdentifier] = useState('')
  const [password, setPassword] = useState('')
  const [cooldown, setCooldown] = useState(0)
  const [sendingCode, setSendingCode] = useState(false)
  const [submitting, setSubmitting] = useState(false)
  const [errorText, setErrorText] = useState<string | null>(null)
  const [mfa, setMfa] = useState<MfaChallenge | null>(null)
  const [mfaMethod, setMfaMethod] = useState<'totp' | 'email'>('totp')
  const [mfaCode, setMfaCode] = useState('')
  const [mfaCooldown, setMfaCooldown] = useState(0)

  useEffect(() => {
    if (cooldown <= 0) {
      return
    }
    const timer = window.setTimeout(() => setCooldown((c) => Math.max(0, c - 1)), 1000)
    return () => window.clearTimeout(timer)
  }, [cooldown])

  useEffect(() => {
    if (mfaCooldown <= 0) {
      return
    }
    const timer = window.setTimeout(() => setMfaCooldown((c) => Math.max(0, c - 1)), 1000)
    return () => window.clearTimeout(timer)
  }, [mfaCooldown])

  const formatError = (error: unknown): string => {
    if (error instanceof RankChordApiError) {
      if (error.code === 'network_error') {
        return t('commonNetworkErrorToast')
      }
      return error.message
    }
    return error instanceof Error ? error.message : t('unknownError')
  }

  const onSendEmailCode = async () => {
    const cleanEmail = email.trim()
    if (!cleanEmail || !cleanEmail.includes('@') || sendingCode || cooldown > 0) {
      return
    }
    setSendingCode(true)
    setErrorText(null)
    try {
      const res = await sendRankChordEmailOtp(cleanEmail)
      setCooldown(Math.max(1, res.cooldownSeconds || 60))
      showToast({ key: 'rcAccountCodeSentToast' })
    } catch (error) {
      setErrorText(formatError(error))
    } finally {
      setSendingCode(false)
    }
  }

  const onSubmitEmailLogin = async () => {
    const cleanEmail = email.trim()
    const cleanCode = otpCode.trim()
    if (!cleanEmail || cleanCode.length < 6 || submitting) {
      return
    }
    setSubmitting(true)
    setErrorText(null)
    try {
      const res = await verifyRankChordEmailOtp(cleanEmail, cleanCode, { activate })
      showToast({ key: res.isNewUser ? 'rcAccountRegisterSuccess' : 'rcAccountLoginSuccess' })
      onSuccess?.()
    } catch (error) {
      setErrorText(formatError(error))
    } finally {
      setSubmitting(false)
    }
  }

  const onSubmitPasswordLogin = async () => {
    const cleanId = identifier.trim()
    if (!cleanId || !password || submitting) {
      return
    }
    setSubmitting(true)
    setErrorText(null)
    try {
      const res = await loginRankChordPassword(cleanId, password, { activate })
      if (res.mfaRequired) {
        setMfa({
          mfaToken: res.mfaToken,
          methods: res.methods,
          maskedEmail: res.maskedEmail,
        })
        setMfaMethod(res.methods.includes('totp') ? 'totp' : 'email')
        setMfaCode('')
        setMfaCooldown(0)
        return
      }
      showToast({ key: 'rcAccountLoginSuccess' })
      onSuccess?.()
    } catch (error) {
      if (error instanceof RankChordApiError && error.code === 'password_not_set') {
        if (cleanId.includes('@')) {
          setEmail(cleanId)
        }
      }
      setErrorText(formatError(error))
    } finally {
      setSubmitting(false)
    }
  }

  const onSendMfaEmailCode = async () => {
    if (!mfa || sendingCode || mfaCooldown > 0) {
      return
    }
    setSendingCode(true)
    setErrorText(null)
    try {
      const res = await sendRankChordMfaEmailOtp(mfa.mfaToken)
      setMfaCooldown(Math.max(1, res.cooldownSeconds || 60))
      showToast({ key: 'rcAccountCodeSentToast' })
    } catch (error) {
      setErrorText(formatError(error))
    } finally {
      setSendingCode(false)
    }
  }

  const onSubmitMfa = async () => {
    if (!mfa || mfaCode.trim().length < 6 || submitting) {
      return
    }
    setSubmitting(true)
    setErrorText(null)
    try {
      await verifyRankChordMfa(mfa.mfaToken, mfaMethod, mfaCode.trim(), { activate })
      showToast({ key: 'rcAccountLoginSuccess' })
      onSuccess?.()
    } catch (error) {
      if (
        error instanceof RankChordApiError &&
        (error.code === 'invalid_mfa_token' || error.code === 'mfa_expired')
      ) {
        setMfa(null)
      }
      setErrorText(formatError(error))
    } finally {
      setSubmitting(false)
    }
  }

  if (mfa) {
    const canSwitchMethod = mfa.methods.length > 1
    return (
      <div className={styles.form}>
        <div className={styles.mfaHeader}>
          <span className={styles.mfaTitle}>{t('rcAccountMfaTitle')}</span>
          <button
            type="button"
            className={styles.linkBtn}
            onClick={() => {
              setMfa(null)
              setErrorText(null)
            }}
          >
            {t('dshBack')}
          </button>
        </div>

        {canSwitchMethod ? (
          <div className={styles.tabs}>
            <button
              type="button"
              className={clsx(styles.tab, mfaMethod === 'totp' && styles.tabActive)}
              onClick={() => {
                setMfaMethod('totp')
                setErrorText(null)
              }}
            >
              {t('rcAccountMfaMethodTotp')}
            </button>
            <button
              type="button"
              className={clsx(styles.tab, mfaMethod === 'email' && styles.tabActive)}
              onClick={() => {
                setMfaMethod('email')
                setErrorText(null)
              }}
            >
              {t('rcAccountMfaMethodEmail')}
            </button>
          </div>
        ) : null}

        <div className={styles.hint}>
          {mfaMethod === 'totp'
            ? t('rcAccountMfaTotpHint')
            : t('rcAccountMfaEmailHint', { email: mfa.maskedEmail || identifier })}
        </div>

        <div className={styles.inputPill}>
          <input
            type="text"
            inputMode="numeric"
            autoComplete="one-time-code"
            maxLength={6}
            placeholder={t('rcAccountCodePlaceholder')}
            value={mfaCode}
            onChange={(event) => {
              setMfaCode(event.target.value.replace(/\D/g, '').slice(0, 6))
              if (errorText) {
                setErrorText(null)
              }
            }}
            onKeyDown={(event) => {
              if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
                void onSubmitMfa()
              }
            }}
          />
          {mfaMethod === 'email' ? (
            <button
              type="button"
              className={styles.codeAction}
              disabled={sendingCode || mfaCooldown > 0}
              onClick={() => void onSendMfaEmailCode()}
            >
              {mfaCooldown > 0
                ? t('rcAccountResendIn', { seconds: mfaCooldown })
                : t('rcAccountSendCode')}
            </button>
          ) : null}
        </div>

        {errorText ? <div className={styles.error}>{errorText}</div> : null}

        <button
          type="button"
          className={styles.submitBtn}
          disabled={submitting || mfaCode.trim().length < 6}
          onClick={() => void onSubmitMfa()}
        >
          {submitting ? t('rcAccountLoggingIn') : t('rcAccountMfaVerifyButton')}
        </button>
      </div>
    )
  }

  return (
    <div className={styles.form}>
      <div className={styles.tabs}>
        <button
          type="button"
          className={clsx(styles.tab, tab === 'email' && styles.tabActive)}
          onClick={() => {
            setTab('email')
            setErrorText(null)
          }}
        >
          {t('rcAccountTabEmail')}
        </button>
        <button
          type="button"
          className={clsx(styles.tab, tab === 'password' && styles.tabActive)}
          onClick={() => {
            setTab('password')
            setErrorText(null)
          }}
        >
          {t('rcAccountTabPassword')}
        </button>
      </div>

      {tab === 'email' ? (
        <>
          <div className={styles.inputPill}>
            <input
              type="email"
              inputMode="email"
              autoComplete="email"
              spellCheck={false}
              placeholder={t('rcAccountEmailPlaceholder')}
              value={email}
              onChange={(event) => {
                setEmail(event.target.value)
                if (errorText) {
                setErrorText(null)
              }
              }}
            />
          </div>
          <div className={styles.inputPill}>
            <input
              type="text"
              inputMode="numeric"
              autoComplete="one-time-code"
              maxLength={6}
              placeholder={t('rcAccountCodePlaceholder')}
              value={otpCode}
              onChange={(event) => {
                setOtpCode(event.target.value.replace(/\D/g, '').slice(0, 6))
                if (errorText) {
                setErrorText(null)
              }
              }}
              onKeyDown={(event) => {
                if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
                  void onSubmitEmailLogin()
                }
              }}
            />
            <button
              type="button"
              className={styles.codeAction}
              disabled={sendingCode || cooldown > 0 || !email.trim().includes('@')}
              onClick={() => void onSendEmailCode()}
            >
              {cooldown > 0
                ? t('rcAccountResendIn', { seconds: cooldown })
                : t('rcAccountSendCode')}
            </button>
          </div>
          {errorText ? <div className={styles.error}>{errorText}</div> : null}
          <button
            type="button"
            className={styles.submitBtn}
            disabled={submitting || !email.trim().includes('@') || otpCode.trim().length < 6}
            onClick={() => void onSubmitEmailLogin()}
          >
            {submitting ? t('rcAccountLoggingIn') : t('rcAccountSubmitLogin')}
          </button>
        </>
      ) : (
        <>
          <div className={styles.inputPill}>
            <input
              type="text"
              autoComplete="username"
              spellCheck={false}
              placeholder={t('rcAccountIdentifierPlaceholder')}
              value={identifier}
              onChange={(event) => {
                setIdentifier(event.target.value)
                if (errorText) {
                setErrorText(null)
              }
              }}
            />
          </div>
          <div className={styles.inputPill}>
            <input
              type="password"
              autoComplete="current-password"
              placeholder={t('rcAccountPasswordPlaceholder')}
              value={password}
              onChange={(event) => {
                setPassword(event.target.value)
                if (errorText) {
                setErrorText(null)
              }
              }}
              onKeyDown={(event) => {
                if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
                  void onSubmitPasswordLogin()
                }
              }}
            />
          </div>
          {errorText ? <div className={styles.error}>{errorText}</div> : null}
          <button
            type="button"
            className={styles.submitBtn}
            disabled={submitting || !identifier.trim() || !password}
            onClick={() => void onSubmitPasswordLogin()}
          >
            {submitting ? t('rcAccountLoggingIn') : t('rcAccountSubmitPasswordLogin')}
          </button>
        </>
      )}

      <div className={styles.legal}>
        {t('rcAccountLegalPrefix')}
        <a
          href={TERMS_URL}
          target="_blank"
          rel="noopener noreferrer"
          onClick={(event) => handleExternalAnchorClick(event, TERMS_URL)}
        >
          {t('rcAccountTerms')}
        </a>
        {t('rcAccountLegalAnd')}
        <a
          href={PRIVACY_URL}
          target="_blank"
          rel="noopener noreferrer"
          onClick={(event) => handleExternalAnchorClick(event, PRIVACY_URL)}
        >
          {t('rcAccountPrivacy')}
        </a>
      </div>
    </div>
  )
}
