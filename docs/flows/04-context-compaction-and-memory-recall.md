# 04 — 长上下文自动/手动压缩、Token 双口径统计与关键词回溯全流程规范

本文档定义 Nuwa 四端（**Android Native**、**iOS Native**、**HarmonyOS NEXT**、**Web / Capacitor `chat-demo`**）统一实现的长对话非破坏性记忆压缩（Context Compaction）、规则附件跨段保活、0ms 本地逆文档频率（IDF）历史原文回溯、服务端实测 vs 本地 BPE 校准双口径 Token 统计，以及跨会话零费用记忆承接（Handoff）的端到端工程规范。

---

## 1. 核心架构设计与不变量（Core Architectural Invariants）

Nuwa 的长上下文引擎围绕以下五条不可妥协的架构不变量构建：

1. **100% 非破坏性树状锚定（Non-Destructive Branch-Aware Overlay）**：
   - 压缩绝不修改、截断或删除会话消息树（`messages`）中的任何原始节点。所有阶段记忆均作为独立的 `CompactionSpan` 追加存储在 `session.compactions` 列表中，通过起止消息 ID `(startMessageId, endMessageId)` 锚定区间。
   - **平行分支天然隔离**：`resolveActiveCompactions` 仅激活起止锚点**同时落在当前可见分支路径（`visibleMessages`）**且 `disabled != true` 的记忆块；当用户通过 `< 1/N >` 切换到另一条剧情分支时，不匹配的记忆块自动隐退，无需任何树拷贝或回滚。
   - **软停用秒级无损恢复**：用户点击“还原原文”仅将 `span.disabled` 置为 `true` 并刷新 `compactionsUpdatedAt`，原始对话立即重新进入请求上下文，且随时支持一键撤销恢复。

2. **四区（Zone 1–4）Prefix Cache 友好上下文投影**：
   为了最大化命中 DeepSeek / Anthropic / OpenAI / Gemini 服务端的前缀 KV 缓存（Prefix Cache），每次发包时由 `projectContextItems` 将上下文严格划分为四个单调稳定的区域：
   - **Zone 1（静态前缀层）**：系统提示词（普通助手身份或角色静态人设 + 常驻世界书 + 核心记忆）。
   - **Zone 2（冻结阶段记忆层）**：被活跃 `CompactionSpan` 覆盖的早期连续轮次折叠为协议兼容的合成 `user`（`<context_memory>` + 跨段保活规则附件）与 `assistant` 确认应答对。只要前序压缩块不变，追加新对话绝不改变 Zone 2 的字节序列与携带附件列表。
   - **Zone 3（原汁原味近期原文层）**：固定受保护的末尾 **`8` 轮**（`PROTECTED_TAIL_ROUNDS = 8`）未压缩原始问答，确保人物口癖、文风节奏与近期细节零损耗。
   - **Zone 4（当轮动态注入层）**：0ms 本地 IDF 检索命中的 `<recalled_memory>` 早期历史原文切片 + `latest_reminder`（时间/地理位置提示）+ 用户本轮提问与当轮附件。曾触发过回溯的未压缩历史轮次在后续轮次组装时保持 Append-Only 原位复原，直至被下一轮压缩折叠，绝不打碎 Prefix Cache。

3. **32K 扩展模式 `<->` 1M 长上下文通道施密特迟滞路由（Hysteresis Routing）**：
   - DeepSeek 等网关在请求携带扩展工具（`tools`）或自动标题（`title.enabled`）时会将输入上限收紧至 `32,768` tokens。
   - 当未开启联网搜索且提问不含 URL 时，若 `effectiveTokens + questionTokens >= 31,000`（`PROACTIVE_1M_TOKEN_THRESHOLD`）或携带需服务端展开的富文档，客户端主动剥离扩展字段切入 **1M 长窗口通道**；压缩完成后，仅当总输入回落至 **`< 27,000`**（`PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD`）**且**投影上下文中不含重型富文档/超 `40 KiB` 文本附件时才释放 1M 锁定（`shouldRelease1MMode`），形成 `4,000` tokens 迟滞带防止临界点反复震荡。

4. **平台代付路由与渠道级隐私授权隔离**：
   - 所有压缩摘要请求统一通过 `SponsoredSummarizer` / `streamRankAICompaction` 路由至平台内置免费通道（`RANKAI_BASE_URL` / `RANKAI_MODEL`，强制关闭 `thinking`、`search`、`title` 与原图上传），**零消耗用户自有 API 额度**。
   - 当用户处于非 RankAI 免费模式（如自配第三方 API Key 或 DeepSeek 开放平台账号）时，外发早期对话至 RankAI 压缩前必须通过绑定当前凭据哈希指纹（`MemoryAccess` / `compactionConsent` / `MemoryRouting` / `NativeModelRoute`）的显式隐私授权；一旦中途切换账号、密钥或网关地址，在途压缩任务立即中止（`abort` / `CancellationException`）。

5. **计费安全与防越压越长红线**：
   - 压缩请求一旦在服务端流出任何 SSE 事件或遇到网关超时/断连，严禁自动重发；仅在流前明确收到输入体积超限（HTTP `413` 或带超限语义的 `400`/`422`）时才允许二分拆块，且子块序列化字节必须严格小于被拒父块（`sentBytes < rejectedBytes`）。
   - 新摘要连同 `<context_memory>` 包装及确认回复的总估算 Token 必须严格小于原轮次总估算 Token（`wrappedCost < originalTokensEstimate`），否则判定为负收益拒收并保留原文。

---

## 2. 全链路时序图与分块执行状态机

### 2.1 发送前自动压缩、本地回溯与双口径写回时序图

