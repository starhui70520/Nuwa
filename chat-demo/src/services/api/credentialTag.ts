/**
 * 模块职责：基于 32 位 FNV-1a 算法的轻量级非加密短哈希工具，用于生成本机缓存分区与附件/压缩授权隔离指纹。
 * 调用链与依赖：被 `api/balance.ts`、`api/openaiFiles.ts`、`chat/compactionConsent.ts` 调用，对 API Key、Token、BaseURL 等敏感字符串生成 8 位十六进制摘要。
 * 核心约束：
 * - 输出固定为 8 位小写十六进制字符串（无符号 32 位整数补零），严禁截断或拼接原始密钥明文前缀；
 * - 仅用于本地缓存隔离与状态同一性比对，不可用于密码学安全校验。
 */
/** 仅用于本机缓存分区，不包含密钥前缀。 */
export const shortHash = (input: string): string => {
  let h = 0x811c9dc5
  for (let i = 0; i < input.length; i++) {
    h = Math.imul(h ^ input.charCodeAt(i), 0x01000193)
  }
  return (h >>> 0).toString(16).padStart(8, '0')
}
