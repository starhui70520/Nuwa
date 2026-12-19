/**
 * 模块职责：执行单跳零自动重定向（`maxRedirects: 0`）的受控流式 HTTP 文件下载，将响应流实时写入指定本地路径并返回状态码、落盘字节数与重定向 `Location` 头。
 * 调用链与依赖：上游由通过分享/导出链接下载外部 ZIP 归档的导入器逐跳调用（每跳由调用方校验重定向目标域名合法性）；下游依赖 `@kit.CoreFileKit` `fileIo` 与 `@kit.NetworkKit` `http`。
 * 核心约束：
 * 1. 严格 512 MiB 体积熔断：流式接收过程中一旦累计字节超过 `MAX_DOWNLOAD_BYTES`（512 MiB）立即置 `active = false` 中止接收并销毁 HTTP 实例，防止超大响应撑爆设备存储。
 * 2. 单跳独立句柄与持久化屏障：每次调用独占一个文件描述符与 `HttpRequest`，2xx 响应必须经 `fileIo.fsync` 刷盘并在 `finally` 关闭文件描述符后才向调用方返回。
 */
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';

const MAX_DOWNLOAD_BYTES: number = 512 * 1024 * 1024;
const STORAGE_ERROR: string = '保存下载文件失败，请检查设备存储空间';

/** 单跳流式远程下载完成后的响应摘要（HTTP 状态码、已写入字节数及可选重定向目标地址）。 */
export interface NativeRemoteResponse {
  status: number;
  size: number;
  location: string;
}

function redirectLocation(headers: Object | undefined): string {
  if (!headers || typeof headers !== 'object') return '';
  const entries = Object.entries(headers as Record<string, Object>);
  for (let i = 0; i < entries.length; i++) {
    if (entries[i][0].toLowerCase() !== 'location') continue;
    const value = entries[i][1];
    if (typeof value === 'string') return value;
    if (Array.isArray(value) && value.length > 0 && typeof value[0] === 'string') return value[0] as string;
  }
  return '';
}

/**
 * 发起单跳零自动重定向的流式 HTTP GET 下载并将响应体实时刷入 `path`（调用方负责在失败或重定向时管理临时文件）。
 */
// Own exactly one descriptor and request for each hop. The caller owns the completed temporary path.
export async function downloadNativeResponse(path: string, target: string, agent: string): Promise<NativeRemoteResponse> {
  let file: fileIo.File;
  try {
    file = await fileIo.open(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  } catch {
    throw new Error(STORAGE_ERROR);
  }
  let active = true;
  let failure = '';
  let total = 0;
  let location = '';
  let status = 0;
  try {
    const request = http.createHttp();
    try {
      status = await new Promise<number>((resolve, reject): void => {
        const fail = (reason: string): void => {
          active = false;
          failure = reason;
          reject(new Error(reason));
        };
        request.on('headersReceive', (headers: Object): void => {
          if (active) location = redirectLocation(headers) || location;
        });
        request.on('dataReceive', (bytes: ArrayBuffer): void => {
          if (!active || !bytes.byteLength) return;
          if (total + bytes.byteLength > MAX_DOWNLOAD_BYTES) {
            fail('导出文件过大，无法导入');
            return;
          }
          try {
            let offset = 0;
            while (offset < bytes.byteLength) {
              const written = fileIo.writeSync(file.fd, offset > 0 ? bytes.slice(offset) : bytes);
              if (written <= 0 || written > bytes.byteLength - offset) throw new Error('short write');
              offset += written;
            }
            total += bytes.byteLength;
          } catch {
            fail(STORAGE_ERROR);
          }
        });
        void request.requestInStream(target, {
          method: http.RequestMethod.GET,
          header: { 'user-agent': agent },
          usingCache: false,
          maxRedirects: 0,
          connectTimeout: 15000,
          readTimeout: 60000,
        }).then(resolve, reject);
      });
    } finally {
      active = false;
      try { request.destroy(); } catch {}
    }
    if (status >= 200 && status < 300) {
      try { await fileIo.fsync(file.fd); } catch { failure = STORAGE_ERROR; }
    }
  } catch {
    failure = failure || '链接下载失败，请检查网络或链接是否有效';
  } finally {
    try { await fileIo.close(file); } catch { failure = failure || STORAGE_ERROR; }
  }
  if (failure) throw new Error(failure);
  return { status: status, size: total, location: location };
}
