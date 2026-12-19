/**
 * @fileoverview 跨环境（安全上下文 Clipboard API 与局域网 HTTP 降级）剪贴板文本复制工具。
 *
 * 模块职责：
 * - 优先调用异步 `navigator.clipboard.writeText` 写入剪贴板；
 * - 在非 HTTPS 局域网调试访问或 WebView 权限受限时，自动回退至离屏只读 `<textarea>` + `document.execCommand('copy')` 同步复制方案。
 *
 * 调用链与依赖：
 * - 上游：消息全文复制、代码块一键复制、分享链接与诊断编号复制按钮；
 * - 下游：浏览器 DOM / Clipboard API。
 *
 * 核心约束：
 * - 降级 `<textarea>` 必须固定 `font-size: 16px`、`position: fixed` 与 `preventScroll: true`，防止移动端 iOS Safari 聚焦时触发视口自动放大或页面跳动，并在 `finally` 中立即移除节点。
 */

/** 将指定文本写入系统剪贴板，返回是否复制成功。 */
export const copyText = async (text: string): Promise<boolean> => {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text)
      return true
    }
  } catch {
    // 剪贴板权限受限时尝试兼容方式。
  }

  // 兼容手机通过局域网 HTTP 访问的情况。
  const textarea = document.createElement('textarea')
  textarea.value = text
  textarea.readOnly = true
  textarea.style.cssText = 'position:fixed;top:0;left:0;opacity:0;font-size:16px'

  try {
    document.body.appendChild(textarea)
    textarea.focus({ preventScroll: true })
    textarea.select()
    textarea.setSelectionRange(0, textarea.value.length)
    return document.execCommand('copy')
  } catch {
    return false
  } finally {
    textarea.remove()
  }
}