```mermaid
sequenceDiagram
    actor User as 用户
    participant UI as 会话界面与状态环
    participant Orchestrator as 发送与压缩编排器
    participant Engine as ContextCompaction核心引擎
    participant Consent as 隐私门禁与熔断器
    participant Sponsor as SponsoredSummarizer免费路由
    participant Guard as CompactionGuard乐观锁
    participant MainLLM as 用户当前主对话渠道

    User->>UI: 点击发送消息 (或手动点击立即整理)
    UI->>Orchestrator: 提交当轮草稿与可见分支历史
    Orchestrator->>Engine: inspectContextStats (计算 effectiveTokens 与未压缩轮数)
    Engine-->>Orchestrator: ContextStats (判定 shouldAutoCompact / 空洞区间)

    alt 满足自动压缩阈值 或 用户手动触发批量整理
        Orchestrator->>Consent: 校验渠道隐私授权 & AutomaticSummaryGate 熔断态
        Consent-->>Orchestrator: 授权通过 (绑定当前凭据 Scope 与取消信号)
        Orchestrator->>Engine: selectAutoCompactionTargets / selectBatchCompactionTargets
        Engine-->>Orchestrator: 待压缩分块队列 (保护末尾 8 轮，扫描全部未覆盖空洞)

        opt 分块总数 > 3 且首块包含第 1 轮
            Orchestrator->>Sponsor: 串行执行首块 (提炼开篇人设与硬性规则锚点)
            Sponsor-->>Guard: 返回流式摘要文本 + stop_reason
            Guard->>Guard: 校验 end_turn + 净节省 + 分支原文未变
            Guard-->>Orchestrator: 原子落盘第 1 段 CompactionSpan (推进 compactionsUpdatedAt)
        end

        par 最高 3 路并发 Worker 追赶剩余分块 (<=3 块时串行保证衔接)
            Orchestrator->>Engine: recentPreviousSummaries (首段开篇锚点 + 最近 2 段)
            Orchestrator->>Engine: CompactionPrompt (识别 CREATIVE/GENERAL + 提取 16k 预算规则文档摘录)
            Orchestrator->>Sponsor: POST RankAI 免费摘要接口 (thinking=off, imageCap=0)
            Sponsor-->>Guard: 汇总流式文本与 <!-- KEYWORDS: ... -->
            Guard->>Guard: 剥离关键词 + 校验 wrapped < original + 乐观锁比对
            Guard-->>Orchestrator: 逐块即时落盘并刷新进度 (done / total)
        end
    end

    Orchestrator->>Engine: recallRelevantHistory(query, visibleMessages, compactions)
    Engine-->>Orchestrator: 0ms 本地 IDF 命中 Top-2 历史原文切片 (<recalled_memory>)
    Orchestrator->>Engine: projectContextItems + CompactionAttachmentPolicy
    Engine-->>Orchestrator: 投影序列 (<context_memory> + <=4 文档/<=6 图 + 未压缩原文轮)

    Orchestrator->>MainLLM: 发送组装后的多协议流式请求 (打上当前 contextVersion)
    MainLLM-->>Orchestrator: SSE 流式增量 + message_delta / usage 真实输入统计
    Orchestrator->>UI: 渲染回复气泡 + RecalledMemoryPill + 更新双口径上下文状态环
```

### 2.2 分块压缩容错降级与验收门禁流程图

```mermaid
flowchart TD
    A["开始处理待压缩分块 Target"] --> B{"乐观锁预检会话与分支未变?"}
    B -->|"已切分支或原文被改"| Z1["抛 StaleCompaction / changed 立即中止批次"]
    B -->|"校验通过"| C["识别 CREATIVE / GENERAL 场景并提取本地文本与 DOCX 规则摘录"]
    C --> D{"存在父块被拒字节上限 rejectedBytes?"}
    D -->|"是且当前字节 >= rejectedBytes"| E{"可剥离 previousSummaries?"}
    E -->|"是"| F["清空或仅留首段既有摘要并重算序列化字节"]
    F --> G{"重算后字节 < rejectedBytes?"}
    E -->|"否"| Z2["拒收当前块 (too_large) 保留该段原文"]
    G -->|"否"| Z2
    G -->|"是"| H["发往 SponsoredSummarizer (RankAI 免费通道)"]
    D -->|"无上限或已严格缩小"| H

    H --> I{"请求与 SSE 流返回结果?"}
    I -->|"流前 HTTP 413 或 400/422 明确输入超长"| J{"当前块轮数 >= 4?"}
    J -->|"是"| K["splitCompactionTarget 中点二分拆为左右子块并记录 rejectedBytes"]
    K --> L["推回队列头部继续调度 (total + 1)"]
    J -->|"否 (< 4 轮不可再拆)"| M{"尚未剥离 previousSummaries?"}
    M -->|"是"| N["标记 strippedPreviousSummaries=true 推回队首重试一次"]
    M -->|"否"| Z2

    I -->|"HTTP 429 / 408 / 5xx / 网络断连 / 半截流"| Z3["pauseQueue 暂停后续新块派发 (放行在途成功块落盘，记入失败报告阻断自动重试)"]
    I -->|"HTTP 401 / 402 / 403 鉴权或配额拒绝"| Z4["Halt 立即熔断取消同批所有任务"]
    I -->|"收到完整流响应"| O{"stop_reason == end_turn/stop 且正文合法非模板?"}
    O -->|"否 (如 length/max_tokens 截断或含残留标签)"| Z5["拒收该块 (truncated / invalid) 保留该段原文"]
    O -->|"是"| P["剥离末尾 KEYWORDS 注释并计算 <context_memory> 包装后总 Token"]
    P --> Q{"包装后成本 < 原轮次估算 Token?"}
    Q -->|"否 (越压越长)"| Z6["拒收该块 (noGain / no_savings) 保留该段原文"]
    Q -->|"是"| R{"CompactionGuard 二次核验乐观锁与无重叠?"}
    R -->|"冲突"| Z1
    R -->|"通过"| S["合入 session.compactions，按需清理 100% 覆盖的未手改旧停用块，推进 compactionsUpdatedAt"]
```

---

## 3. 自动触发阈值、空洞扫描与手动批量压缩机制

### 3.1 有效上下文轮次提取（`contextRounds`）
只有同时满足以下条件的相邻消息对 `(user, assistant)` 才构成 `1` 个有效上下文轮次（1-based 计轮）：
- `user` 消息后面紧跟 `assistant` 消息；
- `assistant.status` 为已完成（`DONE`）或用户手动停止（`STOPPED`）；
- `assistant.stopReason != "refusal"`（安全拒答轮次严禁回传或进入摘要）；
- 不包含归档导入的富媒体占位模板块（`!hasTemplateBlock` / `nativeArchivedReplyTemplate == undefined`），且有效回答纯文本非空。

