# 06 — 创作项目工作室、世界书 FTS 检索、信息迷雾与导演多角色调度全流程规范

本文档定义 Nuwa 原生三端（**Android Native**、**iOS Native**、**HarmonyOS NEXT**）的群像创作项目工作室（Project Studio）、`< 2ms` 三层世界书混合检索引擎（Worldbook FTS4 + Local IDF）、角色视角信息迷雾（Information Fog / Anti-Metagaming ACL）、协议无关多角色导演调度（3-Stage Director Turn），以及工作室整包无损导入导出（`StudioPackageCodec` / `StudioImportPlan`）的端到端工程规范。

---

## 1. 创作项目（`CreationGroup`）、角色卡与专属世界书绑定拓扑

### 1.1 核心领域实体与引用关系
Nuwa 创作工坊将“跨项目复用的演员库”与“单项目隔离的世界观及章节会话”解耦为五类持久化实体：

1. **`CharacterCard`（全局角色卡）**：持有角色人设（`personality` + `persona`）、别名（`aliases`）、头像（`avatarPreset` / 受管 `avatarUri`）、开场白及角色个人双轨记忆库（`CharacterMemoryEntry[]`，按 `characterId` 归属）。同一角色卡可同时参演多个不同创作项目，也可进行 1v1 角色单聊（自动聚合其参演项目的可见非手动世界书）。
2. **`CreationGroup`（创作项目 / 企划分组）**：
   - 通过 `characterIds: List<String>` 多对多绑定本项目的参演角色阵容（Cast）；
   - **开放阵容 vs 受限阵容删卡防越权不变量（`CreationGroup.afterCardRemoval` / `castFor`）**：仅当用户显式将 `characterIds` 设为空列表 `[]` 时代表“开放全角色库可调用”；若项目原本配置了指定演员名单，当最后一个参演角色被用户删除时，系统通过专门守卫保持“零有效演员”状态而非意外退化为空数组“开放全库”，彻底阻断删卡导致的跨项目角色越权暴露。
3. **`WorldbookEntry`（专属世界书词条）**：按 `groupId` 严格归属于单个 `CreationGroup`，包含 `title`、`category`、`content`、`keywords`、`priority`（整数优先级）、`enabled` 开关、**激活模式 `activationMode`** 及 **信息迷雾可见域 `visibilityScope` + `allowedCharacterIds`**。
4. **`SessionCreationBinding`（会话创作绑定）**：
   - 将主聊天库中的 `ChatSession.id` 绑定为 `CREATION_SESSION`（挂载到特定 `groupId`，在侧边栏该项目折叠树下按分页窗口展示章节会话）或 `CHARACTER_CHAT`（挂载到特定 `characterId`）。
   - 整包备份导出时携带 `sourceSessionId` 与 `sessionCreatedAt`，支持聊天归档与工坊备份先后异步导入时的延迟绑定重映射。
5. **`CharacterInvocationRecord`（子角色演绎调用轨迹）**：按 `(sessionId, assistantMessageId, seqOrder)` 记录导演主会话中每一次 `<call_character>` 调用的输入情境、导演透传背景、触发的世界书标题、唤醒记忆数、角色真实回复、耗时及状态（`STREAMING` / `DONE` / `ERROR`），驱动回复气泡上方的可展开子智能体演绎卡片。

### 1.2 三端持久化与跨库一致性架构
- **Android（双独立 SQLite WAL + 跨库预写日志）**：
  由于 Android SQLite 在活跃写连接上 `ATTACH` 双库会强制退化关闭 WAL 并发模式，主聊天库（`nuwa_native_preview.db`）与工坊知识库（`nuwa_knowledge.db`，含 `knowledge_fts` 无内容 FTS4 虚拟表）保持物理独立：
  - **新建会话绑定原子投递**：首轮发送在主库同一事务内写入 `SessionBindingJournal`（`pending_session_bindings`），提交后投递至 `KnowledgeDatabase` 并按 `(session_id, created_at)` 核销；
  - **级联删除幂等重放**：删会话/删角色在主库同一事务登记 `HistoryCleanup`，崩溃重启后跨库幂等清理孤儿绑定与调用轨迹；
  - **30 万规模跨库只读联查**：`StudioHistory` 每次打开一次性 `:memory:` 只读连接 `ATTACH` 两库构建 `TEMP VIEW visible_bindings`（融合未决绑定并扣除待删墓碑），结合 `ProjectHistoryController`（LRU 最多展开 4~8 个项目窗口）实现零常驻连接污染。
- **iOS（双 SQLite WAL + 专用串行 `ioQueue`）**：
  `sessions.sqlite3` 与 `nuwa_knowledge.sqlite3`（`NSLock` + `KnowledgeWriteTransaction` RAII `BEGIN IMMEDIATE` 事务 + `knowledge_fts` FTS4 索引）通过 `CharacterStudioStore.ioQueue` 串行协调；`bindingsAvailable` 标志位防止工坊库异常时把项目章节误降级为白板普通对话；`SessionDrawerSnapshot` 按 `120` 行窗口化切片支撑 27 万绑定零卡顿。
- **HarmonyOS（32 MiB 原子快照 + 512K 分片流式绑定解析）**：
  `NativeCharacterStudioStorage` 将全量快照以 `.tmp -> fsyncSync -> renameSync -> syncNativeDirectory` 原子持久化至 `nuwa-character-studio/studio-state.json`（上限 `32 MiB`，严格校验“先成功 `load()` 获得租约后才允许串行 `save()`”）；面对 27 万条会话绑定时，`readLargeBindings` 先用空绑定外壳往返校验结构合法性，再按 `512K` 字符批次切分 `bindings` 并穿插 `yieldNativeTurn()` 让出事件循环。

