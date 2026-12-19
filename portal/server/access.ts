/**
 * 模块职责：负责管理后台登录/登出鉴权、CI 自动化部署令牌校验、受信任反向代理链配置（`TRUSTED_PROXIES`）、真实客户端 IP 提取及有界内存滑动时间窗限流（`RequestWindow`）。
 * 调用链与依赖：依赖 `node:crypto` 与 `node:net`；被 `index.ts` 调用以挂载 `/api/admin/login`、`/api/admin/logout` 并生成 `requireAdmin` 鉴权中间件，同时导出 `RequestWindow` 与 `clientAddress` 供 `reports.ts` 复用。
 * 核心约束：
 *   1. 常量时间密码/令牌比对：先对期望值与候选输入分别计算 32 字节 SHA-256 摘要，再调用 `crypto.timingSafeEqual`，消除不同 UTF-8 字节长度引发的时序侧信道泄露。
 *   2. 仅存摘要的内存会话（`AdminSessions`）：内存中仅保存 64 位十六进制随机会话令牌的 SHA-256 摘要（有效期 8 小时，容量上限 128 个 FIFO 淘汰，重启或登出即失效），且当 `ADMIN_PASSWORD` 为空或等于历史弱口令 `rankchord-admin` 时直接禁用密码登录（HTTP 503，但仍允许独立的 `CI_DEPLOY_TOKEN` 工作）。
 *   3. 防伪造代理头与防内存耗尽限流：未配置合法非全网掩码（拒绝 `/0`）的 `TRUSTED_PROXIES` 时忽略 `X-Forwarded-For`；`RequestWindow` 最多跟踪 `maxClients = 8192` 个活跃 IP，满额时直接拒绝新陌生源站而绝不驱逐已有违章计数桶。
 */
import crypto from 'node:crypto';
import { isIP } from 'node:net';
import type { Express, Request, RequestHandler } from 'express';

/** 默认限流滑动时间窗口长度（10 分钟） */
const TEN_MINUTES = 10 * 60 * 1000;
/** 管理后台单次登录会话有效期（8 小时） */
const SESSION_MS = 8 * 60 * 60 * 1000;
/** 内存中同时保留的最大并发管理员会话数 */
const MAX_SESSIONS = 128;

/** 计算任意 UTF-8 字符串的 32 字节固定长度 SHA-256 二进制摘要 */
function digest(value: string) {
  return crypto.createHash('sha256').update(value, 'utf8').digest();
}

/** 常量时间比对候选明文与预期摘要：统一先哈希为 32 字节定长 Buffer，避免候选口令长度差异泄露时序信息 */
function matches(expected: Buffer | null, candidate: string): boolean {
  return expected !== null && crypto.timingSafeEqual(expected, digest(candidate));
}

/**
 * 提取请求的可信客户端 IP 地址：
 * 仅信任 Express 基于 `trust proxy` 白名单解析出的最近一级非受信任地址 `req.ip`，非法或缺失时回退至底层 Socket 远端地址。
 */
/** 将合法 IPv6 文本展开为 8 个 16 位分组；调用方保证已经过 `isIP` 校验。 */
function ipv6Hextets(address: string): number[] | null {
  let value = address.toLowerCase().split('%')[0];
  const lastColon = value.lastIndexOf(':');
  const dotted = value.slice(lastColon + 1);
  if (isIP(dotted) === 4) {
    const octets = dotted.split('.').map(Number);
    value = value.slice(0, lastColon + 1)
      + ((octets[0] << 8) | octets[1]).toString(16) + ':'
      + ((octets[2] << 8) | octets[3]).toString(16);
  }
  const halves = value.split('::');
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const missing = 8 - left.length - right.length;
  if (missing < 0 || (halves.length === 1 && missing !== 0)) return null;
  const groups = [...left, ...Array<string>(Math.max(0, missing)).fill('0'), ...right]
    .map(part => Number.parseInt(part, 16));
  return groups.length === 8 && groups.every(group => Number.isFinite(group)) ? groups : null;
}

/**
 * 将客户端地址规范化为限流键：IPv4 与 IPv4-mapped IPv6 合并为点分地址，
 * 普通 IPv6 聚合到 /64 前缀，防止单一终端轮换接口标识无限重置登录/反馈配额。
 */
export function clientAddress(req: Request): string {
  // Express only uses forwarded addresses from the explicitly trusted portion of the proxy chain.
  const value = req.ip;
  const raw = value && isIP(value) ? value : req.socket.remoteAddress || 'unknown';
  if (isIP(raw) === 4) return raw;
  if (isIP(raw) !== 6) return raw;
  const lower = raw.toLowerCase();
  const mappedDotted = lower.startsWith('::ffff:') ? lower.slice('::ffff:'.length) : '';
  if (mappedDotted && isIP(mappedDotted) === 4) return mappedDotted;
  const groups = ipv6Hextets(lower);
  if (!groups) return raw;
  if (groups.slice(0, 5).every(group => group === 0) && groups[5] === 0xffff) {
    return `${groups[6] >> 8}.${groups[6] & 0xff}.${groups[7] >> 8}.${groups[7] & 0xff}`;
  }
  return `ipv6:${groups.slice(0, 4).map(group => group.toString(16).padStart(4, '0')).join(':')}::/64`;
}

/**
 * 有界内存滑动时间窗限流器：
 * 按客户端键（通常为 IP）记录窗口内命中时间戳；当活跃键达到 `maxClients` 上限时拒绝新陌生键准入，防止随机伪造源耗尽内存或冲刷既有封禁计数。
 */
export class RequestWindow {
  private readonly buckets = new Map<string, number[]>();
  private nextSweep = 0;