### 3.2 自动压缩四重阈值与防抖设计
发送非续写（`prefix == null`）消息前，若会话与全局自动压缩开启（角色 1v1 单聊固定默认开启），按以下常量判定 `shouldAutoCompact`：

| 常量名称 | 数值 | 工程语义与防抖设计目的 |
| :--- | :--- | :--- |
| `PROTECTED_TAIL_ROUNDS` | `8` 轮 | 自动压缩绝对不触碰的近期原文保护区，维持近期语气、口癖与在场动作细节。 |
| `AUTO_COMPACT_UNCOMPACTED_ROUNDS` | `20` 轮 | 未压缩轮数达 20 轮（扣除 8 轮尾部后可压 12 轮）时触发一次区块折叠。 |
| `AUTO_COMPACT_TOKEN_THRESHOLD` | `28,000` tokens | **首次压缩触发线**（当前尚无任何活跃摘要时）：赶在 DeepSeek `32,768` 扩展工具墙前提前压缩，避免掉入无工具的降级模式。 |
| `AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD` | `24,000` tokens | **增量压缩触发线**（已有活跃摘要后）：仅统计**未压缩轮次**的累计 Token（`uncompactedTokens >= 24,000`），彻底解决早期摘要已占 15K+ Token 时每隔 5~6 轮就反复触发压缩打碎 Prefix Cache 的抖动问题。 |
| `AUTO_MIN_COMPACTABLE_ROUNDS` | `10` 轮 | 常规自动压缩要求保护区外至少攒够 10 轮未覆盖对话才启动。 |
| `AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS` | `64,000` tokens | **紧急水位兜底线**：当总 `effectiveTokens >= 64,000` 时，哪怕未攒够 10 轮，只要保护区外有 `>= 6` 轮（`AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS = 6`）即强制启动减压。 |
| `MAX_COMPACT_ROUNDS_PER_SPAN` / `MAX_COMPACT_TOKENS_PER_SPAN` | `25` 轮 / `26,000` tokens | 自动压缩单块上限（按 0.65 CJK 权重约合 4 万汉字），而且采用**渐进止步策略**：每规划一块即扣减剩余未压缩轮数与 Token（预估新摘要占 `+900` tokens），一旦回落到自动阈值以下立即停止切分，绝不过度折叠中近期原文。 |

### 3.3 手动批量整理、全空洞扫描与并发二分拆块
当用户在记忆面板点击“立即整理记忆”时，执行 `selectBatchCompactionTargets`：
1. **全空洞扫描（`collectUncoveredRanges`）**：线性扫描 `[0, totalRounds - tailKeep)` 内所有未被活跃摘要覆盖的区间（包括此前某块失败或被用户单段还原留下的前部空洞），彻底消除“前块失败、后块成功导致空洞被永久跳过”的死锁。
2. **动态二段尾部保留（`manualTailKeep`）**：当未压缩轮数 `>= 10` 时默认保留末尾 `8` 轮；若用户在整理后仍想极致压缩剩余短对话（未压缩轮数 `< 10`），第二次点击可自动将尾部保护收缩至 `2` 轮（`MANUAL_MIN_TAIL_ROUNDS = 2`，最少可压 `MANUAL_MIN_COMPACTABLE_ROUNDS = 2` 轮）。
3. **40 轮 / 32K 分块与防孤儿尾块均衡切分**：手动批量模式按 `BATCH_MAX_ROUNDS_PER_SPAN = 40` 轮、`BATCH_MAX_TOKENS_PER_SPAN = 32,000` tokens（约 4.9 万汉字）切分导入的数百轮长历史。若某连续区间的最后剩余不足 `5~6` 轮（极易因 `<context_memory>` 包装成本高于短原文而被净节省门禁拒收）或仅剩 `1` 轮孤儿，规划器自动与前一块对半均衡借调轮次（同时确保两侧均不超 `32,000` tokens）。
4. **首块锚点串行 + 3 路并发追赶（`BATCH_COMPACT_CONCURRENCY = 3`）**：
   - 当待处理分块数较多且首块包含第 1 轮（`startRoundNumber == 1`）时，调度器**强制先串行跑完首块**并落盘，使后续并发块能通过 `getLivePreviousSummaries` 拿到第 1 段提炼出的核心人设与世界观锚点；
   - 随后拉起最多 `3` 个并发 Worker 消费队列；
   - 遭遇流前 HTTP `413` 或明确上下文超长的 `400`/`422` 时，对 `>= 4` 轮的分块执行 `splitCompactionTarget` 中点二分并记录父块 `rejectedBytes`，拆出的左右子块压回队首；若已缩至 `2~3` 轮不可再拆，则尝试剥离 `previousSummaries`（`strippedPreviousSummaries = true`）做最后一次降级尝试。

---

## 4. 场景识别、提示词工程、既有摘要衔接与免费压缩路由

### 4.1 `CompactionScenes` 创作/陪伴 vs 通用协作 O(1) 场景识别
压缩器不依赖任何额外 LLM 请求，在本地对切片的**前 6 轮 + 后 4 轮**执行常数时间启发式判定：
- **直接祈使快速通道**（Android `CompactionScenes.request` / HarmonyOS `EXPRESSIVE_SCENE_REGEX` / iOS `CompactionRules.styleSignal`）：只要用户提问句首直接发出角色扮演、写小说/散文/剧本或“陪我聊聊/安慰我”等情感陪伴请求，命中 **1 次**即锁定为 `CREATIVE`（跳过技术讨论中偶然引用的引号文字）。
- **文学与设定线索累积**：扫描问答双方的设定词（`角色扮演|人设|世界观|小说|剧情|伏笔|口癖|第一章|修仙|穿越`）、直角引号台词（`「...」` / `『...』`）及人物神态动作描写（`他/她...说道/低声/轻笑/皱眉`），累计满 **3 处**即判定为 `CREATIVE`。
- **会话级场景继承**：若当前会话已有任一活跃摘要标题包含 `"剧情记忆"`，或全会话首尾采样达标，后续过渡性日常分块自动继承 `CREATIVE`（生成标题 `第 X–Y 轮剧情记忆`；否则为 `GENERAL`，标题 `第 X–Y 轮对话记忆`），避免同一长篇会话体裁断裂。

