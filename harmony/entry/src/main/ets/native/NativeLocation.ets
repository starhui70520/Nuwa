/**
 * 模块职责：管理应用的双语区域设置（`NativeLocale`）、国家/中国省市级联位置选项解析、持久化反序列化校验及 DeepSeek 对话协议所需的 `latestReminder` 环境提示串生成。
 * 调用链与依赖：
 * - 上游由 `NativeSettings.ets`、设置页地区选择器、`NativeLegacyPreferences.ets` 及 `NativeReplyStream.ets`（构造每轮环境提醒）调用；
 * - 下游依赖 `@kit.LocalizationKit`（`i18n` 系统语言与国家展示名、`intl` 排序与星期格式化）及 `NativeLocationData.ets`。
 * 核心约束：
 * 1. 地区代码强校验：`restoreNativeLocation` 严格校验国家码存在于 `regionCodes` 且中国省市代码上下级前缀匹配，非法或损坏的 JSON 一律安全回退为 `null`。
 * 2. 协议五元组对齐：`createNativeLatestReminder` 严格按 `YYYY-MM-DD,星期,地区名,Web,语言` 五段逗号分隔格式输出，与 DeepSeek 官方对话协议预期一致。
 */
import { i18n, intl } from '@kit.LocalizationKit';
import { cityNames, nativeRegionNameOverride, provinceNames, regionCodes } from './NativeLocationData';

/** 原生客户端支持的界面与提示词语言区域类型。 */
export type NativeLocale = 'zh-CN' | 'en-US';

/** 用户选择的地理位置配置（ISO 地区码，及 `CN` 下的可选省/市行政区划代码）。 */
export interface NativeUserLocation {
  region: string;
  province?: string;
  city?: string;
}

/** 地区/省份/城市下拉选择器的标准化选项结构。 */
export interface NativeLocationOption {
  code: string;
  name: string;
}

const provinceOptions: NativeLocationOption[] = Object.keys(provinceNames).map<NativeLocationOption>(
  (code: string): NativeLocationOption => ({ code, name: provinceNames[code] }));
const regionSet = new Set<string>(regionCodes);
const regionOptions = new Map<NativeLocale, NativeLocationOption[]>();
const cityOptions = new Map<string, NativeLocationOption[]>();

/** 判断当前系统语言是否为中文环境（用于决定默认位置选择器层级）。 */
export function usesChineseLocationPicker(): boolean {
  return i18n.System.getSystemLanguage().toLowerCase().startsWith('zh');
}

/** 根据系统语言推断应用的初始默认 `NativeLocale`（中文系统为 `'zh-CN'`，其余为 `'en-US'`）。 */
export function defaultNativeLocale(): NativeLocale {
  return usesChineseLocationPicker() ? 'zh-CN' : 'en-US';
}

function nativeRegionName(code: string, locale: NativeLocale): string {
  if (!regionSet.has(code)) {
    return '';
  }
  const override = nativeRegionNameOverride(code, locale);
  if (override) {
    return override;
  }
  try {
    return i18n.System.getDisplayCountry(code, locale, false) || code;
  } catch {
    return code;
  }
}

/** 返回中国省级行政区划选项列表。 */
export function nativeProvinceOptions(): NativeLocationOption[] {
  return provinceOptions;
}

/** 根据省级行政区划代码（匹配前两位前缀）获取并缓存下辖城市选项列表。 */
export function nativeCityOptions(province: string): NativeLocationOption[] {
  if (!provinceOptions.some((option: NativeLocationOption): boolean => option.code === province)) {
    return [];
  }
  const cached = cityOptions.get(province);
  if (cached) {
    return cached;
  }
  const cities: NativeLocationOption[] = Object.keys(cityNames)
    .filter((code: string): boolean => code.startsWith(province.slice(0, 2)))
    .map<NativeLocationOption>((code: string): NativeLocationOption => ({ code, name: cityNames[code] }));
  cityOptions.set(province, cities);
  return cities;
}

/** 获取按指定区域语言本地化并按 `intl.Collator` 字典序排列的全球国家/地区选项列表。 */
export function nativeRegionOptions(locale: NativeLocale): NativeLocationOption[] {
  const cached = regionOptions.get(locale);
  if (cached) {
    return cached;
  }
  const collator = new intl.Collator(locale);
  const options = regionCodes
    .map<NativeLocationOption>((code: string): NativeLocationOption => ({ code, name: nativeRegionName(code, locale) }))
    .sort((a: NativeLocationOption, b: NativeLocationOption): number => collator.compare(a.name, b.name));
  regionOptions.set(locale, options);
  return options;
}

/** 将用户位置结构解析为适合当前界面语言展示的地区/城市名称文本。 */
export function nativeLocationName(location: NativeUserLocation | null, locale: NativeLocale): string {
  if (!location) {
    return '';
  }
  if (location.region === 'CN' && locale === 'zh-CN') {
    const province = location.province ?? '';
    const city = nativeCityOptions(province).find(
      (option: NativeLocationOption): boolean => option.code === location.city);
    return city?.name ?? provinceOptions.find(
      (option: NativeLocationOption): boolean => option.code === province)?.name ?? nativeRegionName('CN', locale);
  }
  return nativeRegionName(location.region, locale);
}

/** 从持久化 JSON 字符串安全反序列化并校验 `NativeUserLocation`（不合法时返回 `null`）。 */
export function restoreNativeLocation(serialized: string): NativeUserLocation | null {
  let location: NativeUserLocation | null;
  try {
    location = JSON.parse(serialized) as NativeUserLocation | null;
  } catch {
    return null;
  }
  if (!location || !regionSet.has(location.region)) {
    return null;
  }
  if (location.region !== 'CN') {
    return { region: location.region };
  }
  const province = location.province;
  const city = location.city;
  if (province === undefined) {
    return city === undefined ? { region: 'CN' } : null;
  }
  if (!provinceOptions.some((option: NativeLocationOption): boolean => option.code === province) ||
    (city !== undefined && !nativeCityOptions(province).some((option: NativeLocationOption): boolean => option.code === city))) {
    return null;
  }
  return city ? { region: 'CN', province, city } : { region: 'CN', province };
}

/** 生成符合 DeepSeek 聊天协议五字段格式的当前日期、星期、地理位置与语言提醒字符串。 */
export function createNativeLatestReminder(locale: NativeLocale, location: NativeUserLocation | null,
  now: Date = new Date()): string {
  const date = [
    String(now.getFullYear()).padStart(4, '0'),
    String(now.getMonth() + 1).padStart(2, '0'),
    String(now.getDate()).padStart(2, '0'),
  ].join('-');
  const weekday = new intl.DateTimeFormat(locale, { weekday: 'long' }).format(now);
  // Match the five fields expected by DeepSeek's chat protocol.
  return [date, weekday, nativeLocationName(location, locale), 'Web', locale === 'zh-CN' ? '中文' : 'English'].join(',');
}
