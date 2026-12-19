# 02 — 核心对话流式生成、深度思考、联网搜索与消息分支树全流程规范

> **适用范围**：Nuwa 四端客户端（Android Native `android-native/`、iOS Native `ios/`、HarmonyOS Native `harmony/`、Web & Capacitor `chat-demo/`）  
> **核心领域**：草稿提交与上下文投影、32K/1M 长上下文迟滞升降级、三协议 SSE 帧解码与防截断校验、深度思考计时、服务端联网工具时间线与 `[citation:N]` 引用角标、VSync 节流渲染与崩溃检查点、前缀续写 `continueReply`、有向消息分支树（`< 1/2 >`）及北京时间分时计费估算。

---

## 1. 端到端核心对话生成时序图

```mermaid
sequenceDiagram
    autonumber
    actor User as "用户"
    participant Composer as "输入栏与草稿仓 (Composer / DraftStore)"
    participant Engine as "流式调度与上下文引擎 (ViewModel / ChatStore / streamReply)"
    participant Transport as "多协议传输与 SSE 解码器 (AiStreamClient / AIClient / NativeChatClient)"
    participant UI as "VSync 节流视图与时间线 (LiveReplyRows / ReplyProcessView)"
    participant DB as "持久化与钱包结算 (SQLite WAL / RDB / IDB)"

    User->>Composer: 输入文本 / 挂载附件 / 切换深度思考与联网搜索 -> 点击发送
    Composer->>Engine: 预检附件可读性与限额 -> 锁定渠道世代 -> 追加 [User, Pending Assistant] 节点并清空输入框
    Engine->>Engine: 1. 补齐附件当前作用域 serverId (或内联编码)；2. 按需发送前自动分块压缩 (保末尾 8 轮)；3. 0ms 本地 IDF 历史记忆回溯 (recalled_memory 临时注入)；4. 投影上下文轮次 + 31K/27K 迟滞评估切换 1M 模式
    Engine->>Transport: 组装 OpenAI / Anthropic / Gemini 请求体并发起流式 POST (redirect 禁用)

    alt 未收到任何 SSE 事件前返回 HTTP 400/413/422 明确参数/附件拒绝
        Transport->>Transport: RequestFallbacks 有界协商 (降级搜索/思考/文件块格式、切 1M、剔除历史坏图、续期失效 file_id)
        Transport->>Transport: 透明重发修正后的请求
    end

    loop 持续接收 SSE 字节流 (严格 UTF-8 + 4M 单帧上限)
        Transport-->>Engine: 归一化增量事件 (ThinkingDelta / ServerToolUse / TextDelta / Citations / Usage)
        Engine->>Engine: 累加思考计时 (startedAt..endedAt)、配对工具结果、构建 1-based 去重 SourceRegistry
        Engine-->>UI: 投递不可变快照 -> VSync / rAF 自适应节流刷屏 (冻结已完成段落, 仅重绘流式尾块)
        opt 移动端每隔 1.5s~3s 或 >=600 字符
            Engine->>DB: 异步写入流中崩溃恢复检查点 (Checkpoint, 状态收敛为 STOPPED)
        end
    end

    alt 收到明确协议完成帧 ([DONE] / message_stop + 合法 stop_reason)
        Transport-->>Engine: 排空尾部 500ms~1500ms 宽限期捕获尾随 Usage -> 正常完成
        Engine->>DB: 结算状态 DONE (若 stop_reason=refusal 清空思考与正文) -> 正式落盘 + 异步增量更新 FTS4 索引
        Engine->>DB: 触发 0s / 2.5s / 12s 三段延迟余额补刷 & 可选前台 TTS 自动朗读
    else 用户点击停止生成 (Stop) 或切换账号
        User->>Engine: 推进 TurnGeneration / abort()
        Engine->>DB: 立即切断 Socket, 保留已流出部分文本与思考结算为 STOPPED 落盘
    else TCP 提前 EOF 缺失终止标志 或 流内 error 事件
        Transport-->>Engine: 抛出 InterruptedStream / stream 错误 (严禁静默重发第二次 POST!)
        Engine->>DB: 保留已接收片段并标记 ERROR 状态落盘, 展示手动重试/续写入口
    end
```

---

## 2. 助手回复生命周期与计费安全状态机

