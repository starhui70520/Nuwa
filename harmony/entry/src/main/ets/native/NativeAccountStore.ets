/**
 * 模块职责：HarmonyOS 原生 DeepSeek 账号凭据安全存储模块，基于 `@kit.AssetStoreKit` 系统级关键资产存储服务持久化登录令牌与账号标签。
 * 调用链与依赖：
 * - 上游：由 `NativeDeepSeekAccount`、`NativeChat.ets` 与备份/渠道鉴权流程调用；
 * - 下游：依赖 `@kit.AssetStoreKit`（硬件/TEE 保护资产库）及 `./NativeCredentialPresence`（存在性探测）。
 * 核心约束：
 * 1. HarmonyOS `asset.Tag.SECRET` 单条密文字节上限为 `1024` 字节（`MAX_SECRET_BYTES`）：令牌本身超限时直接拒绝，若完整账号 JSON 超过 1024 字节则自动降级为仅存储裸 `token` 并通过 `DATA_LABEL_NORMAL_1 = 'token'` 标记；
 * 2. 访问级别固定为 `DEVICE_FIRST_UNLOCKED`（设备首次解锁后可后台访问），支持流式会话切后台继续鉴权；
 * 3. 错误码 `24000002`（`ASSET_NOT_FOUND`）在读取与删除中均视为空态幂等处理，不向上抛出异常。
 */
import { hasNativeAssetRecord } from './NativeCredentialPresence';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { NativeDeepSeekAccount } from './NativeDeepSeekAccount';

const ACCOUNT_ALIAS = 'nuwa_native_deepseek_account';
const ASSET_NOT_FOUND = 24000002;
const FORMAT_TAG: asset.Tag = asset.Tag.DATA_LABEL_NORMAL_1;
const MAX_SECRET_BYTES = 1024;
const encoder = new util.TextEncoder();
const decoder = util.TextDecoder.create('utf-8');

/** 构造按固定别名 `nuwa_native_deepseek_account` 检索系统 AssetStore 的基础查询映射。 */
function queryAccount(): asset.AssetMap {
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, encoder.encodeInto(ACCOUNT_ALIAS));
  return query;
}

/** 轻量探测系统安全资产库中是否已保存 DeepSeek 账号凭据（不解密密文载荷）。 */
export function hasStoredNativeAccount(): Promise<boolean> {
  return hasNativeAssetRecord(ACCOUNT_ALIAS);
}

/**
 * 从系统 AssetStore 读取并反序列化 DeepSeek 账号信息；
 * 兼容完整 JSON 记录（`record`）与超长元数据降级后的纯令牌格式（`token`），未找到时返回 `null`。
 */
export async function loadNativeAccount(): Promise<NativeDeepSeekAccount | null> {
  const query = queryAccount();
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
  try {
    const records = await asset.query(query);
    const secret = records[0]?.get(asset.Tag.SECRET);
    const format = records[0]?.get(FORMAT_TAG) ?? records[0]?.get(asset.Tag.DATA_LABEL_CRITICAL_1);
    if (secret instanceof Uint8Array && secret.length > 0) {
      const value = decoder.decodeToString(secret);
      if (format instanceof Uint8Array && decoder.decodeToString(format) === 'token') {
        return { token: value, label: 'DeepSeek API 账号' };
      }
      const account = JSON.parse(value) as NativeDeepSeekAccount;
      if (typeof account?.token === 'string' && account.token && typeof account.label === 'string') {
        return account;
      }
    }
    return null;
  } catch (error) {
    if ((error as BusinessError).code === ASSET_NOT_FOUND) {
      return null;
    }
    throw new Error('无法读取账号凭据');
  }
}

/**
 * 保存、更新或删除系统 AssetStore 中的 DeepSeek 账号凭据。
 * @param account 待写入的账号对象；传 `null` 时幂等删除已有凭据。
 * @param insertOnly 为 `true` 时跳过 `asset.update` 直接执行 `asset.add`（用于明确首次写入场景）。
 */
export async function saveNativeAccount(account: NativeDeepSeekAccount | null, insertOnly: boolean = false): Promise<void> {
  const query = queryAccount();
  if (!account) {
    try {
      await asset.remove(query);
    } catch (error) {
      if ((error as BusinessError).code !== ASSET_NOT_FOUND) {
        throw new Error('无法删除账号凭据');
      }
    }
    return;
  }
  const token = encoder.encodeInto(account.token);
  if (!token.length || token.length > MAX_SECRET_BYTES) {
    throw new Error('账号令牌长度超出系统安全存储限制');
  }
  const record = encoder.encodeInto(JSON.stringify(account));
  const tokenOnly = record.length > MAX_SECRET_BYTES;
  const attributes: asset.AssetMap = new Map();
  attributes.set(asset.Tag.SECRET, tokenOnly ? token : record);
  attributes.set(FORMAT_TAG, encoder.encodeInto(tokenOnly ? 'token' : 'record'));
  if (!insertOnly) {
    try {
      await asset.update(query, attributes);
      return;
    } catch (error) {
      if ((error as BusinessError).code !== ASSET_NOT_FOUND) throw new Error('无法更新账号凭据');
    }
  }
  attributes.set(asset.Tag.ALIAS, encoder.encodeInto(ACCOUNT_ALIAS));
  attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
  await asset.add(attributes);
}
