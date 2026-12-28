/**
 * 模块职责：单次模型请求的协议参数兼容性协商状态机，处理 OpenAI 兼容网关与 Gemini 端点在思考模式、联网搜索、文件块格式上的按需降级重试。
 * 调用链与依赖：上游由对话回合与导演/角色调用控制器实例化，在每次尝试前调用 `prepare`、收到有效载荷时调用 `received`、失败时调用 `retry`；下游依赖 `./NativeChatClient` 维护端点能力缓存。
 * 核心约束：
 * 1. 实例生命周期严格绑定单次逻辑请求，可跨同请求重试复用，严禁跨账号或跨会话共享。
 * 2. 一旦收到任何正文/推理内容或流事件（`emitted` / `receivedContent` / `receivedEvent`），绝不允许重放重试，防止产生重复计费或双份输出。
 * 3. 仅针对明确的客户端参数校验错误（HTTP 400/422、特定 413 限额或 Gemini 搜索配额拒绝）协商降级，绝不重试网关或传输层故障。
 */
import {
  getNativeOpenAIFileCapability, getNativeOpenAISearchMode, isDeepSeekOfficialNativeHost,
  markNativeOpenAIThinkingUnsupported, NativeChatConfig, NativeChatMessage, NativeModelError,
  NativeOpenAIFileBlockStyle, NativeOpenAISearchMode, nextNativeOpenAISearchFallback,
  setNativeOpenAIFileCapability, setNativeOpenAISearchMode, shouldIncludeNativeOpenAIThinking,
} from './NativeChatClient';

/** 单次兼容性协商决策结果：直接重试、回退为内联附件后重试、明确拒绝文件或不再重试。 */
export type NativeRequestRetry = 'retry' | 'prepareInline' | 'rejectFile' | 'none';

/**
 * 有界单请求协议形状协商器。
 * 在同一请求的多次降级尝试间推进状态（如切换文件块嵌套风格、关闭思考参数或回退搜索模式），并在首个有效输出到达时持久化端点能力。
 */
export class NativeRequestCompatibility {
  private readonly config: NativeChatConfig;
  private readonly openAI: boolean;
  private readonly gemini: boolean;
  private geminiThinking: boolean;
  private geminiSearch: boolean;
  private openAIThinking: boolean;
  private searchMode: NativeOpenAISearchMode;
  private fileStyle: NativeOpenAIFileBlockStyle;
  private readonly modes = new Set<NativeOpenAISearchMode>();
  private triedOtherFileStyle: boolean = false;
  private usedFileBlock: boolean = false;
  private confirmed: boolean = false;
  private emitted: boolean = false;
  inlineOnly: boolean = false;

  constructor(config: NativeChatConfig) {
    this.config = config;
    this.openAI = !config.accountToken && (config.protocol === 'openai' || !config.protocol);
    this.gemini = !config.accountToken && config.protocol === 'gemini';
    this.geminiThinking = this.gemini && config.thinking === true;
    this.geminiSearch = this.gemini && config.search === true;
    this.fileStyle = this.openAI && getNativeOpenAIFileCapability(config.baseUrl) === 'openai-nested' ?
      'openai-nested' : 'deepseek-flat';
    this.searchMode = this.openAI && config.search === true ? getNativeOpenAISearchMode(config.baseUrl, config.model) : 'none';
    this.modes.add(this.searchMode);
    this.openAIThinking = this.openAI && shouldIncludeNativeOpenAIThinking(config.baseUrl, config.model);
  }

  /**
   * 在发起本次 HTTP 请求前同步当前协商出的思考、搜索及文件块格式至 `NativeChatConfig`，并扫描消息是否携带远端文件引用块。
   */
  prepare(messages: NativeChatMessage[]): void {
    this.emitted = false;
    this.confirmed = false;
    if (this.openAI) {
      this.usedFileBlock = false;
      for (const message of messages) {
        for (const file of message.files ?? []) {
          if (file.serverId && !file.dataUrl && !file.inlineText) this.usedFileBlock = true;
        }
      }
      this.config.openAIFileBlockStyle = this.fileStyle;
      this.config.openAISearchMode = this.searchMode;
      this.config.openAIIncludeThinking = this.openAIThinking;
    } else if (this.gemini) {
      this.config.geminiIncludeThinking = this.geminiThinking;
      this.config.geminiEnableSearch = this.geminiSearch;
    }
  }

  /**
   * 标记当前尝试已发出流式增量；若收到有效文本或推理输出，则将该 OpenAI 兼容端点的文件块风格与搜索模式确认为可用。
   */
  received(textOrReasoning: boolean): void {
    this.emitted = true;
    if (!this.openAI || this.confirmed || !textOrReasoning) return;
    this.confirmed = true;
    if (this.usedFileBlock) setNativeOpenAIFileCapability(this.config.baseUrl, this.fileStyle);
    if (this.searchMode !== 'none') setNativeOpenAISearchMode(this.config.baseUrl, this.config.model, this.searchMode);
  }

  /**
   * 判断模型错误是否满足无副作用的参数形状协商重试条件。
   */
  canRetry(error: NativeModelError): boolean {
    if (this.emitted || error.replayUnsafe || error.receivedContent || error.receivedEvent || error.kind !== 'http') return false;
    // Only explicit client-side validation failures can negotiate shape. Never replay a gateway failure.
    return error.status === 400 || error.status === 422 ||
      (error.status === 413 && (error.inputLimit || error.maxImagesLimit > 0)) ||
      (this.gemini && this.geminiSearch && error.geminiSearchQuotaRejected);
  }

  /**
   * 根据服务端拒绝原因推进内部降级状态并返回下一步重试策略；对 DeepSeek 官方域名跳过异构文件块格式试探。
   */
  retry(error: NativeModelError): NativeRequestRetry {
    if (!this.canRetry(error)) return 'none';
    if (this.geminiThinking && error.thinkingParamRejected) {
      this.geminiThinking = false;
      return 'retry';
    }
    if (this.geminiSearch && (error.searchParamRejected || error.geminiSearchQuotaRejected)) {
      this.geminiSearch = false;
      return 'retry';
    }
    const config = this.config;
    if (this.openAI && this.searchMode !== 'none' && error.searchParamRejected) {
      this.searchMode = nextNativeOpenAISearchFallback(this.searchMode, this.modes, config.baseUrl);
      this.modes.add(this.searchMode);
      if (this.searchMode === 'none') setNativeOpenAISearchMode(config.baseUrl, config.model, 'none');
      return 'retry';
    }
    if (this.openAIThinking && error.thinkingParamRejected) {
      markNativeOpenAIThinkingUnsupported(config.baseUrl, config.model);
      this.openAIThinking = false;
      return 'retry';
    }
    if (this.openAI && this.usedFileBlock && error.modelFileUnsupported) return 'rejectFile';
    if (this.openAI && this.usedFileBlock && error.fileBlockRejected && !this.inlineOnly) {
      if (!this.triedOtherFileStyle && !isDeepSeekOfficialNativeHost(config.baseUrl)) {
        this.triedOtherFileStyle = true;
        this.fileStyle = this.fileStyle === 'deepseek-flat' ? 'openai-nested' : 'deepseek-flat';
        return 'retry';
      }
      setNativeOpenAIFileCapability(config.baseUrl, 'unsupported');
      this.inlineOnly = true;
      return 'prepareInline';
    }
    return 'none';
  }
}
