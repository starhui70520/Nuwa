/**
 * 模块职责：Markdown 代码块语法高亮后台 Worker 线程，调用原生移植的 `PrismNative` 分词器在非 UI 线程异步完成代码着色序列化。
 * 调用链与依赖：
 * - 上游：由 `NativeCodeHighlightQueue` 投递 `NativeCodeHighlightRequest`（携带请求 `id`、语言标识 `language` 与源码 `source`）；
 * - 下游：调用 `../native/prism/PrismNative`（`tokenizePrism`）并通过 `workerPort` 回传 `NativeCodeHighlightReply`。
 * 核心约束：未知语法或分词异常必须在此线程静默兜底返回空 `payload: ''`，保证每个请求 `id` 必有应答且不阻塞或崩溃上层代码块渲染回退。
 */
import { MessageEvents, worker } from '@kit.ArkTS';
import { NativeCodeHighlightReply, NativeCodeHighlightRequest } from '../native/NativeCodeHighlightQueue';
import { tokenizePrism } from '../native/prism/PrismNative';

const port = worker.workerPort;

port.onmessage = (event: MessageEvents): void => {
  const request = event.data as NativeCodeHighlightRequest;
  let payload = '';
  try {
    payload = tokenizePrism(request.language, request.source);
  } catch {
    // Unknown or failed grammars are rendered as the original unstyled source.
  }
  const reply: NativeCodeHighlightReply = { id: request.id, payload: payload };
  port.postMessage(reply);
};
