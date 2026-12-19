# 05 — 角色单聊 IM 系统、双轨记忆自演化与 AI 识图导卡全流程规范

本文档定义 Nuwa 原生三端（**Android Native**、**iOS Native**、**HarmonyOS NEXT**）的角色 1v1 沉浸式即时通讯（Character IM）系统、防记忆磨损的双轨长期记忆自演化引擎（Dual-Track Memory Self-Evolution），以及“本地二进制/JSON 零网络解析 + 显式授权 AI 视觉识图建卡”两级角色卡导入全流程规范。

> [!NOTE]
> Web 端（`chat-demo/src/`）聚焦于标准 AI 助手与长上下文压缩基准实现，不包含角色创作工坊（Character Studio）与角色 IM 子系统；本规范覆盖 Android、iOS、HarmonyOS 三大原生客户端。

---

## 1. 角色单聊（`CHARACTER_CHAT`）与普通对话的交互与状态隔离设计

为了消除传统大模型聊天中“像在调试提示词工具、缺乏真人陪伴沉浸感”的割裂体验，Nuwa 通过 `SessionCreationBinding(mode = CHARACTER_CHAT, characterId)` 将角色 1v1 单聊与普通 AI 助手会话在生命周期、上下文策略、推理参数、时间线渲染和重试语义五个维度做了彻底的工程隔离：

| 隔离维度 | 普通 AI 助手会话（Ordinary Chat） | 角色 1v1 单聊会话（Character IM） | 核心工程约束与目的 |
| :--- | :--- | :--- | :--- |
| **会话拓扑与入口** | 每次“新建对话”或底部上拉创建独立空白会话，支持无限新建与自动生成标题。 | **单角色独立持续会话**：点击角色卡优先激活已绑定的专属持续会话；**禁用底部上拉新建手势**（`canPullUpNewChat = false`）与自动标题生成（会话名固定为角色名），仅通过“清空/重置聊天记录”显式开启新周期。 | 模拟微信/LINE 联系人单窗口长线相处体验，配合自动挂载所属项目的可见世界书。 |
| **开场白（Greeting）机制** | 无预设助手消息，首条必为 `user` 消息。 | 创建或首轮发送时自动将角色卡 `openingGreeting` 作为根节点 `assistant` 消息展示；发包时由 `CharacterTurnPolicy.withOpening` 将孤立根开场白拼接回首条 `user` 消息前缀（`【角色已说出的开场白】...`）。 | 满足各大模型网关首条消息必须为 `user` 的协议约束，同时确保角色记得自己刚说过的第一句话。 |
| **长上下文自动压缩** | 默认关闭，由用户按会话或全局开关自主开启，顶栏展示四色上下文压力环，消息流展示内联压缩分割条。 | **固定默认开启自动上下文压缩**（`autoCompact = true`，受非 RankAI 渠道隐私授权门禁约束）；**隐藏顶栏上下文圆环与内联压缩分割横幅**，且全局关闭普通会话自动压缩时豁免角色私聊。 | 让用户在数百上千轮长线陪伴中无感突破上下文窗口限制，不在 IM 界面暴露技术参数噪音。 |
| **推理与工具模式** | 遵循全局 DeepThink（深度思考）与联网搜索开关。 | **回合级非破坏性覆写（`CharacterTurnPolicy.settings`）**：局部副本强制关闭 `thinkingEnabled = false`（不篡改用户全局设置），并在官方 `api.deepseek.com` 渠道自动将 `deepseek-reasoner` 降级映射为低延迟 `deepseek-chat`；界面完全隐藏思考折叠框。 | 避免数千字推理链造成几十秒首字等待，保持即时通讯秒回节奏。 |
| **分支树与重新生成** | 任意历史轮次重生成或编辑均调用 `appendBranch` 派生兄弟节点，气泡下方展示 `< 1/N >` 分支切换器。 | **隐藏分支切换器与原地重试设计**（Android 实现严格单线 `beginCharacterRetry` 原地原子替换，iOS 与鸿蒙存在跨端差异，详见 1.1 节与第 8 节）。 | 真人 IM 对话不存在“平行宇宙时间线切换器”，并防止半截报错覆盖角色已说出的台词。 |

### 1.1 原地重试（`beginCharacterRetry`）与三端重生成机制对比
- **Android 严格单线原地原子重试（`ChatModels.kt:576-607`）**：
  1. **仅限末条回复**：隐藏 `< 1/N >` 分支胶囊，且仅允许对当前可见路径的**最后一条**已完成角色回复发起重试（`target == visibleMessages().lastOrNull()`）。
  2. **内存态 `retryOriginal` 崩溃保护**：调用 `ChatSession.beginCharacterRetry(target, draft)` 将原回复暂存于**纯内存字段 `retryOriginal`**（不落盘），并用同 `id` 的流式草稿占位。重试完成前任何后台 WAL 检查点或进程被杀调用 `durableSnapshot()` 时，均**自动回滚写回 `retryOriginal` 旧回复**，杜绝磁盘出现半截残句或报错气泡覆盖原剧情。
  3. **完整终态验收与压缩失效联动**：流结束后 `resolveCharacterRetry()` 严格要求新回复满足 `status == DONE && stopReason in ("end_turn", "stop_sequence", "stop") && fullTextContent.isNotBlank() && !hasTemplateBlock` 才正式丢弃 `retryOriginal` 并自动将任何以该 `old.id` 结尾的旧 `CompactionSpan` 标记为 `disabled = true`；凡中途停止、断网、拒答或截断，一律无损还原旧回复。
