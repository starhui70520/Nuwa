// Independent of transport, attachment storage and conversation rendering.
export interface NativeMessageUsage {
  inputTokens: number;
  outputTokens: number;
  cachedInputTokens?: number;
  // Totals above include reported usage of all calls in this reply. Isolated character calls
  // are billable but do not describe the main conversation's context window.
  lastRequestInputTokens?: number;
  lastRequestOutputTokens?: number;
  requestCompactionsUpdatedAt?: number;
}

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
