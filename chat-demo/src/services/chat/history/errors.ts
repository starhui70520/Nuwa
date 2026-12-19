/**
 * 模块职责：历史会话 ZIP 归档导入与导出流程的结构化业务异常定义，绑定国际化错误提示键（`TranslationKey`）。
 * 调用链与依赖：被 `history/importArchive.ts`、`history/fromArchive.ts`、`history/zipReader.ts` 等校验逻辑调用，并由 `chat/backup.ts` 重导出供 UI 层捕获展示对应多语言文案。
 * 核心约束：
 * - 所有格式损坏、版本不兼容、分支断裂或附件缺失错误统一通过 `fail(key)` 抛出 `BackupError`，便于与底层 I/O 或 `AbortError` 精确区分。
 */
import { translate, type TranslationKey } from '../../../i18n/index.js'

/** 导入导出失败的原因，key 对应界面提示文案。 */
export class BackupError extends Error {
  constructor(readonly key: TranslationKey) {
    super(translate(key))
    this.name = 'BackupError'
  }
}

/** 构造并立即抛出携带指定多语言文案键 `key` 的 `BackupError`。 */
export const fail = (key: TranslationKey): never => {
  throw new BackupError(key)
}