- **iOS 与 HarmonyOS 的当前实现差异**：
  - **iOS（`CharacterCreationSheets.swift:224-230` -> `ChatStore.swift:1376-1424`）**：`CharacterChatBubbleGroupView` 同样隐藏了 `< 1/N >` 分支切换器与压缩分割卡，但上下文菜单的“重新生成”直接复用了普通会话的 `regenerateReply(messageId:)` -> `appendBranch`，且未限制仅末条可点（导致重生成历史中段消息会把后续对话折叠进无 UI 切换入口的隐藏兄弟分支，详见第 8 节 `D-01`）。
  - **HarmonyOS（`NativeChat.ets:7068-7102, 9224, 9442`）**：角色 IM 气泡复用了 `settledReplyControls` 保留 `< 1/N >` 分支切换器；重生成历史中段消息前弹出“将创建新分支并暂时折叠后续 N 轮对话”确认框，用户可随时通过 `< 1/2 >` 切回原分支，安全无丢消息风险，但交互形态上保留了分支树控件。

---

## 2. 端到端时序图与导卡流程图

### 2.1 角色 1v1 IM 对话、流式分气泡与后台双轨记忆演化时序图

```mermaid
sequenceDiagram
    actor User as 用户
    participant IMUI as 角色IM界面与气泡引擎
    participant Controller as 会话控制器 (ViewModel/Store)
    participant Policy as CharacterTurnPolicy与口吻检测
    participant LoreDB as KnowledgeDatabase三层检索
    participant LLM as 主对话模型 (thinking=off)
    participant MemEngine as 双轨记忆提炼与MemorySlotPolicy

    User->>IMUI: 在角色单聊发送消息
    IMUI->>Controller: 提交消息 (若首轮存在孤立根开场白则由 withOpening 注入前缀)
    opt 未压缩轮数 >= 20 或输入 >= 28K
        Controller->>MemEngine: 压缩折叠前先强制触发一次记忆提炼 (force=true)
        Controller->>Controller: 后台静默执行 SponsoredSummarizer 自动压缩 (保护末尾 8 轮)
    end

    Controller->>LoreDB: retrieveKnowledge(query, recentTail, characterVisibleLore, forCharacter=card)
    LoreDB-->>Controller: Tier1(常驻世界书+置顶记忆+最新8状态槽) + Tier2/3(动态触发词条与唤醒记忆)
    Controller->>Policy: hasExplicitStyleOrFormatOverride(persona, latestUserMsg)
    Policy-->>Controller: 判定采用「日常微信短句口吻」或自动让路「长文/旁白演绎口吻」
    Controller->>Controller: 组装 Zone-1 SystemPrompt + Zone-4 <character_context_slice>

    Controller->>LLM: 发起流式请求 (隐藏思考面板，展示跳动三点「正在输入...」气泡)
    loop 收到 SSE 文本或工具增量
        LLM-->>Controller: TextDelta / SearchToolEvent
        Controller->>IMUI: splitStreamingCharacterBubbles(answerText, isStreaming=true)
        alt 正在联网搜索 或 短句尾段 <= 85 字尚未换行
            IMUI->>IMUI: 封口已换行 committedBubbles，底部维持「正在输入... / 正在搜索...」等待气泡
        else 未闭合代码块 ``` 或单段超 85 字长文或紧邻结构化行
            IMUI->>IMUI: 展开 activeBubble 实时平滑流式渲染正文
        end
    end
    LLM-->>Controller: 流正常完结 (DONE + end_turn)
    Controller->>IMUI: splitStreamingCharacterBubbles(fullText, isStreaming=false) 渲染完整多气泡簇

    opt 满足轮次推进阈值且当前渠道已获记忆提炼授权
        Controller->>MemEngine: 异步调用 extractNewCharacterMemories (快照最近 8000 字完结问答 + 45 条既有记忆)
        MemEngine->>LLM: 单轮非思考后台请求输出 JSON 变更数组
        LLM-->>MemEngine: [{"action":"add",...}, {"action":"update","slot_key":"...",...}]
        MemEngine->>MemEngine: 过滤机械计数 + 硬拦截只读「事件/偏好」覆写 + 规范化 slotKey
        MemEngine->>LoreDB: 乐观锁核验记忆基线未变后单事务写入/覆写槽位
    end