---

## 2. 信息迷雾隔离架构图与导演三阶段调度时序图

### 2.1 世界书信息迷雾（Information Fog）与三层检索视角隔离架构图

```mermaid
flowchart TD
    subgraph WB["创作项目专属世界书 (Worldbook Entries)"]
        L1["公开设定: visibilityScope = ALL_CHARACTERS / all\n(例: 王国地理、公开阵营法则)"]
        L2["角色私密设定: visibilityScope = SPECIFIC_CHARACTERS / specific\n(例: 仅角色A知晓的卧底身份)"]
        L3["上帝视角幕后机密: visibilityScope = DIRECTOR_ONLY / director\n(例: 第三幕反转真凶、未揭晓伏笔)"]
    end

    subgraph Engine["< 2ms 本地三层知识检索引擎 (retrieveKnowledge)"]
        F0{"调用视角判定 forCharacter?"}
        DView["导演主会话视角 (forCharacter == null)\n全量放行可见词条，注入密级警示标签:\n[导演隐藏机密·勿直接透传给不知情角色]"]
        CView["子角色独立视角 (forCharacter == Actor A)\n硬性执行 isVisibleToCharacter(A.id) 物理过滤"]
        Blocked["违规命中审计: blockedSecretTitles\n(供世界书检索沙盒实时高亮已拦截机密)"]
        Tiers["三层 Token 预算分配 (主会话 2800 / 子角色 2400 tokens)\nTier 1: ALWAYS 常驻词条 + 置顶核心记忆 + 最新 8 状态槽\nTier 2: 标题/关键词精确触发 + 1-Hop 正文级联扩散\nTier 3: SQLite FTS4 1.2x 助推 + 单趟平滑 TF-IDF 补召"]
    end

    subgraph Agents["多智能体上下文注入边界"]
        DirPrompt["导演 Agent (主控叙事统筹)\nZone-1 常驻大纲 + Zone-4 <worldbook_recalled_context>\n自主裁剪在场环境写入 <call_character><knowledge>"]
        ActAPrompt["角色 A 对话接口 (invokeCharacterDialogue)\n仅含: A 人设 + A 记忆 + L1 公开 + L2(含A) + 导演透传线索\n+ A 自身最近 2~4 次私有演绎历史 (分类名脱敏为 已知内情)"]
        ActBPrompt["角色 B 对话接口 (invokeCharacterDialogue)\n仅含: B 人设 + B 记忆 + L1 公开 + 导演透传线索\n(物理隔绝 L2 A卧底身份、L3 导演机密与 A 的原始上下文)"]
    end

    L1 --> F0
    L2 --> F0
    L3 --> F0
    F0 -->|"forCharacter == null"| DView
    F0 -->|"forCharacter != null"| CView
    CView -->|"无权限但命中触发词"| Blocked
    DView --> Tiers
    CView -->|"仅已授权词条进入打分池"| Tiers
    Tiers -->|"导演流"| DirPrompt
    DirPrompt -->|"选择性在场线索 <knowledge>"| ActAPrompt
    DirPrompt -->|"选择性在场线索 <knowledge>"| ActBPrompt
    Tiers -->|"A 专属检索结果"| ActAPrompt
    Tiers -->|"B 专属检索结果"| ActBPrompt
```

### 2.2 导演模式（`DirectorTurn`）三阶段多角色协同与异常自愈时序图

```mermaid
sequenceDiagram
    actor User as 用户
    participant UI as 创作会话时间线与子角色卡片
    participant Director as DirectorReply / DirectorTurn控制器
    participant LoreDB as KnowledgeDatabase (信息迷雾检索)
    participant Transport as TurnTransport / DirectorAttempt自愈层
    participant CastRunner as CastTurnRunner子角色执行器
    participant ActorLLM as 子角色独立视角模型

    User->>UI: 发送剧情推进指令 (如 "@沈清 @林晚 推开密室石门")
    UI->>Director: 启动三阶段创作回合 (绑定路由代际与会话持久化保护)
    Director->>LoreDB: Pass 1 检索 retrieveKnowledge(forCharacter = null, budget = 2800)
    LoreDB-->>Director: 返回含 DIRECTOR_ONLY 幕后机密的全量匹配世界书

    Director->>Transport: 发起 Pass 1 导演统筹流 (注入演员名册与 <call_character> XML 协议)
    loop Pass 1 流式规划与 XML 实时遮罩
        Transport-->>Director: TextDelta / ThinkingDelta / WebSearch
        Director->>UI: visibleDirectorStreamPrefix 实时剥离 <call_character 及残缺前缀展示开场导语
        opt Android/鸿蒙检测到 </call_character> 闭合后幻觉续写 > 18 字符
            Director->>Transport: shouldCutoverToCharacterExecution 立即主动截断 Pass 1 流
        end
    end

    Director->>Director: 校验流完整结束 + 开闭标签成对 + 全部点名演员均无歧义存在于项目 Cast
    alt 无 <call_character> 调用 (纯大纲探讨或设定问答)
        Director->>UI: 直接将 Pass 1 正文结算为 DONE 落盘，零额外调用
    else 解析出 1..N 个角色调用 (Android/鸿蒙截断执行前 3 个，iOS 上限 4 个)
        loop Stage 2 串行调度每个被点名角色 (4 道阵容稳定性检查点)
            Director->>CastRunner: 派发 (actor, injectedKnowledge, promptToCharacter)
            CastRunner->>LoreDB: 子角色视角检索 retrieveKnowledge(forCharacter = actor, budget = 2400)
            LoreDB-->>CastRunner: 物理剔除 DIRECTOR_ONLY 与他人私密词条，提取 actor 专属记忆
            CastRunner->>CastRunner: 提取 actor 在当前可见分支的最近 2 次 (iOS 4 次) 自身演绎历史
            CastRunner->>ActorLLM: invokeCharacterDialogue (小说演绎口吻 120~360 字，thinking=off)
            ActorLLM-->>UI: 40ms 节流实时刷新子角色演绎折叠卡 (STREAMING)
            ActorLLM-->>CastRunner: 流完整结束 (GeneratedTurnGuard 核验)
            CastRunner->>LoreDB: 先落盘持久化 CharacterInvocationRecord，再发布卡片 DONE 状态
        end

        Director->>Director: beginSynthesis: 锁定开场导语 + XML 转义封装 <character_response> + 继承 Pass 1 Token 与检索证据
        Director->>Transport: 发起 Pass 2 汇总成文流 (若遇参数/32K/失效 file_id 前置拒收仅在本阶段自愈重试，绝不重跑演员调用)
        Transport-->>UI: 续接开场导语流式渲染融合后的连贯小说正文
        Director->>Director: 终态校验无递归 <call_character> 标签 + 合并双阶段账单 Usage (保持单次窗口测量值)
        Director->>UI: 提交最终 DONE 消息并落盘
    end
```

