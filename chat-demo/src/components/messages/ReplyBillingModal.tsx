/**
 * @file ReplyBillingModal.tsx
 * @description 单轮 AI 回复 Token 计费估算按钮与底部抽屉明细组件（模块职责：基于回复的输入缓存命中/未命中 Token、输出 Token、模型档位及峰谷时段估算人民币消耗，并展示当前上下文窗口占用环）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`AssistantMessage.tsx` 底部操作栏渲染 `<ReplyBillingButton />`。
 * - 下游依赖：`calculateReplyBilling` / `isReplyBillingSupported`（`services/chat/billing.js`）、`registerModalBackHandler`、`IconButton` 与 `createPortal`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 渠道可见性：仅当回复携带 `usage` 统计且属于受支持的计费来源（`rankai` 免费额度或 `deepseek` 官方渠道）时渲染入口按钮；缺失 `billingSource` 的历史消息仅在其 `model` 属于 DeepSeek / RankAI 白名单家族时才展示人民币估算，绝不回退当前全局设置把第三方历史回复误按官方价计费；仅明确标记 `billingSource === 'rankai'` 的回复展示「免费」角标。
 * - 手势与返回栈：底部抽屉支持单指下滑超过 72px 手势关闭、点击遮罩关闭及注册至全局返回栈（响应 Esc 与 Android 物理返回键）。
 */
