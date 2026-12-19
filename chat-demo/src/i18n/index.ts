/**
 * 模块职责：轻量级多语言（`zh-CN` / `en-US`）翻译运行时与 React 响应式订阅 Hook。
 * 调用链与依赖：依赖 `services/settings.ts` 的 `locale` 状态及同目录 `zh.ts`、`en.ts` 词典；向全应用 UI 组件暴露 `useTranslate` Hook，向非 React 服务层（如 `api/client.ts`、`chat/describe.ts`、`compactionCoordinator.ts`）暴露命令式 `translate` 与 `isTranslationKey`。
 * 核心约束：
 * - `TranslationKey` 以 `zh` 词典键集合为唯一事实来源；
 * - `{name}` 模板插值仅替换值为 `string | number` 的参数，未提供参数时保留原占位符文本不抛错；
 * - 历史持久化数据中的动态 key 必须先经 `isTranslationKey` 校验（基于 `Object.hasOwn` 防原型链污染）后再传入 `translate`。
 */
import { useSettings } from '../services/settings.js'
import { en } from './en.js'
import { zh } from './zh.js'

/** 合法的多语言文案键名联合类型（以中文词典 `zh` 为准）。 */
export type TranslationKey = keyof typeof zh
/** 模板文案占位符 `{key}` 的插值参数字典。 */
export type TranslationParams = Record<string, string | number>
/** 结构化可延迟翻译消息对象，便于持久化存储后按当前语言动态渲染。 */
export type TranslationMessage = { key: TranslationKey; params?: TranslationParams }
/** 带文字链接的提示：link 跟在正文后，在新窗口打开；type 为 error 时前面带错误图标 */
export type LinkedMessage = TranslationMessage & {
  type?: 'error'
  link?: { key: TranslationKey; href: string }
}

/** 运行时校验未知值是否为受支持的 `TranslationKey`（兼容跨版本导入的历史错误码）。 */
export const isTranslationKey = (key: unknown): key is TranslationKey =>
  typeof key === 'string' && Object.hasOwn(zh, key)

/** 基于指定语种词条表生成带 `{name}` 占位符替换能力的纯函数翻译器。 */
const createTranslate =
  (messages: Record<TranslationKey, string>) =>
  (key: TranslationKey, params?: TranslationParams): string =>
    messages[key].replace(/\{(\w+)\}/g, (placeholder, name: string) => {
      const value = params?.[name]
      return typeof value === 'string' || typeof value === 'number' ? String(value) : placeholder
    })

const translators = {
  'zh-CN': createTranslate(zh),
  'en-US': createTranslate(en),
}

/** 组件订阅语言变化；普通函数在调用时读取当前语言。 */
export const useTranslate = () => useSettings((state) => translators[state.locale])

/** 命令式读取当前全局语言设置并翻译指定键，适用于非 React 组件的服务层与异常构造。 */
export const translate = (key: TranslationKey, params?: TranslationParams): string =>
  translators[useSettings.getState().locale](key, params)