  constructor(
    private readonly limit: number,
    private readonly duration = TEN_MINUTES,
    private readonly maxClients = 8192
  ) {}

  /** 判断指定 `key` 在当前时刻是否允许放行，放行时追加时间戳并按最多 30 秒间隔惰性清扫过期桶 */
  allow(key: string, now = Date.now()): boolean {
    if (now >= this.nextSweep) {
      for (const [ip, hits] of this.buckets) {
        if (hits[hits.length - 1] <= now - this.duration) this.buckets.delete(ip);
      }
      this.nextSweep = now + Math.min(30_000, this.duration);
    }
    const hits = (this.buckets.get(key) ?? []).filter(time => time > now - this.duration);
    if (hits.length >= this.limit || (hits.length === 0 && !this.buckets.has(key)
      && this.buckets.size >= this.maxClients)) return false;
    hits.push(now);
    this.buckets.set(key, hits);
    return true;
  }

  /** 登录校验成功后重置指定源站的失败尝试计数 */
  reset(key: string) {
    this.buckets.delete(key);
  }
}

/**
 * 管理员内存会话管理器：仅保存随机令牌的 SHA-256 十六进制摘要与过期时间戳，进程重启或调用 `revoke` 立即撤销。
 */
export class AdminSessions {
  private readonly sessions = new Map<string, number>();

  /** 清理过期会话并在超过 `MAX_SESSIONS` 时淘汰最早签发的会话，随后签发新的 32 字节（64 hex）高熵令牌 */
  issue(now = Date.now()): string {
    for (const [key, expiry] of this.sessions) {
      if (now >= expiry) this.sessions.delete(key);
    }
    while (this.sessions.size >= MAX_SESSIONS) {
      this.sessions.delete(this.sessions.keys().next().value!);
    }
    const token = crypto.randomBytes(32).toString('hex');
    this.sessions.set(digest(token).toString('hex'), now + SESSION_MS);
    return token;
  }

  /** 校验 64 位小写十六进制会话令牌是否存在且处于合法有效时间区间（防御时钟回拨与超期使用） */
  valid(token: string, now = Date.now()): boolean {
    if (!/^[0-9a-f]{64}$/.test(token)) return false;
    const key = digest(token).toString('hex');
    const expiry = this.sessions.get(key);
    if (expiry === undefined) return false;
    if (now < expiry && now >= expiry - SESSION_MS) return true;
    this.sessions.delete(key);
    return false;
  }

  /** 幂等撤销指定明文会话令牌对应的内存摘要记录 */
  revoke(token: string) {
    this.sessions.delete(digest(token).toString('hex'));
  }
}

/** 从 HTTP `Authorization: Bearer <token>` 请求头提取令牌字符串 */
function bearer(req: Request): string {
  const header = req.headers.authorization || '';
  return header.startsWith('Bearer ') ? header.slice(7).trim() : '';
}

/**
 * 配置 Express 受信任代理链、挂载 `/api/admin` 禁缓存头与登录/登出接口，并返回校验管理员会话或受限 `CI_DEPLOY_TOKEN` 的 `requireAdmin` 中间件。
 * CI 令牌仅可用于 `/api/admin/releases` 及其子路径的版本发布/读取，不得读取用户反馈、管理文章或修改商店链接。
 */
export function configureAccess(app: Express): RequestHandler {
  const proxies = (process.env.TRUSTED_PROXIES ?? '').split(',').map(value => value.trim()).filter(Boolean);
  if (proxies.length) {
    for (const proxy of proxies) {
      const [ip, mask, extra] = proxy.split('/');
      const version = isIP(ip);
      if (!version || extra !== undefined || (mask !== undefined && (!/^[1-9]\d{0,2}$/.test(mask)
        || Number(mask) > (version === 4 ? 32 : 128)))) throw new Error('Invalid TRUSTED_PROXIES');
    }
    app.set('trust proxy', proxies);
  }
  const configured = process.env.ADMIN_PASSWORD ?? '';
  const password = configured.trim() && configured.trim() !== 'rankchord-admin' ? digest(configured) : null;
  const deploy = process.env.CI_DEPLOY_TOKEN?.trim();
  const ciDigest = deploy ? digest(deploy) : null;
  const attempts = new RequestWindow(6);
  const sessions = new AdminSessions();
  app.use('/api/admin', (_req, res, next) => {
    res.setHeader('Cache-Control', 'no-store');
    next();
  });

  app.post('/api/admin/login', (req, res) => {
    if (!password) {
      res.status(503).json({ error: '管理登录未启用，请配置独立的管理密码并重启服务。' });
      return;
    }
    const source = clientAddress(req);
    if (!attempts.allow(source)) {
      res.status(429).json({ error: '登录尝试过于频繁，请稍后重试。' });
      return;
    }
    if (typeof req.body?.password !== 'string' || !matches(password, req.body.password)) {
      res.status(401).json({ error: '管理密码错误' });
      return;
    }
    attempts.reset(source);
    res.json({ token: sessions.issue() });
  });
  app.post('/api/admin/logout', (req, res) => {
    sessions.revoke(bearer(req));
    res.status(204).end();
  });

  return (req, res, next) => {
    const token = bearer(req);
    if (!token) {
      res.status(401).json({ error: '未授权或登录已过期，请重新登录管理后台。' });
      return;
    }
    if (!sessions.valid(token)) {
      const path = (req.originalUrl || req.url || '').split('?')[0];
      const deployPath = /^\/api\/admin\/releases(?:\/|$)/.test(path);
      if (!deployPath || !matches(ciDigest, token)) {
        res.status(401).json({ error: '未授权或登录已过期，请重新登录管理后台。' });
        return;
      }
    }
    next();
  };
}
