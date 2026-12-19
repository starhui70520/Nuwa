/**
 * 模块职责：实现 RankChord 会话令牌（`refreshToken`、`accessToken`、`rankaiApiKey`）在 HarmonyOS Asset Store（关键资产存储）与 `Preferences` 之间的 A/B 双槽位崩溃安全持久化与进程内世代隔离存储。
 * 调用链与依赖：
 * - 上游由 `NativeRankChordAccount.ets`、`NativeLegacyPreferences.ets` 及聊天鉴权监听层调用；
 * - 下游依赖 `@kit.AssetStoreKit`（`DEVICE_FIRST_UNLOCKED` 级别加密存储秘密令牌）、`@kit.ArkData` `preferences`（原子提交激活槽位指针与非敏感用户资料）及 `NativeCredentialPresence.ets`。
 * 核心约束：
 * 1. A/B 双槽位原子切换（`_a` / `_b`）：每次保存先将全部秘密写入非激活槽位，校验登录尝试号/会话世代未失效后再通过 `Preferences.flush()` 原子切换 `sessionV2` 槽位指针，最后擦除旧槽位；中途异常立即回滚指针并擦除候选槽位，杜绝半写状态污染。
 * 2. 单次 Refresh Token 内存兜底：当服务端已轮换单次使用的 `refreshToken`（`rotated === true`）但本地 Asset Store 落盘偶发失败时，在当前进程内存保留新令牌不抛错，避免无法重放旧令牌导致登录态意外丢失。
 * 3. 同步即时登出屏障：`clearNativeRankChordSession` 在入队擦除磁盘前，同步推进 `loginAttempt` 与 `sessionGeneration`、置 `signedOutInProcess = true` 并通知所有订阅者，使一切在途登录或刷新响应立即作废。
 */
import { hasNativeAssetRecord } from './NativeCredentialPresence';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';

/** RankChord 账户元数据与设备 ID 使用的 `Preferences` 存储文件名。 */
export const RC_PREFS: string = 'nuwa_native_rankchord';
const RC_REFRESH_ALIAS: string = 'nuwa_rc_refresh_token';
const RC_ACCESS_ALIAS: string = 'nuwa_rc_access_token';
const RC_RANKAI_KEY_ALIAS: string = 'nuwa_rc_rankai_key';
const ASSET_NOT_FOUND: number = 24000002;
const MAX_SECRET_BYTES: number = 1024;
const encoder = new util.TextEncoder();
const decoder = util.TextDecoder.create('utf-8');

/** RankChord 通行证用户公开资料结构。 */
export interface NativeRankChordUser {
  id: string;
  username: string;
  nickname: string;
  avatarUrl: string;
  primaryEmail: string;
}

/** RankChord 完整内存会话快照（含进程本地单调世代号 `generation`、双令牌、用户信息与设备托管 `rankaiApiKey`）。 */
export interface NativeRankChordSession {
  // Process-local identity. Independent of token rotation and server session ID changes.
  generation: number;
  accessToken: string;
  refreshToken: string;
  accessExpiresAt: number;
  sessionId: string;
  user: NativeRankChordUser;
  rankaiApiKey: string;
  rankaiKeyId: string;
  dailyQuotaMode: string;
}

function cloneSession(source: NativeRankChordSession): NativeRankChordSession {
  const user: NativeRankChordUser = {
    id: source.user.id,
    username: source.user.username,
    nickname: source.user.nickname,
    avatarUrl: source.user.avatarUrl,
    primaryEmail: source.user.primaryEmail,
  };
  return {
    generation: source.generation,
    accessToken: source.accessToken,
    refreshToken: source.refreshToken,
    accessExpiresAt: source.accessExpiresAt,
    sessionId: source.sessionId,
    user: user,
    rankaiApiKey: source.rankaiApiKey,
    rankaiKeyId: source.rankaiKeyId,
    dailyQuotaMode: source.dailyQuotaMode,
  };
}

async function readAssetSecret(alias: string): Promise<string> {
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, encoder.encodeInto(alias));
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
  try {
    const records = await asset.query(query);
    const secret = records[0]?.get(asset.Tag.SECRET);
    if (secret instanceof Uint8Array && secret.length > 0) {
      return decoder.decodeToString(secret);
    }
    return '';
  } catch (error) {
    if ((error as BusinessError).code === ASSET_NOT_FOUND) {
      return '';
    }
    throw error as Error;
  }
}

