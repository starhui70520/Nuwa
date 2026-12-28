/**
 * 模块职责：对接 HarmonyOS NetStack `requestInStream` 乱序/分段回调的流式 HTTP 生命周期状态机，统一协调响应头解析、首包前缓冲、SSE 协议帧喂入、错误体截断保护与幂等收尾。
 * 调用链与依赖：上游由 `NativeChatClient` 在发起单次流式模型请求时实例化并绑定至 `headersReceive`/`dataReceive`/完成回调；下游依赖 `./NativeReplyStream` 与 `@kit.ArkTS`。
 * 核心约束：
 * 1. 兼容 NetStack 不同系统版本将状态行作为键名或 `Status-Line` 字段传入的特性，忽略 `1xx` 与代理 `Connection established` 中间响应头，且一旦记录 `>= 500` 网关错误绝不被后续状态覆盖为可重放的 4xx。
 * 2. 在响应头到达前最多缓冲 `MAX_BYTES_AWAITING_HEADERS`（1 MiB）数据块；错误响应体最多采集 `MAX_ERROR_BODY_BYTES`（8 KiB），一旦发生截断（`errorTruncated`）则拒绝解析局部 JSON 错误消息，防止掩盖真实失败原因。
 * 3. `close()` 必须严格单次幂等，在通知观察者前先行置位 `this.closed = true` 并清空待决缓冲，拦截销毁底层连接时同步重入的迟到回调；同时检测疑似残余 `data:`/`event:` 帧标记 `receivedEvent` 以禁止危险重试。
 */
import { util } from '@kit.ArkTS';
import {
  NativeModelErrorKind, NativeReplyOutcome, NativeReplyStream, NativeReplyStreamError, ReplyDeltaCallback,
} from './NativeReplyStream';

const MAX_ERROR_BODY_BYTES: number = 8192;
const MAX_BYTES_AWAITING_HEADERS: number = 1024 * 1024;

interface HttpErrorDetail {
  code?: string;
  message?: string;
}

interface HttpErrorBody {
  error?: HttpErrorDetail;
  message?: string;
}

function httpErrorMessage(bytes: Uint8Array, fallback: string): string {
  const response = util.TextDecoder.create('utf-8').decodeToString(bytes).trim();
  try {
    const parsed: Object = JSON.parse(response) as Object;
    // Multiple validation failures do not provide one unambiguous retry instruction.
    if (Array.isArray(parsed) && parsed.length !== 1) return fallback;
    const body: HttpErrorBody | undefined = Array.isArray(parsed)
      ? (parsed as HttpErrorBody[])[0]
      : (parsed as HttpErrorBody);
    const message = body?.error?.message ?? body?.message;
    const code = body?.error?.code;
    if (typeof code === 'string' && /^(?:insufficient_quota|insufficient_balance|model_not_available|model_not_found)$/i.test(code)) {
      return code + (typeof message === 'string' ? ' ' + message : '');
    }
    if (typeof message === 'string' && message.trim()) {
      return message;
    }
  } catch {
    // Plain text error bodies from compatible providers are meaningful as well.
  }
  return response || fallback;
}

function successfulStatus(status: number): boolean {
  return status >= 200 && status < 300;
}

interface StreamResponseHead {
  status: number;
  stream: boolean;
  interim: boolean;
}

function streamResponseHead(header: Object): StreamResponseHead {
  const fields = header as Record<string, string>;
  let status = 0;
  let stream = false;
  let interim = false;
  for (const key of Object.keys(fields)) {
    const name = key.toLowerCase();
    if (name === 'content-type') {
      stream = typeof fields[key] === 'string' && fields[key].split(';')[0].trim().toLowerCase() === 'text/event-stream';
      continue;
    }
    // NetStack inserts the HTTP status line as a key. Some versions report it as Status-Line instead.
    const line = name === 'status-line' ? fields[key] : key;
    const match = /^HTTP\/[\d.]+\s+(\d{3})\b/i.exec(line);
    if (!match) continue;
    const code = Number(match[1]);
    if (code < 200 || /\bconnection established\b/i.test(line)) {
      interim = true;
    } else {
      status = code;
    }
  }
  return { status, stream, interim: interim && !status };
}

/** 流式传输层或协议层失败详情，携带是否已收到正文/SSE 事件以供上层兼容性状态机判断是否允许重试。 */
export interface NativeStreamFailure {
  kind: NativeModelErrorKind;
  message: string;
  status: number;
  receivedContent: boolean;
  receivedEvent: boolean;
  notSent?: boolean;
  replayUnsafe?: boolean;
}

