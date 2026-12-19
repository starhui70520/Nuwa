/**
 * 模块职责：统一封装管理后台（`/api/admin/*`）的 Bearer 鉴权请求客户端（`adminRequest`）、带上传进度回调的构建产物 XHR 发送器（`sendBuild`）、响应契约解码器（`readAdminResponse`）以及会话过期/错误提示分流器。
 * 调用链与依赖：被 `AdminPanel.tsx`、`AdminConsole.tsx`、`AdminBuilds.tsx`、`AdminArticles.tsx`、`AdminReportsTab.tsx`、`useAdminActions.ts`、`useReportList.ts` 及 `tests/client.test.mjs` 调用。
 * 核心约束：
 *   1. 防反向代理脏文本回显：`readAdminResponse` 从不假设错误响应必为 JSON，亦不直接渲染网关原始 HTML/诊断输出；仅提取服务端 JSON `error` 字符串（截断至 200 字符），其余一律回退为标准中文 HTTP 状态提示。
 *   2. 401 与延迟清理（`cleanupPending`）统一协议：`fetch` 与 `XMLHttpRequest` 共享同一套 `readAdminResponse` 解码器；任何 401（含非 JSON 网关 401）均抛出 `status = 401` 的 `AdminError` 触发单次会话失效下线，HTTP 202 或 `cleanupPending: true` 标记为 `AdminError(..., true)` 交由 `useAdminActions` 引导清理重试。
 *   3. 文件选择器即时释放：`takeFile` 提取首个 `File` 后立即将 `input.value` 置空，允许管理员连续重新选择同名文件触发 `onChange`。
 */

/** 管理端 API 受控异常：携带 HTTP 状态码（网络中断为 0）与存储延迟清理挂起标志 `cleanupPending` */
export class AdminError extends Error {
  constructor(readonly status: number, message: string, readonly cleanupPending = false) {
    super(message);
  }
}

/** 提取面向管理员展示的安全错误文案（非 `AdminError` 的底层网络/运行时异常统一映射为友好网络提示） */
export function adminMessage(error: unknown) {
  return error instanceof AdminError ? error.message : '请求失败，请检查网络后重试。';
}

/** 将管理端请求失败分流：401 触发 `expire()` 退回登录界面，其余错误触发 `notify()` 横幅或表单提示 */
export function reportAdminFailure(
  reason: unknown, expire: () => void, notify: (message: string) => void
) {
  if (reason instanceof AdminError && reason.status === 401) expire();
  else notify(adminMessage(reason));
}

/**
 * 统一解码 `fetch` 与 `XMLHttpRequest` 返回的管理端响应：
 * 校验 HTTP 状态码、`cleanupPending` 延迟清理状态以及必填业务字段 `field`，绝不向界面暴露反向代理原始非 JSON 报错正文。
 */
export function readAdminResponse<T>(status: number, text: string, field?: string): T {
  if (status === 204 && !field) return {} as T;
  let body: Record<string, unknown> | undefined;
  try {
    const parsed = JSON.parse(text);
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) body = parsed;
  } catch { /* Non-JSON responses are handled below using the status alone. */ }
  if (status === 401) throw new AdminError(401, '管理密码错误或会话已过期。');
  if (status === 202 || body?.cleanupPending === true) {
    throw new AdminError(status, '操作已受理，存储清理尚未完成，请稍后重试。', true);
  }
  if (status < 200 || status >= 300) {
    const description = typeof body?.error === 'string' ? body.error.trim().slice(0, 200) : '';
    throw new AdminError(status, description || (status ? '请求失败（HTTP ' + status + '）。' : '网络中断，请重试。'));
  }
  if (!body || field && !body[field]) {
    throw new AdminError(status, '服务返回的数据不完整，请刷新列表确认操作结果。');
  }
  return body as T;
}

/** `adminRequest` 请求配置项 */
interface AdminOptions {
  method?: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE';
  body?: FormData | object;
  signal?: AbortSignal;
  field?: string;
  keepalive?: boolean;
}

/** 发送携带 `Authorization: Bearer <token>` 头的 `/api/admin/<path>` 请求并按统一契约解码响应（自动识别 `FormData` 与 JSON 请求体） */
export async function adminRequest<T = Record<string, unknown>>(
  path: string, token: string, options: AdminOptions = {}
): Promise<T> {
  const { method = 'GET', body, field, signal, keepalive } = options;
  const headers = new Headers();
  if (token) headers.set('Authorization', 'Bearer ' + token);
  if (body && !(body instanceof FormData)) headers.set('Content-Type', 'application/json');
  const response = await fetch('/api/admin/' + path, {
    method, signal, headers, keepalive,
    body: body instanceof FormData ? body : JSON.stringify(body)
  });
  if (response.status === 401) throw new AdminError(401, '管理密码错误或会话已过期。');
  return readAdminResponse<T>(response.status, await response.text(), field);
}

/** 从 `<input type="file">` 读取选中的单个文件并立即清空控件 `value`，确保重复选取同名文件时仍能触发变更事件 */
export function takeFile(input: HTMLInputElement) {
  const file = input.files?.[0];
  input.value = '';
  return file;
}

/**
 * 通过 `XMLHttpRequest` 向 `/api/admin/releases` 上传大体积安装包 `FormData`：
 * 实时回调上传百分比进度，绑定外部 `AbortSignal` 支持会话切换/卸载时立即中止传输，并复用 `readAdminResponse` 校验返回结果。
 */
export function sendBuild(
  token: string, form: FormData, signal: AbortSignal, progress: (percent: number) => void
) {
  return new Promise<void>((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    const abort = () => xhr.abort();
    xhr.open('POST', '/api/admin/releases');
    xhr.setRequestHeader('Authorization', 'Bearer ' + token);
    xhr.upload.onprogress = (event) => {
      if (!signal.aborted && event.lengthComputable && event.total > 0) {
        progress(Math.round(event.loaded / event.total * 100));
      }
    };
    xhr.onload = () => {
      try {
        readAdminResponse(xhr.status, xhr.responseText, 'release');
        resolve();
      } catch (error) { reject(error); }
    };
    xhr.onerror = xhr.ontimeout = () => reject(new AdminError(0, '上传中断，请先刷新列表确认发布状态。'));
    xhr.onabort = () => reject(new AdminError(0, '上传已取消。'));
    xhr.onloadend = () => signal.removeEventListener('abort', abort);
    signal.throwIfAborted();
    signal.addEventListener('abort', abort, { once: true });
    try { xhr.send(form); } catch (error) {
      signal.removeEventListener('abort', abort);
      reject(error);
    }
  });
}