---

## 3. 世界书激活机制与 `< 2ms` 三层混合检索引擎

### 3.1 三类激活模式（`LoreActivationMode`）
每条 `WorldbookEntry` 通过 `activationMode` 控制何时进入上下文（`enabled == false` 时全局跳过）：
1. **`ALWAYS` / `'always'`（常驻核心法则）**：不依赖对话关键词，在 **Tier 1** 按 `priority` 降序优先装入 Zone-1 System Prompt，最大化复用服务端 Prefix Cache（适合世界基础物理/魔法设定、核心叙事基调）。
2. **`KEYWORD` / `'keyword'`（关键词与语义混合激活）**：同时参与 **Tier 2**（标题/关键词精确字面触发 + 1 跳正文关联级联扩散）与 **Tier 3**（SQLite FTS4 倒排候选助推 + 本地平滑 TF-IDF 隐式补召），动态注入当轮 Zone-4 前缀，不污染静态前缀缓存。
3. **`MANUAL_ONLY` / `'manual'`（仅手动/按需引用）**：
   - 对所有子角色视角（`forCharacter != null`）**100% 屏蔽自动注入**；
   - 在导演视角（`forCharacter == null`）下：Android `KnowledgeRetrieval.kt:39` 将 `MANUAL_ONLY` 从自动检索全流程剔除（仅在用户手动引用时生效）；iOS `KnowledgeDatabase.swift:900` 与 HarmonyOS `NativeCharacterStudio.ets:735` 在 Tier 1/2 跳过它，但允许导演主会话在用户查询高分命中其专名时于 Tier 3 按需隐式补召（跨端差异详见第 8 节 `B-05`）。

### 3.2 `< 2ms` 三层 Token 预算检索引擎详解
检索引擎在严格的总 Token 预算内（导演主会话与 1v1 单聊默认 **`2,800` tokens**，子角色独立调用默认 **`2,400` tokens**）按顺序填充三层高信噪比上下文：

1. **Tier 1 —— 常驻核心层（Pinned Core & Live State Slots）**：
   - 将通过可见域过滤的所有 `ALWAYS` 世界书按 `priority DESC` 依次扣减预算装入 `pinnedLore`；
   - 若为角色视角（`forCharacter != null`），继续装入该角色所有 `isPinned == true && slotKey.isEmpty` 的核心底色记忆（`pinnedMemories`），以及按 `updatedAt DESC` 排序的最新 **Top-8 唯一可变状态槽记忆**（`activeStateMemories`）。
2. **Tier 2 —— 确定性关键词触发与 1-Hop 关联级联扩散（Associative Expansion）**：
   - 拼接扫描文本 `combinedScanLower = (queryText + "\n" + recentContextText).lowercase()`；
   - 按 `priority DESC` 扫描剩余 `KEYWORD` 词条：只要词条任一 `keyword`（`>= 2` 字）或剥离 `【】[]《》()` 括号后的无空格短 `title`（`2..16` 字）在扫描文本中命中，且剩余预算充足（预留 `32` tokens 尾余量），即收入 `triggeredLore`；
   - **1 跳级联激活**：将刚触发的所有 `triggeredLore.content` 拼成一跳扫描串 `firstHopLower`，再次匹配尚未触发的 `KEYWORD` 候选集——例如用户提到“青云宗”（触发词条 A，A 正文提及镇派禁地“诛仙剑阵”），引擎会自动一跳联带召回词条 B“诛仙剑阵”，实现网状设定联动。
