/**
 * 模块职责：统一管理应用非敏感用户偏好（ArkData `Preferences`）与 BYOK API 密钥（`AssetStoreKit` 双槽位加密存储）的原子读写、渠道隔离及旧版 WebView 配置迁移。
 * 调用链与依赖：上游由 `NativeChat`、`NativeOnboarding`、`NativeSettingsSheet` 及 `NativeLegacyPreferences` 调用；下游依赖 `@kit.ArkData`、`@kit.AssetStoreKit`、`./NativeCredentialBoundary`、`./NativeCredentialPresence`、`./NativeLocation` 与 `./NativeDevicePerf`。
 * 核心约束：
 * 1. API 密钥绝不落入明文 `Preferences`，而是与 `{ baseUrl, protocol }` 绑定标签共同存入 Asset Store 主备双槽位（`nuwa_native_api_key` / `_secondary`），先写入新槽位并成功 `flush()` 槽位指针后才清理旧槽位，防止掉电或刷盘失败丢失原可用凭据。
 * 2. 所有偏好修改与登出操作必须通过模块级 `serializedWrites` 链严格串行化，刷盘异常时调用 `removePreferencesFromCache` 驱逐脏内存缓存。
 * 3. `load()` 仅在端点满足安全边界（`secureNativeKeyEndpoint`）、密钥符合个人密钥规范（排除内置 `RANKAI_API_KEY`）且绑定标签精确匹配当前 `{ baseUrl, protocol }` 时才导出 `apiKey`，否则置空并标记 `apiBindingMismatch`，杜绝跨地址或未验证改绑泄露密钥。
 */
import { normalizedNativeOutputTokens } from './NativeOutputTokens';
import { common } from '@kit.AbilityKit';
import type { NativeApiCredential } from './NativeApiCredential';
import { secureNativeKeyEndpoint } from './NativeCredentialBoundary';
import { hasNativeAssetRecord } from './NativeCredentialPresence';
import { preferences } from '@kit.ArkData';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { defaultNativeLocale, NativeLocale, NativeUserLocation, restoreNativeLocation } from './NativeLocation';
import {
  NativeVisualEffectMode, normalizeHarmonyVisualEffectMode, setHarmonyVisualEffectMode,
} from './NativeDevicePerf';
import { HarmonySpeechEngine, HarmonySpeechVoice } from '../speech/HarmonySpeechOptions';

export type NativeApiProtocol = 'openai' | 'anthropic' | 'gemini';
export type NativeAuthMode = 'api-key' | 'deepseek-account' | 'rankai-free' | 'unselected';
export type NativeTheme = 'system' | 'light' | 'dark';
export type NativeAutoTitleMode = 'auto' | 'on' | 'off';
export type NativeManualPreference = 'locale' | 'location';
export const NATIVE_CHAT_FONT_SIZES: number[] = [12, 14, 16, 18, 20, 22];
export const RANKAI_BASE_URL: string = 'https://api.rankai.rankchord.com/v1';
export const RANKAI_MODEL: string = 'deepseek-v4.1-flash';
export const RANKAI_API_KEY: string = 'chd_cm6J1GxDVbfPvFKycJGi74TtbJbsmrpXi_HSpF3p1lc';

/** 校验密钥是否为合法的个人 BYOK 密钥（非空可见 ASCII、长度 <= 1024 且不等于内置托管密钥）。 */
export function personalNativeKey(key: string): boolean {
  return /^[\x21-\x7e]+$/.test(key) && key.length <= 1024 && key !== RANKAI_API_KEY;
}

/** 内置模型服务商连接预设项定义。 */
export interface NativeProviderPreset {
  id: string;
  nameZh: string;
  nameEn: string;
  protocol: NativeApiProtocol;
  baseUrl: string;
  defaultModel: string;
}