### 4.2 `CompactionPrompt` 附件规则摘录与既有摘要衔接
1. **既有摘要“首段锚点 + 最近两段”衔接（`MAX_PREVIOUS_SUMMARIES_IN_PROMPT = 3`）**：
   - 若当前分块前方的活跃摘要不超过 3 段，全量注入 `【既有记忆】`；
   - 若超长会话前方已有数十段摘要，固定选取 **`[preceding[0], preceding[n-2], preceding[n-1]]`**（始终保留第 1 段开篇核心设定/人设/规则锚点 + 紧邻当前分块的最近 2 段记忆），既防止请求体积爆炸，又杜绝后期遗忘开篇设定。
2. **有界附件规则摘录（整块 `16,000` 字 / 单文件 `6,000` 字）**：
   - 仅提取未标记 `excludeFromMemory` 的非图片可读文档（支持 UTF-8 / UTF-16 BOM / GBK 纯文本及流式剥离 XML 标签的 `.docx` `word/document.xml`；iOS 端在用户显式授权下额外支持端侧 Apple `Vision` 离线图片 OCR）。
   - 单文件超出预算时采用 **70% 头部 + 30% 尾部** Surrogate-safe / UTF-8 码点安全双窗口截断（`DocumentExcerpt.fit` / `headAndTail` / `boundedNativeExcerpt`），兼顾开篇总则与文末禁忌补充。
   - **超大规则文档优先均分（Android `CompactionPrompt.excerpts`）**：超过 `80 KiB` 无法在后续请求中原件透传的纯文本规则文件拥有最高摘录优先级（Priority 3），且多个规则文档按 `remaining / rulesLeft` 公平共享 `16,000` 字配额，防止排在前面的单个大附件耗尽预算。
   - **幻觉抑制守卫**：对于图片或未能读取正文的二进制文档（如 PDF），提示词显式注入 `（仅依据对话文字记录已提及的要点，不猜测图片/文档内容）`，严禁摘要模型根据文件名脑补规则。
3. **分场景结构化大纲与尾部关键词索引**：
   - `CREATIVE` 提示词要求区分硬性规则与文风示例（不擅自推断未知性别/关系，不把散文偏好写成死命令），按需输出：`### 0. 硬性格式、篇幅与写作约束`（无明确要求时省略）-> `### 1. 核心设定与人设锚点`（首块完整提炼，后续块仅记新增/变更）-> `### 2. 剧情脉络` -> `### 3. 人物状态与关系变化` -> `### 4. 关键物品、约定与未回收伏笔` -> `### 5. 尾声衔接锚点（时间、地点、在场人物与动作）`。
   - `GENERAL` 提示词按需输出：`### 0. 硬性格式、输出规范与约束` -> `### 1. 核心目标与约束偏好` -> `### 2. 已确认的结论与关键事实` -> `### 3. 重要细节` -> `### 4. 未决问题与后续衔接点`。
   - 两类模板均强制要求在最后一行输出 `<!-- KEYWORDS: 关键词1、关键词2、... -->`（5–12 个专有名词/实体词），由客户端正则剥离存入 `CompactionSpan.keywords`（长度 2–24 去重）供本地 0ms 回溯检索使用。

---

## 5. 完整性门禁（`CompactionGuard`）与跨段附件保留策略（`CompactionAttachmentPolicy`）

### 5.1 `CompactionGuard` 四道安全验收门禁
1. **流完整性与 `finish_reason=length` 截断拦截**：
   - 必须收到协议级正常结束原因（Anthropic / 统一事件 `stop_reason == "end_turn"`，OpenAI 原生 `finish_reason == "stop"`）及流结束帧（`message_stop` / `[DONE]`）；
   - 任何 `max_tokens` / `length` 截断、网络提前 EOF、流内错误帧、空正文、含模板占位块或残留 `<think>` / 未剥离 `<!-- KEYWORDS:` 的输出一律拒收，绝不落盘覆盖原对话。
2. **防越压越长（净节省硬门槛）**：
   - 将候选 `CompactionSpan` 连同该段实际会被选中的 `carriedFiles` 一起传入 `toCompactionMessagePair` 生成真实线上 `<context_memory>` `user` 消息与 `assistant` 确认消息，按同一分词估算器计算 `wrappedTokens = estimate(userText) + estimate(assistantText) + 16`；
   - 必须满足 **`wrappedTokens < target.originalTokensEstimate`**，否则抛出 `noGain` / `no_savings` 拒收。
3. **乐观并发提交锁（防并发过期写回）**：
   - 批次启动时快照 `sessionId`、当前可见分支消息序列/对象引用及 `compactions` 列表（或 `compactionsUpdatedAt` 版本号）；
   - 每个并发 Worker 返回摘要准备落盘前，以及数据库写事务内，均核验用户在压缩期间**未切换分支、未编辑/重生成被覆盖轮次、未手动修改其他记忆块**，且新跨度与已有活跃跨度无任何轮次重叠；一旦失配立即抛出 `StaleCompaction` / `changed` 丢弃过期摘要。
4. **安全淘汰旧停用记忆**：
   - 当用户重新整理含已停用记忆（`disabled == true`）的会话时，仅在某条旧停用记忆未被用户手工校订（`!editedByUser`）且其覆盖轮次已被本批次新成功生成的活跃摘要 **100% 覆盖**时才将其物理移除；若重整理中途暂停或部分失败，未触及区间的旧停用备份完好保留。