3. **Tier 3 —— SQLite FTS4 倒排助推 + 单趟 O(M×K) 平滑 TF-IDF 补召**：
   - **查询特征词提取（`extractKnowledgeTerms`）**：对 `> 600` 字查询采样前 `360` + 后 `240` 字，按 **引号专名（2..16 字） -> ASCII 词元 -> 汉字连续串 3-gram 优先于 2-gram（去停用词）** 提取最多 **`36` 个**特征词。
   - **无内容 FTS4 候选集召回（Android & iOS `knowledge_fts`）**：
     - Android 与 iOS 在 `KnowledgeDatabase` 中维护 `CREATE VIRTUAL TABLE knowledge_fts USING fts4(content="", tokens)`，写入时采用 CJK 单字+二元语法 + ASCII 词项索引，并在 SQL 查询层**先按 `group_id` / `character_id` 与 `active = 1` 过滤后再执行 `LIMIT`**，防止其他大项目的词条挤占候选页；
     - **架构铁律**：FTS4 命中 ID 集合仅在已通过可见性校验的内存候选池上提供 **`1.2x` 排序助推乘数**（HarmonyOS 直接在内存池执行同一单趟 TF-IDF 打分），既保证千条世界书亚毫秒级响应，又确保截断或陈旧的 FTS 页绝不会越权泄露机密或否决更强的字面匹配。
   - **单趟 TF-IDF 公式**：对候选池（规模 $M$）单次遍历计算每个命中词的平滑逆文档频率：
     $$\text{weight}(t) = \left(\ln\frac{M + 1.5}{df + 0.5} + 0.6\right) \times \begin{cases} 1.6 & |t| \ge 3 \\ 1.0 & |t| < 3 \end{cases}$$
     若词项同时命中词条的 `keywords` / `title` 字段则额外乘以 **`1.65x`**（叠加 FTS4 命中后最高再乘 **`1.2x`**）；剔除总分低于门槛（$M \le 6$ 时 `1.3`，否则 `1.75`）的弱相关噪音后，在剩余 Token 预算内最多补召 **Top-3 世界书词条**（`ftsRecalledLore`）与 **Top-4 角色非置顶记忆**（`recalledMemories`）。

---

## 4. 信息迷雾（Information Fog）防未卜先知与防串戏工程机制

在多角色悬疑、权谋、跑团或群像小说创作中，若所有角色共享同一份全知系统提示词，角色会频繁出现“未卜先知说出反派幕后阴谋”或“把别人在私密房间里说的话当面复述”的严重串戏（Metagaming）。Nuwa 构建了四层纵深信息迷雾隔离体系：

### 4.1 三级可见性作用域（`LoreVisibilityScope`）
- **`ALL_CHARACTERS` / `'all'`（全员可见常识）**：导演与项目内所有角色均可检索知晓。
- **`SPECIFIC_CHARACTERS` / `'specific'`（指定角色可见机密）**：仅导演以及 `entry.allowedCharacterIds` 白名单中包含 `character.id` 的特定角色可见（例如卧底暗桩、单方暗恋心事、阵营密令）。
- **`DIRECTOR_ONLY` / `'director'`（仅导演主会话可见）**：仅 `forCharacter == null` 的主控导演 Agent 可见，**对所有参演子角色 100% 物理不可见**（例如终局反转设定、尚未揭晓的真凶、幕后世界真相）。

### 4.2 四道纵深防串戏屏障
1. **检索入口物理隔离与 `blockedSecretTitles` 审计**：`retrieveKnowledge` 在进入 Tier 1/2/3 之前即用 `entry.isVisibleToCharacter(forCharacter.id)` 硬性剔除无权词条；若某无权词条本可被当前对话关键词触发，引擎仅将其标题记入返回结果的 `blockedSecretTitles`，供世界书面板内置的**“三层检索与信息迷雾沙盒”**直观展示“某角色视角下已成功拦截哪些机密词条”。
2. **导演侧防泄密标签警示**：在导演主会话的 Zone-1 常驻大纲与 Zone-4 `<worldbook_recalled_context>` 中，每条受限词条后均强制追加醒目警示标签 `（仅导演主会话机密，角色不知情）` / `[导演隐藏机密·勿直接透传给不知情角色]`，并在 `<call_character>` 协议规范中严令导演在 `<knowledge>` 块内仅能透传该角色当前在场可感知的环境线索。
3. **角色注入侧敏感元词汇脱敏**：当某条 `SPECIFIC_CHARACTERS` 私密设定被合法注入知情角色的 `<character_context_slice>` 时，`buildDynamicCharacterKnowledgePrefix` 会自动将含有“机密/秘密”的分类名改写为中性词 **`[已知内情]`**，并用正则剥离正文开头的 `^【仅[^】]{1,30}知晓】\s*` 标注——避免诱导角色在公开群戏中脱口说出“虽然这是只有我知晓的机密……”或触发部分模型的安全审校拒答。
4. **角色私有历史窗口隔离（`actorHistory` / `DirectorContext.dialogue` / `nativeDirectorActorMessages`）**：
   子角色模型请求**绝不接收主会话完整对话历史**，也绝不接收同轮前序其他演员返回的 `<character_response>`；仅从当前活跃可见分支的已完成历史节点中筛选**该角色自身**最近 **2 次**（Android / 鸿蒙，提问限 `1,600` 字、回复限 `2,400` 字且排除已被压缩覆盖的轮次）或 **4 次**（iOS，提问限 `900` 字、回复限 `1,200` 字）的独立演绎问答对，彻底杜绝跨角色台词污染。

---

## 5. 导演模式（`DirectorTurn`）多角色调度、调用上限与异常自愈回退

### 5.1 为何采用协议无关的 `<call_character>` XML 调度协议
Nuwa 刻意不依赖 OpenAI / Anthropic / Gemini 各自互不兼容的原生 Function Calling `tools` Schema，而是设计了纯文本流式 XML 协议：
```xml
<call_character name="角色精确名称">
<knowledge>选择性透露给该角色的在场环境与线索（严禁泄露其不知情的导演机密）</knowledge>
<prompt>当前向该角色抛出的具体情境、对手言行或需要TA回应的问题</prompt>
</call_character>
```
**两大核心架构收益**：
1. **全渠道零门槛通吃**：无论是 RankAI 免费通道、DeepSeek 网页/开放平台账号，还是任何不支持 Tool Use 的第三方中转/本地模型，均能 100% 稳定运行多角色剧场。
2. **突破 DeepSeek 32K 工具墙直达 1M 长上下文**：DeepSeek 服务端一旦收到非空 `tools` 字段即强制将上下文窗口锁死在 `32,768` tokens；采用纯文本 XML 协议使数十万字的长篇连载在 1M 长上下文通道下依然能够无缝调度多角色协同演绎。

