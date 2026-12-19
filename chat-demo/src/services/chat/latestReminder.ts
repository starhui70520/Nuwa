/**
 * @fileoverview 模型请求环境快照（`latest_reminder`）构造服务。
 *
 * 模块职责：
 * - 按与服务端模型约定的固定逗号分隔五元组（本地日期、本地星期、用户地理位置、客户端形态 `Web`、界面目标语言），生成随轮次注入的 `latest_reminder` 系统上下文快照。
 *
 * 调用链与依赖：
 * - 上游：`./streamReply.ts`（首次发送或重新生成回答时生成并持久化到 `AssistantMessage.latestReminder`）；
 * - 下游：`../location.js`（行政区划与国家地区名称映射）、`../../utils/format.js`（`formatDate`）、`../../i18n/index.js`（`translate`）。
 *
 * 核心约束：
 * - 日期与星期必须使用浏览器本地时区而非 UTC，防止北京时间凌晨 0–8 点发生跨日偏差；
 * - 快照一经生成即绑定在对应回复消息上，后续多轮请求仅在快照变化时插入，确保历史 Prefix Cache 稳定命中。
 */
import { getRegionName, provinces, type UserLocation } from '../location.js'
import type { Locale } from '../settings.js'
import { formatDate } from '../../utils/format.js'
import { translate } from '../../i18n/index.js'

/** 将用户配置的位置信息按当前语言格式化为城市/省份（中文大陆）或国家/地区名称；未设置时返回空串。 */
const locationName = (location: UserLocation | null, locale: Locale): string => {
  if (!location) {
    return ''
  }
  if (location.region === 'CN' && locale === 'zh-CN') {
    const province = provinces.find((item) => item.code === location.province)
    const city = province?.cities.find((item) => item.code === location.city)
    return city?.name ?? province?.name ?? getRegionName('CN', locale)
  }
  return getRegionName(location.region, locale)
}

/** 模型约定的五项信息；日期与星期使用浏览器本地时区，避免 UTC 日期跨日。 */
export const createLatestReminder = (
  { locale, location }: { locale: Locale; location: UserLocation | null },
  now = new Date()
): string => {
  return [
    formatDate(now),
    new Intl.DateTimeFormat(locale, { weekday: 'long' }).format(now),
    locationName(location, locale),
    'Web',
    translate('latestReminderLanguage'),
  ].join(',')
}
