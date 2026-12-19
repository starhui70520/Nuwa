/**
 * 模块职责：负责 HarmonyOS 客户端版本读取、RankChord 发布门户新版本查询、历史发版记录获取、AppGallery 商店链接白名单校验及更新弹窗免打扰调度持久化。
 * 调用链与依赖：上游由 `NativeChat` 启动/前台恢复轮询及设置页“检查更新/版本历史”调用；下游依赖 `@kit.AbilityKit`（`bundleManager`）、`@kit.NetworkKit`（`http`）、`@kit.ArkData`（`preferences`）及 `@kit.ArkTS`（`url`）。
 * 核心约束：
 * 1. 新版本判定优先对比正整数 `versionCode`，仅当任一方缺失有效 `versionCode` 时才回退至语义化版本号分段数值比较（`compareVersions`）。
 * 2. 缓存恢复与接口返回的 `appGalleryUrl` 必须为无凭据的 `https:` 协议且域名严格限定为 `appgallery.huawei.com` 或 `appgallery.cloud.huawei.com`；直链 `downloadUrl` 严格限定为发布门户标准 `/api/releases/<id>/download` 路径，防止缓存投毒或开放重定向。
 * 3. 用户点击“暂不更新”后对同一 `latestVersion` 实施 6 小时（`UPDATE_SNOOZE_MS`）静默期，`checked` 与 `dismissed` 写入均保证时间戳单调不回退。
 */
import { preferences } from '@kit.ArkData';
import { bundleManager, common } from '@kit.AbilityKit';
import { url } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';

const STORE_NAME = 'nuwa_native_updates';
const PENDING_UPDATE_KEY = 'pendingUpdate';
export const UPDATE_POLL_MS: number = 30 * 60 * 1000;
export const UPDATE_RESUME_MS: number = 10 * 60 * 1000;
const UPDATE_SNOOZE_MS = 6 * 60 * 60 * 1000;

const PORTAL_BASE_URL: string = 'https://dl.rankchord.com';
const PORTAL_RELEASES_URL: string = 'https://dl.rankchord.com/api/releases';

interface PortalReleaseItem {
  id?: string;
  platform?: string;
  version?: string;
  versionCode?: number;
  changelog?: string;
  createdAt?: string;
  published?: boolean;
}

interface PortalHarmonyConfig {
  status?: string;
  url?: string;
  note?: string;
}

interface PortalLatest {
  harmony?: PortalReleaseItem | null;
}

interface PortalReleasesResponse {
  latest?: PortalLatest;
  releases?: PortalReleaseItem[];
  harmony?: PortalHarmonyConfig;
}

/** 单条已发布的 HarmonyOS 历史版本日志记录。 */
export interface NativeReleaseHistoryItem {
  id: string;
  version: string;
  versionCode: number;
  changelog: string;
  createdAt: string;
}

/** 单次客户端版本检查结果快照（含门户直链与可选 AppGallery 跳转信息）。 */
export interface NativeUpdateCheck {
  currentVersion: string;
  currentVersionCode: number;
  latestVersion: string;
  latestVersionCode: number;
  hasUpdate: boolean;
  notes: string;
  releaseUrl: string;
  downloadUrl: string | null;
  appGalleryUrl: string | null;
  appGalleryNote: string;
}

interface NativeBundleVersion {
  versionName: string;
  versionCode: number;
}