```mermaid
stateDiagram-v2
    state "草稿就绪 (Composer Idle)" as Idle
    state "前置准备与附件补传 (Preparing & Auto-Compact)" as Preparing
    state "流前协议握手与降级协商 (Pre-Stream Negotiating, received=false)" as Negotiating
    state "草稿无损恢复 + 上传错误态 (Error: upload)" as UploadError
    state "SSE 流式接收与 VSync 节流输出 (Streaming, received=true)" as Streaming
    state "安全拒答清洗态 (Done: refusal, 抹除已流出思考与正文)" as Refusal
    state "正常完结态 (Done: end_turn / stop)" as Done
    state "输出上限截断态 (Done: max_tokens)" as MaxTokens
    state "用户中止或崩溃恢复态 (Stopped)" as Stopped
    state "流中断或网关错误态 (Error: interrupted / http / stream)" as StreamError
    state "原位前缀续写 (Continue Reply / Prefill)" as Continuing
    state "父子有向树新增兄弟分支 (appendBranch: Regenerate / Edit)" as Branching

    [*] --> Idle
    Idle --> Preparing : "点击发送 (锁定 providerGeneration)"
    Preparing --> UploadError : "当轮附件缺失/超限/上传失败 (空闲输入框自动回填原草稿)"
    Preparing --> Negotiating : "附件与上下文投影就绪, 发出 HTTP POST"

    Negotiating --> Negotiating : "HTTP 400/413/422 参数/32K/图片配额/失效 file_id 有界自愈重发"
    Negotiating --> StreamError : "HTTP 401/402/429/5xx 或网络超时 (计费安全铁律: 禁止自动重发)"
    Negotiating --> Streaming : "收到首个 SSE 事件帧 (含 Usage / Tool / Thinking / Text)"

    Streaming --> Done : "收到终止帧 + stop_reason=end_turn"
    Streaming --> MaxTokens : "收到终止帧 + stop_reason=max_tokens"
    Streaming --> Refusal : "收到 stop_reason=refusal"
    Streaming --> Stopped : "用户点击停止 / 切号取消 / 进程强杀重启恢复"
    Streaming --> StreamError : "未收终止帧提前 EOF / 流内 error 帧 (绝不自动重发)"

    Stopped --> Continuing : "点击继续生成 (仅限可见末条且无服务端工具块)"
    MaxTokens --> Continuing : "点击继续生成 (原位复用消息 ID 累加 Usage)"
    Continuing --> Negotiating : "携带 assistant Prefill 前缀发起续写请求"

    Done --> Branching : "重新生成回答 或 编辑历史提问"
    Stopped --> Branching : "重新生成回答"
    StreamError --> Branching : "点击重试 (或 upload 错误原位 retryUpload)"
    Branching --> Preparing : "父节点 selectedChildId 切至新分支, 旧分支完整保留可 < 1/2 > 切回"
```

---

## 3. 分阶段核心工程机制详解

### 3.1 发送草稿、上下文投影与 1M 长上下文迟滞升降级

1. **草稿原子移交与失败回填（`DraftRecovery`）**：
   - 输入框按键仅更新独立的状态轨道（Android `_composerDraft`、iOS `DraftStore`、HarmonyOS `draft`、Web `useDrafts`），彻底隔离时间线重绘。
   - 点击发送时，先同步校验不存在未完成的相册/文件异步读取锁（`DraftReads` / `beginFileRead` / `pendingPhotos`）及单次请求内联上限（如 `DraftAttachmentCheck`），随即将 `[UserMessage, Pending AssistantMessage]` 挂载至会话分支树并清空当前会话输入框。
   - 若在正式发出推理请求前因当轮附件不可读、超出限额或上传被拒失败，且当前会话输入框仍处于空闲未编辑态，自动将原文本与已上传成功的附件无损恢复回输入框（`restoreUnsentDraft` / `DraftRecovery.shouldRestore`）。
2. **有效轮次过滤与非破坏性压缩投影（`getContextRounds` -> `projectContextItems`）**：
   - **轮次入模准则**：仅成对保留可见分支上 `UserMessage` 紧跟**可用助手回复**（`status` 为 `done` 或 `stopped`、`stopReason !== 'refusal'`、不含服务端归档提示模板块 `isTemplate`、且可见文本非空白）的轮次；标记了 `excludeFromMemory == true` 的历史附件自动剥离。
   - **压缩跨度折叠与零延迟回溯**：`resolveActiveCompactions` 贪心选取锚定在当前分支上的非重叠活跃 `CompactionSpan`，将其覆盖的历史轮次折叠为一对 `<context_memory title="..." rounds="...">` 合成问答消息，并携带至多 `4` 份高优先级规则文档与 `6` 张参考图；同时 `recallRelevantHistory` 在本地 `0ms` 通过 IDF 词权重检索已折叠原文，若命中回忆意图或跨度关键词，将 Top-2 原文切片包装为 `<recalled_memory>` 注入当轮提问前缀（且在后续轮次构建历史时原样复原该历史轮次的 `recalledMemory.blockText`，维持 Append-Only 字节级一致以保护服务端 Prefix Cache）。
3. **32K 扩展模式 vs 1M 长上下文模式迟滞切换（Hysteresis）**：
   - **协议背景**：DeepSeek 原生网关在请求携带扩展工具（`tools: [deepseek_read_url, deepseek_web_search]`）或自动标题（`title: { enabled: true }`）且 `safety_check: { level: "high" }` 时，会将用户输入窗口上限收紧至 **`32,768` tokens**；省略扩展参数并将 `safety_check` 设为 `"low"` 后即可解锁 **`1M`（1,000,000 tokens）**长上下文窗口。
   - **主动预判切入（`>= 31,000` tokens 或含文档附件）**：当本轮未开启联网搜索且提问不含 `http(s)://` 链接时，若 `effectiveTokens + questionTokens >= 31,000`（`PROACTIVE_1M_CONTEXT_TOKENS`）或当轮附带非图片文档，客户端直接置 `omitExtended = true` 走 1M 通道并登记 `sessionsRequiring1M`，避免冷启动首轮白撞一次 HTTP 400。
   - **被动 400 捕获降级**：若开启了搜索或带链接的请求在吐字前撞上 HTTP 400 `user input too long ... exceeds max 32768 tokens`，客户端自动置 `omitExtended = true`、记录 `sessionsRequiring1M` 并透明重试（HarmonyOS 等端同步 Toast 提示已切至长上下文模式）。
   - **迟滞释放（`< 27,000` tokens 且无大长文档）**：已进入 `sessionsRequiring1M` 的会话不会在 `30,999` tokens 处反复横跳，必须等用户完成记忆压缩使总预估输入回落至 **`< 27,000` tokens** 且投影上下文中不再携带需要长窗口的大型文档（`shouldRelease1MMode`）时才恢复扩展工具，防止临界区开关震荡击穿服务端 KV Cache。