### 5.2 `CompactionAttachmentPolicy`：4 文档 + 6 图片跨段去重保留预算
文本摘要无法替代用户早先上传的 PDF 排版手册、人设参考图或数万字格式规范附件。`CompactionAttachmentPolicy`（Web/iOS/鸿蒙对应 `selectCarriedAttachmentsBySpan`）在投影时跨所有活跃压缩段统一执行预算筛选：
- **显式原件优先排他**：若某个附件已在**未压缩尾部轮次**或**本轮待发送草稿**中出现，压缩段自动跳过该文件，避免同一请求重复上传两份相同附件。同时跳过用户在记忆附件列表中手动关闭的 `excludeFromMemory == true` 附件。
- **跨轮次内容去重键（`attachmentDedupKey`）**：优先提取本地内容寻址文件名的 24–64 位 SHA-256 十六进制前缀（`hash:<hex>`），其次回退渠道作用域远端键 `(serverIdScope, serverId)` 或本地附件 `id`。同一规则文件被用户重发多次时自动合并去重、继承最高规则优先级，并锚定到最新所在段。
- **三级规则信号打分**：
  - **Priority 3（最高）**：文件名或所在轮用户提问命中规则信号正则（`格式|规则|要求|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|对话|提示词|指令|世界观|角色卡|背景|大纲|禁止|必须|不要|切记|规范|遵守|strict|rule|format|prompt|style|guideline`）；
  - **Priority 2**：会话开场前 3 轮（`roundIndex < 3`）上传的奠基附件，或用户简短提问（`<= 40` 字）且助手开头 320 字内明确回复确认遵守（`明白|收到|好的|严格遵守|遵循|记住`）；
  - **Priority 1**：普通历史参考附件。
- **体积与数量硬上限**：
  - 跨所有压缩段总计最多携带 **`4` 份文档**（`MAX_CARRIED_COMPACTION_DOCS = 4`）与 **`6` 张图片**（`MAX_CARRIED_COMPACTION_IMAGES = 6`）；
  - 文档单文件上限：普通纯文本 `<= 40 KiB`；Priority 3 规则纯文本放宽至 `<= 80 KiB`（HarmonyOS 放宽至 `200 KiB`）；富版式文档（PDF / Office 等）`<= 5 MiB`。
  - **开场规则图保底槽位**：按 `priority DESC -> roundIndex DESC` 选出最近 6 张图后，若开场规则图被后续多张同优先级配图挤出前 6，自动用最早的开场规则图置换第 6 个槽位，确保开篇人设/排版参考图永不丢失。

---

## 6. `<context_memory>` 投影、硬性规则强调与 `<recalled_memory>` 原文回溯

### 6.1 `<context_memory>` 合成对与硬性规则零损耗闭环
在早期的上下文压缩设计中，若将规则提取做成每次发包动态扫描拼接的独立函数（早期原型中的 `extractActiveRules`），会导致每次新增规则时前序消息字节变动从而击穿服务端 Prefix Cache。Nuwa 现行四端架构将其演进为**“摘要期结构化提炼 + 投影期原件挂载 + 尾注强约束”**的 Prefix-Cache 不变式三层闭环：
1. **摘要期 `### 0.` 规则专章与免去重豁免**：`CompactionPrompt` 将用户明确指定的量化字数、视角、模板与禁忌单列于摘要顶部的 `### 0.` 章节原话保留，且在增量摘要规则中明确规定“剧情不重复抄写，但硬性格式与写作约束即使重申也必须完整保留”。
2. **投影期原件块挂载**：`toRequestMessages` / `buildOpenAIRequestMessages` / `buildGeminiRequestMessages` 将该段选出的 `carriedFiles`（作为 `file_id` 引用块、内联图片或纯文本块）与 `<context_memory>` 文本一同组装进同一条合成 `user` 消息。
3. **合成对格式与防脑补尾注**：
   ```xml
   <context_memory title="第 1–20 轮剧情记忆" rounds="20">
   ### 0. 硬性格式、篇幅与写作约束
   - 每轮回复保持第三人称过去时，对话使用直角引号「」...
   ...
   </context_memory>
   以上是此前已整理的对话记忆，并随本段原样保留了此前发送的规则/参考附件（写作规范.docx）。请严格遵循记忆与附件中的格式规范、字数/篇幅要求、设定、禁忌与上下文状态，自然承接后续对话。
   ```
   紧跟固定 `assistant` 应答：`已载入此前记忆，我将保持上下文与设定连贯继续。`，严格满足所有模型网关的 `user`/`assistant` 角色交替校验。

### 6.2 `<recalled_memory>` 0ms 本地 IDF 历史原文切片检索
当早期某轮的具体台词、密码、暗号或定情信物细节在高层摘要中被概括，而用户在数十轮后追问“你还记得当初那块玉佩上刻着哪八个字吗？”时，客户端在发包前执行 **0ms 纯本地确定性回溯**（`recallRelevantHistory` / `recallCoveredNativeRounds`）：
1. **双条件触发门禁**（满足其一才启动打分，日常顺聊零误触）：
   - 用户当轮提问命中 `RECALL_INTENT_REGEX`（`记得|记不记得|来着|当初|之前|最早|上次|那次|刻着|写着|发誓|答应|说过|原话|临终|暗号|真名` 等）；
   - 或用户提问以合法词边界（英文防子串误匹配）命中了某段活跃摘要的 `keywords`，**且该关键词未在当前未压缩尾部原文中出现**。
2. **查询分词与平滑 IDF 加权模型**：
   - 对长提问采样前 `500` + 后 `300` 共 `800` 字，按优先级提取最多 `96` 个去重词项：命中的摘要 `keywords` -> 引号内专名（2–12 字）-> ASCII 标识符 -> 汉字连续片段的 `3-gram` 与 `2-gram`（过滤高频停用词）。
   - 在总共 $N$ 个已压缩覆盖轮次上统计每个词项的文档频率 $df$，仅保留 $1 \le df \le \max(3, \lfloor 0.12 N \rfloor)$ 的高区分度词项（精确索引词豁免上限），计算权重：
     $$w(t) = \left(\ln\frac{N + 1}{df + 0.5} + 0.5\right) \times \text{lenBoost}(t) \times \text{kwBoost}(t) \times \text{tailPenalty}(t)$$
     其中：词长 $\ge 3$ 时 $\text{lenBoost} = 1.5$（否则 $1.0$）；属于摘要 `keywords` 时 $\text{kwBoost} = 1.6$（否则 $1.0$）；若该词已在未压缩尾部出现则施加 $\text{tailPenalty} = 0.35$。
