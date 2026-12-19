/**
 * 模块职责：提供 Express 路由挂载依赖注入容器类型（`Routes`）、Express 4 异步异常转发包装器（`asyncRoute`）、跨平台安全文件名清洗器（`sanitizeFileName`）及外部商店 URL 安全校验器（`isStoreUrl`）。
 * 调用链与依赖：零业务状态纯工具模块；被 `index.ts`、`releases.ts`、`downloads.ts`、`articles.ts`、`media.ts` 与 `reports.ts` 共同引用。
 * 核心约束：
 *   1. Express 4 Promise 异常兜底：Express 4 不会自动捕获 `async` 处理器返回的 Rejected Promise，所有异步路由必须包裹 `asyncRoute` 以确保错误统一流入 `index.ts` 末尾的脱敏错误中间件。
 *   2. 文件名可移植性：`sanitizeFileName` 仅保留 `[a-zA-Z0-9._-]`、截断至 176 字符并剥离尾随点与空格，防止路径穿越、S3 键过长及 Windows 文件系统尾点截断歧义。
 *   3. URL 协议白名单：`isStoreUrl` 强制 `http(s)://` 协议且拒绝控制字符、反斜杠与内嵌 `username:password@` 凭据，阻断 `javascript:` / `file:` 注入与钓鱼跳转。
 */
import type { Request, Response, NextFunction } from 'express';
import type multer from 'multer';
import type { Express, RequestHandler } from 'express';
import type { StorageService } from './storage.js';

/** 各业务路由模块共享的依赖注入上下文 */
export type Routes = {
  app: Express;
  storage: StorageService;
  requireAdmin: RequestHandler;
  upload: multer.Multer;
};

/** 包装异步 Express 路由处理器，将未捕获的 Promise Rejection 自动转发给 `next(err)` 全局错误中间件 */
export function asyncRoute(handler: (req: Request, res: Response) => Promise<void>) {
  return (req: Request, res: Response, next: NextFunction) => {
    void handler(req, res).catch(next);
  };
}

/** 将上传原始文件名清洗为安全、有界且 Windows/POSIX/S3 通用的 ASCII 文件名（空结果回退为 `'file'`） */
export function sanitizeFileName(name: string): string {
  return name.replace(/[^a-zA-Z0-9._-]/g, '_').slice(0, 176).replace(/[. ]+$/, '') || 'file';
}

/** 校验应用商店跳转地址或下载基地址是否为合法、无内嵌账号密码且不含空白/控制字符的 HTTP(S) URL */
export function isStoreUrl(value: string): boolean {
  if (!/^https?:\/\//i.test(value) || /[\x00-\x20\\]/.test(value)) return false;
  try {
    const url = new URL(value);
    return !!url.hostname && !url.username && !url.password;
  } catch {
    return false;
  }
}
