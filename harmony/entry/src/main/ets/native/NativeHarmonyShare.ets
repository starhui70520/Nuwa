/**
 * 模块职责：统一编排 HarmonyOS 原生系统级分享（System Share）、文件打开接入（ViewData）、Markdown 导出，以及鸿蒙专属近场/空间交互（碰一碰分享 Knock Share、隔空手势传送 Gestures Share、碰一碰直传接收 Data Receive）与跨设备协同媒体落盘。
 * 调用链与依赖：
 * - 上游由 `EntryAbility.ets`（解析外部传入 `Want`）、聊天页/侧边栏分享导出操作、记忆面板自选轮次导出及窗口级近场分享生命周期调用；
 * - 下游依赖 `@kit.ShareKit`（`systemShare`、`harmonyShare`）、`@kit.CoreFileKit`（`fileIo`、`fileUri`、`picker`）、`NativeChatBackup.ets`、`NativeShareInbox.ets`、`NativeConversation.ets` 与 `NativeFileSystem.ets`。
 * 核心约束：
 * 1. 入站安全沙箱隔离：所有外部传入或碰一碰接收的 URI 均经 `NativeShareInbox`（`incomingFileUri` / `newKnockInbox`）校验或拷入受管收件箱目录；接收异常或未成功移交 UI 队列时立即调用 `releaseShareInbox` 释放临时目录。
 * 2. 导出缓存自清理：生成到 `cacheDir/nuwa-share` 的临时 `.zip` / `.md` 分享文件在每次新导出时异步清理超过 1 小时（`SHARE_CLEANUP_AGE_MS`）的陈旧文件。
 * 3. API 版本渐进增强：碰一碰发送支持 API 12+（空内容提示区分 API 22 `clarifyNonShare` 与 API 15 `reject`），隔空传送与碰一碰直传接收仅在 `sdkApiVersion >= 20` 且存在有效 `windowId` 时动态注册。
 */
import { common, Want } from '@kit.AbilityKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { harmonyShare, systemShare } from '@kit.ShareKit';
import { copyBackupFile } from './NativeBackupFiles';
import { NativeChatBackup, NATIVE_BACKUP_EXPORT_CHANGED, NATIVE_BACKUP_UNREADABLE_CONVERSATION } from './NativeChatBackup';
import {
  defaultNativeMarkdownExportOptions, formatNativeSessionAsMarkdown, NativeMarkdownExportOptions,
} from './NativeContextCompaction';
import { NativeConversation, visibleMessages } from './NativeConversation';
import { ensureNativeDirectory } from './NativeFileSystem';
import { triggerNativeHaptic } from './NativeImmersiveUI';
import { incomingFileUri, newCollaborationFile, newKnockInbox, releaseShareInbox } from './NativeShareInbox';
import { NativeLocale } from './NativeLocation';

/** `AppStorage` 中用于唤醒 UI 层消费新入站分享载荷的单调递增序列号键名。 */
export const NUWA_INCOMING_SHARE_SEQ_KEY: string = 'nuwa_incoming_share_seq';
const SHARE_EXPORT_DIR: string = 'nuwa-share';
const SHARE_CLEANUP_AGE_MS: number = 60 * 60 * 1000;
const DEEPSEEK_SHARE_URL_PATTERN = /https?:\/\/(?:[a-z0-9-]+\.)*deepseek\.com\/(?:a\/chat\/s|share)\/[A-Za-z0-9_-]+/i;

/** 从系统分享、打开方式、碰一碰或跨设备协同解析出的标准化入站载荷。 */
export interface NativeIncomingSharePayload {
  text: string;
  uris: string[];
  archiveUri: string;
  shareLinkUrl: string;
  source: 'share' | 'open' | 'knock' | 'collaboration';
  inbox?: string;
}

const pendingIncomingPayloads: NativeIncomingSharePayload[] = [];
let incomingSequence: number = 0;