3. **尾部已召回轮次去重与聚焦段落裁剪**：
   - 扫描当前未压缩尾部各轮 `reply.recalledMemory.roundNumbers`，**跳过近期已注入过的历史轮号**，杜绝连续追问时重复塞入同一段历史。
   - 过滤得分 $\ge \text{threshold}$（$N \ge 30$ 时为 `8.0`，否则为 `4.2`）的最高分 **Top-2** 轮次，恢复按时间升序排列，每轮对 `user` 和 `assistant` 各自定位命中词最密集的段落并前后扩展裁剪至 `<= 700` 字，封装进 Zone 4：
   ```xml
   <recalled_memory note="以下仅是较早时间点的历史原文切片，仅供核对具体细节；人物当前关系与场景状态请严格以近期对话为准">
   [第 5 轮原始片段 · 第 1–20 轮剧情记忆]
   用户：...
   助手：...
   </recalled_memory>
   ```
   `note` 属性专门防止模型因读到早期切片而把人物关系退回初识阶段。同时 UI 在该条助手回复顶部渲染可点击的蓝点胶囊 `已回溯第 5 轮历史细节`（`RecalledMemoryPill`）。

---

## 7. Token 双口径统计与跨会话承接（`Handoff`）

### 7.1 服务端真实 `usage` vs 本地 `0.65` BPE 估算双口径机制
| 维度 | 口径一：本地投影估算（`estimatedProjectedTokens`） | 口径二：服务端实测输入（`measuredInputTokens`） | 融合决策水位（`effectiveTokens`） |
| :--- | :--- | :--- | :--- |
| **计算公式** | $\lceil 0.65 \times N_{\text{CJK}} + 0.3 \times N_{\text{other}} \rceil$，每轮未压缩问答另加 `+16` 帧开销；汇总活跃摘要文本 + 未压缩轮次。 | 服务端返回 `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`（多阶段请求仅取单次主窗口请求值，不混入累加计费值）。 | 若存在**同记忆版本**且**满足一致性下界**的最新实测值则取实测值；否则平滑回退取 `estimatedProjectedTokens`。 |
| **校准依据** | DeepSeek 中文 BPE 实测约 `0.60~0.65 tokens/汉字`；消除旧式 `1.5x` 高估导致 `<32K` 对话过早误跳 1M 通道的问题。 | 包含系统提示词、`<recalled_memory>`、工具定义及服务端解析 PDF/DOCX 展开后的真实 Token 数。 | 兼顾服务端附件展开后的真实体积与本地编辑/还原记忆后的零延迟响应。 |
| **过期与异常剔除** | 每次记忆增删改、开关或分支切换后在内存 O(N)（带 LRU 缓存）即时重算。 | 通过消息携带的 `contextVersion` / `requestContext.revision` 比对当前会话记忆版本；不一致时在面板标注 `（整理前）` / `(before changes)`。 | 额外校验 `measured >= estimatedProjectedTokens * 0.3`（`STALE_USAGE_RATIO_THRESHOLD`），防止旧版备份还原全文后误采纳历史残留的极小实测值。 |
| **驱动的 UI / 策略** | 顶栏四色状态环与记忆面板主进度条（`pressure = estimated / 1,000,000`：`<50%` 绿/自动压缩蓝，`>=50%` 黄，`>=75%` 橙，`>=90%` 红）。 | 记忆面板副标题单独展示 `最近已报告的实际输入 · X tokens`，并写入脱敏诊断日志 `P=... U=...`。 | 驱动 `28K` / `64K` 自动压缩触发器与 `31K` 进入 / `27K` 退出 1M 长上下文路由。 |

### 7.2 跨会话零费用承接（`Handoff`）
当单会话逼近 1M 物理极限、或用户希望保留主线设定开启新支线时，点击记忆面板“带记忆开新对话 / 复制记忆”触发 `buildHandoffPrompt` / `buildSessionHandoffText`（纯本地 0 Token 消耗，总长硬上限 `MAX_HANDOFF_CHARS = 36,000` 字符）：
1. **第一优先级保底近期原文**：先从预算中划出末尾未压缩原文衔接区（已有阶段记忆时取最近 **`4` 轮** `HANDOFF_TAIL_ROUNDS_WITH_MEMORY`，单条限 `1,200~1,600` 字；无记忆时取最近 **`6` 轮** `HANDOFF_TAIL_ROUNDS_NO_MEMORY`，单条限 `1,500` 字，超长单条按 45% 头 + 55% 尾保留）。
2. **第二优先级编排首尾阶段记忆**：在剩余预算（保底至少 `1,200~4,000` 字）内装载所有活跃 `CompactionSpan`；若总字数超预算，**固定保留第 1 段开篇设定锚点**，再从最新一段向前倒序装入尽可能多的近期记忆，中间省略部分标注 `（中间已省略 N 段较早阶段记忆，如需完整细节可随时回原对话查阅）`。
3. **平滑接力**：分场景生成引导头与确认尾注，调用 `setDraftText(null, handoffText)` 一键切换至新建空白会话并填入输入框草稿，原会话 100% 原样保留。

---

## 8. 四端精确调用链对照表