export const NATIVE_PROVIDER_PRESETS: NativeProviderPreset[] = [
  {
    id: 'deepseek',
    nameZh: 'DeepSeek 官方 (Anthropic)',
    nameEn: 'DeepSeek Official (Anthropic)',
    protocol: 'anthropic',
    baseUrl: 'https://api.deepseek.com',
    defaultModel: 'deepseek-flash',
  },
  {
    id: 'deepseek-openai',
    nameZh: 'DeepSeek (OpenAI 兼容)',
    nameEn: 'DeepSeek (OpenAI)',
    protocol: 'openai',
    baseUrl: 'https://api.deepseek.com',
    defaultModel: 'deepseek-chat',
  },
  {
    id: 'openai',
    nameZh: 'OpenAI 兼容中转',
    nameEn: 'OpenAI Compatible',
    protocol: 'openai',
    baseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-4o-mini',
  },
  {
    id: 'anthropic',
    nameZh: 'Anthropic 官方',
    nameEn: 'Anthropic Official',
    protocol: 'anthropic',
    baseUrl: 'https://api.anthropic.com',
    defaultModel: 'claude-sonnet-4-20250514',
  },
  {
    id: 'gemini',
    nameZh: 'Google Gemini 官方',
    nameEn: 'Google Gemini Official',
    protocol: 'gemini',
    baseUrl: 'https://generativelanguage.googleapis.com',
    defaultModel: 'gemini-flash-latest',
  },
];

/** 尚未完成密钥验证但已暂存的服务端地址、模型与协议草稿。 */
export interface NativeApiCredentialDraft {
  baseUrl: string;
  model: string;
  protocol: NativeApiProtocol;
}

/** 用户可配置运行期设置快照；敏感 API 凭据独立存放于 Asset Store Kit 并在加载时校验端点绑定。 */
export interface NativeSettings {
  baseUrl: string;
  apiKey: string;
  model: string;
  protocol: NativeApiProtocol;
  credentialDraft?: NativeApiCredentialDraft | null;
  apiBindingMismatch?: boolean;
  authMode: NativeAuthMode;
  autoUseOtherQuotas?: boolean;
  imageDescriptionScope?: string;
  fixedRuleScope?: string;
  signedOut: boolean;
  deepSeekSignedOut?: boolean;
  locale: NativeLocale;
  location: NativeUserLocation | null;
  theme: NativeTheme;
  visualEffectMode: NativeVisualEffectMode;
  chatFontSize: number;
  followSystemFontSize: boolean;
  attachmentBinding: string;
  thinking: boolean;
  search: boolean;
  autoCompactEnabled: boolean;
  automaticCompactionBinding: string;
  automaticMemoryBinding: string;
  locationReminderBinding: string;
  ttsMuted: boolean;
  speechEngine: HarmonySpeechEngine;
  speechVoice: HarmonySpeechVoice;
  hapticFeedback: boolean;
  alwaysExpandThinking: boolean;
  autoGenerateTitleMode?: NativeAutoTitleMode;
  /** Markdown 导出是否包含深度思考折叠块（默认开启；缺省或非法值回退为 `true`）。 */
  markdownExportIncludeThinking?: boolean;
  /** Markdown 导出是否在用户消息下附带发送时间（默认关闭；缺省或非法值回退为 `false`）。 */
  markdownExportIncludeTimestamps?: boolean;
  includeTimeContext?: boolean;
  maxOutputTokens?: number;
  pullUpNewChat: boolean;
  migrationPromptHandled: boolean;
  desktopSidebarCollapsed: boolean;
}

const PREFERENCES_NAME: string = 'nuwa_native_settings';
const API_KEY_ALIAS: string = 'nuwa_native_api_key';
const SECONDARY_API_KEY_ALIAS: string = 'nuwa_native_api_key_secondary';
const API_KEY_SLOT_PREFERENCE: string = 'apiKeySecondary';
const DEFAULT_BASE_URL: string = 'https://api.deepseek.com';
const DEFAULT_MODEL: string = 'deepseek-flash';
const CREDENTIAL_BINDING_TAG: asset.Tag = asset.Tag.DATA_LABEL_NORMAL_1;

interface StoredCredential {
  apiKey: string;
  binding: string;
}