### 3.2 三协议 SSE 帧解析、尾帧限时排空与防半截伪装

1. **流式字节分帧与内存护栏**：
   - 采用流式 UTF-8 解码器（跨 TCP 分片保护多字节汉字/Emoji，首块自动剥离 `\uFEFF` BOM）；当分片末尾恰好停在孤立 `\r` 时暂缓切行，防止跨块 `\r\n\r\n` 空行事件分隔符被误拆。
   - 强制单帧长度上限（Android `MAX_FRAME_CHARS = 4,194,304`、iOS `StreamFrameReader`、HarmonyOS `NativeToolTimeline` 4 MiB 帧 / 8 MiB 文本 / 4096 块上限），防御异常网关下发无换行巨型载荷引发 OOM。
   - 兼容粘连无空行的尾随 `data: [DONE]`，并拦截流内 `event: error` 或 `{"error": ...}` JSON 帧，统一脱敏转换为不可自动重试的流级错误（Android `ProviderErrors` / `StreamFrames` 严禁在 UI 或日志中回显网关反射的用户提示词原文）。
2. **软/硬终止尾超时排空（Tail Drain Deadlines）**：
   - 部分反向代理在发出 `finish_reason` 或 `[DONE]` / `message_stop` 后既不立即关闭 TCP 连接，也可能在 `finish_reason` 之后延迟一帧下发 `usage` 账单统计或网关错误帧。
   - 客户端在收到 OpenAI `finish_reason` / Gemini `finishReason`（软结束）后将底层流读取截止时间收紧至 **`1,500ms`** 以等待尾随 `usage` 帧；收到 `[DONE]` 或 Anthropic `message_stop`（硬结束）后收紧至 **`500ms`**（Android `ResponseEventStream.expectEnd`、Web `sse.ts` 500ms 排空定时器），彻底消除流结束后界面转圈挂死问题。
3. **TCP EOF 防半截伪装铁律**：
   - **物理连接断开（EOF）绝不等同于生成完成**。若流结束时既未收到协议终结帧（Anthropic `message_stop`、OpenAI `[DONE]` 或非空 `finish_reason`、Gemini 合法 `finishReason`/`blockReason`）也无明确 `stopReason`，四端解码器一律抛出 `InterruptedStream` / `ApiError('interrupted')` / `NativeReplyStreamError('interrupted')`。半截输出虽对用户保留可见，但绝不会被标记为 `DONE`，从而阻断残缺文本污染上下文记忆压缩、角色状态提炼或群像二阶段合成（`GeneratedTurnGuard`）。

### 3.3 深度思考块计时与安全拒答清洗

- **三协议思考流统一归约**：
  - **Anthropic / DeepSeek 原生**：`content_block_start(type="thinking")` -> `thinking_delta` + `signature_delta` -> `content_block_stop`；
  - **OpenAI 兼容**：识别 `delta.reasoning_content`（及部分网关 `delta.reasoning`），动态开启合成 `thinking` 块并在首个正文/工具块或流结束时自动闭合；
  - **Google Gemini**：识别 `candidate.content.parts[]` 中 `thought: true` 的片段切入思考块，`thought` 为假或缺失时切回正文块，并将 `usageMetadata.thoughtsTokenCount` 合并计入输出 Token。
- **思考计时规则**：首个思考块创建时打上单调/本地毫秒戳 `startedAt`；收到对应 `content_block_stop`、转入正文输出或流终止结算（`settleReply`）时固化 `endedAt`。总思考时长为各思考块耗时之和四舍五入至秒且下限为 `1s`（`Math.max(1, Math.round(totalMs / 1000))`）；对从外部归档导入的不含起止时间戳的历史思考块（`startedAt == undefined && elapsedSeconds == undefined`），折叠栏仅显示静态“深度思考”而不伪造秒数。
- **`refusal` 安全拒答强制清洗**：一旦流事件返回 `stop_reason: "refusal"`（或 Gemini 安全拦截 `SAFETY` / `PROHIBITED_CONTENT` / `BLOCKLIST`），客户端立即在 `settleReply` / `applyReplyOutcome` 中**清空本轮已流出的全部 `thinking` 与 `text` 内容块**，置 `canPrefill = false` 并展示本地化安全拒绝提示，确保符合协议合规要求且不会在下一轮回传违规前缀。

### 3.4 服务端工具时间线与引用角标 `[citation:N]` 合成

1. **跨协议联网检索与网页阅读事件归一化**：
   - **Anthropic / DeepSeek 原生**：原生下发 `server_tool_use`（`kind` 涵盖普通 `search`、`image_search`、边想边搜 `deep_search` / `deep_image_search` 及 `read_link`；`input.action` 涵盖 `search`、`open_page`、`find_in_page`、`read_link`）与对应的 `web_search_tool_result` / `web_fetch_tool_result`（按 `tool_use_id` 乱序配对）。
   - **OpenAI 兼容方言适配**：同时兼容流中实时 `server_tool_event` / `delta.server_tool_calls`（按 `call.id` 或 `call.index` 关联）以及末帧下发的顶层 `search_results` / `citations` / `delta.annotations(url_citation)`。对于末帧才抵达的搜索结果块，归约器通过 `PrependToolBlocks` / `openai_tool_blocks` 将其**前置插入到首个正文文本块之前**，同时平移在途流索引映射表，避免已流出的回答正文被误判为工具调用前的过渡说明（`PreambleStep`）。
   - **Google Gemini `groundingMetadata`**：采集 `webSearchQueries` 与 `groundingChunks[].web`，在流收尾时合成为前置搜索步骤，并根据 `groundingSupports` 的 `segment.endIndex`（UTF-8 字节偏移）切分末尾正文挂载结构化引用。