| 职责模块 | Android Native (`com.rankchord.nuwa.nativeapp`) | iOS Native (`ios/Nuwa`) | HarmonyOS NEXT (`harmony/entry/src/main/ets`) | Web / Capacitor (`chat-demo/src`) |
| :--- | :--- | :--- | :--- | :--- |
| **Token 估算与上下文统计** | `service/ContextCompaction.kt`<br>`estimateTextTokens` (`WeakReference` 4096 LRU)<br>`inspectContextStats` | `Services/ContextCompaction.swift`<br>`estimateTextTokens` (UTF-8 字节直扫 + `NSCache`)<br>`inspectContextStats` | `native/NativeContextCompaction.ets`<br>`estimateNativeTextTokens` (FNV-1a 256 LRU)<br>`inspectNativeContextStats` | `services/chat/compaction.ts`<br>`estimateTextTokens`<br>`inspectContextStats` |
| **分块规划（自动 / 批量 / 拆块）** | `ContextCompaction.selectBatchCompactionTargets(isAuto)`<br>`splitCompactionTarget` | `ContextCompaction.selectAutoCompactionTargets` / `selectBatchCompactionTargets` / `splitCompactionTarget` | `selectAutoNativeCompactionTargets` / `selectBatchNativeCompactionTargets` / `splitNativeCompactionTarget` | `selectAutoCompactionTargets` / `selectBatchCompactionTargets` / `retryCompactionTargets` / `splitCompactionTarget` |
| **场景识别与提示词组装** | `service/CompactionScenes.kt` (`detect`)<br>`service/CompactionPrompt.kt` (`system`, `user`, `excerpts`) | `ContextCompaction.detectConversationScene`<br>`CompactionRules.styleSignal`<br>`formatTranscriptForCompaction` | `detectNativeConversationScene`<br>`systemPromptForCompactionScene`<br>`formatTranscriptForNativeCompaction` | `detectConversationScene`<br>`COMPACTION_SYSTEM_PROMPT_*`<br>`formatTranscriptForCompaction` |
| **附件文本 / DOCX 摘录** | `service/AttachmentStore.kt` (`readTextForCompaction`, `extractDocxPlainText`) + `service/DocumentExcerpt.kt` | `Services/AttachmentStore.swift` (`readTextForCompaction`) + `Services/CompactionRules.swift` (`excerpt`, `imageText` Vision OCR) | `native/NativeDocumentExcerpt.ets` (`boundedNativeExcerpt`) + `native/NativeBackupZip.ets` (`extractNativeWordXmlPlainText`) | `services/chat/compactionAttachments.ts` (`compactionDocumentText`) + `compaction.ts` (`extractPlainTextFromWordXml`) + `textExcerpt.ts` |
| **隐私授权与失败熔断器** | `viewmodel/MemoryAccess.kt` (`allowsSummary`)<br>`viewmodel/AutomaticSummaryGate.kt` | `Services/MemoryRouting.swift` (`compactionCredential`)<br>`Services/CompactionValidation.swift` (`CompactionRetryState`) | `native/NativeModelRoute.ets` (`nativeCompactionNeedsConsent`, `nativeAutomaticCompactionEnabled`) | `services/chat/compactionConsent.ts` (`mayAutoCompact`, `watchCompactionConsent`)<br>`session.compactionReport` |
| **平台免费摘要传输客户端** | `service/SponsoredSummarizer.kt` (`generate` -> `AiStreamClient.streamChat`) | `Services/SponsoredCompactionWorker.swift` -> `AIClient.collectSummary` | `NativeCompactionRunner.summarizeTarget` -> `NativeChatClient.send` | `compaction.ts` (`generateCompactionSpan`) -> `services/api/client.ts` (`streamRankAICompaction`) |
| **并发批次调度与超限恢复** | `service/CompactionBatch.kt` (`run`) | `Services/ChatStore.swift` (`compactSession`) + `CompactionRecovery.action` | `NativeCompactionRunner.runTargets` + `native/NativeCompactionRecovery.ets` (`nativeCompactionRecovery`) | `services/chat/compactionCoordinator.ts` (`compactSession`, `stopCompaction`) |
| **完整性校验与乐观锁合并** | `service/CompactionGuard.kt` (`CompactionResponse.asSpan`, `CompactionGuard.merge`) | `Services/CompactionValidation.swift` (`validateSummary`, `canCommit`) | `acceptNativeCompactionSummary` + `NativeCompactionCommitGuard.commit` | `readCompactionSummary` + `estimateWrappedSummary` + `isCurrentCompactionTarget` + `upsertCompactionSpan` |
| **跨段保活附件筛选（4 文档 + 6 图）** | `service/CompactionAttachmentPolicy.kt` (`retainedFiles`) + `service/MemoryAttachments.kt` | `ContextCompaction.selectCarriedAttachmentsBySpan` | `selectCarriedNativeAttachmentsBySpan` | `selectCarriedAttachmentsBySpan` |
| **上下文投影与 1M 迟滞路由** | `ContextCompaction.projectContextItems` / `toCompactionMessagePair` + `service/ContextRouting.kt` (`select`) | `ContextCompaction.projectContextItems` / `shouldRelease1MMode` + `AIClient.swift` | `projectNativeContextItems` / `toNativeCompactionMessagePair` / `shouldReleaseNative1MMode` | `projectContextItems` / `toCompactionMessagePair` / `shouldRelease1MMode` + `services/chat/streamReply.ts` |
| **0ms 本地 IDF 记忆回溯** | `ContextCompaction.recallRelevantHistory` | `ContextCompaction.recallRelevantHistory` + `CompactionRules.RecallIndex` | `native/NativeContextRecall.ets` (`recallCoveredNativeRounds`) | `compaction.ts` (`recallRelevantHistory`) + `services/chat/memoryIndex.ts` |
| **双口径 Usage 绑定与 Handoff** | `service/RequestUsage.kt` (`contextVersion`)<br>`ContextCompaction.buildHandoffPrompt` | `MessageTokenUsage.measuredInput`<br>`ContextCompaction.buildSessionHandoffText` | `native/NativeRequestUsage.ets` (`requestCompactionsUpdatedAt`)<br>`buildNativeSessionHandoffText` | `compactionRevision` / `requestContext.revision`<br>`buildSessionHandoffText` -> `startHandoffSession` |
| **UI 状态环、记忆抽屉与回溯胶囊** | `ui/components/ReplyProcessView.kt` (`ContextStatusRing`, `CompactionDividerCard`, `RecalledMemoryPill`)<br>`ui/screens/ContextMemorySheet.kt` | `Views/ContextStatusView.swift`<br>`Views/CompactionCardView.swift` | `native/NativeContextMemorySheet.ets` (`NativeCompactionTimelineCard`, `NativeRecalledMemoryPill`, `NativeContextMemorySheet`) | `components/chat/ContextStatus.tsx` (及聊天时间线记忆分割条/回溯徽标) |

---

## 9. 跨端差异与深度走查边界风险清单（Boundary Risks & Audit Findings）

