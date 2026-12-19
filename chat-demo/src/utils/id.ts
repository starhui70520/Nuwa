/**
 * @fileoverview 客户端全局唯一标识符（UUID v4 / 非安全上下文回退 ID）生成器。
 *
 * 模块职责：
 * - 为新建会话、消息树节点、附件修订版本与请求上下文生成本地唯一字符串主键。
 *
 * 调用链与依赖：
 * - 上游：`services/chat/*`、`services/attachments.ts` 等需要生成本地实体 ID 的模块；
 * - 下游：Web Crypto `crypto.randomUUID`（不可用时降级为毫秒时间戳 + 随机数 Base36 拼接）。
 *
 * 核心约束：
 * - 生成结果不含 `/`、`\`、`\0` 等路径分隔或控制字符，可直接用作 IndexedDB 主键与导出归档文件名片段。
 */

/** 生成全局唯一实体 ID（优先使用密码学安全的 `crypto.randomUUID()`）。 */
export const createId = () =>
  typeof crypto.randomUUID === 'function'
    ? crypto.randomUUID()
    : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`
