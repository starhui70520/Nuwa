/**
 * @fileoverview 历史归档（ZIP）内部标准路径常量、会话 ID 合法性校验与附件安全路径编码。
 *
 * 模块职责：
 * - 定义导出 ZIP 中的固定条目路径（`manifest.json`、`user.json`、`chat_session_index.json`、`chat_sessions/{id}.json`）；
 * - 校验会话 ID 是否可安全作为 ZIP 相对路径片段与 IndexedDB 主键（禁止路径穿越、分隔符、空字符与孤立代理项）；
 * - 将附件 ID 与原始文件名规范化为 NFC 且截断长度的安全 ZIP 条目路径。
 *
 * 调用链与依赖：
 * - 上游：`importArchive.ts`、`exportArchive.ts`、`schema.ts`、`toArchive.ts`、`toLocal.ts`、`zipWriter.ts`；
 * - 下游：无外部运行时依赖（纯字符串与正则计算）。
 *
 * 核心约束：
 * - 所有写入与比对的 ZIP 路径统一归一化为 Unicode NFC，确保 macOS（NFD 文件系统）与其他平台往返导入导出完全一致；
 * - `safeName` 按 Unicode 码点截取前 180 个字符，防止超长文件名突破 ZIP 单条目路径字节上限（65535 bytes）。
 */

/** ZIP 条目名。条目顺序固定：manifest → user（可能缺失）→ 全部会话 JSON → index → 全部图片。 */

/** 归档格式版本与元数据清单条目名。 */
export const MANIFEST_PATH = 'manifest.json'
/** 归档用户资料（已脱敏，导入时跳过）条目名。 */
export const USER_PATH = 'user.json'
/** 归档全量会话摘要索引条目名。 */
export const INDEX_PATH = 'chat_session_index.json'

/** 会话 ID 同时用作 ZIP 路径和数据库键。保留非 UUID 字符串，禁止歧义片段。 */
export const isSessionId = (id: string) =>
  id.length > 0 &&
  id !== '.' &&
  id !== '..' &&
  !id.includes('/') &&
  !id.includes('\\') &&
  !id.includes('\0') &&
  !/[\ud800-\udfff]/u.test(id)

/** 生成会话详情 JSON 在 ZIP 归档内的标准 NFC 路径（`chat_sessions/{sessionId}.json`）。 */
export const sessionPath = (sessionId: string) => `chat_sessions/${sessionId.normalize('NFC')}.json`

/** 会话自己的图片目录，带结尾斜杠 */
export const sessionFilesDir = (sessionId: string) =>
  `chat_sessions/${sessionId.normalize('NFC')}_files/`

/** 会话 JSON 条目对应的会话 ID；其他条目返回 null */
export const parseSessionPath = (path: string): string | null =>
  /^chat_sessions\/([^/]+)\.json$/.exec(path)?.[1] ?? null

/** 安全路径片段：路径分隔符映射为 _，空值、. 与 .. 映射为 unnamed */
const safeName = (name: string) => {
  const result = Array.from(name.normalize('NFC').replace(/[/\\\p{Cc}\ud800-\udfff]/gu, '_'))
    .slice(0, 180)
    .join('')
  return result === '' || result === '.' || result === '..' ? 'unnamed' : result
}

/** chat_sessions/{session_id}_files/{file_id}_{file_name}；与 ZIP 读写端一致使用 NFC。 */
export const imagePath = (sessionId: string, fileId: string, fileName: string) =>
  `${sessionFilesDir(sessionId)}${safeName(fileId)}_${safeName(fileName)}`.normalize('NFC')
