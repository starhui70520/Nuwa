/**
 * 模块职责：浏览器窗口级拖拽事件（`DataTransfer`）是否为 `.zip` 历史备份归档的识别工具，用于区分「全局导入备份包遮罩」与「输入框上传普通附件」。
 * 调用链与依赖：被 `App.tsx`（窗口级 ZIP 导入拖拽遮罩）与会话输入区附件拖拽组件调用；无外部依赖。
 * 核心约束：
 * - 兼容不同浏览器拖拽阶段差异：`drop`（或部分桌面环境）可直接读取 `data.files` 文件名后缀 `.zip`；而 `dragenter`/`dragover` 阶段浏览器出于安全策略隐藏文件名时，回退检测 `data.items` 的 `application/zip` 或 `application/x-zip-compressed` MIME 类型。
 */
/** 浏览器在 dragenter 时通常只提供 MIME，drop 时以实际文件名为准。 */
export const isArchiveDrag = (data: DataTransfer | null): boolean => {
  if (!data) {
    return false
  }
  if (data.files?.length) {
    return Array.from(data.files).some((file) => /\.zip$/i.test(file.name))
  }
  return Array.from(data.items ?? []).some(
    (item) =>
      item.kind === 'file' && /^(application\/zip|application\/x-zip-compressed)$/i.test(item.type)
  )
}