### 5.2 三阶段执行流水线与上限控制
1. **Pass 1 —— 导演统筹规划与流式零闪烁遮罩**：
   - 在官方 `api.deepseek.com` 渠道若配置为 `deepseek-reasoner`，规划与子调用阶段自动通过 `CharacterTurnPolicy.synthesisModel` / `nativeDirectorModel` 路由至 `deepseek-chat` 降低首阶段等待并稳定 XML 结构。
   - **流式前缀遮罩（`visibleDirectorStreamPrefix`）**：每收到一帧 delta，状态机不仅截断已完整出现的 `<call_character` 及其后全部内容，还会向后回溯检查末尾 `1..14` 个字符是否构成 `<call_character` 的残缺前缀（如 `<`、`<call_`），确保用户在 UI 上只能看到干净的开场叙事导语（`preText`），**零 XML 协议字符闪烁**。
   - **幻觉续写提前切流（Android & HarmonyOS `shouldCutoverToCharacterExecution`）**：若导演模型在闭合 `</call_character>` 后忘记停笔，未开启新 `<call_` 标签却继续自行编造超过 **`18` 个字符**的正文，控制器立即主动中断 Pass 1 流切入 Stage 2 真实子角色调用，既节省浪费的 Token 又消灭“导演替演员假演一遍”的幻觉（注：iOS `receiveDirectorResponse` 选择完整消费完 Pass 1 流再解析，详见第 8 节 `B-04`）。
   - **免调用直出快速通道**：若用户仅探讨大纲或咨询设定，Pass 1 未输出任何 `<call_character>`，流结束后直接将 Pass 1 回复落盘为最终 `DONE` 消息，零二次请求开销。
2. **全量前置演员名校验与最大调用上限**：
   - 必须先通过 `GeneratedTurnGuard.requireComplete` 确认流完整正常结束，并校验 `<call_character` 与 `</call_character>` 数量严格相等且每个块均含非空角色名与 `<prompt>`。
   - **先全量验名、后付费调用**：对解析出的**全部**调用块（即使超出单轮执行上限的第 4、第 5 个块）逐一执行 `matchCharacterInCast`（精确角色名 -> 精确唯一别名；鸿蒙额外支持 `>=2` 字唯一子串匹配）。只要存在任何一个未入组或重名歧义角色，在发出任何付费子请求前立即抛错中止。
   - **单轮最大自动调用上限**：
     - **Android & HarmonyOS**：硬上限 **`3` 次**（`CharacterTurnPolicy.MAX_CALLS = 3` / `MAX_AUTOMATIC_CALLS = 3`），超出部分平稳截断记入 `plan.omitted` 并弹出 Toast 提示，前 3 个合法角色正常执行；
     - **iOS**：硬上限 **`4` 次**（`DirectorContext.maxCalls = 4`），若导演输出超过 4 个调用块则 `completedDirectorPlan` 直接抛 `StudioResponseError.invalidCall` 拒绝该次规划。
3. **Stage 2 —— `CastTurnRunner` 子角色串行演绎与持久化闸门**：
   - 按序执行每个子角色的 `invokeCharacterDialogue`（以 `40ms` 节流向 UI 推送 `STREAMING` 子卡片实时台词预览）；
   - **4 道阵容并发变更检查点**：在每轮子调用前后核验用户未在后台删改项目参演名单，否则抛 `CastFailure.CHANGED` 阻止错位合成；
   - **先落盘后 `DONE` 铁律**：每完成一个角色，必须先将 `CharacterInvocationRecord` 写入持久化层确认成功，随后才允许在内存发布 `DONE` 状态或进入付费合成阶段；若存储写入失败立即熔断（`CastFailure.STORAGE`），若单角色网络报错则保留已收到的部分台词记为 `ERROR` 并中止合成（`CastFailure.INCOMPLETE`），防止导演对着残缺反馈瞎编。
4. **Pass 2 —— 叙事融合合成、防递归守卫与双阶段计费合并**：
   - 将原提问、Pass 1 已写出的开场铺垫 `narrative`（提示“自然续接其后，不要重复抄写”）、经过严格 XML 实体转义（`&`, `<`, `>`, `"`）的 `<character_response name="...">` 真实角色表现，以及 iOS `DirectorEvidence.synthesisSources` 收集的首轮最多 8 条安全网页检索证据组装为合成提示词；
   - 流式输出无缝拼接在 `intro` 开场导语之后；终态强制断言未再次递归出现 `<call_character` 标签；
   - **双阶段计费与窗口测量分离**：`RequestUsage` / `MessageTokenUsage.combined` / `mergeNativeRequestUsage` 将 Pass 1 与 Pass 2 的输入/缓存/输出 Token 安全累加用于账单费用估算，但 **`contextInputTokens` / `lastRequestInputTokens` 仅保留单次主上下文窗口请求的实测值**，防止双倍累加虚高误触 1M 模式。

