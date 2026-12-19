/**
 * @fileoverview 本地时区日期与月份键格式化工具。
 *
 * 模块职责：
 * - 将时间戳、日期字符串或 `Date` 实例按浏览器本地日历格式化为 `YYYY-MM-DD` / `YYYY/MM/DD`（`formatDate`）及侧边栏按月分组键 `YYYY-MM`（`monthKey`）。
 *
 * 调用链与依赖：
 * - 上游：`../services/chat/latestReminder.ts`、`../services/chat/sessionGroups.ts`、`../services/chat/backup.ts` 及日期展示 UI；
 * - 下游：无外部依赖。
 *
 * 核心约束：
 * - 输入无法解析为有效日期（`NaN`）时统一返回 `null`，调用方无需捕获 `RangeError`。
 */
const pad = (value: number, length = 2): string => String(value).padStart(length, '0')

const toDate = (value: string | number | Date): Date | null => {
  const date = value instanceof Date ? value : new Date(value)
  return Number.isNaN(date.getTime()) ? null : date
}

/** 按本地时区将日期格式化为 `YYYY-MM-DD` 或 `YYYY/MM/DD`；非法日期返回 `null`。 */
export const formatDate = (
  value: string | number | Date,
  separator: '/' | '-' = '-'
): string | null => {
  const date = toDate(value)
  if (!date) {
    return null
  }
  return [pad(date.getFullYear(), 4), pad(date.getMonth() + 1), pad(date.getDate())].join(separator)
}

/** 按本地时区提取 `YYYY-MM` 月份分组键；非法日期返回 `null`。 */
export const monthKey = (value: string | number | Date): string | null => {
  const date = toDate(value)
  return date ? `${date.getFullYear()}-${pad(date.getMonth() + 1)}` : null
}
