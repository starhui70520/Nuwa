/**
 * @fileoverview 基于零权限隔离沙箱 `iframe` 与一次性 `MessageChannel` 的安全 Mermaid 图表 SVG 渲染器。
 *
 * 模块职责：
 * - 按需加载 Mermaid 独立源码包，构造带随机 `nonce` 强 CSP（`default-src 'none'`）与 `sandbox="allow-scripts"` 的离屏不透明源（Opaque Origin）`iframe`；
 * - 通过专用 `MessageChannel` 端口向沙箱传输图表源码与深浅色主题，串行渲染提取 SVG 字符串并立即销毁临时 `iframe`。
 *
 * 调用链与依赖：
 * - 上游：Markdown Mermaid 图表代码块预览组件；
 * - 下游：`mermaid/dist/mermaid.min.js?source`（作为纯文本源码注入隔离沙箱）。
 *
 * 核心约束与安全边界：
 * - 父页面 DOM、Cookie、`localStorage` 与 IndexedDB 与渲染沙箱完全跨源隔离（无 `allow-same-origin`），且 CSP 阻断一切外部网络探测；
 * - 全局通过 `renderQueue` 串行执行图表渲染并施加 20 秒超时保护，避免多张复杂图表同时启动多个沙箱撑爆移动端 WebView 内存。
 */
let renderQueue = Promise.resolve()

// 图表文本仅通过一次性 MessagePort 传给沙箱，从不拼入页面或脚本。
const bootstrap = [
  "addEventListener('message', async ({ source, ports, data }) => {",
  '  if (source !== parent || !ports[0]) return',
  '  try {',
  '    mermaid.initialize({',
  "      theme: data.dark ? 'dark' : 'default', securityLevel: 'strict',",
  '      startOnLoad: false, suppressErrorRendering: true, htmlLabels: false,',
  '      flowchart: { htmlLabels: false }',
  '    })',
  "    const { svg } = await mermaid.render('standalone-mermaid', data.code)",
  '    ports[0].postMessage(svg)',
  '  } catch { ports[0].postMessage(null) }',
  '}, { once: true })',
].join('\n')

/** 覆盖解析及测量阶段生成的临时 DOM，禁止资源加载，并隔离父页存储。 */
export const mermaidFrameDocument = (bundle: string, nonce: string): string => {
  const policy =
    "default-src 'none'; base-uri 'none'; form-action 'none'; style-src 'unsafe-inline'; script-src 'nonce-" +
    nonce +
    "'"
  return (
    '<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="' +
    policy +
    '"><body><script nonce="' +
    nonce +
    '">' +
    bundle.replace(/<\/script/gi, '<\\/script') +
    '\n</script><script nonce="' +
    nonce +
    '">' +
    bootstrap +
    '</script>'
  )
}

/** 在离屏 `sandbox="allow-scripts"` 隔离 `iframe` 中执行单次 Mermaid 渲染，超时（20s）或渲染异常时自动销毁沙箱并拒绝。 */
const renderInSandbox = (bundle: string, code: string, dark: boolean) =>
  new Promise<string>((resolve, reject) => {
    const frame = document.createElement('iframe')
    frame.setAttribute('sandbox', 'allow-scripts')
    frame.setAttribute('aria-hidden', 'true')
    frame.tabIndex = -1
    frame.style.cssText = 'position:fixed;left:-10000px;width:1024px;height:768px;visibility:hidden'
    const channel = new MessageChannel()
    const finish = (svg?: unknown) => {
      clearTimeout(timer)
      channel.port1.close()
      frame.remove()
      if (typeof svg === 'string' && svg.length) {
        resolve(svg)
      } else {
        reject(new Error('Diagram rendering failed'))
      }
    }
    const timer = setTimeout(finish, 20_000)
    channel.port1.onmessage = (event) => finish(event.data)
    frame.onerror = () => finish()
    frame.onload = () => {
      frame.onload = null
      try {
        // sandbox 的 origin 为 opaque，回复只接受专用通道上的渲染结果。
        if (!frame.contentWindow) {
          finish()
          return
        }
        frame.contentWindow.postMessage({ code, dark }, '*', [channel.port2])
      } catch {
        finish()
      }
    }
    const nonce = crypto.getRandomValues(new Uint32Array(4)).join('')
    frame.srcdoc = mermaidFrameDocument(bundle, nonce)
    document.body.append(frame)
  })

/**
 * 将 Mermaid 图表源码排入全局串行渲染队列，生成对应的 SVG 字符串；若排队或渲染期间 `isCancelled()` 为真则提前短路返回 `null`。
 */
export const renderMermaid = (
  code: string,
  dark: boolean,
  isCancelled: () => boolean
): Promise<string | null> => {
  const result = renderQueue.then(async () => {
    if (isCancelled() || !code.trim()) {
      return null
    }
    const { default: bundle } = await import('mermaid/dist/mermaid.min.js?source')
    if (isCancelled()) {
      return null
    }
    const svg = await renderInSandbox(bundle, code, dark)
    return isCancelled() ? null : svg
  })
  renderQueue = result.then(
    () => {},
    () => {}
  )
  return result
}