### 5.3 阶段隔离的协议前置异常自愈回退
在 `TurnTransport`（Android）、`DirectorAttempt`（iOS）、`NativeRequestCompatibility`（HarmonyOS）保护下：
- 若 Pass 1 或 Pass 2 在**尚未收到任何流式内容事件前**遭遇网关参数不兼容（如拒绝 `thinking` / `web_search_options` / 文件块样式）、触发 `32K` 扩展上限、历史单张图片损坏或远端 `file_id` 过期，传输层自动单向降级参数或重传失效文件并原地重试**当前阶段**；
- **绝对禁止跨阶段回退重跑**：一旦 Stage 2 子角色调用已完成落库，即便 Pass 2 合成阶段发生前置协商重试甚至最终网络失败，也**绝不重新执行已扣费完成的 Pass 1 规划与 Stage 2 子角色请求**；已持久化的子角色演绎卡片完整保留在消息顶部供用户查阅。

---

## 6. 工作室整包导入导出与无损冲突消解（`StudioPackageCodec` / `StudioImportPlan`）

### 6.1 多格式自适应编解码（`StudioPackageCodec`）
导出与导入引擎在单一编解码层内双向兼容五种生态格式，并自动拦截包含 `sessions` 但无工坊实体的普通聊天历史备份 JSON：
1. **`nuwa_studio_full_backup_v1`（v2 全量工作室备份）**：完整打包所有 `groups`、`characters`（含全量双轨 `memories`）、`worldbook`、Base64 编码的受管自定义头像资产 `avatars`（鸿蒙总包上限 `64 MiB`），以及携带 `sessionCreatedAt` 的 `bindings`。
2. **`nuwa_studio_package_v1`（单项目分享包）**：仅打包指定 `group`、该项目参演的 `characters`、专属 `worldbook` 及对应头像资产，方便创作者向社区分发完整群像企划。
3. **SillyTavern World Info（`entries` 字典或数组）**：自动将酒馆 `constant == true` 映射为 `LoreActivationMode.ALWAYS`、`selective / key / keys` 映射为 `KEYWORD`、`disable` 映射为 `!enabled`、`order / insertion_order` 映射为 `priority`，未指定目标项目时自动创建宿主 `CreationGroup`。
4. **裸世界书词条 JSON 数组（`lore_array`）**与**单张 SillyTavern V1/V2/V3 角色卡 JSON**（若含 `character_book` 自动建立配套世界书项目）。

### 6.2 增量非破坏性冲突消解规划（`StudioImportPlan` / `mergeStudioProject`）
导入外部工坊包或重复恢复备份绝不粗暴 `DROP / REPLACE` 覆盖用户本地已有创作成果，而是先在内存对当前数据库快照计算确定性 `StudioImportPlan`，再于**单一原子写事务**内执行：
1. **内容等价幂等去重**：逐项比对导入实体与本地同 ID 实体的实质内容（忽略 `updatedAt` 等无关时间戳）；若完全等价则直接幂等跳过，保证重复导入同一备份包 **0 克隆增殖**。
2. **ID 碰撞确定性派生与全链路外键级联重写**：
   - 若导入包中的角色、项目、世界书或记忆与本地已有**不同内容**的实体发生 UUID 碰撞，规划器绝不覆写本地实体，而是按确定性哈希/命名空间规则（Android / iOS：`nuwa:<kind>:<n>:<sourceId>` UUIDv5 风格派生；HarmonyOS：SHA-256 `alternateId`）为其分配稳定的新 ID；
   - **级联重映射**：同步重写导入包内 `CreationGroup.characterIds`、`CharacterMemoryEntry.characterId`、`WorldbookEntry.groupId` 以及信息迷雾白名单 **`WorldbookEntry.allowedCharacterIds`** 中的所有关联外键，确保重映射后信息迷雾权限矩阵 100% 严丝合缝。
3. **沙箱路径与外源会话安全清洗**：
   - 强制剥离外部 JSON 中可能手工构造的任何 `avatarUri` 本地文件路径（防止指向应用私有沙箱敏感文件造成越权读取导出）及外源 `sourceSessionId`；
   - 头像仅允许从包内经过扩展名（`png|jpe?g|webp`）、体积与解码校验的 `avatars` Base64 资产重新写入受管 `character_avatars/` 目录；若事务中途任何一步（如尾步世界书写入）抛错，SQLite 事务与新暂存头像文件同步全量回滚。

---

## 7. 三端（Android / iOS / HarmonyOS）精确调用链对照表

