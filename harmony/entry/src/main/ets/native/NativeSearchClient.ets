import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import type { NativeChatSource } from './NativeChatSources';
import {
  NATIVE_SEARCH_BYTE_LIMIT, NativeQueryTool, NativeSearchCredential, nativeSearchRequest, parseNativeSearchResults,
} from './NativeSearchTools';

/** A single use, cancellable request. RCP supports disabling redirects at the app's minimum API level. */
export class NativeSearchClient implements NativeQueryTool {
  private readonly credential: NativeSearchCredential;
  private session?: rcp.Session;
  private stopped: boolean = false;
  private started: boolean = false;

  constructor(credential: NativeSearchCredential) {
    this.credential = credential;
  }

  cancel(): void {
    this.stopped = true;
    try {
      this.session?.cancel();
    } catch {
      // A completed session no longer has outstanding requests.
    }
  }

  async run(query: string): Promise<NativeChatSource[]> {
    if (this.stopped || this.started) throw new Error('cancelled');
    this.started = true;
    if (!canIUse('SystemCapability.Collaboration.RemoteCommunication')) throw new Error('network');
    const route = nativeSearchRequest(this.credential, query);
    const receive = new Uint8Array(NATIVE_SEARCH_BYTE_LIMIT);
    let size = 0;
    let oversize = false;
    let status = 0;
    try {
      const request = new rcp.Request(route.endpoint, route.method, route.headers, route.body);
      request.destination = (chunk: ArrayBuffer): void => {
        if (oversize || this.stopped) return;
        if (size + chunk.byteLength > receive.byteLength) {
          oversize = true;
          this.cancel();
          return;
        }
        receive.set(new Uint8Array(chunk), size);
        size += chunk.byteLength;
      };
      this.session = rcp.createSession({ requestConfiguration: {
        transfer: { autoRedirect: false, timeout: { connectMs: 10000, inactivityMs: 15000, transferMs: 15000 } },
      } });
      const response = await this.session.fetch(request);
      status = response.statusCode;
    } catch (error) {
      if (oversize) throw new Error('oversize');
      if (this.stopped) throw new Error('cancelled');
      throw new Error((error as BusinessError).code === 1007900028 ? 'timeout' : 'network');
    } finally {
      try {
        this.session?.close();
      } catch {
        // Cancellation may already have closed the session.
      }
      this.session = undefined;
    }
    if (oversize) throw new Error('oversize');
    if (this.stopped) throw new Error('cancelled');
    if (status >= 300 && status < 400) throw new Error('redirect');
    if (status === 401 || status === 403) throw new Error('configuration');
    if (status === 402 || status === 429) throw new Error('quota');
    if (status < 200 || status >= 300) throw new Error('network');
    try {
      const text = util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(receive.subarray(0, size));
      return parseNativeSearchResults(text, this.credential);
    } catch (error) {
      // Never show parser errors, server text, the URL or HTTP headers in notices or logs.
      throw new Error((error as Error).message === 'empty' ? 'empty' : 'format');
    }
  }
}