function isRecord(value: Object | null): boolean {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function normalizeVersion(value: string): string {
  return value.trim().replace(/^v/i, '');
}

function compareVersions(left: string, right: string): number {
  const leftParts = normalizeVersion(left).split(/[^0-9]+/).filter((part: string): boolean => part.length > 0);
  const rightParts = normalizeVersion(right).split(/[^0-9]+/).filter((part: string): boolean => part.length > 0);
  const length = Math.max(leftParts.length, rightParts.length);
  for (let index = 0; index < length; index++) {
    const leftValue = index < leftParts.length ? Number.parseInt(leftParts[index], 10) : 0;
    const rightValue = index < rightParts.length ? Number.parseInt(rightParts[index], 10) : 0;
    if (leftValue > rightValue) {
      return 1;
    }
    if (leftValue < rightValue) {
      return -1;
    }
  }
  return 0;
}

function isNewerBuild(latestVersion: string, latestVersionCode: number, bundle: NativeBundleVersion): boolean {
  return latestVersionCode > 0 && bundle.versionCode > 0
    ? latestVersionCode > bundle.versionCode
    : compareVersions(latestVersion, bundle.versionName) > 0;
}

async function getBundleVersion(): Promise<NativeBundleVersion> {
  const info = await bundleManager.getBundleInfoForSelf(
    bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
  );
  return { versionName: info.versionName, versionCode: info.versionCode };
}

/** 读取当前运行应用自身的 `versionName`（去首尾空白），读取为空时抛出异常。 */
export async function getNativeCurrentVersion(): Promise<string> {
  const info = await getBundleVersion();
  const version = info.versionName.trim();
  if (!version) {
    throw new Error('无法读取应用版本号');
  }
  return version;
}

async function fetchPortalReleases(): Promise<PortalReleasesResponse> {
  const request = http.createHttp();
  try {
    const response = await request.request(PORTAL_RELEASES_URL, {
      method: http.RequestMethod.GET,
      header: { Accept: 'application/json' },
      usingCache: false,
      connectTimeout: 10000,
      readTimeout: 15000,
      expectDataType: http.HttpDataType.STRING,
      maxRedirects: 0,
    });
    if (response.responseCode < 200 || response.responseCode >= 300) {
      throw new Error(`发布服务请求失败 (HTTP ${response.responseCode})`);
    }
    const raw = typeof response.result === 'string' ? response.result : JSON.stringify(response.result);
    const parsed = JSON.parse(raw) as Object;
    if (!isRecord(parsed)) {
      throw new Error('发布服务返回的数据无效');
    }
    return parsed as PortalReleasesResponse;
  } finally {
    try {
      request.destroy();
    } catch {
      // 释放请求不能掩盖发布服务本身的错误。
    }
  }
}

function isPublishedHarmony(release: PortalReleaseItem | null | undefined): boolean {
  return !!release && release.platform === 'harmony' && release.published !== false &&
    typeof release.version === 'string' && release.version.trim().length > 0;
}

function latestHarmony(data: PortalReleasesResponse): PortalReleaseItem | null {
  const latest = data.latest?.harmony;
  if (isPublishedHarmony(latest)) {
    return latest ?? null;
  }
  const releases = data.releases ?? [];
  for (let index = 0; index < releases.length; index++) {
    if (isPublishedHarmony(releases[index])) {
      return releases[index];
    }
  }
  return null;
}

function appGalleryLink(config: PortalHarmonyConfig | undefined): string | null {
  if (!config || config.status !== 'appgallery' || typeof config.url !== 'string') {
    return null;
  }
  try {
    const parsed = url.URL.parseURL(config.url.trim());
    const host = parsed.hostname.toLowerCase();
    if (parsed.protocol !== 'https:' || parsed.username || parsed.password ||
      (host !== 'appgallery.huawei.com' && host !== 'appgallery.cloud.huawei.com')) {
      return null;
    }
    return parsed.href;
  } catch {
    return null;
  }
}

/** 拉取发布门户上所有已发布的 HarmonyOS 平台历史版本列表。 */
export async function fetchNativeReleaseHistory(): Promise<NativeReleaseHistoryItem[]> {
  const data = await fetchPortalReleases();
  const releases = data.releases ?? [];
  const result: NativeReleaseHistoryItem[] = [];
  for (let index = 0; index < releases.length; index++) {
    const item = releases[index];
    if (!isPublishedHarmony(item)) {
      continue;
    }
    result.push({
      id: item.id || `${item.version}-${index}`,
      version: normalizeVersion(item.version || ''),
      versionCode: typeof item.versionCode === 'number' && Number.isFinite(item.versionCode) ? item.versionCode : 0,
      changelog: (item.changelog || '').trim(),
      createdAt: item.createdAt || '',
    });
  }
  return result;
}

/** 检查远端发布门户是否存在比当前安装包更新的 HarmonyOS 版本，并返回经过域名白名单净化的跳转地址。 */
export async function checkNativeUpdate(): Promise<NativeUpdateCheck> {
  const bundle = await getBundleVersion();
  const data = await fetchPortalReleases();
  const currentVersion = normalizeVersion(bundle.versionName);
  const latest = latestHarmony(data);
  const appGallery = data.harmony;
  const storeUrl = appGalleryLink(appGallery);
  const storeNote = storeUrl ? (appGallery?.note || '').trim() : '';
  if (!latest) {
    return {
      currentVersion: currentVersion,
      currentVersionCode: bundle.versionCode,
      latestVersion: currentVersion,
      latestVersionCode: bundle.versionCode,
      hasUpdate: false,
      notes: '',
      releaseUrl: PORTAL_BASE_URL,
      downloadUrl: null,
      appGalleryUrl: storeUrl,
      appGalleryNote: storeNote,
    };
  }
  const latestVersion = normalizeVersion(latest.version || currentVersion);
  const latestVersionCode = typeof latest.versionCode === 'number' && Number.isFinite(latest.versionCode)
    ? latest.versionCode : 0;
  const hasUpdate = isNewerBuild(latestVersion, latestVersionCode, bundle);
  const downloadUrl = hasUpdate && latest.id
    ? `${PORTAL_RELEASES_URL}/${encodeURIComponent(latest.id)}/download`
    : null;
  return {
    currentVersion: currentVersion,
    currentVersionCode: bundle.versionCode,
    latestVersion: latestVersion,
    latestVersionCode: latestVersionCode,
    hasUpdate: hasUpdate,
    notes: (latest.changelog || '').trim(),
    releaseUrl: PORTAL_BASE_URL,
    downloadUrl: downloadUrl,
    appGalleryUrl: storeUrl,
    appGalleryNote: storeNote,
  };
}

/** 本地持久化的更新检查时间戳、免打扰版本记录及待展示更新缓存。 */
export interface NativeUpdatePreferences {
  checkAt: number;
  dismissedAt: number;
  dismissedVersion: string;
  pendingUpdate?: NativeUpdateCheck;
}

function restorePendingUpdate(raw: string, bundle: NativeBundleVersion): NativeUpdateCheck | undefined {
  const parsed = JSON.parse(raw) as Object;
  if (!isRecord(parsed)) return undefined;
  const cached = parsed as NativeUpdateCheck;
  if (cached.hasUpdate !== true || typeof cached.latestVersion !== 'string') return undefined;
  const latestVersion = normalizeVersion(cached.latestVersion);
  const latestVersionCode = typeof cached.latestVersionCode === 'number' && Number.isFinite(cached.latestVersionCode)
    ? cached.latestVersionCode : 0;
  if (!latestVersion || !isNewerBuild(latestVersion, latestVersionCode, bundle)) return undefined;

  const downloadPrefix = PORTAL_RELEASES_URL + '/';
  const downloadUrl = typeof cached.downloadUrl === 'string' && cached.downloadUrl.startsWith(downloadPrefix) &&
    /^[^/?#\\]+\/download$/.test(cached.downloadUrl.slice(downloadPrefix.length)) ? cached.downloadUrl : null;
  const appGalleryUrl = typeof cached.appGalleryUrl === 'string' ?
    appGalleryLink({ status: 'appgallery', url: cached.appGalleryUrl }) : null;
  return {
    currentVersion: normalizeVersion(bundle.versionName),
    currentVersionCode: bundle.versionCode,
    latestVersion: latestVersion,
    latestVersionCode: latestVersionCode,
    hasUpdate: true,
    notes: typeof cached.notes === 'string' ? cached.notes : '',
    releaseUrl: PORTAL_BASE_URL,
    downloadUrl: downloadUrl,
    appGalleryUrl: appGalleryUrl,
    appGalleryNote: appGalleryUrl && typeof cached.appGalleryNote === 'string' ? cached.appGalleryNote : '',
  };
}

/** 更新轮询时间表与免打扰状态持久化管理器。 */
export class NativeUpdateSchedule {
  /** 加载本地更新调度状态，并在升级安装后自动剔除不再高于当前版本的陈旧 `pendingUpdate` 缓存。 */
  async load(context: common.UIAbilityContext): Promise<NativeUpdatePreferences> {
    const store = await preferences.getPreferences(context, STORE_NAME);
    const state: NativeUpdatePreferences = {
      checkAt: store.getSync('checkAt', 0) as number,
      dismissedAt: store.getSync('dismissedAt', 0) as number,
      dismissedVersion: store.getSync('dismissedVersion', '') as string,
    };
    const cached = store.getSync(PENDING_UPDATE_KEY, '');
    if (typeof cached === 'string' && cached) {
      try {
        state.pendingUpdate = restorePendingUpdate(cached, await getBundleVersion());
      } catch {
        // An invalid cache or unavailable local version should not block an update check.
      }
    }
    return state;
  }

  /** 记录一次成功完成的更新检查结果与单调递增检查时间。 */
  async checked(context: common.UIAbilityContext, checkAt: number, update: NativeUpdateCheck): Promise<void> {
    const store = await preferences.getPreferences(context, STORE_NAME);
    const previousCheck = store.getSync('checkAt', 0);
    if (typeof previousCheck === 'number' && previousCheck > checkAt) return;
    if (update.hasUpdate) {
      store.putSync(PENDING_UPDATE_KEY, JSON.stringify(update));
    } else {
      store.deleteSync(PENDING_UPDATE_KEY);
    }
    store.putSync('checkAt', checkAt);
    await store.flush();
  }

  /** 记录用户对指定版本号触发“暂不更新”的免打扰时间戳。 */
  async dismissed(context: common.UIAbilityContext, version: string, at: number): Promise<void> {
    const store = await preferences.getPreferences(context, STORE_NAME);
    const previous = store.getSync('dismissedAt', 0);
    if (typeof previous === 'number' && previous > at) return;
    store.putSync('dismissedVersion', version);
    store.putSync('dismissedAt', at);
    await store.flush();
  }
}

/** 判断给定新版本在当前时刻是否仍处于用户手动关闭后的 6 小时免打扰窗口内。 */
export function isUpdateSnoozed(update: NativeUpdateCheck, state: NativeUpdatePreferences, now: number): boolean {
  return state.dismissedVersion === update.latestVersion && now - state.dismissedAt < UPDATE_SNOOZE_MS;
}
