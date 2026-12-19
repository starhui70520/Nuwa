/**
 * 模块职责：将早期混合 WebView 版本（`chat-demo:*` localStorage 键值）的用户偏好、自定义 API 端点密钥及 DeepSeek 账号令牌安全一次性合并至原生 `Preferences` 与凭据存储。
 * 调用链与依赖：
 * - 上游由旧版 Web 存储迁移流程在提取完 `NativeLegacyWebData.settings` 后调用；
 * - 下游依赖 `NativeSettings.ets`、`NativeApiCredential.ets`、`NativeCredentialBoundary.ets`、`NativeLocation.ets`、`NativeAccountStore.ets` 与 `NativeRankChordSessionStore.ets`。
 * 核心约束：
 * 1. 原生优先不覆盖：非敏感偏好仅在原生 `Preferences` 尚未设置对应键（`!await store.has(name)`）时才补齐；若本机已有受保护 API Key、凭据草稿、原生账号或 RankChord 登录历史，绝不覆盖或清空原生凭据。
 * 2. 端点同源红线：旧版 Web API Key 仅在显式配置了安全 HTTPS 端点且与当前槽位端点/协议严格一致时才允许导入，严禁将旧密钥静默绑定到原生默认网关。
 */
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { NativeApiProtocol, NativeAuthMode, NativeSettingsController, personalNativeKey } from './NativeSettings';
import { allowsKeylessNativeApi, NativeApiCredential } from './NativeApiCredential';
import { sameNativeEndpoint, secureNativeKeyEndpoint } from './NativeCredentialBoundary';
import { restoreNativeLocation } from './NativeLocation';
import { hasStoredNativeAccount, saveNativeAccount } from './NativeAccountStore';
import { hasNativeRankChordHistory } from './NativeRankChordSessionStore';

const legacyValue = (legacy: Record<string, string>, name: string): string | undefined => {
  const key = `chat-demo:${name}`;
  if (!Object.keys(legacy).includes(key)) return undefined;
  const value = legacy[key];
  return typeof value === 'string' ? value : undefined;
};

async function importMissingPreferences(store: preferences.Preferences, legacy: Record<string, string>): Promise<void> {
  const put = async (name: string, value: preferences.ValueType): Promise<void> => {
    if (!await store.has(name)) await store.put(name, value);
  };
  const flag = async (name: string, key: string): Promise<void> => {
    const value = legacyValue(legacy, key);
    if (value === 'true' || value === 'false') await put(name, value === 'true');
  };
  const locale = legacyValue(legacy, 'locale');
  if (locale === 'zh-CN' || locale === 'en-US') await put('locale', locale);
  const raw = legacyValue(legacy, 'location');
  if (raw !== undefined) {
    const location = restoreNativeLocation(raw);
    if (location || raw === 'null') await put('location', JSON.stringify(location));
  }
  const theme = legacyValue(legacy, 'theme-preference');
  if (theme === 'system' || theme === 'light' || theme === 'dark') await put('theme', theme);
  const size = Number(legacyValue(legacy, 'chat-font-size'));
  if (Number.isInteger(size) && [12, 14, 16, 18, 20, 22].includes(size)) await put('chatFontSize', size);
  await flag('thinking', 'thinking');
  await flag('search', 'search');
  await flag('ttsMuted', 'tts-muted');
  const voice = legacyValue(legacy, 'tts-voice');
  if (voice === 'stella' || voice === 'tide') await put('speechVoice', voice);
  const engine = legacyValue(legacy, 'speech-engine');
  if (engine === 'auto' || engine === 'native' || engine === 'cloud') await put('speechEngine', engine);
  await flag('migrationPromptHandled', 'migration-prompt-handled');
  await flag('desktopSidebarCollapsed', 'sider-collapsed');
}

function selectedLegacyMode(legacy: Record<string, string>, token: string, key: string): NativeAuthMode {
  const mode = legacyValue(legacy, 'auth-mode');
  if (mode === 'deepseek-account' || mode === 'api-key' || mode === 'rankai-free') return mode as NativeAuthMode;
  if (mode !== undefined || (!!token && !!key)) return 'unselected';
  if (token) return 'deepseek-account';
  if (key || legacyValue(legacy, 'api-base-url')) return 'api-key';
  return 'unselected';
}

/** Only the original, explicit provider can receive a WebView key. Never substitute native defaults. */
async function importLegacyEndpoint(store: preferences.Preferences, legacy: Record<string, string>,
  key: string): Promise<NativeApiCredential | null> {
  const baseUrl = legacyValue(legacy, 'api-base-url')?.trim() ?? '';
  const rawProtocol = legacyValue(legacy, 'api-protocol') ?? 'openai';
  if (rawProtocol !== 'openai' && rawProtocol !== 'anthropic' && rawProtocol !== 'gemini') return null;
  const protocol = rawProtocol as NativeApiProtocol;
  if (key && !personalNativeKey(key)) return null;
  if (!secureNativeKeyEndpoint(baseUrl) && (key || !allowsKeylessNativeApi(baseUrl, protocol))) return null;
  const currentUrl = await store.get('baseUrl', baseUrl) as string;
  const currentProtocol = await store.get('protocol', protocol) as string;
  if (!sameNativeEndpoint(currentUrl, currentProtocol, baseUrl, protocol)) return null;
  const oldModel = legacyValue(legacy, 'api-model')?.trim() ?? '';
  const model = oldModel || (protocol === 'openai' ? 'deepseek-chat' : 'deepseek-flash');
  if (model.length > 256 || await store.get('model', model) !== model) return null;
  await store.put('baseUrl', baseUrl);
  await store.put('protocol', protocol);
  await store.put('model', model);
  if (!key) return null;
  return { apiKey: key, baseUrl, model, protocol };
}

/**
 * 将旧版 Web `localStorage` 键值记录增量迁移至原生设置控制器与安全凭据仓（幂等且不覆盖已有原生配置）。
 */
export function migrateNativeLegacyPreferences(context: common.UIAbilityContext,
  legacy: Record<string, string>, settingsStore: NativeSettingsController): Promise<void> {
  return settingsStore.importLegacy(context, async (store: preferences.Preferences,
    protectedKey: boolean): Promise<NativeApiCredential | null> => {
    if (!Object.keys(legacy).length) return null;
    await importMissingPreferences(store, legacy);
    if (protectedKey || await store.get('credentialDraft', '') ||
      await hasStoredNativeAccount() || await hasNativeRankChordHistory(context)) return null;
    const nativeUrl = await store.get('baseUrl', '') as string;
    const nativeProtocol = await store.get('protocol', '') as string;
    if (nativeProtocol === 'openai' && allowsKeylessNativeApi(nativeUrl, 'openai')) return null;
    const token = legacyValue(legacy, 'dsh-token') ?? '';
    const key = legacyValue(legacy, 'api-key') ?? '';
    const mode = selectedLegacyMode(legacy, token, key);
    if (mode === 'unselected') return null;
    await store.put('authMode', mode);
    await store.put('attachmentBinding', util.generateRandomUUID(true));
    if (mode === 'api-key') return importLegacyEndpoint(store, legacy, key);
    if (mode === 'deepseek-account' && /^[\x21-\x7e]+$/.test(token) && token.length <= 1024) {
      const rawLabel = legacyValue(legacy, 'dsh-account-label')?.trim() ?? '';
      const label = rawLabel.length > 0 && rawLabel.length <= 80 ? rawLabel : 'DeepSeek API 账号';
      await saveNativeAccount({ token, label }, true);
    }
    return null;
  });
}
