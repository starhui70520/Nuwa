/**
 * @file Nuwa 浏览器扩展跨上下文传输协议与安全校验公共模块。
 *
 * 模块职责：
 * - 定义官方 DeepSeek 导出包识别规则、接收端 URL 白名单校验、本地 `file:///` 安全转换及 Base64 分片收发协议。
 * - 供 Service Worker (`background.js`)、弹窗 (`popup.js`) 与隔离世界内容脚本 (`content.js`) 共享，全程不将 ZIP 字节落盘至 `chrome.storage`。
 *
 * 调用链与依赖：
 * - 上游：`background.js`（通过 `importScripts` 加载）、`popup.js`（通过 `<script>` 加载）、`content.js`（由 `chrome.scripting.executeScript` 先行注入）。
 * - 下游：浏览器 Web API (`URL`, `Blob`, `File`, `atob`, `btoa`) 与扩展 API (`chrome.storage.local`, `chrome.permissions`)。
 *
 * 核心约束：
 * - 单次分片上限 `CHUNK = 192 KiB`，整包上限 `MAX_BYTES = 512 MiB`（规避扩展单条消息体积上限与内存溢出）。
 * - 非本机回环地址强制要求 `https:` 且显式通过 `approvedAppUrl` 与 `chrome.permissions` 双重授权校验。
 */