```

### 2.2 两级角色卡嗅探解析与 `CharacterVision` AI 识图导卡流程图

```mermaid
flowchart TD
    A["用户选择外部文件或相册图片导入角色卡"] --> B["有界流读取字节 (上限 16~24 MiB) 并忽略不可信扩展名按魔数嗅探"]
    B --> C{"检测文件二进制/文本头部魔数?"}

    C -->|"PNG 魔数 89 50 4E 47"| D["extractPngCardJson: 跳过 IDAT O(1) 内存扫描 tEXt / zTXt / iTXt (单块 <= 4 MiB)"]
    D --> E{"含 ccv3 或 chara 角色卡块?"}
    E -->|"命中 (优先 ccv3 > chara)"| F["Base64/UTF-8 解码 -> parseCharacterCardJson (提取人设/开场白/别名/内嵌世界书)"]
    F --> G["本地像素重编码 <= 768px 纯净头像 (剥离原内嵌大块与 EXIF)"]

    C -->|"ZIP 魔数 50 4B (.charx)"| H["parseCharxBytes: 有界解压 card.json (<= 4 MiB) 与 assets 图标 (<= 8 MiB)"]
    H --> G

    C -->|"UTF-8 JSON ({ 开头或代码块包裹)"| I["parseCharacterCardJson: 兼容 Tavern V1/V2/V3 与 Nuwa 角色 JSON"]
    I --> J["CardDraftFields.fillUnchanged: 仅回填用户尚未手改的编辑器表单字段"]
    G --> J

    E -->|"无内嵌元数据 (普通设定图/长截图)"| K["第一级未命中，转入第二级 AI 视觉识图准备"]
    C -->|"JPEG / WebP 等纯图像魔数"| K

    K --> L["本地解码校正 EXIF 朝向，重绘为 <= 1568px 且 <= 4 MiB 纯净不透明 JPEG (剥离 GPS/EXIF/原文件名)"]
    L --> M["解析当前生效模型真实目标域名 host 并挂起弹出隐私与计费确认框 (AskVision)"]
    M --> N{"120s 内用户显式同意 且 账号/路由/表单代际未变?"}
    N -->|"拒绝 / 超时 / 切号 / 关窗"| Z1["零网络上传立即中止，DraftPortraits 自动清理暂存头像"]
    N -->|"确认同意"| O["按渠道发送单次无历史视觉请求 (同源 /files 引用或三协议 Base64 内联)"]
    O --> P{"流完整 end_turn 结束且 JSON 非 unreadable?"}
    P -->|"断流 / 报错 / unreadable:true"| Z2["safeFailure 脱敏报错 (绝不回显后端反射的原图或密钥)，清理无主暂存头像"]
    P -->|"成功解析 ImportedCharacterDraft"| G
    J --> Q["用户点击保存角色卡 -> StudioSubmission 单飞事务落库并移交头像所有权"]
```

---

## 3. 日常陪伴口吻 vs 小说演绎口吻自适应切换机制

在 `buildCharacterSystemPrompt` 中，系统根据**调用上下文（1v1 单聊 vs 导演子智能体调用）**以及**用户/人设显式文风信号**实现零冲突的三态口吻切换：

1. **默认态 —— 活人微信 / LINE 日常陪伴口吻**（`isSubAgentInvocation == false && !userOverridesStyle`）：
   - 强制角色以本人第一人称“我”直接发消息，像真人随手打字一样自然口语化（默认每次 `1~3` 句大白话，总计约 `15~75` 字）；
   - 引导模型在想连发 2~3 条短消息时直接用**空行分段**（客户端自动渲染为多条独立气泡），只需回一句时只发一条；
   - **反“AI 小作文病”专条**：明确禁止“共情 + 分析 + 建议 + 安排吃饭”一条龙情绪闭环，要求留白让对方接话；少用破折号`——`与“至于……/所以……”等书面连接词，**禁止输出 `*动作描写*` 或第三人称“他/她”旁白**，严禁跳出角色自称 AI 或说教。
2. **自动让路态 —— 用户/角色卡显式文风覆写**（`hasExplicitStyleOrFormatOverride == true`）：
   - 一旦 `persona` 或用户当轮消息命中 `EXPLICIT_STYLE_OVERRIDE_REGEX`（`字数|字以上|字以内|字左右|动作描写|心理描写|环境描写|神态描写|括号描写|星号|旁白|小说体|小说风格|小说笔法|剧本|细腻描写|回复格式|输出格式|书信体|文言|古风长文|详细展开|写长一点|写一段剧情|演一段`）或包含星号动作线索 `*...*`（注：iOS 与鸿蒙额外对 `>= 120` 字长消息及括号旁白 `（...）` 自动让路，见第 8 节 `D-02`）；
   - 系统**静默撤除全部短句字数限制与免旁白禁令**，切换为“完全遵从角色设定与用户的文风/篇幅/描写格式要求”，避免默认短句规则与重度 RP 玩家的小说体角色卡打架。
3. **剧场态 —— 创作主会话子智能体演绎口吻**（`isSubAgentInvocation == true`）：
   - 当角色被导演 Agent 通过 `<call_character>` 唤起时，切换为 **`120~360` 字小说演绎口吻**，直接呈现角色在当下情境中的真实动作神态、心理直觉与原声台词供导演采纳成文，并在多人公开场合严守“私下密谋不脱口而出”的戏内视角纪律。
4. **联网搜索戏内融合**：当用户在单聊开启联网搜索询问实时天气、新闻或价格时，提示词追加第 `N` 条指令，要求角色主动调用搜索工具获取事实后再以角色本人自然口吻告知对方，不得因古风/架空人设假装断网拒查。

---

## 4. LINE 风格隐藏思考、“正在输入...”等待气泡与 `splitStreamingCharacterBubbles` 算法

### 4.1 视觉降噪与“正在输入...”状态映射
- **思考链全程隐身**：在 1v1 角色模式下，时间线投影器（Android `ChatTimelineRows` / `LiveReplyRows`、iOS `CharacterChatBubbleGroupView`、HarmonyOS `characterImAssistantMessage`）完全不挂载 `ReplyProcessView` 思考折叠框。即使第三方兼容网关返回了 `reasoning_content`，在正文到达前界面也仅渲染左侧带角色头像的跳动三点等待气泡（`CharacterTypingBubbleRow` / `CharacterTypingDotsBubbleView` / `NativeCharacterTypingBubble`）。
- **工具状态内嵌**：若角色正在执行联网搜索或读取网页，等待气泡内部动态显示轻量状态文案（`正在搜索「关键词」` / `正在查阅网页`），搜索完成后仅在气泡簇底部保留小巧的网页来源胶囊。
- **头像簇对齐与斜体旁白渲染**：同一轮拆出的多条角色气泡共享左侧顶部单枚角色头像，首条气泡左上角采用 `6dp/pt/vp` 尖角指向头像，后续气泡采用 `16~18dp/pt/vp` 圆角；Android `CharacterBubbleRow` 额外对 `*...*` 与 `（...）` 动作神态旁白施加柔和斜体次级色排版。

### 4.2 静态多气泡切分算法（`splitCharacterChatBubbles`）
对已完成文本（或流式已闭合前缀）执行两遍线性扫描（P99 `< 0.5ms`，满足 120Hz 帧率预算）：
1. **Pass 1（围栏代码保护与空行分段）**：统一换行符为 `\n`，逐行维护 `inCodeFence` 布尔翻转状态。遇到 ` ``` ` 代码块时将其整体封存为独立块（绝不在代码块内部的空行处切碎）；非代码区按空行切分为顶层段落块 `rawChunks`。
2. **Pass 2（2–5 行口语短句二次拆泡）**：遍历每个非代码顶层块，若其内部包含单换行分隔的多行文本 `subLines`，仅当同时满足以下三个条件时，才将其按行拆分为多条独立短气泡（否则保留为单个段落气泡）：
   - 行数落在 **`2..5` 行**之间；
   - 每一行长度均 **`<= 80` 字符**；
   - 没有任何一行命中 `MARKDOWN_STRUCTURAL_LINE_REGEX`（`#{1,6}\s` 标题、`[-*+]\s` 无序列表、`\d+\.\s` 有序列表、`>\s` 引用、`|...|` 表格行、`---+`/`===+`/`***+` 分割线）。

