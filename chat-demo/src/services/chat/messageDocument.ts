/**
 * @fileoverview 消息内非图片文档附件的安全本地另存服务。
 *
 * 模块职责：
 * - 剥离原始附件名中的路径前缀、Windows/POSIX 非法文件名字符与控制字符，防范路径穿越与纯点号隐藏文件名；
 * - 强制将 `Blob` MIME 重写为 `application/octet-stream` 后交由跨端保存入口导出，杜绝 HTML/SVG 等活动文档在 WebView 内被直接渲染执行（防存储型 XSS）。
 *
 * 调用链与依赖：
 * - 上游：聊天消息气泡附件卡片点击下载逻辑；
 * - 下游：`./backup.js`（`saveExportArchive`）。
 *
 * 核心约束：
 * - 无论原 `Blob.type` 为何，必须以 `application/octet-stream` 切片包装后再触发下载或原生保存。
 */
import { saveExportArchive } from './backup.js'

/** 文档原件只能另存。即使 WebView 忽略 download 也不按活动文档解析。 */
export const saveMessageDocument = (name: string, original: Blob) => {
  const leaf = name
    .split(/[\\/]/)
    .pop()
    ?.replace(/[:*?"<>|\p{Cc}]/gu, '_')
    .trim()
  const safeName = leaf && !/^\.+$/.test(leaf) ? leaf : 'attachment'
  return saveExportArchive(
    safeName,
    original.slice(0, original.size, 'application/octet-stream'),
    'save'
  )
}