/** 单次流式模型请求的增量输出、原始事件、标题推送与终态关闭观察者接口。 */
export interface NativeStreamObserver {
  onDelta: ReplyDeltaCallback;
  onEvent?: (data: string, outcome: NativeReplyOutcome) => void;
  onTitle?: (title: string) => void;
  onClose: (outcome: NativeReplyOutcome, failure?: NativeStreamFailure) => void;
}

/**
 * 按 NetStack 回调时序接收单次请求的响应头、字节流与传输结束信号的生命周期管理器。
 */
export class NativeStreamLifecycle {
  private readonly observer: NativeStreamObserver;
  private readonly parser: NativeReplyStream;
  private head?: StreamResponseHead;
  private streamError?: NativeReplyStreamError;
  private closed: boolean = false;
  private readonly errorBody: Uint8Array = new Uint8Array(MAX_ERROR_BODY_BYTES);
  private errorLength: number = 0;
  private errorTruncated: boolean = false;
  private replayUnsafe: boolean = false;
  private pendingChunks: ArrayBuffer[] = [];
  private pendingBytes: number = 0;
  private overflowed: boolean = false;

  constructor(protocol: 'openai' | 'anthropic' | 'gemini', observer: NativeStreamObserver) {
    this.observer = observer;
    // The first callback can cancel the request even while parsing a single multi-event buffer.
    this.parser = new NativeReplyStream((content: string, reasoning: string, outcome?: NativeReplyOutcome): void => {
      if (this.closed) return;
      if (outcome) observer.onDelta(content, reasoning, outcome);
      else observer.onDelta(content, reasoning);
    }, protocol, (data: string, outcome: NativeReplyOutcome): void => {
      if (!this.closed) observer.onEvent?.(data, outcome);
    }, (title: string): void => {
      if (!this.closed) observer.onTitle?.(title);
    });
  }

  /** 处理响应头回调：跳过 `1xx`/代理隧道中间头，确认最终状态与 `text/event-stream` 类型后排空首包前暂存分片。 */
  headers(headers: Object): void {
    if (this.closed || !headers || typeof headers !== 'object' || Array.isArray(headers)) return;
    const head = streamResponseHead(headers);
    if (head.interim) return;
    if (this.head?.status && head.status && this.head.status !== head.status) this.replayUnsafe = true;
    if ((this.head?.status ?? 0) >= 500) return;
    this.head = head;
    if (head.stream && this.overflowed) {
      this.streamError = new NativeReplyStreamError('protocol', '无法读取模型回复');
    }
    const pending = this.pendingChunks;
    this.pendingChunks = [];
    this.pendingBytes = 0;
    for (const bytes of pending) {
      if (this.closed || this.streamError) break;
      this.consume(bytes);
    }
  }

  /** 接收流式字节分片：前 8 KiB 同步镜像至错误诊断缓冲，响应头已就绪时立即送入协议解析器，否则做有界暂存。 */
  data(bytes: ArrayBuffer): void {
    if (this.closed || bytes.byteLength === 0) return;
    const copied = Math.min(MAX_ERROR_BODY_BYTES - this.errorLength, bytes.byteLength);
    if (copied < bytes.byteLength) this.errorTruncated = true;
    if (copied > 0) {
      this.errorBody.set(new Uint8Array(bytes, 0, copied), this.errorLength);
      this.errorLength += copied;
    }
    if (this.head) {
      this.consume(bytes);
    } else if (!this.overflowed) {
      this.pendingBytes += bytes.byteLength;
      if (this.pendingBytes <= MAX_BYTES_AWAITING_HEADERS) {
        this.pendingChunks.push(bytes);
      } else {
        this.overflowed = true;
        this.pendingChunks = [];
      }
    }
  }