| 职责模块 | Android Native (`com.rankchord.nuwa.nativeapp`) | iOS Native (`ios/Nuwa`) | HarmonyOS NEXT (`harmony/entry/src/main/ets`) |
| :--- | :--- | :--- | :--- |
| **项目、世界书与调用轨迹模型** | `model/CharacterCreationModels.kt`<br>(`CreationGroup`, `WorldbookEntry`, `LoreActivationMode`, `LoreVisibilityScope`, `CharacterInvocationRecord`) | `Models/CharacterCreationModels.swift`<br>(`CreationGroup`, `WorldbookEntry`, `LoreActivationMode`, `LoreVisibilityScope`, `CharacterInvocationRecord`) | `native/NativeCharacterStudio.ets`<br>(`CreationGroup`, `WorldbookEntry`, `LoreActivationMode`, `LoreVisibilityScope`, `CharacterInvocationRecord`) |
| **工坊持久化与跨库绑定协调** | `data/KnowledgeDatabase.kt` (`nuwa_knowledge.db` WAL + `knowledge_fts`)<br>`data/SessionBindingJournal.kt`<br>`data/StudioHistory.kt` (`:memory:` `ATTACH`)<br>`data/StudioEdits.kt` | `Services/KnowledgeDatabase.swift` (`nuwa_knowledge.sqlite3` + `knowledge_fts`)<br>`Services/KnowledgeWriteTransaction.swift`<br>`Services/CharacterStudioStore.swift` | `native/NativeCharacterStudioStorage.ets` (`studio-state.json` 32 MiB 原子写 + `readLargeBindings` 512K 分片)<br>`native/NativeSidebarDirectory.ets` |
| **三层检索引擎与信息迷雾** | `service/KnowledgeRetrieval.kt` (`retrieveKnowledge`, `matchesLoreTriggers`, `scoreDocumentsByIdf` + FTS4 1.2x boost) | `KnowledgeDatabase.retrieveKnowledge` (`queryFtsCandidates` + `scoreDocumentsByIdf` + `blockedSecretTitles`) | `NativeCharacterStudio.retrieveLocalKnowledge` (`isLoreVisibleToCharacter`, `matchesLoreTriggers`, `scoreDocumentsByIdf`) |
| **导演提示词与 `<call_character>` 解析** | `service/CharacterCreationService.kt`<br>`buildCreationDirectorSystemPrompt`<br>`buildDirectorTurnKnowledgePrefix`<br>`validatedDirectorCalls` / `visibleDirectorStreamPrefix` / `shouldCutoverToCharacterExecution` | `Services/CharacterCreationService.swift`<br>`buildCreationDirectorSystemPrompt`<br>`buildDirectorTurnKnowledgePrefix`<br>`visibleDirectorStreamPrefix` / `completedDirectorPlan` | `NativeCharacterStudio.buildCreationDirectorSystemPrompt`<br>`buildDirectorTurnKnowledgePrefix`<br>`extractCharacterCalls` / `visibleDirectorStreamPrefix` / `shouldCutoverToCharacterExecution` |
| **导演双阶段状态机与角色隔离** | `service/DirectorReply.kt` (`DirectorPlan`, `DirectorReply`)<br>`service/CastTurnRunner.kt` (`run`)<br>`service/CharacterTurnPolicy.kt` (`MAX_CALLS = 3`, `actorHistory` 最近 2 次)<br>`network/TurnTransport.kt` | `Services/DirectorTurn.swift` (`DirectorContext` `maxCalls = 4` & `dialogue` 最近 4 次, `DirectorAttempt`, `DirectorEvidence`)<br>`Services/ChatStore.swift` (`executeCreationDirectorTurn`) | `native/NativeDirectorTurn.ets` (`MAX_AUTOMATIC_CALLS = 3`, `planNativeDirectorCalls`, `nativeDirectorActorMessages` 最近 2 次, `NativeDirectorTurn`)<br>`pages/NativeChat.ets` |
| **整包导入导出与冲突重映射** | `service/StudioPackageCodec.kt`<br>`service/StudioImportPlan.kt`<br>`KnowledgeDatabase.importStudioPackage` | `Services/StudioPackageCodec.swift`<br>`Services/StudioImportPlan.swift`<br>`KnowledgeDatabase.importStudioPackage` | `NativeCharacterStudio.exportAllStudioDataJson` / `exportProjectPackageJson` / `importProjectOrWorldbookJson`<br>`native/NativeStudioProjectImport.ets` (`mergeStudioProject`, `reconcileStudioProject`) |
| **工作室、世界书与沙盒 UI** | `ui/screens/CharacterCreationSheets.kt` (`CreationGroupWorldbookSheet`, `ActiveRoleCreationComposerBar`, `CharacterInvocationTimelineList`)<br>`ui/screens/WorldbookEditor.kt` | `Views/CharacterCreationSheets.swift` (`CreationGroupWorldbookSheet`, `ActiveCreationComposerStripView`, `CharacterCallTraceListView`) | `native/NativeCharacterStudioSheets.ets`<br>`pages/NativeChat.ets` (`NativeCharacterInvocationCards`) |

---

## 8. 边界风险与深度走查隐患清单（Boundary Risks & Audit Findings）