/** 将非空的入站分享载荷推入待处理队列，并递增 `AppStorage` 序列号通知主界面。 */
export function publishIncomingSharePayload(payload: NativeIncomingSharePayload): void {
  if (!payload.text.trim() && payload.uris.length === 0 && !payload.archiveUri && !payload.shareLinkUrl) {
    return;
  }
  pendingIncomingPayloads.push(payload);
  incomingSequence++;
  AppStorage.setOrCreate<number>(NUWA_INCOMING_SHARE_SEQ_KEY, incomingSequence);
}

/** 按先进先出顺序弹出下一条待处理的入站分享载荷。 */
export function nextIncomingShare(): NativeIncomingSharePayload | undefined {
  return pendingIncomingPayloads.shift();
}

function isArchiveFileUri(uri: string): boolean {
  const lower = uri.split('?')[0].split('#')[0].toLowerCase();
  return lower.endsWith('.zip') || lower.endsWith('.nuwa');
}

function extractDeepSeekShareUrl(text: string): string {
  const match = DEEPSEEK_SHARE_URL_PATTERN.exec(text);
  return match ? match[0] : '';
}

function collectSharedRecords(data: systemShare.SharedData,
  source: 'share' | 'knock', ownBundle: string, inbox?: string): NativeIncomingSharePayload | null {
  const texts: string[] = [];
  const uris: string[] = [];
  let archiveUri = '';
  for (const record of data.getRecords()) {
    const uri = incomingFileUri(record.uri ?? '', ownBundle, inbox);
    if (uri) {
      if (!archiveUri && (isArchiveFileUri(uri) ||
        record.utd === uniformTypeDescriptor.UniformDataType.ZIP_ARCHIVE ||
        record.utd === 'com.rankchord.nuwa.session')) {
        archiveUri = uri;
      } else if (!uris.includes(uri)) {
        uris.push(uri);
      }
    }
    if (record.content && record.content.trim()) {
      const value = record.content.trim();
      if (!texts.includes(value)) {
        texts.push(value);
      }
    }
  }
  const combinedText = texts.join('\n').trim();
  const shareLinkUrl = extractDeepSeekShareUrl(combinedText);
  if (!combinedText && uris.length === 0 && !archiveUri && !shareLinkUrl) {
    return null;
  }
  return {
    text: combinedText,
    uris: uris,
    archiveUri: archiveUri,
    shareLinkUrl: shareLinkUrl,
    source: source, inbox: inbox,
  };
}

/**
 * 解析系统分享（`ohos.want.action.sendData`）或文件打开方式（`ohos.want.action.viewData`）传入的 `Want`，提取文本、DeepSeek 分享链接、普通附件 URI 与 `.zip`/`.nuwa` 归档 URI。
 */
export async function parseIncomingShareWant(want: Want, ownBundle: string): Promise<NativeIncomingSharePayload | null> {
  const action = want.action ?? '';
  const isSendData = action === 'ohos.want.action.sendData';
  const isViewData = action === 'ohos.want.action.viewData';
  if (!isSendData && !isViewData) {
    return null;
  }

  if (isSendData) {
    try {
      const sharedData = await systemShare.getSharedData(want);
      const parsed = collectSharedRecords(sharedData, 'share', ownBundle);
      if (parsed) return parsed;
    } catch {
      // Fall back to direct URI inspection below.
    }
  }

  const uris: string[] = [];
  let archiveUri = '';
  const appendUri = (value: string): void => {
    const candidate = incomingFileUri(value, ownBundle);
    if (!candidate) return;
    if (!archiveUri && isArchiveFileUri(candidate)) {
      archiveUri = candidate;
    } else if (!uris.includes(candidate)) {
      uris.push(candidate);
    }
  };

  if (typeof want.uri === 'string' && want.uri) {
    appendUri(want.uri);
  }
  const params = want.parameters;
  if (params) {
    const stream: Object | undefined = params['ability.params.stream'];
    if (Array.isArray(stream)) {
      const items = stream as Array<Object>;
      for (const item of items) {
        if (typeof item === 'string') appendUri(item);
      }
    }
  }

  if (uris.length === 0 && !archiveUri) {
    return null;
  }
  return {
    text: '',
    uris: uris,
    archiveUri: archiveUri,
    shareLinkUrl: '',
    source: isViewData ? 'open' : 'share',
  };
}