import clsx from 'clsx'
import { useEffect, useMemo, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { useTranslate } from '../../i18n/index.js'
import {
  calculateReplyBilling,
  formatCny,
  formatUnitPrice,
  isReplyBillingSupported,
  type ReplyBillingEstimate,
} from '../../services/chat/billing.js'
import type { AssistantMessage } from '../../services/chat/types.js'
import { IconButton } from '../base/IconButton.js'
import { IconCoinsOutline16 } from '../base/icons.js'
import { registerModalBackHandler } from '../base/Modal.js'
import styles from './ReplyBillingModal.module.css'

/** 上下文占用迷你圆环半径（SVG 逻辑像素） */
const MINI_RADIUS = 5.5
/** 上下文占用迷你圆环周长（用于计算 `strokeDashoffset`） */
const MINI_CIRCUMFERENCE = 2 * Math.PI * MINI_RADIUS

/** 将整数 Token 数格式化为千分位分隔字符串 */
const formatInt = (value: number): string => value.toLocaleString('en-US')

/** 本轮 Token 消耗与单价拆分底部抽屉浮层组件 */
const ReplyBillingDrawer = ({
  estimate,
  onClose,
}: {
  estimate: ReplyBillingEstimate
  onClose: () => void
}) => {
  const t = useTranslate()
  const onCloseRef = useRef(onClose)
  onCloseRef.current = onClose
  const dragStartYRef = useRef<number | null>(null)
  const [dragOffset, setDragOffset] = useState(0)

  useEffect(() => registerModalBackHandler(() => onCloseRef.current()), [])

  const periodLabel =
    estimate.period === 'peak' ? t('replyBillingPeriodPeak') : t('replyBillingPeriodOffPeak')
  const tierLabel = estimate.tier === 'pro' ? 'deepseek-v4-pro' : 'deepseek-v4.1-flash'
  const dashOffset =
    MINI_CIRCUMFERENCE * (1 - Math.min(1, Math.max(0.02, estimate.contextPercent / 100)))

  return createPortal(
    <div
      className={styles.overlay}
      role="dialog"
      aria-modal="true"
      aria-label={t('replyBillingTooltip')}
      onClick={(event) => {
        if (event.target === event.currentTarget) {
          onClose()
        }
      }}
    >
      <div
        className={clsx(styles.drawer, dragOffset > 0 && styles.drawerDragging)}
        style={dragOffset > 0 ? { transform: `translateY(${dragOffset}px)` } : undefined}
        onTouchStart={(event) => {
          if (event.touches.length === 1) {
            dragStartYRef.current = event.touches[0].clientY
          }
        }}
        onTouchMove={(event) => {
          if (dragStartYRef.current === null || event.touches.length !== 1) {
            return
          }
          const delta = event.touches[0].clientY - dragStartYRef.current
          if (delta > 0) {
            setDragOffset(delta)
          }
        }}
        onTouchEnd={() => {
          const offset = dragOffset
          dragStartYRef.current = null
          setDragOffset(0)
          if (offset > 72) {
            onClose()
          }
        }}
        onTouchCancel={() => {
          dragStartYRef.current = null
          setDragOffset(0)
        }}
      >
        <div className={styles.handleWrap} aria-hidden="true">
          <div className={styles.handle} />
        </div>

        <div className={styles.headerRow}>
          <div className={styles.titleGroup}>
            <span className={styles.titleIcon} aria-hidden="true">
              <IconCoinsOutline16 />
            </span>
            <span className={styles.titleText}>{t('replyBillingTitle')}</span>
            {estimate.isFree ? (
              <span className={styles.freeBadge}>{t('replyBillingFreeBadge')}</span>
            ) : null}
          </div>
          <div className={styles.totalAmount}>
            {t('replyBillingAmountCny', { amount: formatCny(estimate.totalCost) })}
          </div>
        </div>

        <div className={styles.subtitle}>
          {t('replyBillingSubtitle', { period: periodLabel, model: tierLabel })}
        </div>

        <div className={styles.breakdownCard}>
          <div className={styles.section}>
            <div className={styles.sectionLeft}>
              <span className={styles.sectionTitle}>{t('rankaiPricesInput')}</span>
              <span className={styles.sectionSub}>{t('rankaiPricesCachedInput')}</span>
            </div>
            <div className={styles.sectionRight}>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingUnitPrice')}</span>
                <span className={styles.metricValue}>
                  {t('replyBillingRatePerMillion', {
                    price: formatUnitPrice(estimate.rates.cacheHit),
                  })}
                </span>
              </div>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingUsage')}</span>
                <span className={styles.metricValue}>
                  {formatInt(estimate.cacheHitTokens)} tokens
                </span>
              </div>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingCost')}</span>
                <span className={styles.metricValue}>
                  {t('replyBillingAmountCny', { amount: formatCny(estimate.cacheHitCost) })}
                </span>
              </div>
            </div>
          </div>

          <div className={styles.section}>
            <div className={styles.sectionLeft}>
              <span className={styles.sectionTitle}>{t('rankaiPricesInput')}</span>
              <span className={styles.sectionSub}>{t('replyBillingCacheMiss')}</span>
            </div>
            <div className={styles.sectionRight}>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingUnitPrice')}</span>
                <span className={styles.metricValue}>
                  {t('replyBillingRatePerMillion', {
                    price: formatUnitPrice(estimate.rates.cacheMiss),
                  })}
                </span>
              </div>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingUsage')}</span>
                <span className={styles.metricValue}>
                  {formatInt(estimate.cacheMissTokens)} tokens
                </span>
              </div>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingCost')}</span>
                <span className={styles.metricValue}>
                  {t('replyBillingAmountCny', { amount: formatCny(estimate.cacheMissCost) })}
                </span>
              </div>
            </div>
          </div>

          <div className={styles.section}>
            <div className={styles.sectionLeft}>
              <span className={styles.sectionTitle}>{t('rankaiPricesOutput')}</span>
            </div>
            <div className={styles.sectionRight}>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingUnitPrice')}</span>
                <span className={styles.metricValue}>
                  {t('replyBillingRatePerMillion', {
                    price: formatUnitPrice(estimate.rates.output),
                  })}
                </span>
              </div>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingUsage')}</span>
                <span className={styles.metricValue}>
                  {formatInt(estimate.outputTokens)} tokens
                </span>
              </div>
              <div className={styles.metricRow}>
                <span className={styles.metricLabel}>{t('replyBillingCost')}</span>
                <span className={styles.metricValue}>
                  {t('replyBillingAmountCny', { amount: formatCny(estimate.outputCost) })}
                </span>
              </div>
            </div>
          </div>
        </div>

        <div className={styles.contextFooter}>
          <svg width="14" height="14" viewBox="0 0 14 14" className={styles.miniRing} aria-hidden>
            <circle
              cx="7"
              cy="7"
              r={MINI_RADIUS}
              fill="none"
              strokeWidth="1.6"
              className={styles.miniRingTrack}
            />
            <circle
              cx="7"
              cy="7"
              r={MINI_RADIUS}
              fill="none"
              strokeWidth="1.6"
              strokeDasharray={MINI_CIRCUMFERENCE}
              strokeDashoffset={dashOffset}
              strokeLinecap="round"
              className={styles.miniRingFill}
            />
          </svg>
          <span>{t('replyBillingContextUsed', { percent: estimate.contextPercent })}</span>
        </div>
      </div>
    </div>,
    document.body
  )
}

/** 单条 AI 回复底部的「本轮消耗额度」按钮与底部抽屉明细 */
export const ReplyBillingButton = ({ message }: { message: AssistantMessage }) => {
  const t = useTranslate()
  const [open, setOpen] = useState(false)

  // 历史消息缺失 billingSource 时不得回退全局 settings；只有模型确属 DeepSeek / RankAI 白名单家族才展示估算。
  const supported = useMemo(() => isReplyBillingSupported(message), [message])

  const estimate = useMemo(() => {
    if (!message.usage || !supported) {
      return null
    }
    // 仅明确通过 RankAI 免费额度生成的回复才显示「免费」，DeepSeek 账号/API 与历史消息均不显示
    const isFree = message.billingSource === 'rankai'
    return calculateReplyBilling({
      usage: message.usage,
      model: message.model,
      timestampMs: message.createdAt,
      isFree,
    })
  }, [message.usage, message.model, message.createdAt, message.billingSource, supported])

  if (!estimate) {
    return null
  }

  return (
    <>
      <IconButton
        icon={<IconCoinsOutline16 />}
        tooltip={t('replyBillingTooltip')}
        tooltipPlacement="bottom"
        onClick={() => setOpen(true)}
      />
      {open ? <ReplyBillingDrawer estimate={estimate} onClose={() => setOpen(false)} /> : null}
    </>
  )
}