// Shared by the service worker, popup and isolated content script. No ZIP bytes go to storage.
;(() => {
  if (globalThis.NuwaTransfer) return

  const DEFAULT_APP_URL = 'http://localhost:8090/'
  const SOURCE = 'https://chat.deepseek.com'
  const CHUNK = 192 * 1024
  const MAX_BYTES = 512 * 1024 * 1024
  const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i
  /** 校验任务请求 ID 是否为合法的 UUID v4/通用格式字符串。 */
  const validId = (id) => typeof id === 'string' && UUID.test(id)
  /** 校验归档字节大小是否为 `(0, MAX_BYTES]` 区间内的安全整数。 */
  const validSize = (size) => Number.isSafeInteger(size) && size > 0 && size <= MAX_BYTES

  /**
   * 规范化并校验 Nuwa 接收端地址。
   * 拒绝携带凭据、查询参数、Hash 片段、通配符主机名，以及非本机回环的明文 HTTP 地址。
   *
   * @param {string} input 用户输入或存储中的原始 URL 字符串
   * @returns {string | null} 规范化后的 `url.href`，非法时返回 `null`
   */
  const appAddress = (input) => {
    if (typeof input !== 'string' || !/^https?:\/\//i.test(input.trim())) return null
    try {
      const url = new URL(input.trim())
      if (url.username || url.password || url.search || url.hash || url.hostname.includes('*')) return null
      if (url.protocol === 'http:' && !['localhost', '127.0.0.1', '[::1]'].includes(url.hostname)) return null
      return url.href
    } catch {
      return null
    }
  }

  /**
   * 构造目标地址对应的 Chrome 主机权限请求描述符（`<protocol>//<hostname>/<wildcard>`）。
   * 注意 Chrome 主机权限不区分端口，因此 Worker 与内容脚本必须在运行时二次比对精确 URL。
   */
  const hostPermission = (address) => {
    const url = new URL(address)
    // Chrome host permissions do not restrict ports. The worker and receiver also check the exact URL.
    return { origins: [url.protocol + '//' + url.hostname + '/*'] }
  }

  /**
   * 读取并校验当前已获用户确认且具备宿主访问权限的 Nuwa 接收端地址。
   * 自定义地址必须同时满足 `approvedAppUrl === address` 与 `chrome.permissions.contains` 校验。
   *
   * @returns {Promise<string | null>} 已批准的精确接收 URL，未授权或非法时返回 `null`
   */
  const approvedApp = async () => {
    const { appUrl, approvedAppUrl } = await chrome.storage.local.get(['appUrl', 'approvedAppUrl'])
    const address = appAddress(appUrl ?? DEFAULT_APP_URL)
    if (!address || (address !== DEFAULT_APP_URL && approvedAppUrl !== address)) return null
    if (address !== DEFAULT_APP_URL && !await chrome.permissions.contains(hostPermission(address))) return null
    return address
  }

  /**
   * 校验下载源 URL 是否严格归属于官方 `https://chat.deepseek.com`（支持直链 `https:` 与同源 `blob:`，且禁止内嵌凭据）。
   */
  const isOfficialSource = (raw) => {
    try {
      const url = new URL(raw)
      if (url.origin !== SOURCE || url.username || url.password) return false
      return url.protocol === 'https:' || (url.protocol === 'blob:' && url.pathname.startsWith(SOURCE + '/'))
    } catch {
      return false
    }
  }

  /**
   * 校验官方 `https://chat.deepseek.com`（HTTPS 443）发起导出后 302 跳转的华为云 OBS 签名存储桶地址。
   * 仅允许 `*.myhuaweicloud.com` 子域名、标准 HTTPS 443 端口（`url.port === ''`）且严禁携带 URL 用户名/密码凭据。
   */
  const isOfficialStorageTarget = (raw) => {
    try {
      const url = new URL(raw)
      if (url.protocol !== 'https:' || url.port !== '' || url.username || url.password) return false
      const host = url.hostname.toLowerCase()
      return host.endsWith('.myhuaweicloud.com') && host.length > '.myhuaweicloud.com'.length
    } catch {
      return false
    }
  }

  /**
   * 校验打开的标签页或文档地址是否归属于已批准的 Nuwa 接收端基址（匹配规范化 Origin 与基路径段前缀，兼容 SPA `#/...` Hash 与前端子路由）。
   *
   * @param {string} candidate 标签页或当前文档的实时 URL
   * @param {string} address 已规范化批准的 Nuwa 接收端基址
   * @returns {boolean} 同源且位于该基路径作用域内时返回 `true`
   */
  const matchesAppUrl = (candidate, address) => {
    const normalized = appAddress(address)
    if (!normalized || typeof candidate !== 'string') return false
    try {
      const base = new URL(normalized)
      const target = new URL(candidate)
      if (target.origin !== base.origin || target.username || target.password) return false
      const basePath = base.pathname.replace(/\/+$/, '')
      return basePath === '' || target.pathname === basePath || target.pathname.startsWith(basePath + '/')
    } catch {
      return false
    }
  }

  /** 提取跨平台文件路径末尾的文件名（兼容 `/` 与 `\` 分隔符）。 */
  const leaf = (path) => typeof path === 'string' ? path.split(/[\\/]/).pop() : ''
  /**
   * 判定浏览器下载项是否为官方 DeepSeek 聊天记录导出 ZIP。
   * 同时核验文件名模式（`deepseek_data*.zip`）、初始 URL 与 Referrer 的官方同源性，以及最终 URL 归属官方源或由官方 HTTPS 直链跳转至华为云 OBS，防止本地重导出触发循环。
   */
  const isOfficialExport = (item) => {
    if (!item || !/^deepseek_data(?:[-_ (].*)?\.zip$/i.test(leaf(item.filename))) return false
    if (!isOfficialSource(item.url) || (item.referrer && !isOfficialSource(item.referrer))) return false
    const finalTarget = item.finalUrl || item.url
    if (isOfficialSource(finalTarget)) return true
    return item.url.startsWith(SOURCE + '/') && isOfficialStorageTarget(finalTarget)
  }

  /**
   * 将 `DownloadItem.filename` 的本地绝对路径安全编码为 `file:///` URL。
   * 严格拦截相对路径、UNC 网络共享路径（`//share/...`）、路径穿越（`.` / `..`）与空字节注入，并对分段逐一做 `encodeURIComponent` 以保留 `#`、`?`、`%` 等字面字符。
   */
  // DownloadItem.filename is an absolute local path, never a URL or a network share.
  const localFileUrl = (path) => {
    const normalized = path.replace(/\\/g, '/')
    const drive = /^[A-Za-z]:\//.test(normalized)
    if (!drive && !/^\/[^/]/.test(normalized)) throw new Error('Invalid file path')
    const segments = normalized.slice(drive ? 3 : 1).split('/')
    if (segments.some((part) => !part || part === '.' || part === '..' || part.includes('\0'))) {
      throw new Error('Invalid file path')
    }
    return 'file:///' + (drive ? normalized.slice(0, 3) : '') + segments.map(encodeURIComponent).join('/')
  }

  /** 将 `Uint8Array` 分批编码为 Base64 字符串（按 8192 字节分块避免调用栈溢出）。 */
  const encode = (bytes) => {
    if (typeof bytes.toBase64 === 'function') return bytes.toBase64()
    let raw = ''
    for (let i = 0; i < bytes.length; i += 8192) {
      raw += String.fromCharCode(...bytes.subarray(i, i + 8192))
    }
    return btoa(raw)
  }

  /** 将单块 Base64 字符串严格按预期字节数解码并校验长度一致性。 */
  const decode = (data, size) => {
    if (typeof data !== 'string' || size <= 0 || size > CHUNK || data.length !== Math.ceil(size / 3) * 4) {
      throw new Error('Invalid chunk')
    }
    const raw = atob(data)
    if (raw.length !== size) throw new Error('Invalid chunk size')
    const bytes = new Uint8Array(size)
    for (let i = 0; i < size; i++) bytes[i] = raw.charCodeAt(i)
    return bytes
  }

  /**
   * 创建有状态的分片流式接收器，按严格递增偏移量校验并拼接 ZIP 分片。
   * 任一乱序、重复、越界或提前结束的分片均直接抛错阻断提交。
   */
  const receiver = ({ id, name, size }) => {
    if (!validId(id) || !validSize(size) || !leaf(name) || !/\.zip$/i.test(name)) {
      throw new Error('Invalid archive metadata')
    }
    let offset = 0
    let finished = false
    const parts = []
    return {
      id,
      append(message) {
        if (finished || message.id !== id || message.offset !== offset) throw new Error('Invalid offset')
        const bytes = decode(message.data, Math.min(CHUNK, size - offset))
        parts.push(new Blob([bytes]))
        offset += bytes.byteLength
        return offset
      },
      finish(taskId) {
        if (finished || taskId !== id || offset !== size) throw new Error('Incomplete archive')
        finished = true
        const file = new File(parts, leaf(name), { type: 'application/zip' })
        parts.length = 0
        return file
      },
    }
  }

  /**
   * 将 `File`/`Blob` 按 `CHUNK` (192 KiB) 切片编码后顺序发送，并逐片核验接收端返回的下一期望偏移量 `next`。
   */
  const sendChunks = async (file, id, send) => {
    if (!validSize(file.size) || !validId(id)) throw new Error('Invalid archive')
    for (let offset = 0; offset < file.size; offset += CHUNK) {
      const bytes = new Uint8Array(await file.slice(offset, offset + CHUNK).arrayBuffer())
      const reply = await send({ id, offset, data: encode(bytes) })
      if (reply?.id !== id || reply.next !== offset + bytes.length) throw new Error('Chunk not accepted')
    }
  }

  globalThis.NuwaTransfer = Object.freeze({
    DEFAULT_APP_URL, MAX_BYTES, CHUNK, validId, validSize, leaf, appAddress, hostPermission, approvedApp,
    matchesAppUrl, isOfficialExport, localFileUrl, receiver, sendChunks,
  })
})()