let serializedWrites: Promise<void> = Promise.resolve();

const encode = (value: string): Uint8Array => {
  const encoder = new util.TextEncoder();
  return encoder.encodeInto(value);
};

const decode = (value: Uint8Array): string =>
  util.TextDecoder.create('utf-8').decodeToString(value);

const bindingFor = (baseUrl: string, protocol: NativeApiProtocol): string =>
  JSON.stringify({ baseUrl: baseUrl.trim(), protocol });

const parseCredentialDraft = (value: string): NativeApiCredentialDraft | null => {
  try {
    const draft = JSON.parse(value) as NativeApiCredentialDraft;
    return typeof draft.baseUrl === 'string' && typeof draft.model === 'string' &&
      (draft.protocol === 'openai' || draft.protocol === 'anthropic' || draft.protocol === 'gemini') ? draft : null;
  } catch {
    return null;
  }
};

const writeCredentialDraft = async (store: preferences.Preferences, draft: NativeApiCredentialDraft | null): Promise<void> => {
  await store.put('credentialDraft', draft ? JSON.stringify(draft) : '');
};

const keyAlias = (secondary: boolean): string => secondary ? SECONDARY_API_KEY_ALIAS : API_KEY_ALIAS;

const readCredential = async (secondary: boolean): Promise<StoredCredential | null> => {
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, encode(keyAlias(secondary)));
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
  let matches: Array<asset.AssetMap>;
  try {
    matches = await asset.query(query);
  } catch (error) {
    const code = (error as BusinessError).code;
    if (code === 24000002) {
      return null;
    }
    throw new Error((error as BusinessError).message ?? '无法读取安全凭据');
  }
  if (matches.length === 0) {
    return null;
  }
  const secret = matches[0].get(asset.Tag.SECRET);
  const binding = matches[0].get(CREDENTIAL_BINDING_TAG) ?? matches[0].get(asset.Tag.DATA_LABEL_CRITICAL_1);
  if (!(secret instanceof Uint8Array) || !(binding instanceof Uint8Array)) {
    return null;
  }
  return { apiKey: decode(secret), binding: decode(binding) };
};

const writeApiKey = async (apiKey: string, binding: string, secondary: boolean,
  insertOnly: boolean = false): Promise<void> => {
  const alias = encode(keyAlias(secondary));
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, alias);
  if (!apiKey) {
    try {
      await asset.remove(query);
    } catch (error) {
      if ((error as BusinessError).code !== 24000002) {
        throw new Error((error as BusinessError).message ?? '无法删除安全凭据');
      }
    }
    return;
  }

  const attributes: asset.AssetMap = new Map();
  attributes.set(asset.Tag.SECRET, encode(apiKey));
  attributes.set(CREDENTIAL_BINDING_TAG, encode(binding));
  if (!insertOnly) {
    try {
      await asset.update(query, attributes);
      return;
    } catch (error) {
      if ((error as BusinessError).code !== 24000002) throw new Error('无法更新安全凭据');
    }
  }
  attributes.set(asset.Tag.ALIAS, alias);
  attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
  await asset.add(attributes);
};

const clearStoredApiKeys = async (): Promise<void> => {
  await writeApiKey('', '', false).catch(() => {});
  await writeApiKey('', '', true).catch(() => {});
};

async function hasStoredApiRecord(): Promise<boolean> {
  return await hasNativeAssetRecord(API_KEY_ALIAS) || await hasNativeAssetRecord(SECONDARY_API_KEY_ALIAS);
}

function changeSettings(context: common.UIAbilityContext,
  edit: (store: preferences.Preferences) => Promise<void>): Promise<void> {
  const operation = serializedWrites.then(async (): Promise<void> => {
    const store = await preferences.getPreferences(context, PREFERENCES_NAME);
    try {
      await edit(store);
      await store.flush();
    } catch (error) {
      await preferences.removePreferencesFromCache(context, PREFERENCES_NAME).catch(() => {});
      throw error as Error;
    }
  });
  serializedWrites = operation.catch(() => {});
  return operation;
}