| # | 风险等级 | 涉及平台与精确位置 | 隐患机制与跨端差异说明 | 演进与加固建议 |
| :--- | :---: | :--- | :--- | :--- |
| **R-01** | **Medium-High** | **iOS**<br>`ios/Nuwa/Services/AIClient.swift:1231, 2332` | **Anthropic / Gemini 协议漏调 `compactionLimit?.admit(...)`**：`streamOpenAI`（`L1549, 1724`）通过 `attachStreamingJSONBody` 严格校验了二分拆块后的请求体字节数小于上次失败请求；但 `streamAnthropic`（`L1231`）与 `streamGemini`（`L2332` 漏传 `compactionLimit` 参数）未执行该守卫。若未来自定义压缩路由走这两条协议，字节单调递减熔断将失效。 | 在 `streamAnthropic` 与 `streamGemini` 中统一接入 `attachStreamingJSONBody(..., compactionLimit: params.compactionLimit)`。 |
| **R-02** | **Medium** | **四端**<br>Android `ContextCompaction.kt:590-603`<br>iOS `ContextCompaction.swift:698-703`<br>鸿蒙 `NativeContextCompaction.ets:752-756`<br>Web `compaction.ts:644` | **`<context_memory>` 投影未做 XML 属性与闭合标签转义**：四端 `toCompactionMessagePair` 直接将 `span.title` 与 `span.summary` 字符串插值拼入 `<context_memory title="...">...</context_memory>`。由于允许用户手动编辑摘要或导入外部 v3 JSON 备份（`ArchiveMemoryMetadata`），若标题含 `"` 或摘要正文出现字面量 `</context_memory>`，将提前闭合记忆标签破坏提示词结构边界。 | 对 `span.title` 转义 `&`, `<`, `>`, `"`，并对 `span.summary` 中的 `</context_memory>` 做闭合序列转义。 |
| **R-03** | **Medium** | **HarmonyOS vs 其余三端**<br>鸿蒙 `NativeContextCompaction.ets:196`<br>对比 Android/iOS/Web (`80 * 1024`) | **规则纯文本跨段保活上限跨端不一致**：Android、iOS、Web 的 `MAX_CARRIED_RULE_TEXT_DOC_BYTES` 均为 `80 KiB`（超 80 KiB 转为摘要期优先摘录），而 HarmonyOS 设为 `200 KiB`（并在 `NativeContextMemorySheet.ets:394` 文案中写明 200 KB）。跨端导入同一含 `120 KiB` `.txt` 规则书的会话时，鸿蒙会随请求继续携带原件，其余三端则省略原件。 | 明确记录为鸿蒙端宽限策略，或四端统一对齐阈值与 `omittedDocuments` 提示。 |
| **R-04** | **Medium** | **iOS & Web vs Android & 鸿蒙**<br>iOS `ContextCompaction.swift:1078-1097`<br>Web `compaction.ts:1166-1193` | **超限二分拆块（`splitCompactionTarget`）场景漂移**：Android（`ContextCompaction.kt:473,485`）与 HarmonyOS（`NativeContextCompaction.ets:1124`）在 413 拆块后显式继承父块 `target.scene`；而 iOS 与 Web 重新调用 `buildTarget` 时未传 `sessionRounds` 与 `activeCompactions` 且未覆盖回父块 `scene`。若长篇小说右半子块恰好为平淡日常过渡对话，会从 `creative`（`剧情记忆`）突变为 `general`（`对话记忆`）。 | 在 iOS 与 Web 的 `splitCompactionTarget` 中对齐 Android/鸿蒙，令左右子块直接继承父块的 `target.scene` 并生成对应标题。 |
| **R-05** | **Medium** | **Android & iOS**<br>Android `AttachmentStore.kt:633-666`<br>iOS `AttachmentStore.swift:466-488` | **大附件压缩摘录边界瑕疵**：<br>1. Android `extractDocxPlainText` 先按原始 XML `512 KiB` 字节截断 `word/document.xml` 再剥离标签：由于 Word XML 约 90% 为样式标签，1.5MB XML 被截断后纯文本往往不足 `6,000` 字，导致丢失文档尾部却未追加 `...[已截断]` 标记。<br>2. iOS `readTextForCompaction` 对 `>64 KB` 文本直接按字节偏移切片并用宽松 `String(decoding:as: UTF8.self)` 解码，既可能劈开 3 字节汉字产生 `U+FFFD`，也会把大体积 GBK 文本解码成数千个乱码替换符送入摘要提示词。 | Android 改为流式边解压边剥离 XML 标签（或记录 `zis.read() >= 0` 追加截断标记）；iOS 对齐 `DocumentExcerpt` 在首尾多读 3 字节对齐 UTF-8 标量边界并拒绝高比例替换符文本。 |
| **R-06** | **Medium** | **Android**<br>`ChatScreen.kt:2382-2408`<br>`LiveReplyRows.kt:144-151` | **发送前多段自动压缩进度（`1/N -> 2/N`）在时间线内联头部冻结**：VSync 帧步进协程仅监听 `viewModel.liveReply` 唤醒，而自动压缩分块进度只更新 `_uiState.compactingProgress` 且 `LiveReplyRows` 未将 `compactProgress` 纳入 `headerRow` 重建比对条件，导致多段预压缩期间气泡头部进度停留在初始帧直至首个回复 Token 到达。 | 在 `compactProgress` 变化时唤醒 `LiveReplyRows` 并将其纳入 `headerRow` 差异重建条件。 |
| **R-07** | **Low-Medium** | **iOS**<br>`ChatStore.swift:3076-3095, 4568-4597` | **全局停用历史记忆与大对话懒加载竞态**：切换未加载大对话（`loadSession` 已在 `persistenceQueue` 排队但主线程 `hasLoadedMessages == false`）瞬间触发 `clearAllHistoryCompactions`，异步读回的旧快照会在主线程回调落地后覆盖刚被清库的压缩禁用状态。 | 为会话加载与全局维护共享同一递增代际号（Generation Fence），在 `loadSession` 回调落地时重放晚于读取时刻的全局禁用变更。 |
| **R-08** | **Low** | **Web & Android**<br>Web `compaction.ts:1139`<br>Android `CompactionBatch.kt:73-84` | 1. Web `retryCompactionTargets` 使用 `start >= end` 过滤掉了单轮失败项（`start === end`），导致旧版或导入残留的单轮 `compactionReport.failures` 无法点击“只重试未完成段”却持续阻断自动压缩。<br>2. Android `CompactionBatch` 依赖外部调用方运行在单线程主调度器以串行访问内部 `ArrayDeque` 与 `CompactionGuard.expected`，缺少显式 `Mutex` 或 `limitedParallelism(1)` 自封闭约束。 | Web 改为 `start > end` 或在无可重试项时自动清空陈旧 `failures`；Android 在 `CompactionBatch` 内封装 `Mutex` 保护队列与 `guard` 状态读写。 |
