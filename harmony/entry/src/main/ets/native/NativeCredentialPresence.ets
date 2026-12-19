/**
 * 模块职责：在不解密或读取敏感密钥明文的前提下，探测 HarmonyOS Asset Store（关键资产存储服务）中是否存在指定别名（`alias`）的凭据记录。
 * 调用链与依赖：上游由旧版 Web 迁移与凭据冲突检测模块（如 `NativeMigrationStrategy.ets`、`NativeLegacyWebMigration.ets`）调用；下游依赖 `@kit.AssetStoreKit`。
 * 核心约束：仅请求 `asset.ReturnType.ATTRIBUTES` 元属性，避免触发不必要的密钥访问权限开销；错误码 `24000002`（NOT_FOUND）映射为 `false`，其余系统级异常显式抛出以阻止迁移误覆盖已有本地凭据。
 */
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 查询系统 Asset Store 中是否已存在给定 `alias` 的凭据条目（即使该凭据处于非激活槽位或无法解密亦视为存在）。
 */
// Migration cares about presence even if a credential is unreadable, unbound, or in the inactive slot.
export async function hasNativeAssetRecord(alias: string): Promise<boolean> {
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(alias));
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ATTRIBUTES);
  try {
    return (await asset.query(query)).length > 0;
  } catch (error) {
    if ((error as BusinessError).code === 24000002) return false;
    throw new Error('无法确认本地凭据状态');
  }
}