2. **步骤聚合与 `read_link` 隐式签名回传**：
   - 普通搜索（`search` / `image_search`）按 `kind` 聚合至首次出现的位置；深度搜索（`deep_search`）仅合并相邻同类型步骤，完整保留“思考 -> 搜索 -> 打开网页 -> 页内查找 -> 再思考”的真实时序轨迹。
   - **阅读用户链接（`read_link`）**：仅在 `status === 'wip'`（正在阅读链接…）期间显示在时间线面板中；一旦完成、失败或停止，UI 自动隐藏该步骤，但底层消息完整保留携带非空加密 `signature` 的 `server_tool_use` + `web_fetch_tool_result` 块对。下一轮请求组装时原样回传该签名块对（无签名的残缺 `read_link` 则成对剔除），供 DeepSeek 服务端解密还原网页全文。
3. **`SourceRegistry` 去重编号与 `[citation:N]` 双轨角标转换**：
   - `SourceRegistry` 按网页在搜索结果与深度阅读中**首次出现的顺序**按 URL 唯一分配从 `1` 开始的连续编号 `index`（后续同 URL 仅补齐缺失标题、摘要或站点图标，不覆盖已有信息）。
   - **结构化引用路径**：携带 `citations` 数组的文本块在拼接时将 `[citation:N]` 精确插入在块尾空白（换行/空格）之前。
   - **裸数字标号智能转换路径（`convertInlineNumericCitations`）**：当 OpenAI 兼容网关仅返回了来源列表而在正文中输出裸 `[1]`、`[2]`（无结构化偏移）时，单遍状态机扫描正文将 `1 <= N <= maxIndex` 的 `[N]`（支持连续 `[1][2]` 或单空格分隔 `[1] [2]`）转换为交互式 `[citation:N]` 徽章，同时在复制/TTS 纯文本稿中剥离裸标号；扫描器严格跳过 **` ``` ` / `~~~` 围栏代码块**、**行内反引号代码**、**紧跟标识符后的数组下标（如 `arr[1]`、`$a[1]`）**、**Markdown 链接 `[1](url)`** 以及 **引用链接定义 `[1]:`**。

### 3.5 VSync 节流 UI 刷新、自适应打字步进与流中检查点

| 平台 | 流式帧合并与 VSync 打字步进机制 | Markdown 流式前缀缓存优化 | 流中崩溃恢复持久化策略 |
| :--- | :--- | :--- | :--- |
| **Android Native** | 1. 工作线程 `LiveReplyDelivery` 按 `24~75ms`（随 4K/10K 字长动态放宽）节流发布至 `TurnGeneration` 互斥栅栏。<br>2. UI 层 `ChatTimelinePane` 通过 `Channel.CONFLATED` + `withFrameNanos` 驱动 `LiveReplyRows`，按积压字数在 `36..3600 chars/s` 间自适应推进 UTF-16 代理对与 `[citation:N]` 安全下标；积压归零时挂起至 **0% CPU**；`SMOOTH` 档位或帧耗时 `>24ms` 自动降频至 30Hz。 | `splitStreamingMarkdownPrefix` 将已完成闭合的段落/代码块/公式冻结入 `stableBlockRows`（零重复解析），120Hz 帧更新仅重绘末尾单一 `tailBlockRows` 槽位并叠加 210ms 渐显波浪。 | `LiveReplyDelivery` 每隔 `>=3s`（或新增 `>=600` 字且 `>=1.5s`）向 `SessionPersistenceCoordinator` 投递 `enqueueCheckpoint(expectedCommitSeq)` 写主库 WAL（不触发 FTS 建索引，落盘态强制转为 `STOPPED`）。 |
| **iOS Native** | SSE 增量写入独立 `LiveReplyStore`（与主会话列表解耦），按 `30~72ms` 自适应帧队列排空刷新；思考预览区锁定 `144pt` 高度消除布局抖动，正文首字到达自动折叠。 | `MarkdownParseCache` 缓存流式稳定前缀的 AST 块，仅增量重解析尾部活跃块。 | 流中每 `1.5~3s` 增量写 SQLite WAL + 退后台/定期由 `StreamCheckpointStore` 原子写盘快照；进程被系统强杀后冷启动由 `StreamRecovery` 对账收敛为 `stopped`。 |
| **HarmonyOS Native** | `paintLiveReplies()` 驱动活跃消息更新；`NativeLiveThoughtParagraphs` 采用 120fps（低性能机型 30fps，`isHarmonyLowPerfDevice`）代理对安全步进与 O(1) 尾部 `\n\n` 分段缓存；`NativeThinkingSparkles` 以 `44800ms` 单调时钟取模实现等待行到折叠头无缝相位交接。 | Rspack 预编译无 DOM `MarkdownAstBundle.js` + `NativeCodeHighlightWorker` 异步高亮 + 4000ms 超时看门狗公式渲染队列。 | `scheduleStreamCheckpoint` 定时通过 `historyWithPartialReplies` 将流中快照保存至会话仓；支持跨设备流转（`NativeContinuity`）安全结算在途流。 |
| **Web (`chat-demo`)** | 前台标准设备通过 `requestAnimationFrame(flush)` 每帧合并一次状态更新；低性能设备（`isLowPerfDevice()`）改用 `48ms` 定时器合并；页面处于后台（`document.visibilityState === 'hidden'`）时立即刷出防定时器冻结。 | 稳定前缀分块缓存 + KaTeX 预热 + 代码高亮防抖。 | 流式期间**不逐帧写 IndexedDB**（规避千轮大会话高频 IDB 写事务超时），仅在 `visibilitychange -> hidden` 触发 `streamFlushes` 或流结束 `finally` 时执行 `persist(sessionId)` + 80ms 防抖 Android Vault 镜像。 |

### 3.6 停止生成、前缀续写 `continueReply` 与父子有向消息分支树

#### 3.6.1 停止生成与原位前缀续写（`continueReply`）
- **停止生成**：用户点击停止按钮时，立即调用 `TurnGeneration.clear` / `controller.abort()` / `NativeChatClient.cancel()` 物理断开底层 HTTP 流，将当前已累积的内容结算为 `status = 'stopped'` 落盘。
- **`canContinueReply` 严格准入条件**：
  1. 必须是当前可见分支路径上的**最后一条**消息，且其前驱为 `user` 消息；
  2. 状态为 `stopped`，或状态为 `done` 且 `stopReason === 'max_tokens'`（报错回复、安全拒答 `refusal`、客户端 `tool_use` 均不可续写）；
  3. `prefix / canPrefill === true`，且回复中**不包含任何服务端工具调用或结果块**（`server_tool_use`、`web_search_tool_result`、`web_fetch_tool_result`）、不含归档模板块（群像剧场二阶段合成回复因依赖隐藏子角色调用同样禁止续写）。
- **原位续写与跨轮计费累加**：续写不新建消息节点，而是复用原助手消息 ID 原位恢复为 `pending -> streaming`，沿用原消息记录的 `thinking`/`search`/`latestReminder` 快照；新流产出的增量块直接追加到原块之后，Token 用量通过 `RequestUsage` / `mergeNativeRequestUsage` 跨请求累加总计费成本，同时单独保留最后一次主请求的 `contextInputTokens` 供上下文圆环展示（若用户切换了模型或渠道后再续写，HarmonyOS 将 `billingSource` 标记为 `'mixed'` 避免按单一费率误算历史汇总）。

#### 3.6.2 父子有向消息分支树（`appendBranch` 与 `< 1/2 >` 版本切换）

```mermaid
flowchart TD
    RootPtr["Session.rootMessageId -> U1"] --> U1["User U1 (parentId: null, selectedChildId: A1_v2)"]
    U1 -->|"历史回答版本 1/2"| A1_v1["Assistant A1_v1 (parentId: U1, selectedChildId: U2_old)"]
    A1_v1 --> U2_old["User U2_old (原后续分支完整保留)"]
    U2_old --> A2_old["Assistant A2_old"]

    U1 ==>|"重新生成 appendBranch(U1) -> 当前激活 2/2"| A1_v2["Assistant A1_v2 (parentId: U1, selectedChildId: U2_edit2)"]
    A1_v2 -->|"原提问版本 1/2"| U2_edit1["User U2_edit1 (parentId: A1_v2)"]
    U2_edit1 --> A2_edit1["Assistant A2_edit1"]
    A1_v2 ==>|"编辑提问 appendBranch(A1_v2) -> 当前激活 2/2"| U2_edit2["User U2_edit2 (复用原附件引用, parentId: A1_v2)"]
    U2_edit2 ==> A2_edit2["Assistant A2_edit2 (当前可见末尾)"]