### 4.3 流式分段状态机（`splitStreamingCharacterBubbles`）
为了复刻真人聊天“对方正在输入几秒 -> 啪地弹出一整条短消息 -> 继续显示正在输入 -> 再弹出下一条”的节奏感，同时避免长篇小说回复让用户干等数十秒，流式期（`isStreaming == true`）按五条优先级分支输出 `(committedBubbles, activeBubble, showTypingIndicator)`：

| 优先级 | 流式当前文本特征 | `committedBubbles` | `activeBubble` | `showTypingIndicator` | 用户体感表现 |
| :---: | :--- | :--- | :--- | :---: | :--- |
| **1** | `text` 为空或纯空白（含模型思考期） | `[]` | `null` | `true` | 仅显示 `...` 跳动输入气泡 |
| **2** | 出现奇数个 ` ``` `（处于未闭合代码围栏内） | 最后一个 ` ``` ` 之前文本的静态切分结果 | 从未闭合 ` ``` ` 开始的实时代码流 | `false` | 前序气泡封口，代码块实时打字展开 |
| **3** | `text` 以换行符 `\n` 结尾 | 全文静态切分结果 | `null` | `true` | 刚写完的一句整条弹出，下方立即挂出 `...` 准备下一条 |
| **4** | 存在 `\n`，且末行紧接前文无空行并命中 Markdown 列表/表格等结构行 | 最后一个 `\n` 之前前缀的静态切分结果 | 末行非空结构文本 | 末行为空时 `true` | 多行列表/表格连续平滑流式展开，不卡顿憋行 |
| **5** | 普通未换行尾段 `tail`（或全文尚无 `\n`） | 前缀静态切分结果（无 `\n` 时为 `[]`） | **`tail.length <= 85` 时隐藏为 `null`**；**`> 85` 字时释放为 `tail`** | **`<= 85` 字为 `true`**；**`> 85` 字为 `false`** | 日常短句憋完整句一次弹出；超 85 字长篇剧情无缝转为实时流式输出 |

---

## 5. 后台异步双轨记忆自演化引擎（`extractNewCharacterMemories`）

长期角色扮演最大的痛点是**“记忆磨损（Memory Erosion）”**与**“状态陈旧冲突（Stale State Contradiction）”**：若让模型每次全量改写记忆库，早期珍贵细节（如生日、过敏食物、密码编号、定情信物花纹）会在几次改写后被概括丢失；而若只增不改，旧状态（“初识冷战”）与新状态（“已确立恋人同居”）并存又会导致角色精神分裂。

Nuwa 采用**不可变历史轨道 + 可变唯一状态槽轨道**的双轨分离架构彻底解决这一矛盾：

### 5.1 触发门控、对话清洗与 45 条记忆上下文窗口
- **触发时机**：① 1v1 角色会话在触发自动上下文压缩折叠早期原文前（强制 `force = true` 先提炼记忆再压缩，防止细节随原文折叠而漏提）；② 对话轮次正常推进满足间隔阈值或退后台时自动异步触发；③ 用户点击角色工作坊面板中的“提炼关键记忆”按钮手动触发。
- **隐私与费用门禁**：在第三方自配付费 API Key 渠道下，首次后台自动提炼前必须经 `MemoryAccess.allowsExtraction` / `MemoryRouting.allowsAutomaticCharacterMemory` / `nativeAutomaticMemoryEnabled` 获取绑定当前凭据指纹的用户授权。
- **输入清洗与窗口构造**：
  - 仅通过 `GeneratedTurnGuard.dialogue` / `memoryMessages` 提取**成对且正常完结（`DONE` + `end_turn`/`stop` + 非模板 + 非拒答）**的干净问答，截取最近 **`8,000` 字符**；
  - 从角色已有记忆库中按 **`活跃状态槽（slotKey 非空） -> 关键词命中当轮对话的无槽记忆 -> 其余记忆`** 优先级选取最多 **`45` 条**编号为 `[#1]..[#45]` 注入提示词，并为所有非可变类目显式标注 `·只读历史` 锁标记。
  - **写入门控**：若近期对话仅为日常寒暄或重复已知设定，模型必须直接返回空数组 `[]`；同时通过 `MECHANICAL_COUNTER_SLOT_REGEX`（`计数|遍数|连胜数|排查进度|背诵进度|打卡次数`）在解析层直接丢弃任何机械打卡计数噪音。

### 5.2 双轨记忆分类、常驻锁 `isPinned` 与 `MemorySlotPolicy` 唯一槽位覆写

| 轨道属性 | 轨道一：不可变历史档案（Immutable Events & Preferences） | 轨道二：可变实时状态槽（Mutable Unique State Slots） |
| :--- | :--- | :--- |
| **所属类目（`category`）** | `事件`、`偏好`（且 `slotKey == ""`） | `状态`、`关系`、`秘密`（或任意显式携带非空 `slotKey` 的条目） |
| **写入动作（`action`）** | **只增不改（Append-Only `"add"`）**：提示词严禁改写，且代码解析器在 `parseMemoryMutationsJson` 与 `MemorySlotPolicy.canApplyExtractedMemories` 双重**硬性拦截任何针对既有 `事件`/`偏好` 条目的 `update` / `replace_index` 覆写请求**！ | **按唯一规范化 `slotKey` 原地覆写（In-Place Overwrite `"update"`）**：定位同槽位旧条目替换正文并刷新 `updatedAt`（写明最新生效值与已作废旧值），物理行数零膨胀。 |
| **置顶常驻锁（`isPinned`）** | 用户手动加锁（`isPinned = true`）的核心底色记忆在每轮 Tier-1 检索中**无条件常驻注入 Zone-1 `【角色核心长期底色】`**，永不磨损或被时间挤出；自动新提炼事件默认 `isPinned = false`，按关键词/FTS4+IDF 在 Tier-3 动态按需唤醒。 | **强制锁定 `isPinned = false`**：代码层在落库前强制将所有非空 `slotKey` 条目的 `isPinned` 置为 `false`；因为 Tier-1 检索器会自动选取最新更新的 **Top-8 活跃状态槽**注入 Zone-1 `【角色当前实时状态】`，禁止置顶可防止过时旧状态被永久钉死。 |
| **`MemorySlotPolicy` 标准槽位归一化** | 固定为空字符串 `""`。 | 清洗空白与书名号/括号后按传递等价规则收敛：<br>• 人物指向优先：匹配 `(对\|与\|和)<目标1..8字>(的)?(立场\|关系\|态度\|阵营)` -> `关系:对<目标>`（隔离对不同人物的态度）；<br>• 全局标准槽：`当前关系阶段`、`专属称呼`、`当前居住与见面状态`、`用户当前生活近况`、`当前联络暗号`、`当前藏身据点`、`当前伪装造型`、`当前阵营立场`。 |

### 5.3 乐观并发事务写回（Optimistic Concurrency Guard）
由于记忆提炼在后台异步运行（耗时数秒），期间用户可能正在角色编辑器中手动增删改记忆：
- Android `KnowledgeDatabase.applyExtractedMemories` 在 SQLite `BEGIN IMMEDIATE` 写事务内再次调用 `MemorySlotPolicy.canApplyExtractedMemories(snapshot, currentDbMemories, changes)`，核对当前数据库记忆 ID 集合与提炼启动时的 `snapshot` 完全一致、被修改条目确属可变类目且未篡改原槽位归属，任何并发冲突立即安全放弃本次自动写回，绝不覆盖用户手改内容。

---

## 6. PNG `tEXt/zTXt/iTXt`、CHARX、JSON 角色卡与 `CharacterVision` 识图导入

### 6.1 第一级：零网络多格式本地解析（`CharacterCardImageCodec` / `CharacterCardReader`）
导入器忽略外部 ContentProvider 或文件系统可能伪造的扩展名与 MIME，在 `24 MiB`（Android `StudioInput`）/ `16 MiB`（鸿蒙）流读取上限内直接嗅探文件头魔数：
1. **PNG 内嵌角色卡块扫描（`extractPngCardJson`）**：
   - 校验 8 字节 PNG 签名 `89 50 4E 47 0D 0A 1A 0A` 后按 `[4B Big-Endian Length][4B Chunk Type][Data][4B CRC]` 线性跳跃扫描，**直接跳过数兆至数十兆的 `IDAT` 像素数据块**，实现 O(1) 堆内存极速提取（4MB 高清立绘扫描 P99 `< 15ms`）。
   - 支持全部三种标准 PNG 文本块（单块解压硬上限 **`4 MiB`**，通过有界 `Inflater` / `zlib` 防御压缩炸弹）：
     - `tEXt`：Latin-1 `keyword\0base64OrJson`；
     - `zTXt`：`keyword\0\0` + zlib 压缩流（`windowBits = 15`）；
     - `iTXt`：`keyword\0compFlag\0compMethod\0langTag\0translatedKw\0` + UTF-8 原文或 zlib 压缩流。
   - **版本优先级**：完整扫描至 `IEND`，若同时存在 SillyTavern V3 与 V2 块，严格按 **`ccv3`（Character Card V3）优先于 `chara`（V2/V1）** 选取载荷，兼容标准 Base64、URL-safe Base64（自动补齐 `=`）及裸 JSON。
2. **`.charx` ZIP V3 角色卡容器（`parseCharxBytes`）**：
   - 针对 `PK\x03\x04` 压缩包定位中央目录，有界解压根目录 `card.json`（上限 `4 MiB`，Android 整包累计解压上限 `64 MiB` 并拒绝大小写冲突的重复 `CARD.JSON`），同时提取 `assets/**/icon/*` 或 `main.(png|jpg|jpeg|webp)`（上限 `8 MiB`）作为候选头像。
3. **SillyTavern V1 / V2 / V3 JSON 语义重组（`parseCharacterCardJson`）**：
   - 自动剥离 Markdown 代码围栏与 UTF-8 BOM，兼容顶层扁平字段（V1）与 `data` 嵌套对象（V2 / `chara_card_v3`）。
   - 将 `extensions.depth_prompt.prompt`（核心人设锚点）、`description`、`personality`、`scenario`、`system_prompt`、`post_history_instructions`、`mes_example` 去重拼接为结构化 `persona`，并将所有 `{{char}}` / `<BOT>` 占位符替换为真实角色名。
   - 从 `nickname`、`aliases` 及过滤掉 `META_SKIP_TAGS`（`sfw`/`nsfw`/`ccv3`/`sillytavern`/`中文`/`女性向` 等 30+ 元标签）后的短 `tags` 中提取最多 `6` 个干净别名；若包含 `character_book.entries`，一并解析为 `embeddedWorldbook` 随卡原子落库（`saveCharacterWithLore`）。

### 6.2 第二级：`CharacterVision` AI 视觉识图导入与隐私生命周期保护
当用户选入的是微博/小红书/插画社区保存的**普通人物设定长图或截图**（PNG 无 `ccv3`/`chara` 块，或为纯 JPEG/WebP）时，转入第二级多模态视觉提取管道：
1. **端侧像素脱敏重编码（`visionJpeg` / `CharacterVisionImage`）**：
   - 在触碰任何网络逻辑前，先在本地读取 EXIF 旋转方向并将第 0 帧重绘到不透明浅色背景上，按最长边 `<= 1568px`（鸿蒙按 `[1568, 1176, 784]` 与递减质量阶梯尝试）重新编码为 **`<= 4 MiB`** 的纯净 JPEG，强制校验首尾 `0xFFD8`..`0xFFD9` 魔数。
   - **零隐私外泄**：彻底剥离原图携带的相机 EXIF、拍摄地理位置 GPS、多帧动画、未知私有 PNG 块与原始文件名；若本地解码/重编码失败直接中止，绝不回退上传用户原图字节；且该内存字节绝不写入聊天附件缓存库。
2. **显式目标主机与计费确认门禁（`AskVision` / `Confirmation`）**：
   - 提取当前激活模型渠道的真实归一化 `host[:port]`（剥离路径、查询串与密钥），挂起任务弹出确认框告知用户“图片不含内嵌角色卡，是否将压缩后的图片发送至 `<host>`（`<model>`）进行 AI 识图建卡？”。
   - Android 设置 `120s` 授权超时，三端均绑定当前账号/路由代际（`sameNativeVisionRoute` / `providerGeneration`）：一旦等待期间用户切换了账号、修改了 API 地址或关闭了编辑页，授权立即作废，保证**零未授权外发**。
3. **跨协议单次传输与错误脱敏**：
   - 确认后发起关闭思考、关闭搜索、无历史上下文的单次视觉请求（DeepSeek 账号 / RankAI / 官方 DeepSeek 自动走同源 `/files` 临时上传引用，自配 OpenAI / Anthropic / Gemini API Key 走单次内联 Base64）。
   - 强制经 `GeneratedTurnGuard` / `stopReason == "end_turn"` 校验流完整收尾（半截 JSON 即使局部可解析也坚决拒收），若图片无设定文字返回 `{"unreadable":true}` 则友好提示；任何上游网关报错统一经 `CharacterVisionImage.safeFailure` 脱敏，防止网关反射回显 Base64 图像或鉴权头写入日志。
4. **非破坏性字段填充与草稿头像孤儿 GC**：
   - **尊重用户并发输入（`CardDraftFields.fillUnchanged`）**：对比导入启动时记录的表单初始快照 `start`，视觉识别返回后**仅自动填充用户在等待期间未曾手动修改过的空白/原值字段**。
   - **暂存头像零泄漏（`DraftPortraits` / `deliverPortrait` / `AvatarFiles` / `NativeStudioAvatarFiles`）**：导入期落地到 `character_avatars/` 的高清候选头像纳入编辑会话引用跟踪；若异步写盘返回瞬间协程已被取消、或用户放弃保存直接下拉关闭弹窗、或连续导入多张卡替换了旧候选，未正式通过 `StudioSubmission` 提交移交所有权（`holdForCommit` / `handOff`）的暂存头像文件会被立即物理回收。

---

## 7. 三端（Android / iOS / HarmonyOS）精确调用链对照表

| 职责模块 | Android Native (`com.rankchord.nuwa.nativeapp`) | iOS Native (`ios/Nuwa`) | HarmonyOS NEXT (`harmony/entry/src/main/ets`) |
| :--- | :--- | :--- | :--- |
| **角色与记忆领域模型** | `model/CharacterCreationModels.kt`<br>(`CharacterCard`, `CharacterMemoryEntry`, `SessionRoleMode`) | `Models/CharacterCreationModels.swift`<br>(`CharacterCard`, `CharacterMemoryEntry`, `SessionRoleMode`) | `native/NativeCharacterStudio.ets`<br>(`CharacterCard`, `CharacterMemoryEntry`, `SessionRoleMode`) |
| **单聊会话隔离与原地重试** | `model/ChatModels.kt` (`beginCharacterRetry`, `durableSnapshot`, `resolveCharacterRetry`)<br>`service/CharacterTurnPolicy.kt` (`settings`, `withOpening`) | `Services/ChatStore.swift` (`startCharacterChat`, `streamReply` `.characterChat` 分支, `regenerateReply`) | `pages/NativeChat.ets` (`openCharacterSession`, `clearCharacterChatHistory`, `canPullUpNewChat`, `shouldShowContextRing`) |
| **口吻切换与角色 System Prompt** | `service/CharacterCreationService.kt`<br>`hasExplicitStyleOrFormatOverride`<br>`buildCharacterSystemPrompt`<br>`buildDynamicCharacterKnowledgePrefix` | `Services/CharacterCreationService.swift`<br>`hasExplicitStyleOrFormatOverride`<br>`buildCharacterSystemPrompt`<br>`buildDynamicCharacterKnowledgePrefix` | `native/NativeCharacterStudio.ets`<br>`hasExplicitStyleOrFormatOverride`<br>`buildCharacterSystemPrompt`<br>`buildDynamicCharacterKnowledgePrefix` |
| **流式多气泡切分算法** | `CharacterCreationService.splitCharacterChatBubbles`<br>`splitStreamingCharacterBubbles` | `CharacterCreationService.splitCharacterChatBubbles`<br>`splitStreamingCharacterBubbles` | `NativeCharacterStudio.splitCharacterChatBubbles`<br>`splitStreamingCharacterBubbles` |
| **IM 气泡与等待指示器 UI** | `ui/screens/CharacterMessageRows.kt` (`CharacterBubbleRow`, `CharacterTypingBubbleRow`)<br>`ui/screens/ChatTimelineRows.kt` / `LiveReplyRows.kt` | `Views/CharacterCreationSheets.swift` (`CharacterChatBubbleGroupView`, `CharacterTypingDotsBubbleView`) | `pages/NativeChat.ets` (`characterImAssistantMessage`, `NativeCharacterTypingBubble`) |
| **双轨记忆提炼与槽位策略** | `CharacterCreationService.extractNewCharacterMemories`<br>`service/MemoryArrayReader.kt`<br>`service/MemorySlotPolicy.kt`<br>`data/KnowledgeDatabase.kt` (`applyExtractedMemories`) | `CharacterStudioStore.maybeAutoExtractCharacterMemories`<br>`CharacterCreationService.extractNewCharacterMemories` / `parseMemoryMutationsJson` / `normalizeSlotKey` | `NativeCharacterStudio.buildMemoryExtractionPrompts` / `parseMemoryMutationsJson` / `normalizeMemorySlotKey` / `upsertMemoryInSnapshot` |
| **PNG / CHARX / JSON 本地导卡** | `service/CharacterCardReader.kt`<br>`service/CharacterCardImageCodec.kt`<br>`service/StudioInput.kt` (24 MiB) | `Services/CharacterCardSource.swift`<br>`Services/CharacterCardImageCodec.swift` | `NativeCharacterStudio.extractPngCardJson` / `parsePngCardBytes` / `parseCharxBytes` / `parseCharacterCardJson` |
| **AI 视觉识图与隐私门禁** | `service/CharacterImportTask.kt` (`AskVision` 120s)<br>`service/CharacterAvatarStore.kt` (`visionJpeg`)<br>`network/CharacterVisionImage.kt` (4 MiB) | `Services/CharacterCardImporter.swift` (`Confirmation`, `approve`)<br>`CharacterCardSource` (`ImageIO` 纯净首帧重绘) | `native/NativeCharacterVision.ets` (`visionJpeg`, `nativeVisionDestination`, `extractNativeVisionCard`) |
| **表单无损回填与草稿头像 GC** | `service/CardDraftFields.kt` (`fillUnchanged`)<br>`service/DraftPortraits.kt` + `service/StudioSubmission.kt` | `Services/StudioDrafts.swift`<br>`Services/AvatarFiles.swift` (`stageJPEG`, `relinquish`, `reclaim`) | `native/NativeStudioAvatarFiles.ets` (`stage`, `abandon`, `published`) + `NativeCharacterStudioSheets.ets` |

---

## 8. 已知跨端不一致点与边界隐患清单（Cross-Platform Divergences & Findings）

| # | 严重度 | 涉及平台与精确位置 | 跨端不一致或流程隐患机制说明 | 对齐与修复建议 |
| :--- | :---: | :--- | :--- | :--- |
| **D-01** | **High** | **Android vs iOS vs 鸿蒙**<br>Android `ChatModels.kt:576-607`<br>iOS `CharacterCreationSheets.swift:224` & `ChatStore.swift:1409`<br>鸿蒙 `NativeChat.ets:7078, 9442` | **角色单聊“重新生成”与分支切换器三端行为不一致**：<br>• **Android** 严格隐藏 `< 1/N >` 且仅允许末条通过 `beginCharacterRetry` 原地内存暂存替换（失败自动回滚保旧回复）；<br>• **iOS** 在 `CharacterChatBubbleGroupView` 中隐藏了 `< 1/N >` 切换器，却允许对任意历史角色气泡触发 `regenerateReply` -> `appendBranch`，导致重生成早期气泡后**后续所有聊天轮次被折叠进无 UI 切换入口的隐藏分支**，且半截失败会直接覆盖展示；<br>• **HarmonyOS** 在角色 IM 下保留了 `< 1/N >` 分支切换器与折叠确认弹窗，功能自洽但暴露了分支控件。 | iOS 与 HarmonyOS 建议对齐 Android 的单线 IM 契约：角色单聊仅开放末条回复重试，并引入内存态 `retryOriginal` 原地原子替换语义。 |
| **D-02** | **Medium** | **Android vs iOS & 鸿蒙**<br>Android `CharacterCreationService.kt:78, 86-96`<br>iOS `CharacterCreationService.swift:88, 107-115`<br>鸿蒙 `NativeCharacterStudio.ets:305, 310-318` | **日常口吻自动让路（`hasExplicitStyleOrFormatOverride`）触发阈值差异**：iOS 与 HarmonyOS 只要用户单条消息 `>= 120` 字符或包含中文括号 `（...4~60字...）` 即判定解除微信短句约束；Android 端为防止用户倾诉日常长句或括号补充说明时角色突然切回“AI 长篇小说腔”，已移除 `120` 字长度触发且 `NARRATION_CUE_REGEX` 仅匹配星号 `*...*`（由 `CharacterTurnPolicyTest` 守护）。 | iOS 与 HarmonyOS 同步移除 `trimmedUser.length >= 120` 与普通圆括号触发条件，仅保留显式文风词与 `*...*` 动作描写触发。 |
| **D-03** | **Medium-High** | **Android vs iOS & 鸿蒙**<br>Android `MemorySlotPolicy.kt:15, 34`<br>iOS `CharacterCreationService.swift:854, 940-953`<br>鸿蒙 `NativeCharacterStudio.ets:1083, 1106-1117` | **关系记忆槽位（`关系:对XX`）归一化与子串匹配双向边界缺陷**：<br>1. **译名间隔号撞槽（三端共有）**：`TARGET_REL_SLOT_REGEX` 仅允许 `[\u4e00-\u9fa5A-Za-z0-9]{1,8}`，不含译名间隔号 `·`（`\u00B7`）且限 8 字；如 `"对阿尔·泰尔的立场"` 匹配失败后落入后续 `"立场"` 分支被坍缩为全局唯一槽 `"当前阵营立场"`，导致对不同外国角色的态度互相覆盖。<br>2. **双字前缀人物误覆写（iOS / 鸿蒙）**：Android `MemorySlotPolicy.matches` 要求归一化后精确相等（`name == normalize(right)`），而 iOS `slotsMatch` 与鸿蒙 `memorySlotsMatch` 允许 `ta.contains(tb) || tb.contains(ta)`（`>=2` 字）：当故事中同时存在 `林晚` 与 `林晚秋`（或 `皇子` 与 `二皇子`）时，新增对其中一人的关系会静默覆盖另一人的关系槽。 | 1. 将 `TARGET_REL_SLOT_REGEX` 放宽支持 `·`、`-`、`_` 及 16 字长度，并在全局“立场”分支排除 `对/与` 开头词；<br>2. iOS 与鸿蒙移除 `关系:对` 槽位的子串包含宽松匹配，对齐 Android 精确槽名相等判定。 |
| **D-04** | **Medium-High** | **Android**<br>`ChatScreen.kt:1552`<br>`CharacterCreationSheets.kt:2615-2660` | **`ActiveRoleCreationComposerBar` 的 `CHARACTER_CHAT` 分支不可达（死代码）**：组件内部完整实现了 `SessionRoleMode.CHARACTER_CHAT` 快捷栏（展示记忆条数徽章、一键“提炼关键记忆”胶囊与关联世界书入口），但唯一挂载点 `ChatScreen.kt:1552` 写了 `activeRoleBinding.mode == SessionRoleMode.CREATION_SESSION`，导致单聊发出首条消息隐藏欢迎浮层后，输入框上方快捷提炼记忆栏永远不会渲染。 | 若设计意图保留单聊快捷栏则放宽 `ChatScreen.kt:1552` 挂载条件允许 `CHARACTER_CHAT`；若追求极简 IM 界面则将“提炼关键记忆”入口移入顶栏角色菜单并清理死分支。 |
| **D-05** | **Medium** | **三端**<br>Android `CharacterCreationService.kt:657, 717`<br>iOS `CharacterCreationService.swift:45, 723`<br>鸿蒙 `NativeModelRoute.ets:52` | **后台记忆提炼模型路由与注释偏差**：三端 `extractNewCharacterMemories` 均直接调用用户当前主渠道（而非文档曾提及的优先免费 RankAI）；且在用户配置自定义 OpenAI 兼容协议直连 `https://api.deepseek.com` 并手动填写模型名 `deepseek-reasoner` 时，Android `settings.effectiveModel(thinking = false)` 与 iOS `modelNonThinking` 仍返回 `"deepseek-reasoner"`（未像 `CharacterTurnPolicy.synthesisModel` 那样降级为 `deepseek-chat`），导致后台静默提炼调用推理模型增加耗时与成本。 | 后台记忆提炼统一复用 `CharacterTurnPolicy.synthesisModel` / `nativeDirectorModel` 将官方 `deepseek-reasoner` 映射为 `deepseek-chat`。 |
| **D-06** | **Medium** | **iOS**<br>`CharacterStudioStore.swift:684-700` | **高清 PNG 角色卡导入头像全尺寸位图解码峰值**：虽然 `extractPngCardJson` 跳过 `IDAT` 实现了 O(1) 扫描，但 `saveAvatarImageData` 保存立绘头像时使用了 `UIImage(data:)` + `UIGraphicsImageRenderer`（而非 `AttachmentStore` 采用的 `CGImageSourceCreateThumbnailAtIndex` 流式下采样），遇到 4000x6000 级高清酒馆原图时会瞬间在 4GB 设备上展开 ~100MB 未压缩 RGBA 位图。 | 改用 `ImageIO` `CGImageSourceCreateThumbnailAtIndex`（`kCGImageSourceCreateThumbnailFromImageAlways` + `maxPixelSize: 768`）流式生成头像。 |