/**
 * 原生设置与安全凭据持久化控制器。
 * 使用 `Preferences` 存储普通偏好，使用双槽位加密 `AssetStoreKit` 存储绑定到特定端点的个人 API 密钥。
 */
export class NativeSettingsController {
  /** 等待在途写入完成后读取并归一化全部设置项，校验当前槽位 API 密钥与端点协议绑定关系。 */
  async load(context: common.UIAbilityContext): Promise<NativeSettings> {
    await serializedWrites;
    const store = await preferences.getPreferences(context, PREFERENCES_NAME);
    const signedOut = await store.get('signedOut', false) === true;
    const secondary = await store.get(API_KEY_SLOT_PREFERENCE, false) === true;
    const credential = signedOut ? null : await readCredential(secondary);
    if (signedOut) await clearStoredApiKeys();
    const baseUrl = await store.get('baseUrl', DEFAULT_BASE_URL) as string;
    const model = await store.get('model', DEFAULT_MODEL) as string;
    const protocol = await store.get('protocol', 'anthropic') as string;
    const authMode = await store.get('authMode', 'unselected') as string;
    const deepSeekSignedOut = await store.get('deepSeekSignedOut', false) === true;
    const locale = await store.get('locale', '') as string;
    const location = restoreNativeLocation(await store.get('location', 'null') as string);
    const theme = await store.get('theme', 'system') as string;
    const visualEffectRaw = await store.get('visualEffectMode', 'auto') as string;
    const visualEffectMode = normalizeHarmonyVisualEffectMode(visualEffectRaw);
    setHarmonyVisualEffectMode(visualEffectMode);
    const chatFontSize = await store.get('chatFontSize', 16) as number;
    const followSystemFontSize = await store.get('followSystemFontSize', false) === true;
    const binding = await store.get('attachmentBinding', '') as string;
    const resolvedBinding = binding || util.generateRandomUUID(true);
    if (!binding) {
      try {
        await store.put('attachmentBinding', resolvedBinding);
        await store.flush();
      } catch {
        // Non-fatal on read-only startup.
      }
    }
    const thinking = await store.get('thinking', false) as boolean;
    const search = await store.get('search', false) as boolean;
    const autoCompactEnabled = await store.get('autoCompactEnabled', false) as boolean;
    const automaticCompactionBinding = await store.get('automaticCompactionBinding', '') as string;
    const automaticMemoryBinding = await store.get('automaticMemoryBinding', '') as string;
    const locationReminderBinding = await store.get('locationReminderBinding', '') as string;
    const ttsMuted = await store.get('ttsMuted', true) as boolean;
    const speechEngine = await store.get('speechEngine', 'auto') as string;
    const speechVoice = await store.get('speechVoice', 'stella') as string;
    const hapticFeedback = await store.get('hapticFeedback', true) as boolean;
    const alwaysExpandThinking = await store.get('alwaysExpandThinking', false) === true;
    const autoGenerateTitleRaw = await store.get('autoGenerateTitleMode', 'auto') as string;
    const autoGenerateTitleMode: NativeAutoTitleMode = autoGenerateTitleRaw === 'on'
      ? 'on'
      : (autoGenerateTitleRaw === 'off' ? 'off' : 'auto');
    const markdownExportIncludeThinking = await store.get('markdownExportIncludeThinking', true) !== false;
    const markdownExportIncludeTimestamps = await store.get('markdownExportIncludeTimestamps', false) === true;
    const includeTimeContext = await store.get('includeTimeContext', true) !== false;
    const maxOutputTokensRaw = await store.get('maxOutputTokens', 0) as number;
    const maxOutputTokens = normalizedNativeOutputTokens(maxOutputTokensRaw) ?? 0;
    const pullUpNewChat = await store.get('pullUpNewChat', true) !== false;
    const migrationPromptHandled = await store.get('migrationPromptHandled', false) as boolean;
    const desktopSidebarCollapsed = await store.get('desktopSidebarCollapsed', false) as boolean;
    const credentialDraft = signedOut ? null : parseCredentialDraft(await store.get('credentialDraft', '') as string);
    const resolvedProtocol: NativeApiProtocol = protocol === 'anthropic'
      ? 'anthropic'
      : (protocol === 'gemini' ? 'gemini' : 'openai');
    const apiKey = credential && credential.binding === bindingFor(baseUrl, resolvedProtocol) &&
      secureNativeKeyEndpoint(baseUrl) && personalNativeKey(credential.apiKey)
      ? credential.apiKey : '';
    return {
      baseUrl,
      apiKey,
      model,
      protocol: resolvedProtocol,
      credentialDraft,
      apiBindingMismatch: !!credential && !apiKey,
      authMode: authMode === 'deepseek-account' || authMode === 'rankai-free' || authMode === 'api-key' ?
        authMode as NativeAuthMode : 'unselected',
      signedOut,
      autoUseOtherQuotas: !signedOut && await store.get('autoUseOtherQuotas', false) === true,
      imageDescriptionScope: signedOut ? '' : await store.get('imageDescriptionScope', '') as string,
      fixedRuleScope: signedOut ? '' : await store.get('fixedRuleScope', '') as string,
      deepSeekSignedOut,
      locale: locale === 'zh-CN' || locale === 'en-US' ? locale : defaultNativeLocale(),
      location,
      theme: theme === 'dark' || theme === 'light' ? theme : 'system',
      visualEffectMode,
      chatFontSize: NATIVE_CHAT_FONT_SIZES.includes(chatFontSize) ? chatFontSize : 16,
      followSystemFontSize,
      attachmentBinding: resolvedBinding,
      thinking,
      search,
      autoCompactEnabled,
      automaticCompactionBinding,
      automaticMemoryBinding,
      locationReminderBinding,
      ttsMuted,
      speechEngine: speechEngine === 'native' || speechEngine === 'cloud' ? speechEngine : 'auto',
      speechVoice: speechVoice === 'tide' ? 'tide' : 'stella',
      hapticFeedback,
      alwaysExpandThinking,
      autoGenerateTitleMode,
      markdownExportIncludeThinking,
      markdownExportIncludeTimestamps,
      includeTimeContext,
      maxOutputTokens,
      pullUpNewChat,
      migrationPromptHandled,
      desktopSidebarCollapsed,
    };
  }

