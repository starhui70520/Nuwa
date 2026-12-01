import clsx from 'clsx'
import { useCallback, useEffect, useMemo, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import { refreshBalance } from '../../services/api/balance.js'
import {
  exportRankAIUsageStatementPdf,
  fetchRankAIInvocations,
  fetchRankAIJournal,
  fetchRankAIModelPrices,
  fetchRankAISubscriptions,
  fetchRankAIWallet,
  formatPriceCredits,
  formatRankAICredits,
  redeemRankAISubscription,
  updateRankAISubscriptionSettings,
  type RankAIInvocationItem,
  type RankAIInvocationSummary,
  type RankAIJournalEntry,
  type RankAIModelPrice,
  type RankAISubscription,
  type RankAIWallet,
} from '../../services/api/rankaiAccount.js'
import {
  getBeijingDateYmd,
  RankChordApiError,
  runRankAIDailyCheckin,
} from '../../services/api/rankchordAccount.js'
import { openExternalUrl } from '../../services/externalLink.js'
import { isNativeAndroid, isNativeIos } from '../../services/nativeBridge.js'
import { isRankAIDailyGrantMode } from '../../services/settings.js'
import { Button } from '../base/Button.js'
import { IconChevronRightOutline14 } from '../base/icons.js'
import { showToast } from '../base/toastState.js'
import styles from './RankAIBalancePage.module.css'

const RANKAI_CONSOLE_URL = 'https://rankai.rankchord.com'

type BalanceTab = 'overview' | 'subscriptions' | 'journal' | 'invocations' | 'prices'
type PdfRangeKey = '7d' | '30d' | 'month'

const formatDateTimeShort = (iso: string | null | undefined): string => {
  if (!iso) {
    return ''
  }
  const ts = Date.parse(iso)
  if (!Number.isFinite(ts)) {
    return iso
  }
  const cst = new Date(ts + 8 * 3600_000)
  const yyyy = cst.getUTCFullYear()
  const mm = String(cst.getUTCMonth() + 1).padStart(2, '0')
  const dd = String(cst.getUTCDate()).padStart(2, '0')
  const hh = String(cst.getUTCHours()).padStart(2, '0')
  const min = String(cst.getUTCMinutes()).padStart(2, '0')
  const curYear = new Date(Date.now() + 8 * 3600_000).getUTCFullYear()
  return yyyy === curYear ? `${mm}-${dd} ${hh}:${min}` : `${yyyy}-${mm}-${dd} ${hh}:${min}`
}

const formatCompactTokens = (value: number): string => {
  if (!Number.isFinite(value) || value <= 0) {
    return '0'
  }
  if (value >= 1_000_000) {
    return `${(value / 1_000_000).toFixed(2).replace(/\.?0+$/, '')}M`
  }
  if (value >= 1_000) {
    return `${(value / 1_000).toFixed(1).replace(/\.0$/, '')}K`
  }
  return String(Math.round(value))
}

const formatErrorMessage = (error: unknown, fallback: string): string => {
  if (error instanceof RankChordApiError && error.message) {
    return error.message
  }
  if (error instanceof Error && error.message) {
    return error.message
  }
  return fallback
}

const computePdfRange = (range: PdfRangeKey): { from: string; to: string; fileName: string } => {
  const now = new Date()
  const toIso = now.toISOString()
  let fromDate: Date
  if (range === '7d') {
    fromDate = new Date(now.getTime() - 7 * 24 * 3600_000)
  } else if (range === 'month') {
    const cstNow = new Date(now.getTime() + 8 * 3600_000)
    const cstStartUtc = Date.UTC(cstNow.getUTCFullYear(), cstNow.getUTCMonth(), 1, 0, 0, 0) - 8 * 3600_000
    fromDate = new Date(cstStartUtc)
  } else {
    fromDate = new Date(now.getTime() - 30 * 24 * 3600_000)
  }
  const stamp = getBeijingDateYmd(now.getTime())
  return {
    from: fromDate.toISOString(),
    to: toIso,
    fileName: `rankai-usage-${range}-${stamp}.pdf`,
  }
}

export const RankAIBalancePage = () => {
  const t = useTranslate()
  const [tab, setTab] = useState<BalanceTab>('overview')

  // Wallet & overview
  const [wallet, setWallet] = useState<RankAIWallet | null>(null)
  const [walletLoading, setWalletLoading] = useState(true)
  const [walletError, setWalletError] = useState<string | null>(null)
  const [checkingIn, setCheckingIn] = useState(false)
  const [checkedInToday, setCheckedInToday] = useState(false)
  const [pdfRange, setPdfRange] = useState<PdfRangeKey>('30d')
  const [pdfBusy, setPdfBusy] = useState(false)

  // Subscriptions
  const [subs, setSubs] = useState<RankAISubscription[] | null>(null)
  const [subsLoading, setSubsLoading] = useState(false)
  const [subsError, setSubsError] = useState<string | null>(null)
  const [redeemCode, setRedeemCode] = useState('')
  const [redeeming, setRedeeming] = useState(false)
  const [togglingOverage, setTogglingOverage] = useState(false)

  // Journal
  const [journal, setJournal] = useState<RankAIJournalEntry[] | null>(null)
  const [journalLoading, setJournalLoading] = useState(false)
  const [journalError, setJournalError] = useState<string | null>(null)

  // Invocations
  const [invSummary, setInvSummary] = useState<RankAIInvocationSummary | null>(null)
  const [invItems, setInvItems] = useState<RankAIInvocationItem[] | null>(null)
  const [invNextCursor, setInvNextCursor] = useState<string | null>(null)
  const [invLoading, setInvLoading] = useState(false)
  const [invLoadingMore, setInvLoadingMore] = useState(false)
  const [invError, setInvError] = useState<string | null>(null)

  // Prices
  const [prices, setPrices] = useState<RankAIModelPrice[] | null>(null)
  const [pricesLoading, setPricesLoading] = useState(false)
  const [pricesError, setPricesError] = useState<string | null>(null)
  const [priceSearch, setPriceSearch] = useState('')

  const loadWallet = useCallback(async () => {
    setWalletLoading(true)
    setWalletError(null)
    try {
      const data = await fetchRankAIWallet()
      setWallet(data)
      void refreshBalance({ force: true })
    } catch (error) {
      setWalletError(formatErrorMessage(error, t('unknownError')))
    } finally {
      setWalletLoading(false)
    }
  }, [t])

  const loadSubscriptions = useCallback(async () => {
    setSubsLoading(true)
    setSubsError(null)
    try {
      const data = await fetchRankAISubscriptions()
      setSubs(data)
    } catch (error) {
      setSubsError(formatErrorMessage(error, t('unknownError')))
    } finally {
      setSubsLoading(false)
    }
  }, [t])

  const loadJournal = useCallback(async () => {
    setJournalLoading(true)
    setJournalError(null)
    try {
      const data = await fetchRankAIJournal()
      setJournal(data)
    } catch (error) {
      setJournalError(formatErrorMessage(error, t('unknownError')))
    } finally {
      setJournalLoading(false)
    }
  }, [t])

  const loadInvocations = useCallback(async () => {
    setInvLoading(true)
    setInvError(null)
    try {
      const page = await fetchRankAIInvocations({ limit: 30 })
      setInvSummary(page.summary)
      setInvItems(page.items)
      setInvNextCursor(page.nextCursor)
    } catch (error) {
      setInvError(formatErrorMessage(error, t('unknownError')))
    } finally {
      setInvLoading(false)
    }
  }, [t])

  const loadMoreInvocations = async () => {
    if (!invNextCursor || invLoadingMore) {
      return
    }
    setInvLoadingMore(true)
    try {
      const page = await fetchRankAIInvocations({ limit: 30, cursor: invNextCursor })
      setInvItems((prev) => [...(prev ?? []), ...page.items])
      setInvNextCursor(page.nextCursor)
    } catch (error) {
      showToast({
        key: 'apiKeyVerificationFailed',
        params: { message: formatErrorMessage(error, t('unknownError')) },
        type: 'error',
      })
    } finally {
      setInvLoadingMore(false)
    }
  }

  const loadPrices = useCallback(async () => {
    setPricesLoading(true)
    setPricesError(null)
    try {
      const data = await fetchRankAIModelPrices()
      setPrices(data)
    } catch (error) {
      setPricesError(formatErrorMessage(error, t('unknownError')))
    } finally {
      setPricesLoading(false)
    }
  }, [t])

  useEffect(() => {
    void loadWallet()
  }, [loadWallet])

  useEffect(() => {
    if (tab === 'subscriptions' && subs === null && !subsLoading) {
      void loadSubscriptions()
    } else if (tab === 'journal' && journal === null && !journalLoading) {
      void loadJournal()
    } else if (tab === 'invocations' && invItems === null && !invLoading) {
      void loadInvocations()
    } else if (tab === 'prices' && prices === null && !pricesLoading) {
      void loadPrices()
    }
  }, [
    tab,
    subs,
    subsLoading,
    loadSubscriptions,
    journal,
    journalLoading,
    loadJournal,
    invItems,
    invLoading,
    loadInvocations,
    prices,
    pricesLoading,
    loadPrices,
  ])

  const onCheckin = async () => {
    if (checkingIn) {
      return
    }
    setCheckingIn(true)
    try {
      const res = await runRankAIDailyCheckin({ force: true, silent: false })
      if (res?.alreadyClaimed) {
        setCheckedInToday(true)
        showToast({ key: 'rankaiCheckinAlreadyToast' })
      } else if (res?.granted) {
        setCheckedInToday(true)
        void loadWallet()
      }
    } finally {
      setCheckingIn(false)
    }
  }

  const onExportPdf = async (mode: 'save' | 'share') => {
    if (pdfBusy) {
      return
    }
    setPdfBusy(true)
    try {
      const { from, to, fileName } = computePdfRange(pdfRange)
      const res = await exportRankAIUsageStatementPdf({ from, to, fileName, mode })
      if (res.savedPath) {
        showToast({ key: 'rankaiPdfSavedToast', params: { path: res.savedPath } })
      } else if (mode === 'save') {
        showToast({ key: 'rankaiPdfSavedGenericToast' })
      }
    } catch (error) {
      showToast({
        key: 'rankaiPdfExportFailed',
        params: { message: formatErrorMessage(error, t('unknownError')) },
        type: 'error',
      })
    } finally {
      setPdfBusy(false)
    }
  }

  const onRedeem = async () => {
    const clean = redeemCode.trim()
    if (!clean || redeeming) {
      return
    }
    setRedeeming(true)
    try {
      const res = await redeemRankAISubscription(clean)
      setRedeemCode('')
      showToast({ key: res.replayed ? 'rankaiSubRedeemReplayed' : 'rankaiSubRedeemSuccess' })
      void loadSubscriptions()
      void loadWallet()
    } catch (error) {
      showToast({
        key: 'apiKeyVerificationFailed',
        params: { message: formatErrorMessage(error, t('unknownError')) },
        type: 'error',
      })
    } finally {
      setRedeeming(false)
    }
  }

  const onToggleOverage = async () => {
    if (!wallet || togglingOverage) {
      return
    }
    const next = !wallet.planAllowOverage
    setTogglingOverage(true)
    try {
      const confirmed = await updateRankAISubscriptionSettings(next)
      setWallet((prev) => (prev ? { ...prev, planAllowOverage: confirmed } : prev))
      showToast({ key: 'rankaiSubOverageSaved' })
    } catch (error) {
      showToast({
        key: 'apiKeyVerificationFailed',
        params: { message: formatErrorMessage(error, t('unknownError')) },
        type: 'error',
      })
    } finally {
      setTogglingOverage(false)
    }
  }

  const filteredPrices = useMemo(() => {
    if (!prices) {
      return []
    }
    const q = priceSearch.trim().toLowerCase()
    if (!q) {
      return prices
    }
    return prices.filter(
      (item) =>
        item.publicName.toLowerCase().includes(q) ||
        item.slug.toLowerCase().includes(q) ||
        item.packageName.toLowerCase().includes(q)
    )
  }, [prices, priceSearch])

  const modeLabel = wallet
    ? wallet.unlimited || wallet.billingMode === 'unlimited'
      ? t('rankaiModeUnlimitedBadge')
      : isRankAIDailyGrantMode(wallet.billingMode)
        ? t('rankaiModeDailyGrantBadge')
        : t('rankaiModeStrictBillingBadge')
    : t('rankaiModeUnlimitedBadge')

  const getJournalKindLabel = (kind: string): string => {
    switch (kind) {
      case 'grant':
        return t('rankaiJournalKindGrant')
      case 'reserve':
        return t('rankaiJournalKindReserve')
      case 'settle':
        return t('rankaiJournalKindSettle')
      case 'release':
        return t('rankaiJournalKindRelease')
      case 'reversal':
        return t('rankaiJournalKindReversal')
      case 'expire':
        return t('rankaiJournalKindExpire')
      default:
        return t('rankaiJournalKindAdjustment')
    }
  }

  const tabs: Array<{ id: BalanceTab; label: string }> = [
    { id: 'overview', label: t('rankaiTabOverview') },
    { id: 'subscriptions', label: t('rankaiTabSubscriptions') },
    { id: 'journal', label: t('rankaiTabJournal') },
    { id: 'invocations', label: t('rankaiTabInvocations') },
    { id: 'prices', label: t('rankaiTabPrices') },
  ]

  const isNative = isNativeAndroid() || isNativeIos()

  return (
    <div className={styles.wrap}>
      <div className={styles.tabBar} role="tablist">
        {tabs.map((item) => (
          <button
            key={item.id}
            type="button"
            role="tab"
            aria-selected={tab === item.id}
            className={clsx(styles.tabBtn, tab === item.id && styles.tabBtnActive)}
            onClick={() => setTab(item.id)}
          >
            {item.label}
          </button>
        ))}
      </div>

      {tab === 'overview' ? (
        <>
          {walletError ? (
            <div className={styles.errorBox}>
              <span>{walletError}</span>
              <Button size="s" variant="outlined" onClick={() => void loadWallet()}>
                {t('retry')}
              </Button>
            </div>
          ) : null}

          <div className={styles.heroCard}>
            <div className={styles.heroTop}>
              <span className={styles.modePill}>{modeLabel}</span>
              <button
                type="button"
                className={styles.heroRefresh}
                disabled={walletLoading}
                onClick={() => void loadWallet()}
              >
                {walletLoading ? '...' : t('rankaiRefreshButton')}
              </button>
            </div>
            <div className={styles.heroLabel}>{t('rankaiWalletAvailableLabel')}</div>
            <div className={styles.heroAmount}>
              {wallet ? `¥${formatRankAICredits(wallet.availableCredits)}` : '--'}
            </div>
            <div className={styles.heroSubGrid}>
              <div className={styles.heroMetric}>
                <span className={styles.heroMetricLabel}>{t('rankaiWalletCashLabel')}</span>
                <span className={styles.heroMetricValue}>
                  {wallet ? `¥${formatRankAICredits(wallet.cashAvailableCredits)}` : '--'}
                </span>
              </div>
              <div className={styles.heroMetric}>
                <span className={styles.heroMetricLabel}>{t('rankaiWalletGiftLabel')}</span>
                <span className={styles.heroMetricValue}>
                  {wallet ? `¥${formatRankAICredits(wallet.giftAvailableCredits)}` : '--'}
                </span>
              </div>
              <div className={styles.heroMetric}>
                <span className={styles.heroMetricLabel}>{t('rankaiWalletReservedLabel')}</span>
                <span className={styles.heroMetricValue}>
                  {wallet ? `¥${formatRankAICredits(wallet.reservedCredits)}` : '--'}
                </span>
              </div>
            </div>
            {wallet && isRankAIDailyGrantMode(wallet.billingMode) ? (
              <div className={styles.checkinRow}>
                <button
                  type="button"
                  className={styles.checkinBtn}
                  disabled={checkingIn || checkedInToday}
                  onClick={() => void onCheckin()}
                >
                  {checkedInToday ? t('rankaiCheckinClaimed') : t('rankaiCheckinAction')}
                </button>
              </div>
            ) : null}
          </div>

          {wallet ? (
            <div
              className={
                wallet.todayConsumedCredits !== null ? styles.statsGridThree : styles.statsGrid
              }
            >
              {wallet.todayConsumedCredits !== null ? (
                <div className={styles.statTile}>
                  <div className={styles.statLabel}>{t('rankaiWalletTodayConsumed')}</div>
                  <div className={styles.statValue}>
                    ¥{formatRankAICredits(wallet.todayConsumedCredits)}
                  </div>
                </div>
              ) : null}
              <div className={styles.statTile}>
                <div className={styles.statLabel}>{t('rankaiWalletMonthConsumed')}</div>
                <div className={styles.statValue}>
                  ¥{formatRankAICredits(wallet.monthConsumedCredits)}
                </div>
              </div>
              <div className={styles.statTile}>
                <div className={styles.statLabel}>{t('rankaiWalletLifetimeConsumed')}</div>
                <div className={styles.statValue}>
                  ¥{formatRankAICredits(wallet.lifetimeConsumedCredits)}
                </div>
              </div>
            </div>
          ) : null}

          <div className={styles.card}>
            <div className={styles.sectionHeader}>
              <span className={styles.sectionTitle}>{t('rankaiGiftLotsTitle')}</span>
            </div>
            {wallet && wallet.giftLots.length > 0 ? (
              <div className={styles.list}>
                {wallet.giftLots.map((lot) => (
                  <div key={lot.id} className={styles.listRow}>
                    <div className={styles.listMain}>
                      <span className={styles.listTitle}>
                        {lot.channelScope === 'global'
                          ? t('rankaiGiftLotScopeGlobal')
                          : lot.channelScope}
                      </span>
                      <span className={styles.listSub}>
                        {lot.expiresAt
                          ? t('rankaiGiftLotExpiresAt', {
                              time: formatDateTimeShort(lot.expiresAt),
                            })
                          : t('rankaiGiftLotNoExpiry')}
                      </span>
                    </div>
                    <div className={styles.listRight}>
                      <span className={styles.amountPositive}>
                        ¥{formatRankAICredits(lot.remainingCredits)}
                      </span>
                    </div>
                  </div>
                ))}
              </div>
            ) : (
              <div className={styles.emptyState}>
                {walletLoading ? '...' : t('rankaiGiftLotsEmpty')}
              </div>
            )}
          </div>

          <div className={styles.card}>
            <div className={styles.sectionHeader}>
              <span className={styles.sectionTitle}>{t('rankaiPdfTitle')}</span>
            </div>
            <div className={styles.sectionDesc}>{t('rankaiPdfDesc')}</div>
            <div className={styles.chipRow}>
              {(
                [
                  { id: '7d', label: t('rankaiPdfRange7d') },
                  { id: '30d', label: t('rankaiPdfRange30d') },
                  { id: 'month', label: t('rankaiPdfRangeMonth') },
                ] as const
              ).map((item) => (
                <button
                  key={item.id}
                  type="button"
                  className={clsx(styles.pillChip, pdfRange === item.id && styles.pillChipActive)}
                  onClick={() => setPdfRange(item.id)}
                >
                  {item.label}
                </button>
              ))}
            </div>
            <div className={styles.pdfActions}>
              <Button
                variant="primary"
                size="m"
                disabled={pdfBusy}
                onClick={() => void onExportPdf('save')}
              >
                {pdfBusy ? t('rankaiPdfExporting') : t('rankaiPdfSaveBtn')}
              </Button>
              {isNative ? (
                <Button
                  variant="outlined"
                  size="m"
                  disabled={pdfBusy}
                  onClick={() => void onExportPdf('share')}
                >
                  {t('rankaiPdfShareBtn')}
                </Button>
              ) : null}
            </div>
          </div>
        </>
      ) : null}

      {tab === 'subscriptions' ? (
        <>
          <div className={styles.card}>
            <div className={styles.sectionHeader}>
              <span className={styles.sectionTitle}>{t('rankaiSubRedeemTitle')}</span>
            </div>
            <div className={styles.inputRow}>
              <input
                type="text"
                className={styles.textInput}
                placeholder={t('rankaiSubRedeemPlaceholder')}
                value={redeemCode}
                onChange={(event) => setRedeemCode(event.target.value)}
                onKeyDown={(event) => {
                  if (event.key === 'Enter') {
                    void onRedeem()
                  }
                }}
              />
              <Button
                variant="primary"
                size="m"
                disabled={redeeming || !redeemCode.trim()}
                onClick={() => void onRedeem()}
              >
                {t('rankaiSubRedeemBtn')}
              </Button>
            </div>
          </div>

          {wallet ? (
            <div className={styles.card}>
              <div className={styles.toggleRow}>
                <div className={styles.listMain}>
                  <span className={styles.listTitle}>{t('rankaiSubOverageLabel')}</span>
                  <span className={styles.listSub}>{t('rankaiSubOverageDesc')}</span>
                </div>
                <button
                  type="button"
                  role="switch"
                  aria-checked={wallet.planAllowOverage}
                  disabled={togglingOverage}
                  className={clsx(
                    styles.switchTrack,
                    wallet.planAllowOverage && styles.switchTrackOn
                  )}
                  onClick={() => void onToggleOverage()}
                >
                  <span
                    className={clsx(
                      styles.switchThumb,
                      wallet.planAllowOverage && styles.switchThumbOn
                    )}
                  />
                </button>
              </div>
            </div>
          ) : null}

          <div className={styles.card}>
            <div className={styles.sectionHeader}>
              <span className={styles.sectionTitle}>{t('rankaiSubListTitle')}</span>
              <Button
                size="s"
                variant="outlined"
                disabled={subsLoading}
                onClick={() => void loadSubscriptions()}
              >
                {t('rankaiRefreshButton')}
              </Button>
            </div>

            {subsError ? (
              <div className={styles.errorBox}>
                <span>{subsError}</span>
              </div>
            ) : subsLoading && subs === null ? (
              <div className={styles.emptyState}>...</div>
            ) : !subs || subs.length === 0 ? (
              <div className={styles.emptyState}>{t('rankaiSubEmpty')}</div>
            ) : (
              <div>
                {subs.map((sub) => {
                  const total = Number(sub.monthlyCredits)
                  const rem = Number(sub.remainingCredits)
                  const pct =
                    Number.isFinite(total) && total > 0 && Number.isFinite(rem)
                      ? Math.max(0, Math.min(100, Math.round((rem / total) * 100)))
                      : 0
                  const statusClass =
                    sub.status === 'active'
                      ? styles.badgeGreen
                      : sub.status === 'cancelled'
                        ? styles.badgeRed
                        : styles.badgeNeutral
                  const statusLabel =
                    sub.status === 'active'
                      ? t('rankaiSubStatusActive')
                      : sub.status === 'cancelled'
                        ? t('rankaiSubStatusCancelled')
                        : t('rankaiSubStatusExpired')
                  const discountText =
                    sub.discountBps > 0 && sub.discountBps < 10000
                      ? (sub.discountBps / 1000).toFixed(1).replace(/\.0$/, '')
                      : null

                  return (
                    <div key={sub.id} className={styles.subCard}>
                      <div className={styles.subCardHead}>
                        <span className={styles.listTitle}>{sub.name}</span>
                        <div className={styles.chipRow}>
                          {discountText ? (
                            <span className={clsx(styles.badge, styles.badgeBrand)}>
                              {t('rankaiSubDiscountBadge', { discount: discountText })}
                            </span>
                          ) : null}
                          <span className={clsx(styles.badge, statusClass)}>{statusLabel}</span>
                        </div>
                      </div>

                      {sub.quotaDisplayMode !== 'hidden' && total > 0 ? (
                        <>
                          <div className={styles.listSub} style={{ marginTop: 6 }}>
                            {sub.quotaDisplayMode === 'percentage'
                              ? t('rankaiSubQuotaPercent', { percent: String(pct) })
                              : t('rankaiSubQuotaRemaining', {
                                  remaining: formatRankAICredits(sub.remainingCredits),
                                  total: formatRankAICredits(sub.monthlyCredits),
                                })}
                          </div>
                          <div className={styles.progressTrack}>
                            <div className={styles.progressFill} style={{ width: `${pct}%` }} />
                          </div>
                        </>
                      ) : null}

                      <div className={styles.listSub} style={{ marginTop: 6 }}>
                        {sub.currentCycleEndsAt
                          ? t('rankaiSubCycleEnds', {
                              time: formatDateTimeShort(sub.currentCycleEndsAt),
                            })
                          : null}
                        {sub.currentCycleEndsAt && sub.endsAt ? ' · ' : null}
                        {sub.endsAt
                          ? t('rankaiSubEndsAt', { time: formatDateTimeShort(sub.endsAt) })
                          : null}
                      </div>
                    </div>
                  )
                })}
              </div>
            )}
          </div>
        </>
      ) : null}

      {tab === 'journal' ? (
        <div className={styles.card}>
          <div className={styles.sectionHeader}>
            <span className={styles.sectionTitle}>{t('rankaiTabJournal')}</span>
            <Button
              size="s"
              variant="outlined"
              disabled={journalLoading}
              onClick={() => void loadJournal()}
            >
              {t('rankaiRefreshButton')}
            </Button>
          </div>
          {journalError ? (
            <div className={styles.errorBox}>
              <span>{journalError}</span>
            </div>
          ) : journalLoading && journal === null ? (
            <div className={styles.emptyState}>...</div>
          ) : !journal || journal.length === 0 ? (
            <div className={styles.emptyState}>{t('rankaiJournalEmpty')}</div>
          ) : (
            <div className={styles.list}>
              {journal.map((entry) => {
                const delta = Number(entry.deltaCredits)
                const isPos = Number.isFinite(delta) && delta > 0
                const sign = isPos ? '+' : delta < 0 ? '-' : ''
                const absFormatted = formatRankAICredits(Math.abs(Number.isFinite(delta) ? delta : 0))
                const detail = [entry.modelSlug, entry.reason || entry.operation]
                  .filter(Boolean)
                  .join(' · ')
                return (
                  <div key={entry.id} className={styles.listRow}>
                    <div className={styles.listMain}>
                      <span className={styles.listTitle}>{getJournalKindLabel(entry.kind)}</span>
                      {detail ? <span className={styles.listSub}>{detail}</span> : null}
                      <span className={styles.listSub}>
                        {formatDateTimeShort(entry.createdAt)}
                      </span>
                    </div>
                    <div className={styles.listRight}>
                      <span className={isPos ? styles.amountPositive : styles.amountNegative}>
                        {sign}¥{absFormatted}
                      </span>
                      <span className={styles.listSub}>
                        {t('rankaiJournalAfterBalance', {
                          amount: formatRankAICredits(entry.balanceAfterCredits),
                        })}
                      </span>
                    </div>
                  </div>
                )
              })}
            </div>
          )}
        </div>
      ) : null}

      {tab === 'invocations' ? (
        <>
          {invSummary ? (
            <div className={styles.statsGrid}>
              <div className={styles.statTile}>
                <div className={styles.statLabel}>{t('rankaiInvocationsCount')}</div>
                <div className={styles.statValue}>{invSummary.invocationCount}</div>
              </div>
              <div className={styles.statTile}>
                <div className={styles.statLabel}>{t('rankaiInvocationsSettled')}</div>
                <div className={styles.statValue}>
                  ¥{formatRankAICredits(invSummary.settledCredits)}
                </div>
              </div>
              <div className={styles.statTile}>
                <div className={styles.statLabel}>{t('rankaiInvocationsTokens')}</div>
                <div className={styles.statValue}>
                  {formatCompactTokens(invSummary.inputTokens + invSummary.outputTokens)}
                </div>
              </div>
              <div className={styles.statTile}>
                <div className={styles.statLabel}>{t('rankaiInvocationsSuccessRate')}</div>
                <div className={styles.statValue}>
                  {invSummary.succeededCount} / {invSummary.failedCount}
                </div>
              </div>
            </div>
          ) : null}

          <div className={styles.card}>
            <div className={styles.sectionHeader}>
              <span className={styles.sectionTitle}>{t('rankaiTabInvocations')}</span>
              <Button
                size="s"
                variant="outlined"
                disabled={invLoading}
                onClick={() => void loadInvocations()}
              >
                {t('rankaiRefreshButton')}
              </Button>
            </div>
            {invError ? (
              <div className={styles.errorBox}>
                <span>{invError}</span>
              </div>
            ) : invLoading && invItems === null ? (
              <div className={styles.emptyState}>...</div>
            ) : !invItems || invItems.length === 0 ? (
              <div className={styles.emptyState}>{t('rankaiInvocationsEmpty')}</div>
            ) : (
              <>
                <div className={styles.list}>
                  {invItems.map((item) => {
                    const isOk = item.status === 'succeeded' || item.status === 'completed'
                    const isFail = item.status === 'failed' || item.status === 'blocked'
                    const statusBadgeClass = isOk
                      ? styles.badgeGreen
                      : isFail
                        ? styles.badgeRed
                        : styles.badgeAmber
                    const statusText = isOk
                      ? t('rankaiInvocationsStatusOk')
                      : isFail
                        ? t('rankaiInvocationsStatusFailed')
                        : t('rankaiInvocationsStatusRunning')
                    const durationSec =
                      item.durationMs !== null ? `${(item.durationMs / 1000).toFixed(1)}s` : ''

                    return (
                      <div key={item.id} className={styles.listRow}>
                        <div className={styles.listMain}>
                          <div className={styles.chipRow}>
                            <span className={styles.listTitle}>
                              {item.modelDisplayName || item.logicalModel}
                            </span>
                            <span className={clsx(styles.badge, statusBadgeClass)}>
                              {statusText}
                            </span>
                          </div>
                          <span className={styles.listSub}>
                            In {formatCompactTokens(item.usage.inputTokens)} · Out{' '}
                            {formatCompactTokens(item.usage.outputTokens)}
                            {item.usage.cachedInputTokens > 0
                              ? ` · Cache ${formatCompactTokens(item.usage.cachedInputTokens)}`
                              : ''}
                            {durationSec ? ` · ${durationSec}` : ''}
                          </span>
                          <span className={styles.listSub}>
                            {formatDateTimeShort(item.startedAt)}
                            {item.errorCode ? ` · ${item.errorCode}` : ''}
                          </span>
                        </div>
                        <div className={styles.listRight}>
                          <span className={styles.amountNegative}>
                            ¥{formatRankAICredits(item.settledCredits)}
                          </span>
                        </div>
                      </div>
                    )
                  })}
                </div>
                {invNextCursor ? (
                  <div className={styles.loadMoreWrap}>
                    <Button
                      variant="outlined"
                      size="m"
                      disabled={invLoadingMore}
                      onClick={() => void loadMoreInvocations()}
                    >
                      {invLoadingMore
                        ? t('rankaiInvocationsLoadingMore')
                        : t('rankaiInvocationsLoadMore')}
                    </Button>
                  </div>
                ) : null}
              </>
            )}
          </div>
        </>
      ) : null}

      {tab === 'prices' ? (
        <div className={styles.card}>
          <div className={styles.sectionHeader}>
            <span className={styles.sectionTitle}>{t('rankaiTabPrices')}</span>
            <span className={styles.listSub}>{t('rankaiPricesUnitPerMillion')}</span>
          </div>
          <div className={styles.inputRow} style={{ marginBottom: 10 }}>
            <input
              type="search"
              className={styles.textInput}
              placeholder={t('rankaiPricesSearchPlaceholder')}
              value={priceSearch}
              onChange={(event) => setPriceSearch(event.target.value)}
            />
          </div>

          {pricesError ? (
            <div className={styles.errorBox}>
              <span>{pricesError}</span>
            </div>
          ) : pricesLoading && prices === null ? (
            <div className={styles.emptyState}>...</div>
          ) : filteredPrices.length === 0 ? (
            <div className={styles.emptyState}>{t('rankaiPricesEmpty')}</div>
          ) : (
            <div>
              {filteredPrices.map((model) => {
                const hasReasoning = Number(model.reasoningTokenCredits) > 0
                const hasImage = Number(model.imageUnitCredits) > 0
                const hasAudio = Number(model.audioSecondCredits) > 0
                const hasVideo = Number(model.videoSecondCredits) > 0
                const hasReq = Number(model.requestCredits) > 0

                return (
                  <div key={`${model.logicalModelId}-${model.slug}`} className={styles.subCard}>
                    <div className={styles.subCardHead}>
                      <div className={styles.listMain}>
                        <span className={styles.listTitle}>{model.publicName}</span>
                        <span className={styles.listSub}>
                          {model.slug}
                          {model.packageName ? ` · ${model.packageName}` : ''}
                        </span>
                      </div>
                      <span className={clsx(styles.badge, styles.badgeNeutral)}>{model.kind}</span>
                    </div>

                    <div className={styles.priceGrid}>
                      <div className={styles.priceItem}>
                        <span className={styles.priceItemLabel}>{t('rankaiPricesInput')}</span>
                        <span className={styles.priceItemValue}>
                          ¥{formatPriceCredits(model.inputTokenCredits)}
                        </span>
                      </div>
                      <div className={styles.priceItem}>
                        <span className={styles.priceItemLabel}>{t('rankaiPricesOutput')}</span>
                        <span className={styles.priceItemValue}>
                          ¥{formatPriceCredits(model.outputTokenCredits)}
                        </span>
                      </div>
                      <div className={styles.priceItem}>
                        <span className={styles.priceItemLabel}>
                          {t('rankaiPricesCachedInput')}
                        </span>
                        <span className={styles.priceItemValue}>
                          ¥{formatPriceCredits(model.cachedInputTokenCredits)}
                        </span>
                      </div>
                      {hasReasoning ? (
                        <div className={styles.priceItem}>
                          <span className={styles.priceItemLabel}>
                            {t('rankaiPricesReasoning')}
                          </span>
                          <span className={styles.priceItemValue}>
                            ¥{formatPriceCredits(model.reasoningTokenCredits)}
                          </span>
                        </div>
                      ) : null}
                      {hasReq ? (
                        <div className={styles.priceItem}>
                          <span className={styles.priceItemLabel}>/req</span>
                          <span className={styles.priceItemValue}>
                            ¥{formatPriceCredits(model.requestCredits)}
                          </span>
                        </div>
                      ) : null}
                      {hasImage ? (
                        <div className={styles.priceItem}>
                          <span className={styles.priceItemLabel}>/image</span>
                          <span className={styles.priceItemValue}>
                            ¥{formatPriceCredits(model.imageUnitCredits)}
                          </span>
                        </div>
                      ) : null}
                      {hasAudio ? (
                        <div className={styles.priceItem}>
                          <span className={styles.priceItemLabel}>/audio s</span>
                          <span className={styles.priceItemValue}>
                            ¥{formatPriceCredits(model.audioSecondCredits)}
                          </span>
                        </div>
                      ) : null}
                      {hasVideo ? (
                        <div className={styles.priceItem}>
                          <span className={styles.priceItemLabel}>/video s</span>
                          <span className={styles.priceItemValue}>
                            ¥{formatPriceCredits(model.videoSecondCredits)}
                          </span>
                        </div>
                      ) : null}
                    </div>

                    {model.contextTiers.length > 0 ? (
                      <div className={styles.subBox}>
                        <div className={styles.subBoxTitle}>{t('rankaiPricesContextTiers')}</div>
                        {model.contextTiers.map((tier, idx) => (
                          <div key={idx}>
                            ≥ {formatCompactTokens(tier.minInputTokens)}: {t('rankaiPricesInput')}{' '}
                            ¥{formatPriceCredits(tier.inputTokenCredits)} /{' '}
                            {t('rankaiPricesOutput')} ¥{formatPriceCredits(tier.outputTokenCredits)}
                          </div>
                        ))}
                      </div>
                    ) : null}

                    {model.timePricingRules.length > 0 ? (
                      <div className={styles.subBox}>
                        <div className={styles.subBoxTitle}>{t('rankaiPricesTimeRules')}</div>
                        <div className={styles.chipRow}>
                          {model.timePricingRules.map((rule, idx) => {
                            const mult = (rule.multiplierBps / 10000)
                              .toFixed(2)
                              .replace(/\.?0+$/, '')
                            return (
                              <span key={idx} className={clsx(styles.badge, styles.badgeBrand)}>
                                {rule.label ? `${rule.label} ` : ''}
                                {rule.startTime}-{rule.endTime} · {mult}x
                              </span>
                            )
                          })}
                        </div>
                      </div>
                    ) : null}
                  </div>
                )
              })}
            </div>
          )}
        </div>
      ) : null}

      <button
        type="button"
        className={styles.moreConsoleCard}
        onClick={() => openExternalUrl(RANKAI_CONSOLE_URL)}
      >
        <div className={styles.listMain}>
          <span className={styles.listTitle}>{t('rankaiMoreConsoleTitle')}</span>
          <span className={styles.listSub}>{t('rankaiMoreConsoleDesc')}</span>
        </div>
        <span className={styles.moreConsoleChevron}>
          <IconChevronRightOutline14 />
        </span>
      </button>
    </div>
  )
}
