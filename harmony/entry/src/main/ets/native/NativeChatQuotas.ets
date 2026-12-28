import type { NativeAuthMode, NativeSettings } from './NativeSettings';
import { NativeChatConfig, NativeModelError } from './NativeChatClient';
import { activeNativeModelRoute, savedNativeApiAvailable } from './NativeModelRoute';

/** Keep the manual choice unless the user has explicitly opted into the fixed priority order. */
export function nativeQuotaOrder(settings: NativeSettings, rankSignedIn: boolean, deepToken: string): NativeAuthMode[] {
  if (settings.signedOut) return [];
  const modes: NativeAuthMode[] = [];
  if (rankSignedIn) modes.push('rankai-free');
  if (!settings.deepSeekSignedOut && deepToken.trim()) modes.push('deepseek-account');
  if (savedNativeApiAvailable(settings)) modes.push('api-key');
  return settings.autoUseOtherQuotas === true ? modes :
    modes.filter((mode: NativeAuthMode): boolean => mode === settings.authMode);
}

export function nativePreferredQuota(settings: NativeSettings, rankSignedIn: boolean, deepToken: string): NativeAuthMode {
  if (!settings.autoUseOtherQuotas) return settings.authMode;
  return nativeQuotaOrder(settings, rankSignedIn, deepToken)[0] ?? 'unselected';
}

export interface NativeQuotaRoute {
  mode: NativeAuthMode;
  config: NativeChatConfig;
}

/** A private route snapshot, never persisted. Backups do not inherit location, image library or auxiliary consent. */
export function nativeChatQuotaRoutes(snapshot: NativeSettings, rankSignedIn: boolean, rankKey: string,
  deepToken: string, managedBase: string, managedModel: string): NativeQuotaRoute[] {
  const order = nativeQuotaOrder(snapshot, rankSignedIn, deepToken);
  return order.map((mode: NativeAuthMode): NativeQuotaRoute => {
    const config = activeNativeModelRoute(snapshot, deepToken, rankKey, managedBase, managedModel, mode);
    return { mode, config };
  });
}

/** HTTP rejection or proof that no connection was made. Timeouts and accepted streams are ambiguous. */
export function nativeQuotaUnavailable(error: Error): boolean {
  if (!(error instanceof NativeModelError) || error.replayUnsafe || error.receivedEvent || error.receivedContent ||
    error.invalidFile || error.inputLimit || error.modelFileUnsupported || error.rejectedImage ||
    error.fileBlockRejected || error.maxImagesLimit > 0) return false;
  if (/certificate|cert_verify|ssl(?:_|[ .-])|tls(?:_|[ .-])|x509|x\.509|证书|不受信任|握手失败/i.test(error.message)) return false;
  if (error.kind === 'network') return error.notSent === true;
  if (error.kind !== 'http') return false;
  const status = error.status;
  if (status < 400 || status > 599 || status === 413 || status === 415) return false;
  if (/storage quota|file quota|too (?:large|long)|too many (?:images|files)|context.length|invalid (?:image|file)|payload.size|content.policy|文件.{0,6}(?:过大|上限)|上下文.{0,6}超/i.test(error.message)) return false;
  if ([401, 402, 404, 408, 429].includes(status) || status >= 500) return true;
  return /insufficient[_ ](?:quota|balance|credits?)|(?:quota|credits?|balance).{0,20}(?:exhausted|too low|depleted|exceeded|insufficient)|model[_ ]not[_ ](?:available|found)|(?:余额|额度|配额).{0,10}(?:不足|已用完|已耗尽|用尽)|模型.{0,8}(?:不可用|未开通)/i.test(error.message);
}