async function writeAssetSecret(alias: string, value: string): Promise<void> {
  const aliasBytes = encoder.encodeInto(alias);
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, aliasBytes);
  if (!value) {
    try {
      await asset.remove(query);
    } catch (error) {
      if ((error as BusinessError).code !== ASSET_NOT_FOUND) throw error as Error;
    }
    return;
  }
  const secretBytes = encoder.encodeInto(value);
  if (secretBytes.length > MAX_SECRET_BYTES) {
    throw new Error('账号凭据超出安全存储限制');
  }
  const attrs: asset.AssetMap = new Map();
  attrs.set(asset.Tag.SECRET, secretBytes);
  try {
    await asset.update(query, attrs);
  } catch (error) {
    if ((error as BusinessError).code !== ASSET_NOT_FOUND) throw error as Error;
    attrs.set(asset.Tag.ALIAS, aliasBytes);
    attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    await asset.add(attrs);
  }
}

let rankChordStorageQueue: Promise<void> = Promise.resolve();

function queueRankChordStorage<T>(operation: () => Promise<T>): Promise<T> {
  const result = rankChordStorageQueue.then<T>(operation);
  rankChordStorageQueue = result.then<void, void>(() => {}, () => {});
  return result;
}

// A single preferences value publishes a complete set of Asset Store aliases.
// Empty means the old format. A signed-out marker must never fall back to that format.
const SESSION_RECORD: string = 'sessionV2';
const SIGNED_OUT: string = 'signed-out';
const SLOT_A: string = '_a';
const SLOT_B: string = '_b';

interface SessionRecord {
  slot: string;
  accessExpiresAt: number;
  sessionId: string;
  user: NativeRankChordUser;
  rankaiKeyId: string;
  dailyQuotaMode: string;
}

let sessionGeneration: number = 0;
let loginAttempt: number = 0;
let liveSession: NativeRankChordSession | null = null;
let signedOutInProcess: boolean = false;

/**
 * 检测本机是否曾经登录或残留过任何 RankChord 会话记录/Asset 凭据（用于阻止旧版匿名升级或凭据覆盖）。
 */
// An explicit sign-out, a partial publication, or an old account all preclude anonymous upgrade prompts.
export function hasNativeRankChordHistory(context: common.UIAbilityContext): Promise<boolean> {
  return queueRankChordStorage<boolean>(async (): Promise<boolean> => {
    if (signedOutInProcess || liveSession) return true;
    const store = await preferences.getPreferences(context, RC_PREFS);
    if (await store.has(SESSION_RECORD) || await store.has('user')) return true;
    for (const slot of ['', SLOT_A, SLOT_B]) {
      for (const base of [RC_REFRESH_ALIAS, RC_ACCESS_ALIAS, RC_RANKAI_KEY_ALIAS]) {
        if (await hasNativeAssetRecord(base + slot)) return true;
      }
    }
    return false;
  });
}

const invalidationListeners = new Set<(generation: number) => void>();

/** 订阅 RankChord 显式退出登录事件（回调参数为被作废的旧会话 `generation`），返回取消订阅函数。 */
export function onNativeRankChordSignOut(listener: (generation: number) => void): () => void {
  invalidationListeners.add(listener);
  return (): void => { invalidationListeners.delete(listener); };
}

/** 开启一次新的登录尝试并返回单调递增的尝试令牌号（后发登录或登出会自动使先前尝试失效）。 */
export function beginRankChordLogin(): number {
  return ++loginAttempt;
}

function validRankChordAccess(access: string, refresh: string, expires: number): boolean {
  return !!refresh.trim() || (!!access.trim() && Number.isFinite(expires) && expires > Date.now());
}

/** 校验传入会话是否仍与当前进程存活会话同世代、同用户且凭据有效；通过时返回最新会话的深拷贝。 */
export function currentRankChordSession(source: NativeRankChordSession | null): NativeRankChordSession | null {
  if (!source || !liveSession || source.generation !== liveSession.generation ||
    source.user.id !== liveSession.user.id ||
    !validRankChordAccess(liveSession.accessToken, liveSession.refreshToken, liveSession.accessExpiresAt)) return null;
  return cloneSession(liveSession);
}

function parseSessionRecord(raw: string): SessionRecord {
  const record = JSON.parse(raw) as SessionRecord;
  if ((record.slot !== SLOT_A && record.slot !== SLOT_B) || !record.user?.id?.trim()) {
    throw new Error('账号状态不完整，请重新登录');
  }
  return record;
}

