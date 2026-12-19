/**
 * 模块职责：定义并校验用于历史上下文重放与截断回复“继续生成”（Continue / Prefill）的有序助手内容块序列（`NativePrefillBlock`）。
 * 调用链与依赖：上游由 `NativeReplyStream.ets` 在流式解析中按块顺序采集，由 `NativeConversation.ets` 深拷贝维护，由 `NativeChatStorage.ets` 持久化校验，并由 `NativeChatClient.ets` 在构造续写请求时消费；无外部依赖。
 * 核心约束：`separator` 块用于标记穿插在文本/思考之间的服务端工具调用边界且其 `text` 必须为空串；`signature` 字段仅允许挂载在 `thinking` 类型块上。
 */

/** 保持原始输出先后顺序的助手内容块（正文、带签名的思考块或工具调用分隔符）。 */
export interface NativePrefillBlock {
  type: 'text' | 'thinking' | 'separator';
  text: string;
  signature?: string;
}

/** 为尚未保存块级序列的早期本地会话快照按“思考在前、正文在后”合成最佳有序前缀块列表。 */
export function nativeReplyPrefillBlocks(text: string, reasoning: string,
  thinkingSignature: string): NativePrefillBlock[] {
  const blocks: NativePrefillBlock[] = [];
  if (reasoning.trim()) {
    blocks.push({ type: 'thinking', text: reasoning, signature: thinkingSignature });
  }
  if (text !== '') {
    blocks.push({ type: 'text', text: text });
  }
  return blocks;
}

/** 深拷贝助手预填充内容块数组。 */
export function copyNativePrefillBlocks(blocks: NativePrefillBlock[] | undefined): NativePrefillBlock[] | undefined {
  return blocks?.map((block: NativePrefillBlock): NativePrefillBlock => ({
    type: block.type,
    text: block.text,
    signature: block.signature,
  }));
}

/** 严格校验反序列化后的 `NativePrefillBlock[]` 数组满足类型、空分隔符与思考签名约束。 */
export function validNativePrefillBlocks(blocks: NativePrefillBlock[]): boolean {
  return Array.isArray(blocks) && blocks.every((block: NativePrefillBlock): boolean =>
    !!block && (block.type === 'text' || block.type === 'thinking' ||
      (block.type === 'separator' && block.text === '')) && typeof block.text === 'string' &&
    (block.signature === undefined || (block.type === 'thinking' && typeof block.signature === 'string')));
}
