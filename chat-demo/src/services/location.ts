/**
 * @fileoverview 用户地理位置模型、中国省市二级行政区划树派生与国家/地区多语言名称解析服务。
 *
 * 模块职责：
 * - 按行政区划代码前两位前缀将扁平 `provinceNames` 与 `cityNames` 组装为 `provinces` 二级级联树；
 * - 结合 `Intl.DisplayNames` 与固定覆盖表（`regionNameOverrides`）解析 ISO 3166-1 地区代码的中英文显示名；
 * - 校验并清洗来自持久化存储或外部输入的 `UserLocation` 结构。
 *
 * 调用链与依赖：
 * - 上游：`./settings.ts`、`./chat/latestReminder.ts`、设置页地区选择器组件；
 * - 下游：`./locationData.js`。
 *
 * 核心约束：
 * - 非 `CN` 地区强制剥离 `province` 与 `city` 字段；`CN` 地区若携带 `city` 则必须归属于已校验存在的 `province` 下辖城市列表，否则整体判定无效返回 `null`。
 */
import { cityNames, regionCodes, regionNameOverrides, provinceNames } from './locationData.js'

export { regionCodes } from './locationData.js'

/** 中国省级行政区及其下辖地级市/自治州二级级联字典列表。 */
export const provinces = Object.entries(provinceNames).map(([code, name]) => ({
  code,
  name,
  cities: Object.entries(cityNames)
    .filter(([city]) => city.startsWith(code.slice(0, 2)))
    .map(([code, name]) => ({ code, name })),
}))

/** 用户选定的地理位置结构（ISO 地区代码及可选的中国省市行政区划代码）。 */
export type UserLocation = {
  region: string
  province?: string
  city?: string
}

const regions = new Set(regionCodes)
const regionNames = {
  'zh-CN': new Intl.DisplayNames(['zh-CN'], { type: 'region' }),
  'en-US': new Intl.DisplayNames(['en-US'], { type: 'region' }),
}

/** 根据 ISO 地区代码与目标语言获取本地化地区名称（港澳台地区优先采用固定标准称谓）。 */
export const getRegionName = (code: string, locale: 'zh-CN' | 'en-US'): string =>
  regions.has(code)
    ? (regionNameOverrides[locale][code] ?? regionNames[locale].of(code) ?? code)
    : ''

/** 白名单校验并规范化未知输入为合法的 `UserLocation`，代码不合法或省市层级不匹配时返回 `null`。 */
export const normalizeLocation = (value: unknown): UserLocation | null => {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    return null
  }
  const location = value as Record<string, unknown>
  const { region, province, city } = location
  if (typeof region !== 'string' || !regions.has(region)) {
    return null
  }
  if (region !== 'CN') {
    return { region }
  }
  if (province === undefined) {
    return city === undefined ? { region } : null
  }
  const selectedProvince = provinces.find((item) => item.code === province)
  if (!selectedProvince) {
    return null
  }
  if (city === undefined) {
    return { region, province: selectedProvince.code }
  }
  const selectedCity = selectedProvince.cities.find((item) => item.code === city)
  return selectedCity ? { region, province: selectedProvince.code, city: selectedCity.code } : null
}