async function readSessionRecord(store: preferences.Preferences, raw: string): Promise<SessionRecord | null> {
  if (raw === SIGNED_OUT) return null;
  if (raw) return parseSessionRecord(raw);
  const rawUser = await store.get('user', '') as string;
  if (!rawUser) return null;
  const user = JSON.parse(rawUser) as NativeRankChordUser;
  if (typeof user?.id !== 'string' || !user.id.trim()) return null;
  return {
    slot: '',
    accessExpiresAt: await store.get('accessExpiresAt', 0) as number,
    sessionId: await store.get('sessionId', '') as string,
    user: {
      id: user.id,
      username: user.username || '',
      nickname: user.nickname || '',
      avatarUrl: user.avatarUrl || '',
      primaryEmail: user.primaryEmail || '',
    },
    rankaiKeyId: await store.get('rankaiKeyId', '') as string,
    dailyQuotaMode: await store.get('dailyQuotaMode', '') as string,
  };
}

async function eraseSlot(slot: string): Promise<void> {
  await Promise.allSettled([
    writeAssetSecret(RC_REFRESH_ALIAS + slot, ''),
    writeAssetSecret(RC_ACCESS_ALIAS + slot, ''),
    writeAssetSecret(RC_RANKAI_KEY_ALIAS + slot, ''),
  ]);
}

/** 从 `Preferences` 与 Asset Store 串行加载并校验持久化的 RankChord 会话（兼容 v1 无槽位旧格式自动读取）。 */
export function loadNativeRankChordSession(context: common.UIAbilityContext): Promise<NativeRankChordSession | null> {
  const generation = sessionGeneration;
  return queueRankChordStorage<NativeRankChordSession | null>(async (): Promise<NativeRankChordSession | null> => {
    if (signedOutInProcess) return null;
    if (liveSession || generation !== sessionGeneration) return currentRankChordSession(liveSession);
    try {
      const store = await preferences.getPreferences(context, RC_PREFS);
      const raw = await store.get(SESSION_RECORD, '') as string;
      const record = await readSessionRecord(store, raw);
      if (!record) {
        if (raw === SIGNED_OUT) await Promise.all([eraseSlot(''), eraseSlot(SLOT_A), eraseSlot(SLOT_B)]);
        return null;
      }
      const refreshToken = await readAssetSecret(RC_REFRESH_ALIAS + record.slot);
      const accessToken = await readAssetSecret(RC_ACCESS_ALIAS + record.slot);
      if (!validRankChordAccess(accessToken, refreshToken, record.accessExpiresAt)) return null;
      const rankaiApiKey = await readAssetSecret(RC_RANKAI_KEY_ALIAS + record.slot);
      if (generation !== sessionGeneration) return null;
      liveSession = {
        generation: ++sessionGeneration,
        accessToken: accessToken,
        refreshToken: refreshToken,
        accessExpiresAt: record.accessExpiresAt,
        sessionId: record.sessionId,
        user: record.user,
        rankaiApiKey: rankaiApiKey,
        rankaiKeyId: record.rankaiKeyId,
        dailyQuotaMode: record.dailyQuotaMode?.trim() || '',
      };
      return cloneSession(liveSession);
    } catch {
      // Unreadable secure storage must not be interpreted as a request to overwrite it.
      return null;
    }
  });
}

async function publishSession(
  context: common.UIAbilityContext,
  session: NativeRankChordSession,
  valid: () => boolean,
  committed?: () => void
): Promise<void> {
  const store = await preferences.getPreferences(context, RC_PREFS);
  if (!session.user?.id?.trim()) throw new Error('账号信息不完整');
  const previous = await store.get(SESSION_RECORD, '') as string;
  const oldSlot = previous && previous !== SIGNED_OUT ? parseSessionRecord(previous).slot : '';
  const slot = oldSlot === SLOT_A ? SLOT_B : SLOT_A;
  // Complete every write before publishing. Never reuse a partially written candidate on restart.
  try {
    await writeAssetSecret(RC_REFRESH_ALIAS + slot, session.refreshToken);
    // Some short-lived access tokens exceed the Asset Store item limit. Only a refreshable
    // session may omit one, and the inactive slot must not retain an older user's token.
    const omitAccess = !!session.refreshToken && encoder.encodeInto(session.accessToken).length > MAX_SECRET_BYTES;
    await writeAssetSecret(RC_ACCESS_ALIAS + slot, omitAccess ? '' : session.accessToken);
    await writeAssetSecret(RC_RANKAI_KEY_ALIAS + slot, session.rankaiApiKey);
  } catch (error) {
    await eraseSlot(slot);
    throw error as Error;
  }
  if (!valid()) {
    await eraseSlot(slot);
    throw new Error('登录状态已变化');
  }
  const record: SessionRecord = {
    slot: slot,
    accessExpiresAt: session.accessExpiresAt,
    sessionId: session.sessionId,
    user: session.user,
    rankaiKeyId: session.rankaiKeyId,
    dailyQuotaMode: session.dailyQuotaMode || '',
  };
  try {
    await store.put(SESSION_RECORD, JSON.stringify(record));
    if (!valid()) throw new Error('登录状态已变化');
    await store.flush();
    if (!valid()) throw new Error('登录状态已变化');
  } catch (error) {
    // A cancelled attempt may finish flushing after a newer attempt started.
    // Preserve the old credentials until both the flush and ownership check succeed.
    try {
      await store.put(SESSION_RECORD, signedOutInProcess ? SIGNED_OUT : previous);
      await store.flush();
    } catch {
      // Also erase this candidate so an ambiguous flush cannot activate it on restart.
    }
    await eraseSlot(slot);
    throw error as Error;
  }
  committed?.();
  await eraseSlot(oldSlot);
}