  /** 先持久化全局已登出标记并清空草稿，随后再移除 Asset Store 双槽位密钥，确保任意步骤中断均不会意外恢复登录态。 */
  async markSignedOut(context: common.UIAbilityContext): Promise<void> {
    const operation = serializedWrites.then(async (): Promise<void> => {
      const store = await preferences.getPreferences(context, PREFERENCES_NAME);
      try {
        await store.put('signedOut', true);
        await store.put('deepSeekSignedOut', true);
        await writeCredentialDraft(store, null);
        await store.flush();
      } catch (error) {
        await preferences.removePreferencesFromCache(context, PREFERENCES_NAME).catch(() => {});
        throw error as Error;
      }
      await clearStoredApiKeys();
    });
    serializedWrites = operation.catch(() => {});
    return operation;
  }

  /** 单独记录 DeepSeek 网页账号已登出状态并轮换附件隔离绑定标识，不依赖无关的 API Key 安全存储可读性。 */
  markDeepSeekSignedOut(context: common.UIAbilityContext, activeBinding: string): Promise<void> {
    return changeSettings(context, async (store: preferences.Preferences): Promise<void> => {
      await store.put('deepSeekSignedOut', true);
      if (activeBinding) await store.put('attachmentBinding', activeBinding);
    });
  }

  /** 持久化未验证的接口配置草稿。 */
  saveCredentialDraft(context: common.UIAbilityContext, draft: NativeApiCredentialDraft | null): Promise<void> {
    return changeSettings(context, (store: preferences.Preferences): Promise<void> => writeCredentialDraft(store, draft));
  }

