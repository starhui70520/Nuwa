/**
 * @fileoverview 侧边栏会话历史列表的时间线分组计算工具。
 *
 * 模块职责：
 * - 将已按「置顶优先、`updatedAt` 降序」排好序的 `SessionSummary[]` 划分为「置顶 / 今天 / 昨天 / 7 天内 / 30 天内 / YYYY-MM 按月」时间段分组。
 *
 * 调用链与依赖：
 * - 上游：侧边栏历史会话列表组件；
 * - 下游：`../../i18n/index.js`（`translate`）、`../../utils/format.js`（`monthKey`）、`./types.js`。
 *
 * 核心约束：
 * - 依赖输入列表已预先通过 `sortSessions` 排序，采用单趟相邻同 `key` 合并策略（O(N) 无额外排序开销）。
 */
import { translate } from '../../i18n/index.js'
import { monthKey } from '../../utils/format.js'
import type { SessionSummary } from './types.js'

const DAY = 86_400_000

const startOfDay = (time: number) => new Date(time).setHours(0, 0, 0, 0)

/** 分组：置顶 / 今天 / 昨天 / 7 天内 / 30 天内 / 按月 */
export const groupSessions = (sessions: SessionSummary[], now: number, t = translate) => {
  const groups: { key: string; label: string; sessions: SessionSummary[] }[] = []
  const todayStart = startOfDay(now)
  for (const session of sessions) {
    if (session.pinnedAt) {
      const last = groups.at(-1)
      if (last?.key === 'sessionHistoryTimelineLabelPinned') {
        last.sessions.push(session)
      } else {
        groups.push({
          key: 'sessionHistoryTimelineLabelPinned',
          label: t('sessionHistoryTimelineLabelPinned'),
          sessions: [session],
        })
      }
      continue
    }
    const diff = Math.round((todayStart - startOfDay(session.updatedAt)) / DAY)
    const key =
      diff <= 0
        ? 'sessionHistoryTimelineLabelToday'
        : diff <= 1
          ? 'sessionHistoryTimelineLabelYesterday'
          : diff < 7
            ? 'sessionHistoryTimelineLabel7days'
            : diff < 30
              ? 'sessionHistoryTimelineLabel30days'
              : null
    const groupKey = key ?? monthKey(session.updatedAt) ?? ''
    const last = groups.at(-1)
    if (last?.key === groupKey) {
      last.sessions.push(session)
    } else {
      groups.push({ key: groupKey, label: key ? t(key) : groupKey, sessions: [session] })
    }
  }
  return groups
}
