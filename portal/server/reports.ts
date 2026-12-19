/**
 * 模块职责：挂载客户端问题反馈与运行日志公开上报接口（`POST /api/reports`）以及管理后台问题列表检索、单条诊断详情查看、状态/备注流转与删除接口（`/api/admin/reports`）。
 * 调用链与依赖：依赖 `access.ts`（`RequestWindow` 限流与 `clientAddress` 真实 IP 提取）、`http.ts` 与 `StorageService`（`withReportsLock`、`saveReport`、`deleteReportDetail`）；由 `index.ts` 挂载，对接各端客户端反馈上报及后台 `AdminReportsTab.tsx`。
 * 核心约束：
 *   1. 输入有界清洗与防滥用：单 IP 每 10 分钟最多提交 15 条反馈；设备字段按严格长度白名单裁剪，运行日志最多截取末尾 200 条且单条 `message` <= 1000 字符、`detail` <= 3000 字符。
 *   2. 容量保护不丢旧数据：总存储上限由 `REPORT_CAPACITY`（默认 10,000）控制，在 `withReportsLock` 内基于 `storage.storedReportCount` 严格准入；满额返回 HTTP 503，绝不淘汰已提交的历史报告。
 *   3. 记录码全局唯一性：生成形如 `NW-XXXXXX`（去易混字符表）的记录码时，不仅检查最新 1,000 条索引，还通过 `storage.hasReport` 探查底层全量详情与待清理墓碑，杜绝旧记录码被复用覆盖。
 */
import crypto from 'node:crypto';
import type { Response } from 'express';
import { asyncRoute, type Routes } from './http.js';
import { RequestWindow, clientAddress } from './access.js';
import { StorageFailure } from './storageBackend.js';
import { summarizeReport } from './storageSchemas.js';
import type {
  IssueReportDetail, IssueReportSummary, ReportDeviceInfo, ReportLogEntry, ReportStatus
} from './types.js';

/** 校验路由参数中的问题记录码并统一转为大写；格式非法时直接返回 HTTP 404 */
function readReportCode(value: unknown, res: Response): string | null {
  if (typeof value === 'string' && /^[a-zA-Z0-9-]{1,128}$/.test(value)) return value.toUpperCase();
  res.status(404).json({ error: '未找到该记录码对应的日志' });
  return null;
}

