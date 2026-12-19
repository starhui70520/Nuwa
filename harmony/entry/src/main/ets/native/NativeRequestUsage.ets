/**
 * 模块职责：纯粹的模型请求 Token 用量结构定义与累加合并纯函数，区分总计费消耗与主会话上下文窗口基准。
 * 调用链与依赖：零外部模块依赖（由 `governance-test.cjs` 显式校验无任何 `require` 依赖）；被 `NativeConversation`、`NativeDirectorTurn`、`NativeContextCompaction` 及 `NativeChat` 页面调用。
 * 核心约束：
 * 1. 本模块必须保持绝对零导入，独立于网络传输、附件存储与 UI 渲染层。
 * 2. 导演模式下的隔离角色子调用（`mainRequest = false`）计入累计账单 `inputTokens`/`outputTokens`，但不得覆盖描述主对话上下文窗口占用的 `lastRequestInputTokens` 与 `requestCompactionsUpdatedAt`。
 */

/** 单条助手回复关联的累计与最近一次主请求 Token 用量快照。 */
export interface NativeMessageUsage {
  inputTokens: number;
  outputTokens: number;
  cachedInputTokens?: number;
  /** 最近一次主对话请求上报的输入 Token 数（排除隔离角色调用），用于上下文窗口压力估算。 */
  lastRequestInputTokens?: number;
  /** 最近一次主对话请求上报的输出 Token 数。 */
  lastRequestOutputTokens?: number;
  /** 最近一次主对话请求对应的上下文压缩版本号，用于判定用量是否早于最新压缩编辑。 */
  requestCompactionsUpdatedAt?: number;
}

/**
 * 将单次请求的 Token 用量合并至既有消息用量记录。
 * @param previous 既有累计用量（首次请求时为 `undefined`）
 * @param request 本次调用上报的增量用量
 * @param revision 本次请求构建时捕获的会话压缩修订时间戳
 * @param mainRequest 是否为主会话上下文请求；角色扮演隔离调用传 `false` 以保留主窗口快照
 */
export function mergeNativeRequestUsage(previous: NativeMessageUsage | undefined, request: NativeMessageUsage,
  revision: number, mainRequest: boolean = true): NativeMessageUsage {
  const reportedInput = mainRequest && request.inputTokens > 0;
  return {
    inputTokens: (previous?.inputTokens ?? 0) + request.inputTokens,
    outputTokens: (previous?.outputTokens ?? 0) + request.outputTokens,
    cachedInputTokens: previous?.cachedInputTokens === undefined && request.cachedInputTokens === undefined ?
      undefined : (previous?.cachedInputTokens ?? 0) + (request.cachedInputTokens ?? 0),
    lastRequestInputTokens: reportedInput ? request.inputTokens :
      (previous?.lastRequestInputTokens ?? previous?.inputTokens ?? 0),
    lastRequestOutputTokens: reportedInput ? request.outputTokens :
      (previous?.lastRequestOutputTokens ?? previous?.outputTokens ?? 0),
    requestCompactionsUpdatedAt: reportedInput ? revision : previous?.requestCompactionsUpdatedAt,
  };
}
