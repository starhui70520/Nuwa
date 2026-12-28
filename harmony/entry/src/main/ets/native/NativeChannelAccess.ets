/**
 * 模块职责：应用冷启动与状态重载时的多模型渠道鉴权态统一恢复决策器（协调 DeepSeek 账号、RankAI 免费会话与自定义 API Key 三大渠道）。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets` 初始化与鉴权状态刷新流程调用；
 * - 下游：依赖 `./NativeSettings`、`./NativeAccountStore`、`./NativeRankChordSessionStore` 与 `./NativeModelRoute`。
 * 核心约束：
 * 1. 显式登出清理：若设置标记 `signedOut` 或 `deepSeekSignedOut`，必须先幂等清除残留的系统 AssetStore DeepSeek 账号凭据（全局 `signedOut` 时同步清除 RankChord 会话）；
 * 2. 唯一渠道自愈不变量：仅当 `authMode === 'unselected'`、AssetStore 正常可读（非异常失败）、未显式退出 DeepSeek、无 API 绑定失配且恰好只有唯一一个有效渠道（且不存在已登出的 RankChord 历史记录）时，才自动将该唯一渠道恢复写回 `authMode`；绝不把凭据库读取异常误判为“用户选了其他渠道”；
 * 3. 旧版匿名免费渠道升级提示：仅在 `authMode === 'rankai-free'`、当前无登录会话且从未有过 RankChord 历史记录时单次消费 `takeFreeUpgradeNotice`。
 */
import { common } from '@kit.AbilityKit';
import type { NativeDeepSeekAccount } from './NativeDeepSeekAccount';
import { NativeAuthMode, NativeSettings, NativeSettingsController } from './NativeSettings';
import { loadNativeAccount, saveNativeAccount } from './NativeAccountStore';
import { clearNativeRankChordSession, hasNativeRankChordHistory, loadNativeRankChordSession,
  NativeRankChordSession } from './NativeRankChordSessionStore';
import { util } from '@kit.ArkTS';
import { nativePreferredQuota } from './NativeChatQuotas';
import { savedNativeApiAvailable } from './NativeModelRoute';

/** 渠道鉴权恢复完成后的聚合快照（设置、DeepSeek 账号、RankAI 会话及是否弹出免费渠道升级引导）。 */
export interface NativeChannelAccess {
  settings: NativeSettings;
  account: NativeDeepSeekAccount | null;
  session: NativeRankChordSession | null;
  promptUpgrade: boolean;
}

/**
 * 加载持久化设置与各渠道安全凭据，执行登出幂等清理、未选中态单渠道安全自愈及旧版匿名用户升级提示判定。
 */
export async function restoreNativeChannelAccess(context: common.UIAbilityContext,
  controller: NativeSettingsController): Promise<NativeChannelAccess> {
  const settings = await controller.load(context);
  if (settings.signedOut || settings.deepSeekSignedOut) await saveNativeAccount(null).catch(() => {});
  if (settings.signedOut) {
    await clearNativeRankChordSession(context).catch(() => {});
    return { settings, account: null, session: null, promptUpgrade: false };
  }

  let accountReadable = true;
  const account = settings.deepSeekSignedOut ? null : await loadNativeAccount().catch((): null => {
    accountReadable = false;
    return null;
  });
  const session = await loadNativeRankChordSession(context);
  if (settings.authMode === 'unselected' && accountReadable && !settings.deepSeekSignedOut && !settings.apiBindingMismatch) {
    const available: NativeAuthMode[] = [];
    if (account?.token.trim()) available.push('deepseek-account');
    if (session) available.push('rankai-free');
    if (savedNativeApiAvailable(settings)) available.push('api-key');
    // A partial or logged-out account record cannot be treated as proof that a different provider was chosen.
    if (available.length === 1 && (session || !await hasNativeRankChordHistory(context).catch(() => true)) &&
      await controller.restoreMissingMode(context, available[0])) {
      settings.authMode = available[0];
    }
  }
  if (settings.autoUseOtherQuotas && accountReadable) {
    const preferred = nativePreferredQuota(settings, !!session, account?.token ?? '');
    if (settings.authMode !== preferred) {
      settings.authMode = preferred;
      settings.attachmentBinding = util.generateRandomUUID(true);
      settings.imageDescriptionScope = '';
      await controller.save(context, settings);
    }
  }
  // Users of the old anonymous option have no account record. A logout marker is a record too.
  let promptUpgrade = false;
  if (settings.authMode === 'rankai-free' && !session) {
    try {
      if (!await hasNativeRankChordHistory(context)) promptUpgrade = await controller.takeFreeUpgradeNotice(context);
    } catch {
      // Unreadable account metadata is never evidence of a legacy anonymous user.
    }
  }
  return { settings, account, session, promptUpgrade };
}