  /** 为仅保存了单一有效凭据但尚未写入 `authMode` 的旧版安装执行一次性渠道模式补齐。 */
  async restoreMissingMode(context: common.UIAbilityContext, mode: NativeAuthMode): Promise<boolean> {
    let restored = false;
    await changeSettings(context, async (store: preferences.Preferences): Promise<void> => {
      if (await store.has('authMode') || await store.get('signedOut', false) === true) return;
      await store.put('authMode', mode);
      restored = true;
    });
    return restored;
  }

  /** 消费一次性旧版匿名免费通道升级提示标记，保证同一设备最多弹窗提示一次。 */
  async takeFreeUpgradeNotice(context: common.UIAbilityContext): Promise<boolean> {
    let show = false;
    await changeSettings(context, async (store: preferences.Preferences): Promise<void> => {
      if (await store.get('authMode', '') !== 'rankai-free' || await store.get('signedOut', false) === true ||
        await store.get('legacyFreeUpgradeHandled', false) === true) return;
      await store.put('legacyFreeUpgradeHandled', true);
      show = true;
    });
    return show;
  }

  /**
   * 一次性导入旧版 WebView 阶段保存的缺失偏好；若旧版携带合规个人密钥且当前无受保护渠道记录，则写入备用槽位并与迁移完成标记原子刷盘。
   */
  importLegacy(context: common.UIAbilityContext,
    apply: (store: preferences.Preferences, protectedKey: boolean) => Promise<NativeApiCredential | null>): Promise<void> {
    return changeSettings(context, async (store: preferences.Preferences): Promise<void> => {
      if (await store.get('legacyWebViewPreferencesMigratedV1', false) === true) return;
      const protectedKey = await store.has('authMode') || await store.get('signedOut', false) === true ||
        await store.get('deepSeekSignedOut', false) === true || await hasStoredApiRecord();
      const credential = await apply(store, protectedKey);
      if (credential) {
        if (protectedKey || !secureNativeKeyEndpoint(credential.baseUrl) || !personalNativeKey(credential.apiKey) ||
          await store.get('baseUrl', '') !== credential.baseUrl ||
          await store.get('protocol', '') !== credential.protocol) throw new Error('无法确认旧版服务配置');
        const secondary = await store.get(API_KEY_SLOT_PREFERENCE, false) !== true;
        await writeApiKey(credential.apiKey, bindingFor(credential.baseUrl, credential.protocol), secondary, true);
        await store.put(API_KEY_SLOT_PREFERENCE, secondary);
      }
      await store.put('legacyWebViewPreferencesMigratedV1', true);
    });
  }

