/**
 * 模块职责：承载全局共享的 1x1 隐藏离线 KaTeX 数学公式渲染 WebView 宿主组件（`NativeMathRendererHost`）。
 * 调用链与依赖：上游由聊天主界面根布局挂载；下游将世代挂载回调与 `runJavaScript` 执行器注入 `NativeMathRenderSession.ets`，通过 `@kit.ArkWeb` 加载 `resource://rawfile/math/index.html`。
 * 核心约束：
 * 1. 按需惰性挂载与世代重建：初始 `epoch = -1` 不创建任何 WebView，仅当队列收到公式任务（`epoch > 0`）时才实例化新的 `WebviewController` 与无痕 `Web`，超时或崩溃时递增 `epoch` 彻底销毁重建避免死锁。
 * 2. 强隔离离线沙箱：开启 `blockNetwork(true)`、`fileAccess(false)`、`domStorageAccess(false)`，`onInterceptRequest` 严格白名单仅放行内置 `math/` 脚本与 `data:font/woff2;base64,` 内联字体，其余请求一律返回 403。
 */
import { webview } from '@kit.ArkWeb';
import { NativeMathRenderSession } from './NativeMathRenderSession';

const MATH_ROOT = 'resource://rawfile/math/';
const MATH_PAGE = MATH_ROOT + 'index.html';

/**
 * 全局隐藏离线数学公式光栅化 WebView 宿主组件。
 */
@Component
export struct NativeMathRendererHost {
  @State private epoch: number = -1;
  private controller: webview.WebviewController = new webview.WebviewController();
  private readonly session: NativeMathRenderSession = new NativeMathRenderSession((epoch: number): void => {
    if (epoch > 0) this.controller = new webview.WebviewController();
    this.epoch = epoch;
  }, (script: string): Promise<string> => this.controller.runJavaScript(script));

  aboutToAppear(): void {
    this.session.start();
  }

  aboutToDisappear(): void {
    this.session.stop();
  }

  private rejectResource(target: string): WebResourceResponse | null {
    if (target === MATH_PAGE || target === MATH_ROOT + 'render.js' || target === MATH_ROOT + 'fonts.js' ||
      target === MATH_ROOT + 'katex.min.js' || target === MATH_ROOT + 'mhchem.min.js' ||
      target.startsWith('data:font/woff2;base64,')) {
      return null;
    }
    const response = new WebResourceResponse();
    response.setResponseCode(403);
    response.setReasonMessage('Forbidden');
    response.setResponseMimeType('text/plain');
    response.setResponseData('');
    return response;
  }

  build() {
    Stack() {
      if (this.epoch > 0) {
        ForEach([this.epoch], (epoch: number) => {
          Web({ src: MATH_PAGE, controller: this.controller, incognitoMode: true })
            .width(1).height(1)
            .backgroundColor(Color.Transparent)
            .focusable(false)
            .zoomAccess(false)
            .javaScriptAccess(true)
            .fileAccess(false)
            .domStorageAccess(false)
            .databaseAccess(false)
            .allowWindowOpenMethod(false)
            .blockNetwork(true)
            .onlineImageAccess(false)
            .imageAccess(false)
            .mixedMode(MixedMode.None)
            .onLoadIntercept((event: OnLoadInterceptEvent): boolean =>
              !this.session.canLoad(epoch) || event.data.getRequestUrl() !== MATH_PAGE)
            .onInterceptRequest((event: OnInterceptRequestEvent): WebResourceResponse | null =>
              this.rejectResource(event.request.getRequestUrl()))
            .onPageEnd((event: OnPageEndEvent) => {
              if (event.url === MATH_PAGE) this.session.loaded(epoch);
            })
            .onErrorReceive((event: OnErrorReceiveEvent) => {
              if (event.request.isMainFrame()) this.session.failed(epoch);
            })
            .onRenderExited(() => { this.session.failed(epoch); })
        }, (epoch: number): string => epoch.toString())
      }
    }
    .width(1).height(1)
    .hitTestBehavior(HitTestMode.None)
    .accessibilityLevel('no-hide-descendants')
  }
}
