/**
 * 模块职责：实现仅绑定在 `127.0.0.1` 随机高端口上的极简一次性 HTTP/1.1 OAuth2 PKCE 本地回环回调监听服务器（`NativeOAuthLoopbackServer`）。
 * 调用链与依赖：上游由系统浏览器模式下的 `NativeDeepSeekAccountController` 登录流程启动与关闭；下游依赖 `@kit.NetworkKit` `socket.TCPSocketServer`。
 * 核心约束：
 * 1. 攻击面最小化：严格限定监听与远端连入地址均为 `127.0.0.1`，并发连接上限 4 个、单连接超时 5s、总授权超时 180s、请求头上限 8 KiB 纯可打印 ASCII；强校验 `Host` 头精确匹配且禁止非零 `Content-Length` 与 `Transfer-Encoding` 防请求走私。
 * 2. 严格响应安全头：返回的静态双语结果页附带 `Content-Security-Policy: default-src 'none'`、`Cache-Control: no-store` 与 `X-Content-Type-Options: nosniff`；无关噪声请求（如浏览器图标探测）返回 400 但不消耗当前 PKCE 监听会话。有效回调先标记 `handled` 再同步调用 `onCallback`，这样回调里立刻 `stop()` 仍会等响应写完。
 */
import { socket } from '@kit.NetworkKit';

const LOOPBACK_HOST = '127.0.0.1';
const CALLBACK_PATH = '/oauth/callback';
const MAX_REQUEST_BYTES = 8 * 1024;
const MAX_OPEN_CONNECTIONS = 4;
const CONNECTION_TIMEOUT_MS = 5_000;
const AUTHORIZATION_TIMEOUT_MS = 180_000;

interface LoopbackClient {
  connection: socket.TCPSocketConnection;
  text: string;
  timer: number;
  handled: boolean;
  accepted: boolean;
  draining?: boolean;
}

/** 本地回环回调校验结果：已接收有效授权码、用户拒绝授权、或非预期的无效请求。 */
export type NativeOAuthCallbackResult = 'received' | 'declined' | 'invalid';
/** 回环监听服务非正常结束原因：等待授权超时或底层套接字异常。 */
export type NativeOAuthLoopbackEndReason = 'timeout' | 'unavailable';