  /**
   * 原子保存用户设置快照：校验密钥安全性与验证状态，采用双槽位轮换写入新密钥，仅在显式指定 `manualPreference` 时覆写语言或位置偏好。
   */
  async save(context: common.UIAbilityContext, settings: NativeSettings,
    manualPreference?: NativeManualPreference | NativeManualPreference[], verifiedCredential: boolean = false): Promise<void> {
    const operation = serializedWrites.then(async (): Promise<void> => {
      const store = await preferences.getPreferences(context, PREFERENCES_NAME);
      const currentSecondary = await store.get(API_KEY_SLOT_PREFERENCE, false) === true;
      const credential = await readCredential(currentSecondary);
      const nextBinding = bindingFor(settings.baseUrl, settings.protocol);
      // A theme change or a channel switch must never remove or rebind an unreadable/dormant key.
      const key = settings.signedOut ? '' : settings.apiKey;
      if (key && (!secureNativeKeyEndpoint(settings.baseUrl) || !personalNativeKey(key) ||
        (!verifiedCredential && (credential?.apiKey !== key || credential?.binding !== nextBinding)))) {
        throw new Error('请重新验证当前接口和密钥');
      }
      const replaceKey = (verifiedCredential || settings.signedOut) &&
        (key ? !credential || credential.apiKey !== key || credential.binding !== nextBinding : credential !== null);
      const nextSecondary = replaceKey ? !currentSecondary : currentSecondary;
      // Keep the prior key usable until preferences persist the slot and its endpoint together.
      if (replaceKey) await writeApiKey(key, nextBinding, nextSecondary);
      setHarmonyVisualEffectMode(settings.visualEffectMode);
      try {
        const writes = [
          store.put(API_KEY_SLOT_PREFERENCE, nextSecondary),
          store.put('baseUrl', settings.baseUrl),
          store.put('model', settings.model),
          store.put('protocol', settings.protocol),
          store.put('authMode', settings.authMode),
          store.put('autoUseOtherQuotas', !settings.signedOut && settings.autoUseOtherQuotas === true),
          store.put('imageDescriptionScope', settings.signedOut ? '' : settings.imageDescriptionScope ?? ''),
          store.put('fixedRuleScope', settings.signedOut ? '' : settings.fixedRuleScope ?? ''),
          store.put('signedOut', settings.signedOut),
          store.put('deepSeekSignedOut', settings.signedOut || settings.deepSeekSignedOut === true),
          store.put('theme', settings.theme),
          store.put('visualEffectMode', settings.visualEffectMode),
          store.put('chatFontSize', settings.chatFontSize),
          store.put('followSystemFontSize', settings.followSystemFontSize),
          store.put('attachmentBinding', settings.attachmentBinding),
          store.put('thinking', settings.thinking),
          store.put('search', settings.search),
          store.put('autoCompactEnabled', settings.autoCompactEnabled),
          store.put('automaticCompactionBinding', settings.automaticCompactionBinding),
          store.put('automaticMemoryBinding', settings.automaticMemoryBinding),
          store.put('locationReminderBinding', settings.locationReminderBinding),
          store.put('ttsMuted', settings.ttsMuted),
          store.put('speechEngine', settings.speechEngine),
          store.put('speechVoice', settings.speechVoice),
          store.put('hapticFeedback', settings.hapticFeedback),
          store.put('alwaysExpandThinking', settings.alwaysExpandThinking),
          store.put('autoGenerateTitleMode', settings.autoGenerateTitleMode ?? 'auto'),
          store.put('markdownExportIncludeThinking', settings.markdownExportIncludeThinking !== false),
          store.put('markdownExportIncludeTimestamps', settings.markdownExportIncludeTimestamps === true),
          store.put('includeTimeContext', settings.includeTimeContext !== false),
          store.put('maxOutputTokens', normalizedNativeOutputTokens(settings.maxOutputTokens) ?? 0),
          store.put('pullUpNewChat', settings.pullUpNewChat),
          store.put('migrationPromptHandled', settings.migrationPromptHandled),
          store.put('desktopSidebarCollapsed', settings.desktopSidebarCollapsed),
        ];
        if (verifiedCredential || settings.signedOut) {
          writes.push(writeCredentialDraft(store, null));
        }
        // Changing other settings must preserve both system defaults and the saved location hierarchy.
        const manualPreferences: NativeManualPreference[] = manualPreference === undefined ? [] :
          Array.isArray(manualPreference) ? manualPreference : [manualPreference];
        if (manualPreferences.includes('locale')) {
          writes.push(store.put('locale', settings.locale));
        }
        if (manualPreferences.includes('location')) {
          writes.push(store.put('location', JSON.stringify(settings.location)));
        }
        await Promise.all(writes);
        await store.flush();
      } catch (error) {
        // A failed flush can leave a pending key. Keep both slots until a successful save.
        await preferences.removePreferencesFromCache(context, PREFERENCES_NAME).catch(() => {});
        throw error as Error;
      }
      if (!key && (replaceKey || verifiedCredential || settings.signedOut)) {
        await clearStoredApiKeys();
      } else if (replaceKey || verifiedCredential) {
        await writeApiKey('', '', !nextSecondary).catch(() => {});
      }
    });
    serializedWrites = operation.catch(() => {});
    return operation;
  }

  /** 检测主备任一安全槽位是否存在凭据记录（含未完成写入或旧版绑定格式）。 */
  async hasStoredCredential(_context: common.UIAbilityContext): Promise<boolean> {
    await serializedWrites;
    return hasStoredApiRecord();
  }
}