  /** 处理流式传输正常返回的状态码，按网关 5xx 优先规则判定 HTTP 错误、非流式响应或冲刷解析器尾部状态。 */
  finish(status: number): void {
    if (this.closed) return;
    const reported = this.head?.status ?? 0;
    if (reported && reported !== status) this.replayUnsafe = true;
    // A conflicting success or validation status cannot make a gateway failure eligible for replay.
    if (reported >= 500 || status >= 500) {
      this.failHttp(reported >= 500 ? reported : status);
    } else if (!successfulStatus(status)) {
      this.failHttp(status);
    } else if (reported && !successfulStatus(reported)) {
      this.failHttp(reported);
    } else if (!this.head?.stream) {
      this.fail('protocol', this.errorMessage('服务器未返回流式回复'), status);
    } else if (this.streamError) {
      this.fail(this.streamError.kind, this.streamError.message, status);
    } else {
      try {
        this.parser.end();
      } catch (error) {
        const message = error instanceof Error ? error.message : '无法读取模型回复';
        const kind = error instanceof NativeReplyStreamError ? error.kind : 'protocol';
        this.fail(kind, message, status);
        return;
      }
      this.close();
    }
  }

  /** 处理底层传输异常断开：若解析器已收到协议终止帧（如 `[DONE]` 后对端 RST）则视为正常关闭，否则分类上报错误。 */
  disconnect(code: number, message: string): void {
    if (this.closed) return;
    const status = this.head?.status ?? 0;
    // An interrupted HTTP exchange is never proof that the model did not process the request.
    if (this.head || this.errorLength > 0) this.replayUnsafe = true;
    if (status !== 0 && !successfulStatus(status)) {
      this.failHttp(status);
    } else if (this.streamError) {
      this.fail(this.streamError.kind, this.streamError.message, status);
    } else if (this.head?.stream && this.parser.completed()) {
      // NetStack can report a socket reset after the terminal frame.
      this.close();
    } else if (this.head) {
      this.fail('protocol', message || '无法读取模型回复', status);
    } else {
      // NetStack only proves that no HTTP body reached the server for DNS / connect failures.
      this.fail('network', `无法连接模型服务 (${code})`, 0,
        !this.errorLength && (code === 2300006 || code === 2300007));
    }
  }

  /** 标记底层请求在建连或启动阶段即告失败。 */
  failedToStart(code: number = 0): void {
    this.fail('network', '无法发起模型请求', 0,
      !this.head && !this.errorLength && (code === 2300006 || code === 2300007));
  }

  /** 主动取消流读取并触发单次关闭通知。 */
  cancel(): void {
    this.close();
  }

  private consume(bytes: ArrayBuffer): void {
    const head = this.head;
    if (!head?.stream || this.streamError || (head.status !== 0 && !successfulStatus(head.status))) return;
    try {
      this.parser.push(bytes);
    } catch (error) {
      this.streamError = error instanceof NativeReplyStreamError ? error :
        new NativeReplyStreamError('protocol', error instanceof Error ? error.message : '无法读取模型回复');
      if (successfulStatus(head.status)) this.fail(this.streamError.kind, this.streamError.message, head.status);
      return;
    }
    if (this.parser.completed() && successfulStatus(head.status)) this.close();
  }

  private errorMessage(fallback: string): string {
    // A truncated prefix could hide another invalid attachment or an earlier response frame.
    if (this.errorTruncated) return fallback;
    return httpErrorMessage(this.errorBody.subarray(0, this.errorLength), fallback);
  }

  private failHttp(status: number): void {
    // Never infer permission to resend from a prefix or from a body mixing generated output and an error.
    const raw = util.TextDecoder.create('utf-8').decodeToString(this.errorBody.subarray(0, this.errorLength)).trim();
    if (this.errorTruncated || /^\s*(?:data|event):/m.test(raw) ||
      /"(?:choices|candidates|usage|tool_calls|reasoning_content|thinking|output_text)"\s*:/i.test(raw)) {
      this.replayUnsafe = true;
    }
    if (raw.startsWith('[')) {
      try {
        const errors = JSON.parse(raw) as HttpErrorBody[];
        if (!Array.isArray(errors) || errors.length !== 1) this.replayUnsafe = true;
      } catch {
        this.replayUnsafe = true;
      }
    }
    this.fail('http', this.errorMessage(`服务端请求失败 (HTTP ${status})`), status);
  }

  private fail(kind: NativeModelErrorKind, message: string, status: number, notSent: boolean = false): void {
    this.close({
      kind, message, status, notSent, replayUnsafe: this.replayUnsafe,
      receivedContent: this.parser.receivedContent,
      receivedEvent: this.parser.receivedEvent || /^(?:data|event):/m.test(message),
    });
  }

  private close(failure?: NativeStreamFailure): void {
    if (this.closed) return;
    // Mark the response closed before transport destruction can trigger a late callback.
    this.closed = true;
    this.pendingChunks = [];
    this.observer.onClose(this.parser.currentOutcome(), failure);
  }
}