/** 提交一次完成的登录认证结果：确认 `attempt` 未被取代后双槽位原子落盘并激活为当前 `liveSession`。 */
export function commitRankChordLogin(
  context: common.UIAbilityContext, session: NativeRankChordSession, attempt: number
): Promise<NativeRankChordSession> {
  return queueRankChordStorage<NativeRankChordSession>(async (): Promise<NativeRankChordSession> => {
    const valid = (): boolean => attempt === loginAttempt;
    if (!valid()) throw new Error('登录请求已失效');
    const next = cloneSession(session);
    await publishSession(context, next, valid, (): void => {
      next.generation = ++sessionGeneration;
      liveSession = next;
      signedOutInProcess = false;
    });
    if (!currentRankChordSession(next)) throw new Error('登录请求已失效');
    return cloneSession(next);
  });
}

/** 在串行存储队列内基于最新已提交凭据原子应用局部会话变更（如令牌轮换、资料更新或托管密钥回填）。 */
// Rebase narrow changes on the latest committed credentials inside the same serialized operation.
export function updateRankChordSession(
  context: common.UIAbilityContext, source: NativeRankChordSession,
  change: (latest: NativeRankChordSession) => void, rotated: boolean = false
): Promise<NativeRankChordSession | null> {
  return queueRankChordStorage<NativeRankChordSession | null>(async (): Promise<NativeRankChordSession | null> => {
    const next = currentRankChordSession(source);
    if (!next) return null;
    change(next);
    const valid = (): boolean => currentRankChordSession(source) !== null;
    try {
      await publishSession(context, next, valid);
    } catch (error) {
      // Once the server accepts a single-use refresh token the predecessor cannot be replayed.
      // Keep its successor in memory for this login, allowing a later profile update to retry persistence.
      if (!rotated) throw error as Error;
    }
    if (!valid()) return null;
    liveSession = next;
    return cloneSession(next);
  });
}

/** 更新当前会话记录的 RankAI 配额计费模式标识（如 `daily_grant` / `unlimited`）。 */
export async function setRankChordQuotaMode(
  context: common.UIAbilityContext, source: NativeRankChordSession, mode: string
): Promise<NativeRankChordSession | null> {
  const active = currentRankChordSession(source);
  if (!active || !mode || active.dailyQuotaMode === mode) return active;
  return updateRankChordSession(context, source, (latest: NativeRankChordSession): void => {
    latest.dailyQuotaMode = mode;
  });
}

/** 同步作废内存中的活跃登录态与在途登录请求，并排队写入 `signed-out` 标记及彻底擦除所有 Asset Store 秘密槽位。 */
export function clearNativeRankChordSession(context: common.UIAbilityContext): Promise<void> {
  // Synchronous invalidation precedes all network and storage work, including an in-flight login.
  const previous = liveSession;
  ++loginAttempt;
  ++sessionGeneration;
  liveSession = null;
  signedOutInProcess = true;
  if (previous) {
    invalidationListeners.forEach((listener: (generation: number) => void): void => {
      try { listener(previous.generation); } catch { /* UI cleanup must not block credential revocation. */ }
    });
  }
  return queueRankChordStorage<void>(async (): Promise<void> => {
    try {
      const store = await preferences.getPreferences(context, RC_PREFS);
      await store.put(SESSION_RECORD, SIGNED_OUT);
      await store.put('user', '');
      await store.flush();
    } finally {
      await Promise.all([eraseSlot(''), eraseSlot(SLOT_A), eraseSlot(SLOT_B)]);
    }
  });
}