| # | 风险等级 | 涉及平台与精确位置 | 隐患机制与跨端行为偏差说明 | 加固与修复建议 |
| :--- | :---: | :--- | :--- | :--- |
| **B-01** | **High** | **Android**<br>`StudioPackageCodec.kt:71, 142, 277-278` -> `StudioImportPlan.kt:53-55, 86, 108-110` | **工作室备份导出扁平化 `personality` 导致同机重导入去重失效、全量克隆角色与项目**：导出时 `StudioPackageCodec` 将 `c.combinedPersona` 写入 `"persona"` 并省略了 `"personality"` 字段；重导入解析时 `incoming.personality` 为 `""`，导致 `StudioImportPlan.matches(local, incoming)` 比对非空 `local.personality != ""` 恒返回 `false`。用户重导自己的全量备份会为所有含 `personality` 的角色派生 `nuwa:character:1:<id>` 副本，并级联导致关联 `CreationGroup` 因成员 ID 变化也被重复克隆。 | 在 `StudioPackageCodec` 导出 JSON 中显式保留 `"personality"` 字段（读取端保持向后兼容），并在 `StudioImportPlan.matches` 中兼容 `combinedPersona` 等价判定；同时在 `StudioImportPlan.build` 前对导入记忆运行 `MemorySlotPolicy.forSnapshot` 防止未归一化旧槽键触发 `require` 异常中止整包导入。 |
| **B-02** | **Medium** | **Android**<br>`service/WorldbookDraft.kt:45` | **世界书关键词输入按空白符切分破坏英文多词专名**：`keywordsRaw.split(Regex("[、,，/｜|\\s]+"))` 将空格 `\s+` 纳入了分隔符（不同于 `ContextCompaction` 仅按标点切分）。用户输入 `"Night City、Silver Hand"` 会被拆成 `"Night"`、`"City"`、`"Silver"`、`"Hand"` 四个普通高频英文词，导致任何含 `city` 或 `hand` 的对话都误触发该 `KEYWORD` 世界书词条。 | 移除分隔正则中的 `\s`（改为 `[、,，/｜|\r\n]+`），仅对切分后的每个词条首尾 `trim()`，保留词组内部空格。 |
| **B-03** | **Medium** | **iOS**<br>`Services/KnowledgeDatabase.swift:188, 333-345, 493, 699, 999` | **无内容 FTS4 墓碑累积与删卡残留 `allowedCharacterIds`**：<br>1. `knowledge_fts` 为 `content=""` 无内容 FTS4 表，编辑/删除词条或记忆仅执行 `UPDATE knowledge_fts_docs SET active = 0` 并插入新 `docid`，长期高频编辑后死倒排项在 `knowledge_fts` 内只增不减；<br>2. `deleteCharacter` 清理了 `creation_groups.character_ids_json`，但未同步清理 `worldbook_entries.allowed_character_ids_json` 中的已删角色 ID；<br>3. `loadCharacterCalls` 循环 `while sqlite3_step(stmt) == SQLITE_ROW` 未检查退出码是否为 `SQLITE_DONE`，瞬态锁忙会静默返回截断列表。 | 1. 定期或在墓碑占比超阈值时在事务内重建 `knowledge_fts`；<br>2. 删角色事务同步清洗 `worldbook_entries.allowed_character_ids_json`；<br>3. 核验 `sqlite3_step` 终态为 `SQLITE_DONE`。 |
| **B-04** | **Medium** | **三端跨端差异**<br>Android `CharacterTurnPolicy.MAX_CALLS = 3` / `DirectorReply.kt:36`<br>鸿蒙 `NativeDirectorTurn.ets:18`<br>iOS `DirectorTurn.swift:10, 14` & `CharacterCreationService.swift:581, 623` | **导演模式四项跨端策略参数未完全对齐**：<br>1. **单轮调用上限与超限处理**：Android / 鸿蒙上限 `3` 次且超限平稳截断（`omitted` 提示）；iOS 上限 `4` 次且超限直接抛 `invalidCall` 判整轮失败。<br>2. **Pass 1 幻觉续写提前切流**：Android / 鸿蒙在 `</call_character>` 后续写 `>18` 字立即截断切入角色执行；iOS 完整消费完 Pass 1 全流。<br>3. **子角色私有历史窗口**：Android / 鸿蒙取未压缩可见分支最近 `2` 次（`1600/2400` 字）；iOS 取可见分支最近 `4` 次（`900/1200` 字）。<br>4. **演员名匹配**：鸿蒙在精确姓名与别名未命中时多一层 `>=2` 字唯一子串匹配，Android / iOS 严格要求精确姓名或别名。 | 建议以“上限 3~4 次平稳截断不判败 + `shouldCutoverToCharacterExecution` 防幻觉续写 + 精确姓名/别名无歧义匹配”作为三端统一标准。 |
| **B-05** | **Low-Medium** | **Android vs iOS & 鸿蒙**<br>Android `KnowledgeRetrieval.kt:39`<br>iOS `KnowledgeDatabase.swift:900`<br>鸿蒙 `NativeCharacterStudio.ets:735` | **`MANUAL_ONLY` / `'manual'` 世界书词条在导演视角 Tier-3 的召回差异**：子角色视角下三端均 100% 屏蔽手动词条；但在导演主会话视角（`forCharacter == null`）下，Android 在入口处一刀切排除了 `MANUAL_ONLY`，而 iOS 与 HarmonyOS 允许导演在 Tier-3 IDF 检索高分命中时按需召回 `manual` 词条。 | 统一明确 `MANUAL_ONLY` 语义（若定义为“仅用户显式 `@引用` 才注入”则 iOS/鸿蒙在 Tier-3 同步排除；若定义为“仅导演按需检索”则 Android 放开导演 Tier-3）。 |
| **B-06** | **Medium** | **Android & iOS**<br>Android `ChatViewModel.kt:4941-5000`, `DirectorReply.kt:103`, `LiveReplyRows.kt:135`, `ChatScreen.kt:2233`<br>iOS `ChatStore.swift:5052, 5236`, `CharacterCreationSheets.swift:1996` | **导演回合周边生命周期与 UI 细节缺口**：<br>1. **自动 TTS 守卫缺失**：Android `executeCreationDirectorTurn` 未校验 `stopReason != "refusal"`，iOS 导演完成出口漏检 `UIApplication.shared.applicationState == .active`（退后台等待成文时可能意外播报语音）；<br>2. **Android 流式检查点与子卡片展开态重置**：导演回合未调用 `persistence.enqueueCheckpoint` 写流中防崩溃检查点；且 `LiveReplyRows.kt:135` 未将 `hasCharCalls` 纳入 `headerRow` 条件，Pass 2 正文流出瞬间子角色卡片列表从 `headerRow` 迁移至 fallback 分支重挂载，重置用户已点开的子卡片展开态；`ChatScreen.kt:2233` 用 `.keys.size` 作 `remember` 键会漏检同键数下的调用记录更新；<br>3. **iOS 保存项目打乱演员顺序**：`CharacterCreationSheets.swift:1996` 直接用无序 `Array(selectedCharIds)`（来自 `Set<String>`）构造 `CreationGroup`，每次保存都会随机打乱输入框上方 `@角色` 快捷胶囊顺序。 | 1. 导演回合复用标准回复流的 `applicationState == .active` / 非拒答 TTS 守卫与周期性持久化检查点；<br>2. Android `LiveReplyRows` 纳入 `hasCharCalls` 并以 `studioState.invocationsByMessageId` 引用作 `remember` 键；<br>3. iOS 按原 `characters` 名册顺序过滤 `selectedCharIds` 保持确定性排序。 |