/** 注册客户端公开问题上报接口与管理端问题分诊/排查 CRUD 接口 */
export function mountReports({ app, storage, requireAdmin }: Routes) {
  const REPORT_CODE_ALPHABET = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  const submissions = new RequestWindow(15);
  const maxReports = Number(process.env.REPORT_CAPACITY || 10_000);
  if (!Number.isSafeInteger(maxReports) || maxReports < 1) throw new Error('Invalid REPORT_CAPACITY');

  /** 基于加密安全随机字节生成不与传入集合冲突的 `NW-XXXXXX` 人类可读记录码（移除 0/O/1/I 易混字符） */
  function generateReportCode(existing: Set<string>): string {
    for (let attempt = 0; attempt < 20; attempt++) {
      let suffix = '';
      const bytes = crypto.randomBytes(6);
      for (let i = 0; i < 6; i++) {
        suffix += REPORT_CODE_ALPHABET[bytes[i] % REPORT_CODE_ALPHABET.length];
      }
      const code = `NW-${suffix}`;
      if (!existing.has(code)) return code;
    }
    return `NW-${Date.now().toString(36).toUpperCase().slice(-6)}`;
  }

  /** 清洗并截断客户端上报的日志数组（仅保留最后 200 条，归一化日志级别并限制各字符串字段长度） */
  function sanitizeLogEntries(raw: unknown): ReportLogEntry[] {
    if (!Array.isArray(raw)) return [];
    const out: ReportLogEntry[] = [];
    for (const entry of raw.slice(-200)) {
      if (!entry || typeof entry !== 'object') continue;
      const obj = entry as Record<string, unknown>;
      const rawLevel = String(obj.level || 'info').toLowerCase();
      const level: ReportLogEntry['level'] =
        rawLevel === 'error' || rawLevel === 'warn' ? rawLevel : 'info';
      out.push({
        ts: String(obj.ts || new Date().toISOString()).slice(0, 40),
        level,
        source: String(obj.source || 'app').slice(0, 80),
        message: String(obj.message || '').slice(0, 1000),
        detail: obj.detail ? String(obj.detail).slice(0, 3000) : undefined
      });
    }
    return out;
  }

  /** 按白名单字段与最大字符长度提取并清洗客户端设备环境元数据 */
  function sanitizeDeviceInfo(raw: unknown): ReportDeviceInfo {
    if (!raw || typeof raw !== 'object') return {};
    const obj = raw as Record<string, unknown>;
    const pick = (k: string, max = 300) =>
      typeof obj[k] === 'string' ? (obj[k] as string).trim().slice(0, max) : undefined;
    return {
      appVersion: pick('appVersion', 64),
      platform: pick('platform', 64),
      userAgent: pick('userAgent', 500),
      language: pick('language', 40),
      screen: pick('screen', 64),
      viewport: pick('viewport', 64),
      online: typeof obj.online === 'boolean' ? obj.online : undefined,
      timezone: pick('timezone', 64),
      apiProtocol: pick('apiProtocol', 32),
      authMode: pick('authMode', 32)
    };
  }

  /** 公开接口：接收客户端提交的问题反馈与脱敏运行日志，限流与容量校验通过后分配唯一记录码持久化 */
  app.post('/api/reports', asyncRoute(async (req, res) => {
    const clientIp = clientAddress(req);
    if (!submissions.allow(clientIp)) {
      res.status(429).json({ error: '提交过于频繁，请稍后再试' });
      return;
    }

    const issueType = String(req.body?.issueType || '').trim().slice(0, 80);
    const description = String(req.body?.description || '').trim().slice(0, 4000);
    const contact = String(req.body?.contact || '').trim().slice(0, 120) || undefined;

    if (!issueType) {
      res.status(400).json({ error: '请选择遇到的问题类型' });
      return;
    }
    if (!description) {
      res.status(400).json({ error: '请填写问题描述' });
      return;
    }

    const deviceInfo = sanitizeDeviceInfo(req.body?.deviceInfo);
    const logs = sanitizeLogEntries(req.body?.logs);

    const created = await storage.withReportsLock(async () => {
      // Count all details, including those outside the 1,000-row view. Never evict a user's older report.
      if (storage.storedReportCount >= maxReports) return null;
      const index = await storage.readReportsIndex();
      const existingCodes = new Set(index.map((item) => item.code));
      let generatedCode = generateReportCode(existingCodes);
      // The listing only contains the latest 1,000 reports. Older details and pending removals still reserve codes.
      for (let attempt = 0; await storage.hasReport(generatedCode); attempt++) {
        if (attempt >= 20) throw new StorageFailure('unavailable');
        existingCodes.add(generatedCode);
        generatedCode = generateReportCode(existingCodes);
      }
      const createdIso = new Date().toISOString();

      const summary: IssueReportSummary = {
        code: generatedCode,
        issueType,
        description,
        contact,
        status: 'open',
        appVersion: deviceInfo.appVersion,
        platform: deviceInfo.platform,
        logCount: logs.length,
        createdAt: createdIso,
        updatedAt: createdIso
      };

      const detail: IssueReportDetail = {
        ...summary,
        deviceInfo,
        logs,
        clientIp
      };

      await storage.saveReport(detail, index);
      return { code: generatedCode, nowIso: createdIso };
    });
    if (!created) {
      res.status(503).json({ error: '反馈存储暂时已满，请稍后再试。' });
      return;
    }
    res.status(201).json({ code: created.code, createdAt: created.nowIso });
  }));

  /** 管理端接口：查询最新 1,000 条摘要索引（精确匹配 `NW-XXXXXX` 且超出索引窗口时自动回退底层详情直查），并附带待重试物理清理墓碑列表 */
  app.get('/api/admin/reports', requireAdmin, asyncRoute(async (req, res) => {
    const rawQuery = String(req.query.q || '').trim();
    const q = rawQuery.toLowerCase();
    const statusFilter = String(req.query.status || '').trim().toLowerCase();
    const exactCode = /^NW-[A-Z0-9]{6}$/i.test(rawQuery) ? rawQuery.toUpperCase() : null;
    const { list: baseList, pendingCleanup } = await storage.withReportsLock(async () => {
      const index = await storage.readReportsIndex();
      let combined = index;
      if (exactCode && !index.some((item) => item.code === exactCode)) {
        const older = await storage.readReportDetail(exactCode);
        if (older) combined = [...index, summarizeReport(older)];
      }
      return { list: combined, pendingCleanup: storage.pendingReportRemovals };
    });
    let list = baseList;
    if (statusFilter === 'open' || statusFilter === 'resolved') {
      list = list.filter((item) => item.status === statusFilter);
    }
    if (q) {
      list = list.filter(
        (item) =>
          item.code.toLowerCase().includes(q) ||
          item.issueType.toLowerCase().includes(q) ||
          item.description.toLowerCase().includes(q) ||
          (item.appVersion || '').toLowerCase().includes(q) ||
          (item.platform || '').toLowerCase().includes(q) ||
          (item.contact || '').toLowerCase().includes(q)
      );
    }
    res.json({ reports: list, pendingCleanup });
  }));

  /** 管理端接口：按记录码读取单条问题反馈的完整设备快照、客户端 IP 与运行日志明细（不受 1,000 条列表截断限制） */
  app.get('/api/admin/reports/:code', requireAdmin, asyncRoute(async (req, res) => {
    const code = readReportCode(req.params.code, res);
    if (!code) return;
    const detail = await storage.withReportsLock(() => storage.readReportDetail(code));
    if (!detail) {
      res.status(404).json({ error: '未找到该记录码对应的日志' });
      return;
    }
    res.json({ report: detail });
  }));

  /** 管理端接口：更新指定问题单的修复状态（`open` / `resolved`）或管理员排查备注，并同步刷新摘要索引 */
  app.patch('/api/admin/reports/:code', requireAdmin, asyncRoute(async (req, res) => {
    const code = readReportCode(req.params.code, res);
    if (!code) return;
    const detail = await storage.withReportsLock(async () => {
      const current = await storage.readReportDetail(code);
      if (!current) {
        return null;
      }

      const nextStatus = req.body?.status as ReportStatus | undefined;
      if (nextStatus === 'open' || nextStatus === 'resolved') {
        current.status = nextStatus;
      }
      if (typeof req.body?.adminNote === 'string') {
        current.adminNote = req.body.adminNote.trim().slice(0, 1000) || undefined;
      }
      current.updatedAt = new Date().toISOString();

      const index = await storage.readReportsIndex();
      await storage.saveReport(current, index);
      return current;
    });

    if (!detail) {
      res.status(404).json({ error: '未找到该记录码对应的日志' });
      return;
    }

    res.json({ report: detail });
  }));

  /** 管理端接口：执行指定记录码的两阶段墓碑删除与底层对象清理 */
  app.delete('/api/admin/reports/:code', requireAdmin, asyncRoute(async (req, res) => {
    const code = readReportCode(req.params.code, res);
    if (!code) return;
    const deleted = await storage.withReportsLock(() => storage.deleteReportDetail(code));
    if (!deleted) {
      res.status(404).json({ error: '未找到该记录码对应的日志' });
      return;
    }
    res.json({ ok: true });
  }));
}