```

- **数据拓扑不变量**：会话内所有分支节点扁平存放在 `session.messages` 数组中，通过 `session.rootMessageId` 与每个节点的 `(parentId, selectedChildId)` 构成有向多叉树：
  - **O(N) 可见路径提取（`visibleMessages`）**：先构建 `id -> message` 哈希表，从 `rootMessageId` 出发沿 `selectedChildId` 迭代，每访问一个节点即从临时表中删除其键（`visited/delete`），天然免疫导入异常数据中的环路死锁。
  - **非破坏性分叉（`appendBranch`）**：
    - **重新生成（`regenerateReply`）**：以原 `question.id` 为 `parentId` 挂载新 `[reply]` 并更新 `question.selectedChildId = reply.id`；若被重生成的回复下方还有 `N` 轮后续对话（`countFollowingRoundsAfter > 0`），原生端先弹出确认框提示“将创建新分支并暂时折叠后续 `N` 轮对话，随时可点击 `< 1/2 >` 切回”。（注：Android 1v1 角色直聊还支持 `beginCharacterRetry` 内存态原位重试，未完成前 `durableSnapshot()` 保证磁盘绝不丢失原角色回复）。
    - **编辑提问（`editMessage`）**：以原提问的 `parentId`（首轮提问为 `null`，此时更新 `rootMessageId`）挂载 `[editedQuestion, reply]`，零拷贝复用原提问的 `files` 附件元数据引用。
  - **零重排视口锚定切换（`selectVersion` / `< 1/N >`）**：`buildMessageVersions` 查询所有 `item.parentId === target.parentId` 的同级兄弟节点渲染 `< current/total >` 胶囊；点击切换仅更新父节点 `selectedChildId`（或 `rootMessageId`），并通过控件屏幕坐标锚点（`NativeBranchScrollAnchor` / `HistoryPageAnchor`）补偿切换前后消息高度差，防止列表视口跳动。
  - **整会话派生分支（`cloneSessionAsBranch` / `branchConversation`）**：支持从任意会话一键克隆出独立会话（自动递增去重标题 `标题 · 分支 2`），重新映射全部消息 UUID 与 `CompactionSpan` 首尾锚点 UUID，将所有未完结流状态收敛为 `stopped`，同时共享底层附件物理文件引用计数。

### 3.7 计费安全网络断连判定与北京时间分时计费估算

1. **零双倍扣费重传边界**：
   - **唯一允许底层透明重连的窗口**：Android `AiStreamClient.executeStreamWithPreHeaderRecovery` 通过包装 `RequestBody` 的 `AtomicBoolean` 追踪请求体字节写出状态——**仅当连接池复用陈旧 Socket 在写出 `0` 字节请求体且未收到响应头前抛出 `IOException`** 时，才允许驱逐死连接并附 `Connection: close` 重连一次。
   - **严禁重发红线**：一旦请求体已发出且遭遇超时/断网/切后台中断、收到 HTTP `429`/`5xx`、或已收到任何一帧 SSE 事件（`receivedEvent == true`，哪怕仅收到 `message_start` 或 `usage` 而尚未吐出可见文字），客户端**100% 禁止自动重发第二次 POST**，直接落为 `error` 或 `stopped`。
2. **北京时间（UTC+8）峰谷分时人民币计费估算（`ReplyBilling`）**：
   - **适用渠道**：仅针对 `deepseek-*` 已知定价档位模型（`flash` 档含 `deepseek-chat`/`reasoner`/`v4.1-flash`；`pro` 档含 `deepseek-v4-pro`）且持久化 `billingSource` 属于 DeepSeek 或 RankAI 的回复展示；RankAI `unlimited` 免费期额外展示绿色 `免费 / Free` 徽章。
   - **分时费率表（每百万 Tokens 人民币单价）**：
     - **高峰时段（`peak`，北京时间法定工作日 `09:00–12:00` 及 `14:00–18:00`，支持调休补班日历覆盖）**：Flash 档 `缓存命中 0.04 / 缓存未命中 2.0 / 输出 8.0` 元；Pro 档 `缓存命中 0.30 / 缓存未命中 9.0 / 输出 27.0` 元。
     - **空闲优惠时段（`off_peak`，午休 `12:00–14:00`、晚间至次日晨 `18:00–09:00`、周末及法定节假日，全场五折）**：Flash 档 `0.02 / 1.0 / 4.0` 元；Pro 档 `0.15 / 4.5 / 13.5` 元。
   - **跨协议缓存命中拆算**：OpenAI `prompt_tokens` 包含缓存命中部分，由 `usage.ts` / 解码器拆算 `cacheMiss = max(0, totalInput - cacheHit)`；Anthropic 原生累加 `input_tokens + cache_read_input_tokens + cache_creation_input_tokens`。

---

## 4. 四端核心调用链 `文件:函数` 精确对照总表

| 流程阶段 | Android Native (`com.rankchord.nuwa.nativeapp.*`) | iOS Native (`ios/Nuwa/*`) | HarmonyOS Native (`harmony/entry/src/main/ets/*`) | Web (`chat-demo/src/*`) |
| :--- | :--- | :--- | :--- | :--- |
| **发送入口与草稿恢复** | `viewmodel/ChatViewModel.kt:sendCurrentDraft`, `launchStreamReply`<br>`viewmodel/DraftRecovery.kt:shouldRestore` | `Services/ChatStore.swift:sendCurrentDraft`, `streamReply`<br>`Services/AttachmentPolicy.swift:AttachmentRecovery` | `pages/NativeChat.ets:sendDraft`, `startReply`, `restoreFailedAttachmentDraft` | `services/chat/store.ts:sendMessage`<br>`services/chat/drafts.ts:prepareDraftMessage`, `restoreUnsentDraft` |
| **上下文投影与 1M 升降级** | `service/ContextCompaction.kt:contextRounds`, `projectContextItems`, `recallRelevantHistory`, `shouldRelease1MMode`<br>`service/ContextRouting.kt:select` | `Services/ContextCompaction.swift:projectContextItems`, `recallRelevantHistory`<br>`Services/AIClient.swift:contextRounds` | `native/NativeContextCompaction.ets:projectNativeContextItems`, `shouldReleaseNative1MMode`<br>`native/NativeContextRecall.ets:recallNativeRelevantHistory`<br>`pages/NativeChat.ets:requestReply` | `services/chat/reply.ts:getContextRounds`, `toRequestMessages`<br>`services/chat/compaction.ts:projectContextItems`, `recallRelevantHistory`, `shouldRelease1MMode`<br>`services/chat/streamReply.ts` |
| **SSE 分帧与三协议解码** | `network/StreamFrames.kt:readStreamFrames`<br>`network/ResponseEventStream.kt:expectEnd`<br>`network/AnthropicStreamDecoder.kt`<br>`network/OpenAIStreamDecoder.kt`<br>`network/GeminiStreamDecoder.kt` | `Services/StreamFrameReader.swift`<br>`Services/AIClient.swift:streamAnthropic`, `streamOpenAI`, `streamGemini` | `native/NativeStreamLifecycle.ets`<br>`native/NativeReplyStream.ets:push`, `end`, `dispatch` | `services/api/sse.ts:ServerSentEventDecoder`, `readServerSentEvents`<br>`services/api/parseEvent.ts:readMessageEvent`<br>`services/api/openai.ts:parseOpenAIStream`<br>`services/api/gemini.ts:parseGeminiStream` |
| **状态归约、工具时间线与角标** | `service/LiveReply.kt:accept`, `complete`<br>`model/ReplyPresentation.kt:build`, `convertInlineNumericCitations` | `Services/ReplyStreamState.swift:apply`<br>`Models/ReplyPresentation.swift:convertInlineNumericCitations` | `native/NativeToolTimeline.ets:NativeToolTimeline.apply`<br>`native/NativeChatSources.ets`<br>`native/NativeReadLinks.ets` | `services/chat/reply.ts:applyEvent`, `settleReply`<br>`services/chat/view.ts:buildReplyView`, `convertInlineNumericCitations`, `getTotalThinkingSeconds` |
| **VSync 节流渲染与检查点** | `service/LiveReplyDelivery.kt:collect`<br>`viewmodel/TurnGeneration.kt:publish`<br>`ui/screens/LiveReplyRows.kt`<br>`data/SessionPersistenceCoordinator.kt:enqueueCheckpoint` | `Services/ChatStore.swift:LiveReplyStore`<br>`Services/StreamCheckpoint.swift`<br>`Services/StreamRecovery.swift`<br>`Views/ReplyProcessView.swift` | `pages/NativeChat.ets:paintLiveReplies`, `scheduleStreamCheckpoint`<br>`native/NativeToolTimelinePanel.ets:NativeLiveThoughtParagraphs` | `services/chat/streamReply.ts` (`requestAnimationFrame` / `LOW_PERF_STREAM_COALESCE_MS`)<br>`services/chat/sessionStore.ts:streamFlushes`, `persist` |
| **停止生成与前缀续写** | `viewmodel/ChatViewModel.kt:stopGenerating`, `continueReply`<br>`model/ChatModels.kt:canContinueReply` | `Services/ChatStore.swift:stopGenerating`, `continueReply` | `pages/NativeChat.ets:stopReply`, `canContinue`, `continueReply`, `resumeReplyInPlace`<br>`native/NativeReplyPrefill.ets` | `services/chat/store.ts:stopReply`, `continueReply`<br>`services/chat/reply.ts:canContinueReply` |
| **分支树演进与 `< 1/2 >` 切换** | `model/ChatModels.kt:ChatSession.visibleMessages`, `appendBranch`, `selectVersion`, `clonedAsBranch`<br>`viewmodel/TimelineProjection.kt` | `Models/ChatModels.swift` (`visibleMessages`, `appendBranch`, `selectVersion`)<br>`Views/ChatTimeline.swift` | `native/NativeConversation.ets:visibleMessages`, `appendBranch`, `messageVersions`, `selectMessageVersion`, `branchConversation`<br>`pages/NativeChat.ets:retry`, `edit`, `changeVersion` | `services/chat/branches.ts:getVisibleMessages`, `buildMessageVersions`, `appendBranch`, `selectVersion`, `cloneSessionAsBranch`<br>`services/chat/store.ts:regenerateReply`, `editMessage`, `selectMessageVersion` |
| **分时计费与用量归并** | `service/RequestUsage.kt:accept`<br>`service/ReplyBilling.kt:getBillingPeriod`, `calculateReplyBilling`, `estimateForMessage` | `Models/ChatModels.swift:MessageTokenUsage`<br>`Services/ReplyBilling.swift:resolvePeriod`, `estimateForMessage` | `native/NativeRequestUsage.ets:mergeNativeRequestUsage`<br>`native/NativeReplyBilling.ets:getNativeBillingPeriod`, `estimateNativeReplyBilling` | `services/api/usage.ts:mergeUsage`, `mergeOpenAIUsage`<br>`services/chat/billing.ts:getBillingPeriod`, `calculateReplyBilling` |

---

## 5. 已知跨端差异与深度走查风险清单

| 风险等级 | 涉及平台与精确位置 | 跨端差异或底层缺陷机制 | 实际影响与修复方向 |
| :---: | :--- | :--- | :--- |
| **High** | **Web**<br>`chat-demo/src/services/api/gemini.ts:239`<br>`chat-demo/src/services/api/client.ts:444-447` | `buildGeminiRequestBody` 仅从 `options?.customSystemPrompt?.trim()` 读取系统提示词，未回退读取统一请求对象的 `body.system.trim()`；而上游 `client.ts:444` 调用时未传 `customSystemPrompt`（对比 Android/iOS/HarmonyOS 均正常序列化 `systemInstruction`）。 | Web 端在 Google Gemini 协议下发起的所有对话 100% 静默丢失系统提示词，`systemInstruction` 恒不生成。应改为 `(options?.customSystemPrompt ?? body.system).trim()`。 |
| **High** | **Android**<br>`ui/components/NativeMarkdownView.kt:648, 2095-2101, 2205-2208` | `parseInlineParts` 将 `[label](https://...)` 解析为 `InlinePart.Link` 后，现代 Compose 渲染路径仅附加了蓝色下划线 `SpanStyle` 而未挂载 `LinkAnnotation.Url` / 点击回调，经典 `TextView` 路径也未挂载 `URLSpan` 与 `LinkMovementMethod`。 | Android 原生端助手回复、思考块与角色气泡中的所有行内 Markdown 超链接虽然呈现蓝色下划线样式，但点击无任何响应（底部引用卡片不受影响）。 |
| **Medium-High** | **Android / HarmonyOS / Web 跨端续写差异**<br>Android `AiStreamClient.kt:591, 686, 849`<br>HarmonyOS `NativeChatClient.ets:986, 1066`<br>Web `providerMessages.ts:286-297, 541-549` | `canContinueReply` 对协议无感知：<br>1. **OpenAI 协议**：三端均在 `messages` 末尾追加 `{ role: "assistant", content: prefixText }`，但未携带 DeepSeek Beta 要求的 `"prefix": true` 字段，标准 OpenAI `/v1/chat/completions` 网关会报 HTTP 400 或将其视作已结束轮次返回空串。<br>2. **Gemini 协议**：Web 端在 `assistant` 后额外补了一条 `role: "user"` 续写引导词，而 Android 与 HarmonyOS 直接以 `role: "model"` 结尾发往 `streamGenerateContent`，会被 Google 官方接口以 `400 INVALID_ARGUMENT`（末轮必须为 `user`）拒绝。 | 除 Anthropic / DeepSeek `/anthropic` 原生支持末尾 `assistant` Prefill 外，在第三方 OpenAI 或官方 Gemini 渠道点击“继续生成”易触发 400 失败或重复输出。应为 DeepSeek OpenAI 模式补 `"prefix": true`，为 Gemini 统一对齐 Web 端的尾随 `user` 续写指令（或隐藏不兼容渠道的续写按钮）。 |
| **Medium** | **iOS vs Android/HarmonyOS/Web 计费时段口径不一致**<br>iOS `Services/ReplyBilling.swift` vs Web `billing.ts` / Android `ReplyBilling.kt` / HarmonyOS `NativeReplyBilling.ets:74-95` | Web、Android、HarmonyOS 均按最新北京时间法定工作日 **`09:00–12:00` 与 `14:00–18:00`**（共 7 小时）判定为高峰 `peak`；iOS `ReplyBilling.swift` 按旧版连续区间 **`08:30–00:30` UTC+8** 判定高峰。 | 在北京时间午休（`12:00–14:00`）与晚间（`18:00–00:30`）生成的同一条消息，iOS 端估算的人民币费用为其余三端的 2 倍。需将 iOS 时段表同步至 `09:00–12:00` / `14:00–18:00`。 |
| **Medium** | **Android & iOS vs HarmonyOS 历史计费源污染**<br>Android `ReplyBilling.kt:229-244`<br>iOS `ReplyBilling.swift:230-244`<br>对比 HarmonyOS `NativeReplyBilling.ets:207-213` | 当历史消息的 `message.billingSource` 为空（如在第三方 Claude/GPT/Gemini 自定义渠道下生成的回复）时，Android 与 iOS 回退读取**当前全局激活的 `settings`** 判断是否支持计费；HarmonyOS 则严格要求消息自身持久化了受支持的 `billingSource`。 | 用户先用第三方 API Key 生成 Claude/GPT 回复，随后将当前账号切回 RankAI 或 DeepSeek 时，Android 与 iOS 会把历史第三方消息错误标上 DeepSeek 人民币预估账单。应统一对齐 HarmonyOS 的严格历史归属校验。 |
| **Medium** | **Web**<br>`chat-demo/src/services/api/gemini.ts:310-326, 471, 520-546` | 1. `utf8ByteOffsetToCodePointOffset` 将 Gemini 返回的 UTF-8 字节偏移转为了 **Unicode 码点数**，但下游按 UTF-16 下标或码点混用处理且 `groundingChunksByIndex[idx]` 在多帧下发时按帧内局部下标原地覆盖。<br>2. `reminders.ts:11-29` 在末尾为 `assistant` 的续写请求中未消费暂存的尾随 `latest_reminder`。 | Gemini 开启联网搜索且回答含 Emoji（单码点占 2 个 UTF-16 码元）或多帧增量下发 `groundingChunks` 时，引用角标位置可能左偏或指向被后帧覆盖的 URL。 |
| **Medium** | **Android**<br>`network/GeminiStreamDecoder.kt:83-94`<br>`ui/screens/ChatScreen.kt:2382-2408` & `LiveReplyRows.kt:134-161` | 1. `GeminiStreamDecoder` 对白名单（`STOP`、`MAX_TOKENS` 及 6 个旧安全码）之外的任何新 `finishReason`（如 `IMAGE_PROHIBITED_CONTENT`、`OTHER`、`LANGUAGE`）直接抛 `InterruptedStream`。<br>2. 流前多批次自动压缩期间，进度更新仅写入 `_uiState.compactingProgress` 而未唤醒 `liveReply` 的 `wakeChannel`，且 `LiveReplyRows` 未比对 `compactProgress` 字段变化。 | 1. Gemini 新增安全原因或非标结束码会把已完整生成的文本误判为网络断流；<br>2. Android 多段自动压缩在首个推理 Token 抵达前，气泡头部的 `1/3 -> 2/3` 进度文案冻结在首帧。 |
| **Medium** | **HarmonyOS**<br>`native/NativeSourcesPanel.ets:49`<br>`native/NativeThinkingSparkles.ets:126-131` | 1. `NativeSourcesPanel` 渲染来源卡片图标时调用 `NativeSourceLogo({ iconUrl: source.siteIcon })` 漏传了 `pageUrl: source.url`（对比行内缩略图传了 `pageUrl`）。<br>2. `NativeThinkingSparkles` 仅 `@Watch` 了 `animating`，未监听 `dark` / `muted` 变化。 | 1. OpenAI/Gemini 等不返回 `siteIcon` 的搜索来源在底部来源抽屉中无法触发 `/favicon.ico` 回退，全部显示通用灰链图标；<br>2. 思考面板挂载期间切换深浅色主题，星光 Canvas 保持旧主题配色不重绘。 |
