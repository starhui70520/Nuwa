/**
 * 模块职责：提供前端通用的字节大小格式化、本地化日期格式化、浏览器宿主操作系统嗅探、研究文章路由 Slug 安全解码以及外部应用商店 URL 安全清洗工具。
 * 调用链与依赖：零第三方依赖纯函数模块；被 `App.tsx`、`PublicPortal.tsx`、`HomePage.tsx`、`ResearchPage.tsx`、管理台各 Tab 组件及 `tests/client.test.mjs` 调用。
 * 核心约束：
 *   1. 畸形 URL 容错不崩溃：`readResearchSlug` 捕获非法百分号编码（如残缺 UTF-8 序列 `%EF`）引起的 `URIError` 并回退为空字符串（展示研究列表页而非白屏崩溃）。
 *   2. 前端二次防钓鱼/防 XSS 跳转：`safeStoreLink` 在客户端再次强制校验 `http(s)://` 协议、禁止控制字符/反斜杠及内嵌账号密码凭据，确保渲染到 `<a href>` 的外部链接绝对安全。
 */

/** 将文件字节数格式化为人类可读单位（`B` / `KB` / `MB` / `GB`，非法或非正数统一返回 `'0 B'`） */
export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  const idx = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  const value = bytes / 1024 ** idx;
  return `${value.toFixed(idx === 0 ? 0 : 2)} ${units[idx]}`;
}

/** 将 ISO-8601 时间字符串格式化为 `zh-CN` 年-月-日 时:分 字符串（解析失败时原样返回输入） */
export function formatDate(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return date.toLocaleString('zh-CN', {
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit'
  });
}

/** 客户端浏览器环境识别出的操作系统类别 */
export type DetectedOS = 'android' | 'harmony' | 'ios' | 'desktop';

/** 基于 `navigator.userAgent` 识别访问者当前设备系统（优先识别 HarmonyOS/OpenHarmony/ArkWeb，以在下载页高亮推荐卡片） */
export function detectClientOS(): DetectedOS {
  if (typeof navigator === 'undefined') return 'desktop';
  const ua = navigator.userAgent.toLowerCase();
  if (ua.includes('harmonyos') || ua.includes('openharmony') || ua.includes('arkweb')) {
    return 'harmony';
  }
  if (ua.includes('android')) {
    return 'android';
  }
  if (/iphone|ipad|ipod/.test(ua)) {
    return 'ios';
  }
  return 'desktop';
}

/** 将内部平台枚举映射为界面展示名称（`Android` / `HarmonyOS`） */
export function getPlatformLabel(platform: 'android' | 'harmony'): string {
  return platform === 'android' ? 'Android' : 'HarmonyOS';
}

/** 从浏览器 `pathname` 中提取并安全解码 `/research/<slug>` 文章短链接（空路径、尾斜杠或损坏编码统一返回 `''`） */
export function readResearchSlug(pathname: string): string {
  if (!pathname.startsWith('/research/')) return '';
  try {
    return decodeURIComponent(pathname.slice('/research/'.length).replace(/\/+$/, ''));
  } catch {
    // Old and malformed bookmarks lead to the research list, not a failed application render.
    return '';
  }
}

/** 校验并规范化外部应用商店跳转 URL（仅允许无内嵌凭据、无控制字符的合法 HTTP/HTTPS 链接，不安全输入返回 `''`） */
export function safeStoreLink(value: string): string {
  if (!/^https?:\/\//i.test(value) || /[\x00-\x20\\]/.test(value)) return '';
  try {
    const url = new URL(value);
    return url.hostname && !url.username && !url.password ? url.href : '';
  } catch {
    return '';
  }
}