function callbackFromRequest(request: string, authority: string): string | undefined {
  const end = request.indexOf('\r\n\r\n');
  if (end < 0 || end + 4 !== request.length) return undefined;
  const lines = request.slice(0, end).split('\r\n');
  if (lines.some((line: string): boolean => /[\r\n]/.test(line))) return undefined;
  const target = /^GET (\/oauth\/callback\?[\x21-\x7e]+) HTTP\/1\.[01]$/.exec(lines[0])?.[1];
  if (!target || /[#\\]|%(?![a-f0-9]{2})/i.test(target)) return undefined;

  let hasHost = false;
  let hasContentLength = false;
  for (let index = 1; index < lines.length; index++) {
    const field = /^([a-z0-9-]+):([\t\x20-\x7e]*)$/i.exec(lines[index]);
    if (!field) return undefined;
    const name = field[1].toLowerCase();
    const value = field[2].trim();
    if (name === 'host') {
      if (hasHost || value !== authority) return undefined;
      hasHost = true;
    } else if (name === 'content-length') {
      if (hasContentLength || value !== '0') return undefined;
      hasContentLength = true;
    } else if (name === 'transfer-encoding') {
      return undefined;
    }
  }
  return hasHost ? 'http://' + authority + target : undefined;
}

function responseText(result: NativeOAuthCallbackResult): string {
  const accepted = result === 'received';
  const title = accepted ? 'Authorization received' :
    result === 'declined' ? 'Authorization canceled' : 'Invalid authorization callback';
  const text = accepted ? 'Return to Nuwa to finish signing in.' : 'This request did not complete authorization.';
  const chinese = accepted ? '&#24050;&#25910;&#21040;&#25480;&#26435;&#65292;&#35831;&#36820;&#22238; Nuwa&#12290;' :
    result === 'declined' ? '&#24050;&#21462;&#28040;&#25480;&#26435;&#12290;' : '&#25480;&#26435;&#22238;&#35843;&#26080;&#25928;&#12290;';
  // The page is ASCII so its byte length is exact even with the translated text.
  const body = '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" ' +
    'content="width=device-width,initial-scale=1"><title>Nuwa</title><h1>' + title + '</h1><p>' + text +
    '</p><p lang="zh-CN">' + chinese + '</p></html>';
  return (accepted ? 'HTTP/1.1 200 OK' : result === 'declined' ? 'HTTP/1.1 403 Forbidden' : 'HTTP/1.1 400 Bad Request') +
    '\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nPragma: no-cache' +
    '\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n' +
    "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n" +
    'Connection: close\r\nContent-Length: ' + body.length.toString() + '\r\n\r\n' + body;
}

function closeListener(listener: socket.TCPSocketServer): void {
  try {
    void listener.close().catch(() => {});
  } catch {
    // A failed bind can leave no listener to close.
  }
}

function closeConnection(connection: socket.TCPSocketConnection): void {
  try {
    void connection.close().catch(() => {});
  } catch {
    // A connection may close before its queued events are delivered.
  }
}

/**
 * 仅在单次内存态 PKCE 浏览器登录尝试期间存活的本地回环 HTTP 回调监听器。
 */
export class NativeOAuthLoopbackServer {
  private listener?: socket.TCPSocketServer;
  private readonly clients = new Map<number, LoopbackClient>();
  private timeout: number = -1;
  private expiresAt: number = 0;
  private accepted: boolean = false;

  /**
   * 绑定 `127.0.0.1` 动态空闲端口并开始等待浏览器重定向回调，返回形如 `http://127.0.0.1:<port>/oauth/callback` 的完整回调 URL。
   * 收到合法同意或拒绝回调后自动消费并关闭本次监听器；无关请求仅返回 400 而不终止监听。
   */
  async start(onCallback: (url: string) => NativeOAuthCallbackResult, onEnd?: (reason: NativeOAuthLoopbackEndReason) => void): Promise<string> {
    this.stop();
    const listener = socket.constructTCPSocketServerInstance();
    this.listener = listener;
    try {
      await listener.listen({ address: LOOPBACK_HOST, family: 1, port: 0 });
      if (this.listener !== listener) throw new Error('Authorization callback canceled');
      const bound = await listener.getLocalAddress();
      const port = bound.port ?? 0;
      if (this.listener !== listener || bound.address !== LOOPBACK_HOST || !Number.isSafeInteger(port) ||
        port < 1 || port > 65535) {
        throw new Error('Unable to bind the authorization callback to loopback');
      }
      const authority = LOOPBACK_HOST + ':' + port.toString();
      this.expiresAt = Date.now() + AUTHORIZATION_TIMEOUT_MS;
      listener.on('connect', (connection: socket.TCPSocketConnection): void => {
        this.acceptConnection(connection, listener, authority, onCallback, onEnd);
      });
      listener.on('error', (): void => { this.end(listener, 'unavailable', onEnd); });
      this.timeout = setTimeout((): void => { this.end(listener, 'timeout', onEnd); }, AUTHORIZATION_TIMEOUT_MS);
      return 'http://' + authority + CALLBACK_PATH;
    } catch (error) {
      if (this.listener === listener) {
        this.stop();
      } else {
        // A pending bind can complete after stop() first tried to close it.
        closeListener(listener);
      }
      throw error as Error;
    }
  }

  /** 停止监听并清理所有打开的连接与超时定时器。 */
  stop(): void {
    const listener = this.listener;
    this.listener = undefined;
    this.accepted = false;
    this.expiresAt = 0;
    if (this.timeout >= 0) clearTimeout(this.timeout);
    this.timeout = -1;
    let draining = false;
    for (const client of this.clients.values()) {
      if (client.handled && client.accepted) {
        // The page may reset this attempt as soon as the provider returns a
        // denial. Finish the HTTP response first, bounded by the client timer.
        client.draining = true;
        draining = true;
        continue;
      }
      clearTimeout(client.timer);
      closeConnection(client.connection);
    }
    this.clients.clear();
    if (listener && !draining) closeListener(listener);
  }

  private end(listener: socket.TCPSocketServer, reason: NativeOAuthLoopbackEndReason,
    onEnd?: (reason: NativeOAuthLoopbackEndReason) => void): void {
    if (this.listener !== listener) return;
    const accepted = this.accepted;
    this.stop();
    if (!accepted && onEnd) onEnd(reason);
  }

  private acceptConnection(connection: socket.TCPSocketConnection, listener: socket.TCPSocketServer, authority: string,
    onCallback: (url: string) => NativeOAuthCallbackResult, onEnd?: (reason: NativeOAuthLoopbackEndReason) => void): void {
    if (this.listener !== listener || this.accepted || this.clients.size >= MAX_OPEN_CONNECTIONS) {
      closeConnection(connection);
      return;
    }
    const client: LoopbackClient = { connection, text: '', timer: -1, handled: false, accepted: false };
    this.clients.set(connection.clientId, client);
    client.timer = setTimeout((): void => { this.finishConnection(client, listener); }, CONNECTION_TIMEOUT_MS);
    try {
      connection.on('close', (): void => { this.finishConnection(client, listener, false); });
      connection.on('error', (): void => { this.finishConnection(client, listener); });
      connection.on('message', (info: socket.SocketMessageInfo): void => {
        if (!client.handled && this.listener === listener && !this.accepted) {
          this.receive(client, listener, authority, info, onCallback, onEnd);
        }
      });
    } catch {
      this.finishConnection(client, listener);
    }
  }

  private receive(client: LoopbackClient, listener: socket.TCPSocketServer, authority: string, info: socket.SocketMessageInfo,
    onCallback: (url: string) => NativeOAuthCallbackResult, onEnd?: (reason: NativeOAuthLoopbackEndReason) => void): void {
    if (Date.now() >= this.expiresAt) {
      this.end(listener, 'timeout', onEnd);
      return;
    }
    try {
      if (info.remoteInfo.address !== LOOPBACK_HOST || info.message.byteLength > MAX_REQUEST_BYTES - client.text.length) {
        this.respond(client, listener, 'invalid');
        return;
      }
      for (const octet of new Uint8Array(info.message)) {
        if (octet !== 9 && octet !== 10 && octet !== 13 && (octet < 32 || octet > 126)) {
          this.respond(client, listener, 'invalid');
          return;
        }
        client.text += String.fromCharCode(octet);
      }
      if (!client.text.includes('\r\n\r\n')) return;
      const target = callbackFromRequest(client.text, authority);
      client.text = '';
      if (!target) {
        this.respond(client, listener, 'invalid');
        return;
      }
      if (client.handled || this.listener !== listener) return;
      client.handled = true;
      client.accepted = true;
      this.accepted = true;
      const result = onCallback(target);
      client.accepted = result !== 'invalid';
      this.accepted = client.accepted;
      this.writeOauthResponse(client, listener, result);
    } catch {
      this.respond(client, listener, 'invalid');
    }
  }

  private respond(client: LoopbackClient, listener: socket.TCPSocketServer, result: NativeOAuthCallbackResult): void {
    if (client.handled || this.listener !== listener) return;
    client.handled = true;
    client.accepted = result !== 'invalid';
    this.accepted = client.accepted;
    this.writeOauthResponse(client, listener, result);
  }

  private writeOauthResponse(client: LoopbackClient, listener: socket.TCPSocketServer, result: NativeOAuthCallbackResult): void {
    try {
      void client.connection.send({ data: responseText(result) }).catch(() => {}).finally((): void => {
        this.finishConnection(client, listener);
      });
    } catch {
      this.finishConnection(client, listener);
    }
  }

  private finishConnection(client: LoopbackClient, listener: socket.TCPSocketServer, close: boolean = true): void {
    if (client.draining) {
      client.draining = false;
      clearTimeout(client.timer);
      client.text = '';
      if (close) closeConnection(client.connection);
      closeListener(listener);
      return;
    }
    const key = client.connection.clientId;
    if (this.clients.get(key) !== client) return;
    this.clients.delete(key);
    clearTimeout(client.timer);
    client.text = '';
    if (close) closeConnection(client.connection);
    if (client.accepted && this.listener === listener) this.stop();
  }
}