function sanitizeShareFileName(title: string): string {
  const cleaned = title
    .replace(/[\\/:*?"<>|\u0000-\u001F]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 42);
  return cleaned || 'Nuwa-Chat';
}

async function cleanupStaleShareExports(dir: string): Promise<void> {
  try {
    const now = Date.now();
    const names = await fileIo.listFile(dir);
    for (const name of names) {
      const path = dir + '/' + name;
      try {
        const stat = await fileIo.stat(path);
        if (now - stat.mtime * 1000 > SHARE_CLEANUP_AGE_MS) {
          await fileIo.unlink(path).catch(() => {});
        }
      } catch {
        // Ignore individual cleanup failures.
      }
    }
  } catch {
    // Directory may not exist yet.
  }
}

/**
 * 将单条会话导出为临时 ZIP 归档文件并封装为 HarmonyOS `systemShare.SharedData` 对象。
 */
export async function buildSessionShareData(
  context: common.UIAbilityContext,
  backup: NativeChatBackup,
  session: NativeConversation,
  locale: NativeLocale,
  checkCurrent?: () => boolean
): Promise<systemShare.SharedData> {
  const baseDir = (context.cacheDir || context.filesDir) + '/' + SHARE_EXPORT_DIR;
  await ensureNativeDirectory(baseDir);
  void cleanupStaleShareExports(baseDir);

  const displayTitle = session.title.trim() || (locale === 'en-US' ? 'Nuwa Chat' : 'Nuwa 对话');
  const fileName = 'Nuwa-' + sanitizeShareFileName(displayTitle) + '-' + util.generateRandomUUID(true).slice(0, 8) + '.zip';
  const filePath = baseDir + '/' + fileName;
  await backup.exportSessionsToPath(context, [session], filePath, locale, undefined, checkCurrent);

  const messageCount = visibleMessages(session).length;
  const description = locale === 'en-US'
    ? `Nuwa chat · ${messageCount} ${messageCount === 1 ? 'message' : 'messages'}`
    : `Nuwa 对话 · 共 ${messageCount} 条消息`;

  return new systemShare.SharedData({
    utd: uniformTypeDescriptor.UniformDataType.ZIP_ARCHIVE,
    uri: fileUri.getUriFromPath(filePath),
    title: displayTitle,
    description: description,
    label: 'FILE',
  });
}

/** 将单条会话打包为 ZIP 并调起鸿蒙原生系统分享面板（支持华为分享、微信、QQ、中转站、保存到文件等）。 */
export async function shareSessionWithSystemPanel(
  context: common.UIAbilityContext,
  backup: NativeChatBackup,
  session: NativeConversation,
  locale: NativeLocale,
  checkCurrent?: () => boolean
): Promise<void> {
  const data = await buildSessionShareData(context, backup, session, locale, checkCurrent);
  const controller = new systemShare.ShareController(data);
  triggerNativeHaptic('light');
  await controller.show(context, {
    selectionMode: systemShare.SelectionMode.SINGLE,
    previewMode: systemShare.SharePreviewMode.DETAIL,
  });
}

/** 将一条或多条选中的会话导出为 ZIP 合集（按需加载 `unloaded` 正文，遇损坏会话快速失败）并调起系统分享面板。 */
export async function shareSessionsWithSystemPanel(
  context: common.UIAbilityContext,
  backup: NativeChatBackup,
  sessions: NativeConversation[],
  locale: NativeLocale,
  loadBody?: (id: string) => Promise<NativeConversation>,
  checkCurrent?: () => boolean
): Promise<void> {
  if (sessions.length === 1) {
    const row = sessions[0];
    const session = row.unloaded && loadBody ? await loadBody(row.id) : row;
    if (session.id !== row.id || session.unreadable || session.unloaded) {
      throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
    }
    await shareSessionWithSystemPanel(context, backup, session, locale, checkCurrent);
    return;
  }
  const baseDir = (context.cacheDir || context.filesDir) + '/' + SHARE_EXPORT_DIR;
  await ensureNativeDirectory(baseDir);
  void cleanupStaleShareExports(baseDir);

  const displayTitle = locale === 'en-US'
    ? `Nuwa Chats (${sessions.length})`
    : `Nuwa 对话合集（${sessions.length} 个）`;
  const fileName = 'Nuwa-Batch-' + sessions.length.toString() + '-' + util.generateRandomUUID(true).slice(0, 8) + '.zip';
  const filePath = baseDir + '/' + fileName;
  await backup.exportSessionsToPath(context, sessions, filePath, locale, loadBody, checkCurrent);

  const data = new systemShare.SharedData({
    utd: uniformTypeDescriptor.UniformDataType.ZIP_ARCHIVE,
    uri: fileUri.getUriFromPath(filePath),
    title: displayTitle,
    description: displayTitle,
    label: 'FILE',
  });
  const controller = new systemShare.ShareController(data);
  triggerNativeHaptic('light');
  await controller.show(context, {
    selectionMode: systemShare.SelectionMode.SINGLE,
    previewMode: systemShare.SharePreviewMode.DETAIL,
  });
}

async function writeFullBuffer(fd: number, buffer: ArrayBuffer): Promise<void> {
  let remaining = buffer;
  while (remaining.byteLength > 0) {
    const written = await fileIo.write(fd, remaining);
    if (written <= 0) {
      throw new Error('File write incomplete');
    }
    remaining = written >= remaining.byteLength ? new ArrayBuffer(0) : remaining.slice(written);
  }
}

/**
 * 将给定的 Markdown 文本导出为 `.md` 文件：支持通过系统分享面板发送（`viaShare === true`）或调起系统文件选择器保存到用户指定路径。
 */
export async function exportMarkdownDocument(
  context: common.UIAbilityContext,
  title: string,
  markdown: string,
  viaShare: boolean,
  locale: NativeLocale
): Promise<boolean> {
  const safeTitle = sanitizeShareFileName(title || (locale === 'en-US' ? 'Nuwa-Chat' : 'Nuwa-对话'));
  const fileName = safeTitle + '.md';
  const encoded = new util.TextEncoder().encodeInto(markdown);
  const fullBuf = encoded.buffer.slice(encoded.byteOffset, encoded.byteOffset + encoded.byteLength) as ArrayBuffer;

  if (viaShare) {
    const baseDir = (context.cacheDir || context.filesDir) + '/' + SHARE_EXPORT_DIR;
    await ensureNativeDirectory(baseDir);
    void cleanupStaleShareExports(baseDir);
    const tempPath = baseDir + '/Nuwa-' + util.generateRandomUUID(true).slice(0, 8) + '-' + fileName;
    const tempFile = await fileIo.open(tempPath,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      await writeFullBuffer(tempFile.fd, fullBuf);
      await fileIo.fsync(tempFile.fd);
    } catch (err) {
      await fileIo.close(tempFile).catch(() => {});
      await fileIo.unlink(tempPath).catch(() => {});
      throw err as Error;
    }
    await fileIo.close(tempFile);
    const data = new systemShare.SharedData({
      utd: uniformTypeDescriptor.UniformDataType.MARKDOWN,
      uri: fileUri.getUriFromPath(tempPath),
      title: safeTitle,
      description: fileName,
      label: 'FILE',
    });
    const controller = new systemShare.ShareController(data);
    triggerNativeHaptic('light');
    await controller.show(context, {
      selectionMode: systemShare.SelectionMode.SINGLE,
      previewMode: systemShare.SharePreviewMode.DETAIL,
    });
    return true;
  }

  const saveOpts = new picker.DocumentSaveOptions();
  saveOpts.newFileNames = [fileName];
  const selected = await new picker.DocumentViewPicker(context).save(saveOpts);
  if (!selected[0]) {
    return false;
  }
  const destFile = await fileIo.open(selected[0],
    fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
  try {
    await writeFullBuffer(destFile.fd, fullBuf);
    await fileIo.fsync(destFile.fd);
  } finally {
    await fileIo.close(destFile);
  }
  return true;
}

/**
 * 流式将一条或多条会话导出为 `.md` 文档（逐条按需加载 `unloaded` 会话体并分块写入，避免全量历史在内存中拼接巨型字符串）：
 * 支持通过系统分享面板发送（`viaShare === true`）或通过系统文件选择器保存到本地文件目录；`options` 透传给会话格式化函数（深度思考/发送时间导出选项），缺省为默认选项。
 */
export async function exportSessionsAsMarkdown(
  context: common.UIAbilityContext,
  sessions: NativeConversation[],
  viaShare: boolean,
  locale: NativeLocale,
  loadBody?: (id: string) => Promise<NativeConversation>,
  checkCurrent?: () => boolean,
  options: NativeMarkdownExportOptions = defaultNativeMarkdownExportOptions()
): Promise<boolean> {
  if (sessions.length === 0) return false;
  const isEn = locale === 'en-US';
  const baseTitle = sessions.length === 1
    ? (sessions[0].title.trim() || (isEn ? 'Nuwa-Chat' : 'Nuwa-对话'))
    : (isEn ? `Nuwa-Chats-${sessions.length}` : `Nuwa-对话合集-${sessions.length}`);
  const safeTitle = sanitizeShareFileName(baseTitle);
  const fileName = safeTitle + '.md';
  const encoder = new util.TextEncoder();

  const assertCurrent = (): void => {
    if (checkCurrent && !checkCurrent()) throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
  };
  const streamToFd = async (fd: number): Promise<void> => {
    let writtenCount = 0;
    for (let i = 0; i < sessions.length; i++) {
      assertCurrent();
      const row = sessions[i];
      const loaded = row.unloaded && loadBody ? await loadBody(row.id) : row;
      if (loaded.id !== row.id || loaded.unreadable || loaded.unloaded) {
        throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
      }
      const chunk = (writtenCount > 0 ? '\n---\n\n' : '') + formatNativeSessionAsMarkdown(loaded, locale, options);
      const encoded = encoder.encodeInto(chunk);
      const buf = encoded.buffer.slice(encoded.byteOffset, encoded.byteOffset + encoded.byteLength) as ArrayBuffer;
      await writeFullBuffer(fd, buf);
      writtenCount += 1;
    }
    await fileIo.fsync(fd);
  };

  // Avoid truncating a user document while a cold row can still fail or the catalog can change.
  const baseDir = (context.cacheDir || context.filesDir) + '/' + SHARE_EXPORT_DIR;
  await ensureNativeDirectory(baseDir);
  void cleanupStaleShareExports(baseDir);
  const tempPath = baseDir + '/Nuwa-' + util.generateRandomUUID(true).slice(0, 8) + '-' + fileName;
  let shared = false;
  try {
    const tempFile = await fileIo.open(tempPath,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      await streamToFd(tempFile.fd);
    } finally {
      await fileIo.close(tempFile);
    }
    assertCurrent();
    if (!viaShare) {
      const saveOpts = new picker.DocumentSaveOptions();
      saveOpts.newFileNames = [fileName];
      const selected = await new picker.DocumentViewPicker(context).save(saveOpts);
      if (!selected[0]) return false;
      await copyBackupFile(tempPath, selected[0], assertCurrent);
      return true;
    }
    const data = new systemShare.SharedData({
      utd: uniformTypeDescriptor.UniformDataType.MARKDOWN,
      uri: fileUri.getUriFromPath(tempPath),
      title: safeTitle,
      description: fileName,
      label: 'FILE',
    });
    const controller = new systemShare.ShareController(data);
    triggerNativeHaptic('light');
    await controller.show(context, {
      selectionMode: systemShare.SelectionMode.SINGLE,
      previewMode: systemShare.SharePreviewMode.DETAIL,
    });
    shared = true;
    return true;
  } finally {
    if (!shared) await fileIo.unlink(tempPath).catch(() => {});
  }
}

/** 近场分享协调器向宿主页面查询上下文、当前窗口 ID 及待分享活跃会话的回调接口。 */
export interface NativeProximityShareProvider {
  getContext: () => common.UIAbilityContext;
  getLocale: () => NativeLocale;
  getWindowId: () => number;
  prepareActiveSession: () => Promise<NativeConversation | null>;
  onSharedToast: (message: string) => void;
}

/**
 * 鸿蒙原生近场与空间分享生命周期协调器：
 * - 碰一碰分享（`knockShare`，API 12+）
 * - 隔空抓放传送（`gesturesShare`，API 20+）
 * - 碰一碰沙箱直传接收（`dataReceive`，API 20+）
 */
export class NativeProximityShareCoordinator {
  private readonly backup: NativeChatBackup;
  private readonly provider: NativeProximityShareProvider;
  private active: boolean = false;
  private gesturesRegistered: boolean = false;
  private receiveRegistered: boolean = false;
  private receiveCapability?: harmonyShare.RecvCapabilityRegistry;

  private readonly handleOutboundTarget = (target: harmonyShare.SharableTarget): void => {
    void this.shareToTarget(target);
  };

  private readonly handleInboundTarget = (target: harmonyShare.ReceivableTarget): void => {
    void this.receiveFromTarget(target);
  };

  constructor(backup: NativeChatBackup, provider: NativeProximityShareProvider) {
    this.backup = backup;
    this.provider = provider;
  }

  private async shareToTarget(target: harmonyShare.SharableTarget): Promise<void> {
    const locale = this.provider.getLocale();
    try {
      const session = await this.provider.prepareActiveSession();
      if (!session || visibleMessages(session).length === 0) {
        if (deviceInfo.sdkApiVersion >= 22) {
          await target.clarifyNonShare({
            message: locale === 'en-US'
              ? 'Open a conversation in Nuwa before tapping to share.'
              : '请先在 Nuwa 中打开一段对话，再碰一碰或隔空分享。',
          }).catch(() => {});
        } else if (deviceInfo.sdkApiVersion >= 15) {
          await target.reject(harmonyShare.SharableErrorCode.NO_CONTENT_ERROR).catch(() => {});
        }
        return;
      }
      const data = await buildSessionShareData(this.provider.getContext(), this.backup, session, locale);
      await target.share(data);
      triggerNativeHaptic('medium');
    } catch {
      if (deviceInfo.sdkApiVersion >= 15) {
        await target.reject(harmonyShare.SharableErrorCode.NO_CONTENT_ERROR).catch(() => {});
      }
    }
  }

  private async receiveFromTarget(target: harmonyShare.ReceivableTarget): Promise<void> {
    let dir = '';
    let handedOff = false;
    try {
      const context = this.provider.getContext();
      dir = await newKnockInbox(context);
      const locale = this.provider.getLocale();
      await target.receive(fileUri.getUriFromPath(dir), {
        onDataReceived: (sharedData: systemShare.SharedData): void => {
          const parsed = collectSharedRecords(sharedData, 'knock', context.abilityInfo.bundleName, dir);
          if (parsed) {
            handedOff = true;
            publishIncomingSharePayload(parsed);
            triggerNativeHaptic('medium');
          } else if (!handedOff) {
            void releaseShareInbox(dir);
          }
        },
        onResult: (code: harmonyShare.ShareResultCode): void => {
          if (code === harmonyShare.ShareResultCode.SHARE_SUCCESS) {
            this.provider.onSharedToast(locale === 'en-US' ? 'Received via Harmony Share' : '已通过碰一碰接收内容');
          } else if (!handedOff) {
            void releaseShareInbox(dir);
          }
        },
      });
    } catch {
      if (!handedOff) await releaseShareInbox(dir);
      await target.reject(harmonyShare.ReceivableErrorCode.NO_RECEIVABLE_ERROR).catch(() => {});
    }
  }

  register(): void {
    if (this.active) return;
    this.active = true;
    try {
      harmonyShare.on('knockShare', this.handleOutboundTarget);
    } catch {
      // Simulator or device without NFC/HarmonyShare hardware.
    }
    if (deviceInfo.sdkApiVersion >= 20) {
      try {
        harmonyShare.on('gesturesShare', this.handleOutboundTarget);
        this.gesturesRegistered = true;
      } catch {
        this.gesturesRegistered = false;
      }
      const windowId = this.provider.getWindowId();
      if (windowId > 0) {
        try {
          const capability: harmonyShare.RecvCapabilityRegistry = {
            windowId: windowId,
            capabilities: [
              { utd: uniformTypeDescriptor.UniformDataType.ZIP_ARCHIVE, maxSupportedCount: 1 },
              { utd: 'com.rankchord.nuwa.session', maxSupportedCount: 1 },
              { utd: uniformTypeDescriptor.UniformDataType.IMAGE, maxSupportedCount: 20 },
              { utd: uniformTypeDescriptor.UniformDataType.FILE, maxSupportedCount: 10 },
            ],
          };
          harmonyShare.on('dataReceive', capability, this.handleInboundTarget);
          this.receiveCapability = capability;
          this.receiveRegistered = true;
        } catch {
          this.receiveRegistered = false;
          this.receiveCapability = undefined;
        }
      }
    }
  }

  unregister(): void {
    if (!this.active) return;
    this.active = false;
    try {
      harmonyShare.off('knockShare', this.handleOutboundTarget);
    } catch {
      // Ignore unregister errors.
    }
    if (this.gesturesRegistered) {
      this.gesturesRegistered = false;
      try {
        harmonyShare.off('gesturesShare', this.handleOutboundTarget);
      } catch {
        // Ignore unregister errors.
      }
    }
    if (this.receiveRegistered && this.receiveCapability) {
      this.receiveRegistered = false;
      const capability = this.receiveCapability;
      this.receiveCapability = undefined;
      try {
        harmonyShare.off('dataReceive', capability, this.handleInboundTarget);
      } catch {
        // Ignore unregister errors.
      }
    }
  }
}

function detectCollaborationExtension(bytes: Uint8Array, bufferType: string): string {
  if (bytes.length >= 4) {
    if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4E && bytes[3] === 0x47) return '.png';
    if (bytes[0] === 0xFF && bytes[1] === 0xD8 && bytes[2] === 0xFF) return '.jpg';
    if (bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x38) return '.gif';
    if (bytes.length >= 12 && bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
      bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) {
      return '.webp';
    }
    if (bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 && bytes[3] === 0x46) return '.pdf';
  }
  return bufferType.includes('pdf') ? '.pdf' : '.jpg';
}

/** 跨设备协同拍照/扫描落盘后的本地沙箱文件 URI 与绝对路径。 */
export interface NativeCollaborationFile {
  uri: string;
  path: string;
}

/**
 * 根据魔数嗅探跨设备协同回传的媒体二进制缓冲区格式（PNG/JPG/GIF/WEBP/PDF），原子落盘至受管收件箱并返回其文件 URI。
 */
export async function saveCollaborationBufferToUri(
  context: common.UIAbilityContext,
  bufferType: string,
  buffer: ArrayBuffer
): Promise<NativeCollaborationFile> {
  if (!buffer || buffer.byteLength <= 0) {
    throw new Error('Empty collaboration media buffer');
  }
  const path = await newCollaborationFile(context, detectCollaborationExtension(new Uint8Array(buffer), bufferType));
  try {
    const file = await fileIo.open(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      await writeFullBuffer(file.fd, buffer);
      await fileIo.fsync(file.fd);
    } finally {
      await fileIo.close(file);
    }
    return { uri: fileUri.getUriFromPath(path), path: path };
  } catch (error) {
    await releaseShareInbox(path);
    throw error as Error;
  }
}
