# Nuwa Web 客户端与 Capacitor 双壳宿主全景架构与全量代码地图（`chat-demo` — 229 Files）

- **工程根目录**：`chat-demo/`（纯浏览器 Web 客户端 + Capacitor 双端原生宿主，应用标识 `com.rankchord.nuwa`）
- **构建与运行时基线**：Rspack + SWC（语法转译目标 `es2015`，兼容 `chrome >= 58` / Android 7+ 旧版系统 WebView、`safari >= 15`、`edge >= 88`、`firefox >= 90`）、React 19、Zustand 5、`idb`（IndexedDB `'chat-demo'` `DB_VERSION = 12`）、Format v3 归档协议（`EXPORT_FORMAT_VERSION = 3`，兼容 ZIP32/ZIP64）、Capacitor `8.6.2`（Android Java 宿主 + iOS 15+ Swift/SPM 宿主）
- **全量代码地图覆盖规模**：**229 / 229 个源码、HTML 入口模板、样式类型契约、原生桥接与自动化测试文件（100% 完整索引，含 2026-12-18/19 新增 4 套离线回归套件，187 项用例全绿）**
  - **构建配置、引导与基础支撑（17 个）**：根配置与入口 `5` 个（含 `src/index.html`）+ `src/app/` 壳层与垫片 `6` 个 + `src/i18n/` 国际化 `3` 个 + `src/utils/` 工具 `3` 个
  - **服务层、三大协议网关与持久化引擎（83 个）**：`src/services/api/` `19` 个 + `src/services/chat/` 状态与编排 `27` 个 + 存储引擎与单飞写队列（`db.ts` / `sessionWrites.ts`）`2` 个 + `src/services/chat/history/` 归档与合并引擎 `17` 个 + `src/services/speech/` & `src/services/markdown/` & 顶层公共服务 `18` 个
  - **React 表现层组件树（84 个）**：`src/components/` 下 10 个子域（`base/` `14`、`chatInput/` `7`、`files/` `3`、`markdown/` `7`、`messages/` `20`、`onboarding/` `4`、`search/` `8`、`session/` `6`、`settings/` `10`、`sider/` `5`）
  - **Capacitor 双端原生宿主桥（19 个）**：`android/` Java 原生桥与保险库/保活服务 `12` 个 + `ios/` Swift 原生桥与模态控制器/SPM 清单 `7` 个
  - **离线单测与 30 万会话低内存压测矩阵（26 个）**：`tests/*.test.mjs` & 夹具 `24` 个 + `tests/manual/*.cjs` 96MB V8 堆 Chromium 实机压测 `2` 个

---

## 1. Web 客户端与 Capacitor 双壳分层架构全景图

`chat-demo` 采用**一套前端产物（`dist/`，`publicPath: 'auto'` + `scriptLoading: 'defer'`）同时驱动现代浏览器、局域网非安全上下文（HTTP）、离线 `file://` 页面以及 Capacitor Android / iOS 原生 WebView 双壳**的同构分层架构。组件表现层仅消费细粒度解耦的 Zustand 状态切片；流式生成、非破坏性上下文记忆压缩、跨协议降级与多模态附件生命周期全部收敛在 `services/chat/`；底层分别通过 `services/api/` 对接三大模型协议，通过 `services/chat/db.ts` + Web Locks 管理本地 IndexedDB 多表事务，并通过 `services/nativeBridge.ts`（`DeepSeekMigration` 插件）桥接 Android 与 iOS 原生系统能力。

```mermaid
flowchart TD
    subgraph Bootstrap["入口引导与运行时环境层 (main.tsx / src/app)"]
        Entry["src/main.tsx (首行加载 polyfills -> setupErrorLogging -> ensureKatex 预热 -> setupTheme 防闪挂载)"]
        AppShell["src/app/App.tsx (鉴权门禁 / 返回键栈 __NUWA_HANDLE_BACK__ / 全局 ZIP 拖拽 / 跨端后台守护编排)"]
        AppEnv["polyfills.ts + devicePerf.ts + theme.ts + viewport.ts + ErrorBoundary.tsx (Chrome 58+ 垫片 / 性能分档 / 软键盘视口 / 崩溃自愈)"]
    end

    subgraph UILayer["React 表现层组件树 (src/components/* - 10 个子域 84 文件)"]
        UIShell["sider/ + session/ + onboarding/ (双阶段检索侧栏 / 欢迎页与活动会话工作区 / 1M 上下文压力环 / 多渠道初始引导)"]
        UIMessages["messages/ + search/ (双向分批虚拟窗口 MessageList / 思考与工具时间线 ReplyArea / 多分支锚定切换 / 引用角标与双态面板)"]
        UIMarkdown["markdown/ (耗时自适应节流 useThrottleMarkdownRender -> AST 递归渲染 / 代码块 / KaTeX 公式 / Mermaid 图表)"]
        UIInput["chatInput/ + files/ (按 sessionId 隔离多模态输入栏 / 草稿附件卡片 / 三端语音录制与 60fps DOM 直写频谱)"]
        UIOverlays["settings/ + base/ (多级设置与 RankAI 五标签账单中心 / LIFO 模态返回栈 Modal / 视口锚定浮层 Menu & Select & Tooltip & Toast)"]
    end

    subgraph StoreDomain["Zustand 多源状态编排与领域引擎层 (src/services/chat & markdown & speech & settings)"]
        ChatStores["sessionStore.ts + store.ts (useChatStore: 热目录 sessions[] + LRU 详情缓存 sessionCache + historyEpoch 世代栅栏)"]
        DraftUploadStores["drafts.ts (useDrafts 内存草稿 + pendingPhotos 锁) + attachments.ts (useUploads 3 并发队列 + Canvas 缩图 + inlineFallback)"]
        SettingsAuthStore["settings.ts + rankChordSession.ts (useSettings 三渠道鉴权中心 + rcGeneration 世代围栏 + 单键原子会话持久化)"]
        StreamEngine["streamReply.ts + reply.ts + branches.ts + view.ts (流式帧合并 / 32K-1M 迟滞切换 / 流前零双计费降级 / 多分支消息树)"]
        CompactionEngine["compactionCoordinator.ts + compaction.ts + compactionConsent.ts + memoryIndex.ts (分块记忆压缩 / 0ms 本地 IDF 召回 / 隐私授权门禁)"]
        MediaSandbox["markdown/{parse,highlight,katex,mermaid}.ts + speech/{readAloud,recorder,resample,utterance}.ts (隔离沙箱渲染 / 16kHz 录音与流式 PCM 朗读)"]
    end

    subgraph ApiGateway["统一流式网关与三大协议适配层 (src/services/api/*)"]
        ClientCore["client.ts + sse.ts + errors.ts + providerSession.ts (redirect:error 防凭据泄露 / WHATWG 增量 SSE 解码 / 切号实时 Abort 看门狗)"]
        AnthropicAdapter["anthropic.ts + parseEvent.ts (Anthropic Messages 官方直连白名单清洗 / DeepSeek 扩展流事件容错解析)"]
        OpenAIAdapter["openai.ts + openaiFiles.ts (OpenAI 兼容流适配 / deepseek-flat & openai-nested 文件块 / serverIdScope 跨号隔离与探测缓存)"]
        GeminiAdapter["gemini.ts (Google Gemini v1beta 适配 / 18MiB inlineData 多模态直传 / thought 拆分 / groundingMetadata 引用角标转换)"]
        AccountServices["dshAuth.ts + rankchordAccount.ts + rankaiAccount.ts + balance.ts + speech.ts (PKCE OAuth / Web Locks 单飞续期 / 钱包账单 / 云端 ASR & TTS)"]
    end

    subgraph StorageLayer["持久化多表事务、Format v3 归档与跨标签锁层 (db.ts / sessionWrites.ts / history/*)"]
        WriteQueue["services/chat/sessionWrites.ts (按会话单飞合并写队列 SessionWrites / 3 次阶梯退避重试 / 未落盘内存 Blob 读己之写兜底)"]
        IDBEngine["services/chat/db.ts (IndexedDB chat-demo v12: sessionSummaries 热目录 + sessions 冷正文 + files 版本化原件 + *Staging 暂存 + vaultDeletes 墓碑)"]
        WebLocksArchive["services/chat/history/* + backup.ts (Format v3 ZIP64 流式导入导出 / navigator.locks nuwa-history-staging 跨标签互斥锁 / N-D 无损分叉合并)"]
    end

    subgraph NativeShells["Capacitor 双端原生宿主桥接层 (nativeBridge.ts -> android/ & ios/)"]
        BridgeContract["services/nativeBridge.ts + migrationBridge.ts + pendingMigration.ts (Capacitor DeepSeekMigration 插件契约 / 幂等待办迁移协调器 / HarmonyOS 语音桥)"]
        AndroidHost["android/ (MainActivity + DeepSeekMigrationPlugin + SessionVault .json.gz 原子双写 + StreamKeepAliveService + 64KB 流式 ZIP + OEM ASR/TTS & Flyme 歌词)"]
        IosHost["ios/ (AppDelegate + SceneDelegate + DeepSeekMigrationPlugin + WKWebView PKCE 授权与自动导出 + iCloud Ubiquity 自动备份 + UIBackgroundTask & Speech)"]
    end

    Entry --> AppEnv
    Entry --> AppShell
    AppShell --> UIShell
    AppShell --> UIOverlays
    UIShell --> UIMessages
    UIShell --> UIInput
    UIMessages --> UIMarkdown
    UIMessages --> UIOverlays
    UIInput --> UIOverlays

    UIShell --> ChatStores
    UIShell --> SettingsAuthStore
    UIMessages --> ChatStores
    UIMessages --> StreamEngine
    UIMessages --> CompactionEngine
    UIMessages --> MediaSandbox
    UIMarkdown --> MediaSandbox
    UIInput --> DraftUploadStores
    UIInput --> ChatStores
    UIInput --> MediaSandbox
    UIOverlays --> SettingsAuthStore
    UIOverlays --> AccountServices
    UIOverlays --> WebLocksArchive

    ChatStores --> StreamEngine
    ChatStores --> CompactionEngine
    StreamEngine --> DraftUploadStores
    StreamEngine --> CompactionEngine
    StreamEngine --> ClientCore
    CompactionEngine --> ClientCore
    DraftUploadStores --> ClientCore
    DraftUploadStores --> OpenAIAdapter
    MediaSandbox --> AccountServices

    ClientCore --> AnthropicAdapter
    ClientCore --> OpenAIAdapter
    ClientCore --> GeminiAdapter
    SettingsAuthStore --> AccountServices

    ChatStores --> WriteQueue
    WriteQueue --> IDBEngine
    ChatStores --> IDBEngine
    ChatStores --> WebLocksArchive
    WebLocksArchive --> IDBEngine

    AppShell --> BridgeContract
    IDBEngine --> BridgeContract
    WebLocksArchive --> BridgeContract
    AccountServices --> BridgeContract
    MediaSandbox --> BridgeContract
    BridgeContract --> AndroidHost
    BridgeContract --> IosHost
```

---

## 2. 状态所有权、IndexedDB 多表事务与跨标签页并发控制矩阵

> **目录与版本命名核对说明**：
> 1. **存储模块物理位置**：`chat-demo` 未拆分独立的 `src/services/storage/` 子目录；底层存储引擎收敛于 `src/services/chat/db.ts`（IndexedDB 多表事务 + Android Native Vault 双写镜像）与 `src/services/chat/sessionWrites.ts`（按会话单飞合并写队列），配合 `src/services/chat/history/operations.ts`（Web Locks 跨标签页互斥锁）与 `src/services/rankChordSession.ts`（单键原子鉴权存储）。
> 2. **Schema 版本与归档版本区分**：本地 IndexedDB 数据库 `'chat-demo'` 当前存储结构版本为 **`DB_VERSION = 12`**（内部通过 `sessionSummaries` 热目录表与 `sessions` 冷正文表实现与原生端 `sessions_catalog` / `session_bodies` 等价的冷热分离懒加载）；而跨端通用历史归档 ZIP 协议版本为 **`EXPORT_FORMAT_VERSION = 3`**（`src/services/chat/history/format.ts`，即 Format v3）。

### 2.1 多源 Zustand 状态所有权与高频重绘隔离矩阵

| 状态源（Store / 单例） | 宿主模块 | 核心状态字段与所有权边界 | 持久化策略与内存驱逐 / 生命周期约束 |
| :--- | :--- | :--- | :--- |
| **`useChatStore`** | `src/services/chat/sessionStore.ts` | `sessions: SessionSummary[]`（全量有序热目录）、`sessionCache: Record<string, Session>`（已加载完整消息树缓存）、`activeId`、`streaming`、`compacting`、`sessionSaveErrors`、`importProgress`；辅以模块级 `historyEpoch`、`compactionControllers`、`titleRequests`、`deletingSessions`。 | 冷启动 `initChat()` 仅从 IDB `sessionSummaries` 表加载轻量目录（30 万会话下零正文反序列化）；选中会话时单飞 `ensureSessionLoaded(id)` 懒加载 `sessions` 表并归一化。`trimSessionCache` 执行 LRU 淘汰（常规上限 `5`、低配设备 `2`、`onLowMemory` 告警瞬间收缩至 `1` 并清 AST 缓存），凡命中 `activeId` / `streaming` / `compacting` / `sessionWrites.has(id)` / `deletingSessions` 的会话严格免于驱逐。 |
| **`useDrafts`** | `src/services/chat/drafts.ts` | `drafts: Map<string \| null, Draft>`（按 `sessionId` 隔离，`null` 代表新对话草稿；含 `text`、`attachments: DraftAttachment[]`、`pendingPhotos?: { photoId }[]`）。 | **纯页面内存驻留**（不写 IDB / `localStorage`，彻底消除逐字敲击 I/O 与跨表事务开销）；文本与附件均为空时自动从 `Map` 删除。`pendingPhotos` 对象引用在原生相册异步读图期间锁死 `prepareDraftMessage`（返回 `null` 禁发）并绑定渠道 `scope`；`removeDraftAttachment` / `clearDraft` 立即 `URL.revokeObjectURL` 并取消在途上传，而 `clearSentDraft` 仅释放预览 `ObjectURL` 但保留已完成上传任务（`cancel = false`），流前失败通过 `restoreUnsentDraft` 原地回填。 |
| **`useUploads`** | `src/services/attachments.ts` | `tasks: Record<string, UploadTask>`（跟踪每个草稿/补传附件的 `status`、`serverId`、`serverIdScope`、`expiresAt`、`inlineFallback`、`error`）及模块级 3 并发队列。 | **纯内存任务表**（上传成功后在发送/补传阶段由 `attachmentDelivery.ts` 通过 `saveServerIds` 持久化回对应 `Session` 消息节点）。内置前 16B 魔数嗅探与 `>4096px` Canvas JPEG 转码；Gemini 模式或不支持 Files API 的 OpenAI 端点（图片及 `<=200 KiB` 无 NUL 纯文本）直接调用 `markAttachmentLocalReady(id, true)` 走零网络预上传内联通道；绑定 `watchActiveProvider` 在切号瞬间自动取消全部在途上传。 |
| **`useSettings`** + `rankChordStorage` | `src/services/settings.ts` + `src/services/rankChordSession.ts` | 三渠道互斥鉴权态（`authMode`: `'rankai-free' \| 'deepseek-account' \| 'api-key'`）、`rcGeneration` 世代号、协议类型（`anthropic \| openai \| gemini`）、`apiBaseUrl`、深度思考/联网开关、主题/字号/语言/语音引擎/地区。 | 偏好项分键存 `localStorage`；RankChord 账号、Access/Refresh 令牌对与托管 `rcRankaiApiKey` 聚合至单一 `localStorage['rankchord:session']` 键原子提交（自动迁移旧版散键，配额满时拒绝半截撕裂写）。严禁单渠道退登自动回退借用其他残留付费密钥；修改自定义 `apiBaseUrl` 前强制在草稿态（`useApiKeyForm`）探活成功后才原子落盘。 |
| **`useBalance`** | `src/services/api/balance.ts` | 按凭据 FNV-1a 短哈希（`shortHash`）分区的渠道余额快照、加载态与 15s 冷却时间戳。 | `localStorage` 脱敏标签隔离缓存（不含明文密钥前缀）；回复流结束后按 `0s / 2.5s / 12s` 三段延迟触发异步入账补刷，切号后由 `sameActiveProvider` 拦截旧响应写回。 |
| **`useReadAloud`** | `src/services/speech/readAloud.ts` | 全局单消息互斥 TTS 状态（`messageId`、`status: 'idle' \| 'loading' \| 'playing'`）。 | 纯内存瞬态；云端 24kHz PCM 流式 `AudioContext` 排程与原生/HarmonyOS 系统 TTS 统一受单控制器互斥保护，切换会话、发送新消息或收到 `dsapp:media-stop` 时立即幂等释放音轨与通知栏歌词定时器。 |
| **`useAppUpdateStore`** / UI 微状态 Stores | `src/services/appUpdate.ts`、`toastState.ts`、`searchPanelState.ts`、`settingsDialogState.ts`、`mobileSiderState.ts` | APK 版本检测与下载进度、顶部单通道互斥 `Toast`、右侧/底部引用 `SearchPanel`、设置路由 `SettingsSection`、移动端侧栏手势 `dragProgress`。 | 更新静默期（关闭弹窗同版本 6 小时）持久化于 `localStorage`，其余均为零跨树污染的纯内存 UI 微状态；`DraftAttachments` 按 `item.id`、`ReadAloudButton` 按 `state.messageId === messageId` 精确切片订阅，流式输出与录音期间频谱（`Spectrum.tsx` `rAF` 直写 DOM `transform`）零全局重渲染。 |

### 2.2 IndexedDB (`chat-demo` v12) 六表架构、冷热分离与 `SessionWrites` 单飞写队列矩阵

| Object Store 表名（物理 Schema v12） | 架构分层角色 | 主键与索引结构 | 核心读写不变量、事务边界与容灾机制 |
| :--- | :--- | :--- | :--- |
| **`sessionSummaries`** | **热目录层**（对应 `sessions_catalog`） | `keyPath: 'id'`；二级多值索引 `fileIds`（`multiEntry: true`） | 存储 `StoredSessionSummary`（`id, title, createdAt, updatedAt, pinnedAt, fileIds[]`）。冷启动按设备性能分档分页读取（常规 `8192` 条/页、低配 `512` 条/页）并与 `sessions.getAllKeys()` 对账，一旦发现条数或键集失步自动执行 `rebuildSummariesFromSessions` 重建目录索引。**多表事务铁律**：任何会话新增、保存、改名、置顶、删除必须在**同一 `readwrite` 事务**内同步更新 `sessions` 与 `sessionSummaries`。 |
| **`sessions`** | **冷正文层**（对应 `session_bodies`） | `keyPath: 'id'` | 存储完整 `Session`（多分支消息树 `messages[]`、非破坏性记忆压缩段 `compactions[]`、`compactionReport`、`archiveForkIds`）。仅在三处按需读取：① `selectSession(id)` 单条懒加载；② `searchSessionIdsByContent` 中点切分双有界区间并发游标 + 时间片自适应缩窗扫描；③ `exportArchive` 异步生成器逐条流式读取（峰值内存恒定单会话级）。 |
| **`files`** | **版本化二进制附件池** | `keyPath: 'id'`（值为 `{ id, blob, revision }`） | 同一附件 ID 跨消息分支及 `cloneSessionAsBranch` 派生会话零拷贝共享同一条 `StoredFile`。每次写入调用 `versionFile` 刷新随机 `revision` UUID，供增量合并事务外比对后在提交事务内校验版本未并发篡改。`deleteSession` 仅在同一 `readwrite` 事务内查询 `sessionSummaries.index('fileIds').count(fileId) === 0`（引用计数归零）时才物理删除 `files` 原件。 |
| **`sessionsStaging`** & **`filesStaging`** | **两阶段流式导入暂存区** | `keyPath: 'id'` | Format v3 归档 ZIP 解压期按内存批次（常规 `192` 条 / `1 MiB`，低配 `64` 条 / `256 KiB`）仅刷入这两张暂存表，正式表零改动；中途取消、`AbortError`、CRC32 失败或 `QuotaExceededError` 仅清空暂存表回滚。全包与 `chat_session_index.json` 核验通过且在**事务外**完成同 ID 原件 1 MiB 分块逐字节比对（`sameFileContents`，严禁在 IDB 事务内 `await Blob` 导致 `TransactionInactiveError`）后，在单一 `commitStaging` 或 `mergeStaging` `readwrite` 事务内完成全量切换或 `skip / extend / fork`（`N分支·` / `D分支·`）无损合并并清空暂存区。 |
| **`vaultDeletes`** | **Android 原生保险库删除墓碑表** | `keyPath: 'id'`（`'session:<id>'` 或全量清空令牌） | Android 双壳下，每次 `sessions` 写入提交后通过 **80ms 防抖**脱离 IDB 事务异步序列化镜像至原生 `SessionVault`（`filesDir/nuwa_vault/sessions/<key>.json.gz`）。当删除会话或清空/替换历史时，在**同一 IDB `readwrite` 事务**内原子写入 `vaultDeletes` 墓碑，直至 `retryVaultCleanup` 收到原生 `vaultDeleteSession` / `vaultClearSessions` 明确成功回执才移除墓碑——彻底杜绝删后进程被杀、下次冷启动从原生保险库把已删会话「幽灵复活」。 |

- **`SessionWrites` 按会话单飞合并写队列（`src/services/chat/sessionWrites.ts`）**：
  - 高频状态变更调用 `persist(sessionId, newFiles)` 时不会并发开启多个竞争的 IDB 写事务，而是投入 `sessionWrites.enqueue(session, files)`：同一 `sessionId` 在前序写盘未完成期间的所有新快照与新增 `Blob[]` 自动原地折叠为单条 `pending` 记录。
  - 当前序 `db.saveSession(snapshot.session, snapshot.files)` 成功后，队列通过 `latest.files.slice(snapshot.files.length)` 精确截除已落盘原件，仅携带事务期间新追加的附件进入下一轮串行刷盘。
  - 若遇磁盘瞬态繁忙或配额异常，队列按 **`1000ms -> 2500ms -> 5000ms`** 阶梯退避重试最多 3 次；耗尽后置位 `sessionSaveErrors[id] = true` 但**常驻保留内存 `pending` 快照与 `Blob` 引用**，此时 `loadMessageFile`、`loadLocalFileBlob`、`branchSession` 与 `backup.ts:captureExport` 均优先直读 `sessionWrites` 内存快照（读己之写兜底），并在 `visibilitychange(hidden)` / `pagehide` 时同步刷帧、触发 `retrySaveSessions()` 与 `flushPendingVaultMirrors()`。

### 2.3 跨标签页（Multi-Tab）与跨世代异步并发控制矩阵

| 并发边界 / 竞态场景 | 协调原语与锁名称 | 实现位置 | 互斥范围与故障恢复机制 |
| :--- | :--- | :--- | :--- |
| **多标签页并发导入 / 导出 / 清空历史争用 `*Staging` 暂存表或删改在途导出原件** | Web Locks API `navigator.locks.request('nuwa-history-staging', ...)` + 进程内 FIFO Promise 链 | `src/services/chat/history/operations.ts` (`historyOperations`)、`sessionStore.ts`、`backup.ts` | 所有读写 `sessionsStaging` / `filesStaging`、全量替换（`replaceHistory`）、增量合并（`mergeHistory`）以及全量归档导出期间的未缓存原件读取均串行排队；单任务抛错自动释放锁，绝不卡死后续队列；不支持 Web Locks 的旧版 WebView 平滑退化为当前页内串行队列。 |
| **多标签页同时遇到 HTTP 401 并发轮换一次性 Refresh Token** | Web Locks API 跨标签互斥锁 + 按会话世代 `perSessionFlight` 单飞合并 | `src/services/api/rankchordAccount.ts`、`src/services/rankChordSession.ts` | 后获锁的标签页先重读 `localStorage['rankchord:session']` 最新 `observed` 快照，若兄弟标签页已完成刷新拿到新 `rcAccessToken` 则直接复用零网络重发，避免并发重放旧 Refresh Token 触发服务端安全吊销整条登录链。 |
| **兄弟标签页退出登录、切换账号或更改 API 网关时本页仍在流式对话/传文件/代付压缩** | `window` `'storage'` 事件监听 + `watchActiveProvider` / `watchCompactionConsent` + `rcGeneration` 围栏 | `src/services/settings.ts`、`api/providerSession.ts`、`chat/compactionConsent.ts` | 任一标签页变更活跃凭据或登出时，其余标签页通过 `storage` 事件同步状态并立即触发所有绑定看门狗的 `AbortController.abort()`，实时切断在途 SSE 流、3 并发文件上传队列与平台代付压缩流；且看门狗采用单向熔断（即使切回原号也不恢复旧请求写权限）。 |
| **其他标签页触发 IndexedDB 版本升级或后台 WebView 回收数据库连接** | IDB `openDB` `blocking` / `terminated` 钩子 + `withDbReconnect` 单次自动重连 | `src/services/chat/db.ts` | 收到 `blocking` 事件立即执行 `db.close(); dbPromise = null` 释放旧连接让兄弟标签页完成 `upgrade`；切后台息屏导致 `InvalidStateError` / `TransactionInactiveError` 时自动清空 `dbPromise` 重连重试一次。 |
| **历史全量替换 / 批量维护期间在途懒加载（`ensureSessionLoaded`）或排队删除晚到回写** | 单调递增世代栅栏 `historyEpoch` + `vaultEpoch` | `src/services/chat/sessionStore.ts`、`src/services/chat/db.ts` | `replaceHistory` / `mergeHistory` 先中止全部流式与压缩控制器，递增 `historyEpoch` 并等待 `sessionWrites` 排空；任何跨越 `await` 的懒加载或删除任务在恢复执行时核对 `epoch !== historyEpoch` 立即静默丢弃旧结果。 |
| **原生壳回前台、`focus` 事件与 Promise 回调多路并发唤醒同一待导入迁移包** | `PendingMigration` 单飞收据锁 + 持久化 `receipt` + 旧壳 SHA-256 复核 | `src/services/chat/pendingMigration.ts`、`migrationBridge.ts` | 将 Android `dsapp:native-resume`、iOS `openExportBrowser` 返回与窗口焦点事件合并为单次串行消费；仅在 IDB 合并事务成功提交后才调 `clearPendingExport({ exportId, filePath })` 删除原生 `UUID.zip`，损坏包自动记入 `deferred` 暂缓集不阻塞后续正常包。 |

### 2.4 Rspack 代码分包（Code-Splitting）、重型渲染引擎沙箱与 `file://` 双壳构建策略

`chat-demo/rspack.config.ts` 针对**首屏极速冷启动、Capacitor 离线 `file://` 相对路径加载、老旧 Android 7+ WebView（Chrome 58+）兼容以及不可信模型输出 XSS 隔离**实施了四层构建与按需分包设计：

1. **双壳同构输出与开发态保活基线（`rspack.config.ts`）**：
   - `output.publicPath: 'auto'` 配合 `HtmlRspackPlugin({ scriptLoading: 'defer' })`：运行时根据主入口 `<script>` 自身路径动态推导 `static/js/async/[name].[contenthash:8].js`、`static/css/async/[name].[contenthash:8].css` 与字体资源地址，同时兼容 HTTPS CDN 托管与 Capacitor 本地文件协议。
   - 双层 `builtin:swc-loader` 将业务源码与非 `@swc/helpers`/`core-js` 的 `node_modules` 统一转译至 `es2015`（CSS 经 `builtin:lightningcss-loader` 按 `chrome >= 58` / `safari >= 15` 降级），并在 `src/main.tsx` 第 1 行强制注入 `src/app/polyfills.ts`（补齐 `Object.hasOwn`、ES2023 不可变数组方法、`AbortSignal.prototype.throwIfAborted`、`ResizeObserver`）。
   - `lazyCompilation: false`：禁用异步模块懒编译触发的整页刷新，确保首次渲染代码块或公式时不会冲掉内存中正在进行的流式回复与未发送草稿。
2. **Mermaid 图表：零 SWC 开销 `asset/source` 异步文本块 + 零权限不透明源 `iframe` 沙箱（`src/services/markdown/mermaid.ts` + `components/markdown/MermaidDiagram.tsx`）**：
   - `rspack.config.ts` 为 `mermaid.min.js?source` 单独配置 `{ test: /mermaid\.min\.js$/, resourceQuery: /source/, type: 'asset/source' }` 并在 `swc-loader` 中通过 `resourceQuery: { not: [/source/] }` 排除转译，使庞大的 Mermaid 运行时被拆分为独立异步纯文本 chunk，首屏与无图表会话零下载、零解析开销。
   - 渲染时通过 `await import('mermaid/dist/mermaid.min.js?source')` 拉取源码字符串，注入具有 128-bit 密码学随机 `nonce`、强 CSP（`default-src 'none'; base-uri 'none'; form-action 'none'; script-src 'nonce-...'`）且仅开启 `sandbox="allow-scripts"`（**绝不授予 `allow-same-origin`**）的离屏不透明源 `iframe`；图表代码仅经一次性 `MessageChannel` 端口传入沙箱，受全局串行 `renderQueue` 与 20s 硬超时自毁保护，产出的 SVG 再封装为 `data:image/svg+xml` 交由 `<img>` 标签渲染，彻底封死 SVG 内联脚本访问父页 DOM / `localStorage` / IndexedDB 的全部通道。
3. **KaTeX 数学与化学公式：单飞（Single-flight）JS + CSS 异步并发合并加载（`src/services/markdown/katex.ts` + `components/markdown/MathFormula.tsx`）**：
   - `Promise.all([import('katex'), import('katex/contrib/mhchem'), import('katex/dist/katex.min.css')])` 被拆分为独立异步 JS/CSS chunk 与字体资源。
   - `createKatexLoader` 合并同一帧内多个公式组件的并发加载请求；成功后由 `currentKatex()` 提供同步零闪烁直读（`main.tsx` 在关键路径挂载旁路异步调用 `ensureKatex()` 空闲预热），失败时自动清空 `pending` 并在浏览器触发 `online` 事件时自动重拉。
4. **PrismJS 语法高亮与归档打包器按需分包（`src/services/markdown/highlight.ts` + `services/chat/backup.ts`）**：
   - 首包仅静态保留 Prism 核心内置的 `markup`、`css`、`clike`、`javascript` 4 种语言；其余 35+ 种常用语言（`prismjs/components/prism-*.min.js`）均编译为独立微型异步 chunk，由 `after(deps, load)` 组合子严格按语法继承拓扑顺序（如 `tsx -> [jsx, typescript]`、`cpp -> [c]`、`scala -> [java]`、`php -> [markup-templating]`）动态加载，且对超长流式代码块结合 `isLowPerfDevice()` 自动降级为纯文本 `<pre>`。
   - `src/services/chat/history/exportArchive.ts` 同样在用户触发导出/自动备份时由 `backup.ts` 动态 `import()` 懒加载，保持日常聊天主包精简。

---

## 3. 全量 229 个文件逐目录完整代码地图

### 3.1 Root Config & Entry — 构建与跨端宿主配置及唯一浏览器入口（5 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/capacitor.config.ts` | `config` (`CapacitorConfig`) | Capacitor 原生容器配置；锁定 `appId: 'com.rankchord.nuwa'`、`webDir: 'dist'` 及 `SystemBars.initialViewportFitValueHint: 'cover'` 沉浸式安全区提示。 | `@capacitor/cli` (`cap sync`/`copy`) -> Android / iOS WebView 宿主工程 |
| `chat-demo/rspack.config.ts` | `ConfigOptions`, `createConfig` | Rspack 构建与本地代理配置；目标兼容 `chrome >= 58` / `safari >= 15`（SWC 转译 `es2015`），`publicPath: 'auto'` + `scriptLoading: 'defer'` 兼容 HTTP 与离线 `file://`，`lazyCompilation: false` 防首次高亮重刷丢状态，注入 `__API_ORIGIN__` 与 `application-version` meta。 | `@rspack/cli` / 打包脚本 -> `src/main.tsx`, `src/index.html`, `dist/` |
| `chat-demo/src/env.d.ts` | `*.module.css`, `*.png`, `__API_ORIGIN__`, `mermaid/dist/mermaid.min.js?source` | 构建资源模块、CSS Modules 默认导出与 `DefinePlugin` 注入常量的全局 TypeScript 类型声明契约。 | `tsc` 编译期环境 -> 全仓 `.ts`/`.tsx` 模块 |
| `chat-demo/src/index.html` | `<div id="root">`, `viewport-fit=cover` | Rspack `HtmlRspackPlugin` 唯一 HTML 宿主模板：配置移动安全区 `viewport-fit=cover`、初始 `theme-color` 与 React 根挂载点 `#root`。 | `rspack.config.ts` -> `src/main.tsx` |
| `chat-demo/src/main.tsx` | (Bootstrap entry) | 浏览器唯一入口；强制首行加载 `polyfills.js`，依次执行 `setupErrorLogging()`、异步预热 `ensureKatex()`、同步 `setupTheme()` 防首屏闪白，最后挂载 `<ErrorBoundary><App /></ErrorBoundary>`。 | `index.html` -> `polyfills.ts`, `errorLog.ts`, `katex.ts`, `theme.ts`, `ErrorBoundary.tsx`, `App.tsx` |

### 3.2 `src/app/` — 应用引导壳层、ES2015 垫片、性能分档与视口主题适配（6 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/app/App.tsx` | `App` | 根视图编排器；未登录态仅挂载 `OnboardingScreen`，登录态编排桌面/移动端侧边栏跟手抽屉手势、`window.__NUWA_HANDLE_BACK__` 返回栈、窗口级 `.zip` 拖拽合并导入、会话初始化/持久化绑定、iCloud 自动备份、RankChord 前台同步与 APK 更新守护。 | `src/main.tsx` -> `settings.ts`, `chat/store.ts`, `backup.ts`, `migrationBridge.ts`, `appUpdate.ts`, `rankchordAccount.ts`, 各核心视图组件 |
| `chat-demo/src/app/devicePerf.ts` | `isLowPerfDevice`, `getPerfTier`, `onLowMemory`, `yieldToMain` | 设备性能档位（`low` / `normal`）探测与低内存信号管理；RAM <= 4GB、核心 <= 4、Android 5~10、Chrome <= 114 或收到原生 `dsapp:low-memory` 事件即永久置 `low` 并同步 `body[data-perf-tier="low"]`。 | 模块自举 / 原生 `onTrimMemory` -> `chat/db.ts`, `sessionStore.ts`, `exportArchive.ts`, Markdown 渲染降级 |
| `chat-demo/src/app/ErrorBoundary.tsx` | `ErrorBoundary` | 顶层渲染异常边界；捕获渲染崩溃写入 `recordAppLog`，采用零外部组件依赖的内联样式面板提供「刷新重试」「上报错误日志（返回 `reportCode`）」「返回界面」自愈能力。 | `src/main.tsx` -> `services/errorLog.ts` (`recordAppLog`, `submitIssueReport`) |
| `chat-demo/src/app/polyfills.ts` | `Object.hasOwn`, `Array.prototype.at/toSorted/toReversed/toSpliced/with/findLast/flat/flatMap`, `String.prototype.at/replaceAll/trimStart/trimEnd`, `Promise.allSettled/finally`, `crypto.randomUUID`, `AbortController`, `AbortSignal.prototype.throwIfAborted`, `ResizeObserver` | 面向 Chrome 58+ / Android 7+ 旧版系统 WebView 的运行时 API 垫片；所有原型补丁均设为 `enumerable: false` 且仅在原生缺失时挂载，专门补齐 Chrome 66~99 缺失的 `AbortSignal.prototype.throwIfAborted`。 | `src/main.tsx`（第 1 行副作用导入） -> 全局 JS 运行时 |
| `chat-demo/src/app/theme.ts` | `Theme`, `useTheme`, `setupTheme` | 深浅色主题（手动 / `system`）与聊天字号比例（`--ds-chat-font-scale`）同步；切换帧临时加 `body.change-theme` 屏蔽过渡闪烁，同步 `meta[name="theme-color"]` 与 Android 原生状态栏反色。 | `src/main.tsx`, UI 组件 -> `settings.ts`, `nativeBridge.ts` |
| `chat-demo/src/app/viewport.ts` | `useIsMobile`, `useIsCompactWatch`, `usePreventPageScroll`, `useMobileViewport` | 响应式断点订阅（`<768px` 移动布局、`<=340px` 手表紧凑视口）、单指外层橡皮筋滚动拦截及软键盘 `visualViewport` 同步（双指缩放时不干预，Android 原生壳避免与 `adjustResize` 双重偏移）。 | `App.tsx`, `Sider`, `SessionView`, `ChatInput` -> `nativeBridge.ts`, `window.visualViewport` |

### 3.3 `src/i18n/` — 编译期类型安全双语国际化运行时（3 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/i18n/en.ts` | `en` | 英文（`en-US`）全量翻译词条表，受 `satisfies Record<keyof typeof zh, string>` 强制约束键集合与 `zh.ts` 100% 一致。 | `i18n/index.ts` -> `i18n/zh.ts` (type) |
| `chat-demo/src/i18n/index.ts` | `TranslationKey`, `TranslationParams`, `TranslationMessage`, `LinkedMessage`, `isTranslationKey`, `useTranslate`, `translate` | 轻量多语言运行时；支持 `{param}` 占位符安全插值、React 响应式 `useTranslate()` 与服务层命令式 `translate()`，并提供 `Object.hasOwn` 安全的 `isTranslationKey` 校验历史持久化错误码。 | 全仓组件与服务层 -> `settings.ts`, `zh.ts`, `en.ts` |
| `chat-demo/src/i18n/zh.ts` | `zh` | 简体中文（`zh-CN`）全量基准词条表（`as const`），作为全应用 `TranslationKey` 的唯一编译期事实源。 | `i18n/index.ts`, `i18n/en.ts` -> 无下游依赖 |

### 3.4 `src/utils/` — 跨上下文基础工具（3 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/utils/clipboard.ts` | `copyText` | 优先走 `navigator.clipboard.writeText`，非安全上下文（局域网 HTTP）或权限受限时回退离屏 `16px` 只读 `<textarea>` + `execCommand('copy')`（防移动端聚焦自动缩放跳动）。 | 消息/代码/链接复制交互 -> DOM / Clipboard API |
| `chat-demo/src/utils/format.ts` | `formatDate`, `monthKey` | 按浏览器本地时区安全格式化 `YYYY-MM-DD`（或 `/` 分隔）与 `YYYY-MM` 月份分组键，无效日期统一返回 `null`。 | `latestReminder.ts`, `sessionGroups.ts`, `backup.ts`, `SourceCard.tsx` -> 无外部依赖 |
| `chat-demo/src/utils/id.ts` | `createId` | 优先调用 `crypto.randomUUID()` 生成主键 ID，非安全上下文降级为毫秒时间戳与随机数 Base36 组合。 | 全应用实体与版本戳创建 -> Web Crypto |

### 3.5 `src/services/api/` — 统一流式网关、三大协议适配器与通行证账单服务（19 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/services/api/anthropic.ts` | `ANTHROPIC_API_BASE`, `isOfficialAnthropic`, `officialAnthropicHeaders`, `buildAnthropicBody` | Anthropic 官方直连识别与请求白名单净化；仅纯净官方域名发 `anthropic-dangerous-direct-browser-access: true`，剥离网关私有块、合并同角色轮次、补齐末尾续写 user 提示词并映射 `web_search_20250305`。 | `client.ts`, `balance.ts`, `speech.ts`, `providerMessages.ts` -> `reminders.ts` |
| `chat-demo/src/services/api/balance.ts` | `useBalance`, `refreshBalance`, `refreshBalanceAfterReply` | 多渠道余额查询（RankAI / DeepSeek DSH & Key / OpenRouter / SiliconFlow / OpenAI Billing）、凭据短哈希隔离缓存、15s 冷却节流及回复后 `0s / 2.5s / 12s` 三段延迟入账补刷。 | 侧栏/设置余额 UI、回复结束钩子 -> `settings.ts`, `providerSession.ts`, `credentialTag.ts`, `client.ts` |
| `chat-demo/src/services/api/balanceLoad.ts` | `shouldLoadBalanceTab` | RankAI 余额与套餐多 Tab 懒加载守卫纯函数：仅在未加载且无错误时首次自动拉取，报错后禁止自动重试死循环。 | `RankAIBalancePage.tsx` -> 无依赖 |
| `chat-demo/src/services/api/client.ts` | `API_ORIGIN`, `ApiError`, `request`, `verifyApiKey`, `uploadFile`, `deleteFile`, `streamRankAICompaction`, `streamMessage` | 统一 HTTP / SSE 网关核心；强制 `redirect: 'error'` 防凭据重定向泄漏、`requireActiveSecret` 防切号串发，统一分发 RankAI / OpenAI / Gemini / Anthropic 流并强制校验协议结束帧（提前 EOF 抛 `interrupted`）。 | 设置校验、`attachments.ts`、`compaction.ts`、`streamReply.ts` -> `anthropic.ts`, `openai.ts`, `gemini.ts`, `sse.ts`, `parseEvent.ts`, `compactionConsent.ts` |
| `chat-demo/src/services/api/credentialTag.ts` | `shortHash` | 32 位 FNV-1a 8 字符十六进制非加密哈希，用于本机余额缓存、文件归属作用域与压缩授权分区，不暴露密钥前缀。 | `balance.ts`, `openaiFiles.ts`, `compactionConsent.ts` -> 无依赖 |
| `chat-demo/src/services/api/dshAuth.ts` | `hasHarmonyBridge`, `deepSeekAuthorizationUrl`, `checkPendingAndroidPlatformAuth`, `handleWebOAuthCallback`, `startDeepSeekAccountLogin`, `logoutDeepSeekAccount` | DeepSeek 开放平台账号跨端（Android / iOS / HarmonyOS / Web PKCE）OAuth 登录、严格授权域名白名单校验、回调换取 Token 与远端登出。 | `OnboardingScreen.tsx`, `SettingsDialog.tsx`, `migrationBridge.ts` -> `nativeBridge.ts`, `settings.ts` |
| `chat-demo/src/services/api/errors.ts` | `classifyStatus`, `classifyApiError`, `isRetryableApiError`, `getFileErrorCode`, `extractFileIds`, `getUploadErrorInfo` | HTTP 状态码与接口异常语义归类、可重试判定、400/404/410/422 失效 `file_id` 正则提取及 Files API 配额/解析失败识别。 | `attachments.ts`, `openaiFiles.ts`, `describe.ts`, `requestFiles.ts` -> `client.ts` |
| `chat-demo/src/services/api/gemini.ts` | `resolveGeminiBaseUrl`, `resolveGeminiStreamUrl`, `isGeminiNativeBinaryMime`, `inferGeminiMimeType`, `buildGeminiRequestBody`, `parseGeminiStream` | Google Gemini `v1beta` 原生协议适配器；支持 `<=18 MiB` 图片/PDF/音视频 `inlineData` 直传、相邻同角色合并、`part.thought` 思考块拆分及 `groundingMetadata` 搜索来源与偏移角标转换。 | `client.ts`, `providerMessages.ts` -> `uploadExts.ts`, `reminders.ts`, `sse.ts` |
| `chat-demo/src/services/api/openai.ts` | `resolveOpenAIEndpoint`, `buildOpenAIChatBody`, `parseOpenAIStream` | OpenAI 兼容协议适配器；支持扁平/嵌套两种 `file` 块、DeepSeek 工具/OpenAI `web_search_options` 搜索参数，将 `reasoning_content`、分步工具调用与顶层 `citations`/`annotations` 归一化为 `MessageStreamEvent`。 | `api/client.ts` -> `usage.ts`, `reminders.ts`, `openaiFiles.ts`, `sse.ts` |
| `chat-demo/src/services/api/openaiFiles.ts` | `getActiveFileProviderScope`, `isServerIdUsableForCurrentScope`, `getOpenAIFileCapability`, `getOpenAISearchMode`, `nextOpenAISearchFallback`, `shouldIncludeOpenAIThinking`, `canInlineTextFile`, `readInlineTextFile` | OpenAI 兼容渠道能力探测缓存与附件跨账号隔离；校验 `serverIdScope` 防 `file_id` 跨渠道串发，负向缓存带 2~10 分钟 TTL，对 `<=200 KiB` 无 NUL 纯文本文件提供 `<attached_file>` 内联兜底。 | `attachments.ts`, `drafts.ts`, `attachmentDelivery.ts`, `compactionAttachments.ts`, `providerMessages.ts` -> `credentialTag.ts`, `settings.ts`, `errors.ts` |
| `chat-demo/src/services/api/parseEvent.ts` | `readMessageEvent` | Anthropic / DeepSeek Messages API 流事件运行时结构校验与容错清洗器；保留未知签名字段，局部剔除损坏引用/搜索项，静默忽略未知帧不中断主回复流。 | `api/client.ts` -> `api/usage.ts`, `api/types.ts` |
| `chat-demo/src/services/api/providerSession.ts` | `sameActiveProvider`, `watchActiveProvider` | 内存级当前生效渠道同一性比较与 `AbortController` 自动中止看门狗；忽略主题/字号变更，账号一旦切换立即中止在途请求且切回原号也不恢复写权限。 | `balance.ts`, `client.ts`, `attachments.ts`, `streamReply.ts`, `useApiKeyForm.ts` -> `settings.ts` |
| `chat-demo/src/services/api/rankaiAccount.ts` | `ensurePersonalRankAIKey`, `fetchRankAIWallet`, `fetchRankAIJournal`, `fetchRankAIInvocations`, `fetchRankAISubscriptions`, `redeemRankAISubscription`, `updateRankAISubscriptionSettings`, `fetchRankAIModelPrices`, `exportRankAIUsageStatementPdf` | RankAI 资产、流水、调用明细、订阅套餐兑换、专属折后价目与 PDF 用量明细单跨端导出客户端；内置托管 Key 401 自动重换重试与 `rcGeneration` 世代一致性保护。 | `RankAIBalancePage.tsx` -> `rankchordAccount.ts`, `balance.ts`, `nativeBridge.ts` |
| `chat-demo/src/services/api/rankchordAccount.ts` | `RankChordApiError`, `rcRawRequest`, `sendRankChordEmailOtp`, `verifyRankChordEmailOtp`, `loginRankChordPassword`, `verifyRankChordMfa`, `refreshRankChordSession`, `exchangeRankAIManagedKey`, `runRankAIDailyCheckin`, `syncRankChordOnActive`, `logoutRankChordAccount` | RankChord 通行证认证体系、跨标签 Web Locks 单飞 Refresh Token 轮换、Android 原生 HTTPS 通道、Canvas 头像裁剪压缩上传、RankAI 设备托管 Key 换取/吊销及北京时间自然日签到赠金。 | `App.tsx`, `RankChordAuthForm.tsx`, `rankaiAccount.ts` -> `rankChordSession.ts`, `nativeBridge.ts`, `settings.ts`, `balance.ts` |
| `chat-demo/src/services/api/reminders.ts` | `withInlineReminders` | 将扩展 `latest_reminder` 消息折叠为 `[Context: ...]\n\n` 前缀注入紧邻的下一条 `user` 消息，保持多模态块顺序不变。 | `anthropic.ts`, `openai.ts`, `gemini.ts` -> `types.ts` |
| `chat-demo/src/services/api/speech.ts` | `canUseCloudAsr`, `TTS_SAMPLE_RATE`, `transcribe`, `synthesize` | 云端语音识别（`/v1/tools/asr` 404/405 自动回退 Whisper `/v1/audio/transcriptions`）与 24kHz 单声道 16-bit PCM 流式语音合成（`/v1/tools/tts`），严禁借用非激活模式残留凭据。 | `useVoiceInput.ts`, `speech/readAloud.ts` -> `settings.ts`, `anthropic.ts`, `client.ts` |
| `chat-demo/src/services/api/sse.ts` | `ServerSentEvent`, `ServerSentEventDecoder`, `readStreamPayload`, `readServerSentEvents` | WHATWG 规范增量 SSE 解码器；跨分片 UTF-8 与末尾孤立 `\r` 保护，流关闭时对未加空行的显式错误帧兜底派发，终止标记后设 500ms 排空定时器兼顾尾随错误帧读取与死连接释放。 | `client.ts`, `openai.ts`, `gemini.ts` -> Web `ReadableStream` / `TextDecoder` |
| `chat-demo/src/services/api/types.ts` | `CreateMessageRequest`, `MessageParam`, `MessageStreamEvent`, `MessageUsage`, `ServerToolBlock`, `FileObject`, `FilePurpose`, `StopReason` | 跨协议统一的对话请求、多模态文件块、联网搜索/网页阅读工具块、流式增量事件与 Token 用量协议契约。 | 全仓 `api/*` 与 `chat/*` -> 无运行时依赖 |
| `chat-demo/src/services/api/usage.ts` | `readUsagePatch`, `mergeUsage`, `mergeOpenAIUsage` | 流式 Token 用量安全补丁提取与跨协议归一化；将 OpenAI `prompt_tokens` 拆分为扣除缓存命中后的 `input_tokens` 与 `cache_read_input_tokens`。 | `parseEvent.ts`, `openai.ts`, `chat/reply.ts` -> `types.ts` |

### 3.6 `src/services/chat/` — 聊天状态编排、流式回复、多分支树与上下文压缩（27 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/services/chat/attachmentDelivery.ts` | `isOpenAIProtocolActive`, `isGeminiProtocolActive`, `prepareFiles`, `reuploadInvalidatedFiles` | 发送前补齐本轮与历史/压缩保活附件的 `serverId`（受 `MAX_REQUEST_IMAGES` 预算控制、401/402 立即短路），以及服务端 `file_id` 失效后仅针对本次实际投递附件精准解绑重传自愈。 | `streamReply.ts` -> `attachments.ts`, `openaiFiles.ts`, `sessionStore.ts`, `requestFiles.ts`, `compaction.ts` |
| `chat-demo/src/services/chat/backup.ts` | `exportSession`, `exportAndSaveHistory`, `exportAndSaveSession`, `exportAndSaveSessions`, `buildFilteredSession`, `formatSessionAsMarkdown`, `exportAndSaveSelectedRounds`, `exportHistory`, `importHistory`, `importHistoryFromBytes`, `clearHistory`, `maybeAutoBackupToIcloud` | 全量/单条/批量/自选轮次导出（ZIP / Markdown）、格式预检+流式增量合并导入、全量清空及 iOS 1 小时节流 iCloud 自动快照（校验冷启动与目录完整性防覆盖云端全量备份）。 | `App.tsx`, 侧栏菜单、设置数据管理、`migrationBridge.ts` -> `db.ts`, `sessionStore.ts`, `history/exportArchive.ts`, `history/importArchive.ts`, `nativeBridge.ts` |
| `chat-demo/src/services/chat/billing.ts` | `getBillingPeriod`, `resolveBillingTier`, `isBillingSupportedSettings`, `formatCny`, `calculateReplyBilling` | 北京时间分时段（工作日 9-12 / 14-18 高峰，其余及节假日五折空闲）与 Flash/Pro 档位的人民币费用及 1M 上下文百分比估算。 | `ReplyBillingModal.tsx` -> `api/types.ts`, `settings.ts` |
| `chat-demo/src/services/chat/branches.ts` | `normalizeSession`, `getVisibleMessages`, `buildMessageVersions`, `appendBranch`, `selectVersion`, `makeUniqueBranchTitle`, `cloneSessionAsBranch` | 多分支消息树活跃路径提取（带环路防护）、`WeakMap` 拓扑缓存零分配兄弟版本计算、节点切换及整会话深拷贝分支（重映射全部消息与压缩锚点 ID，零拷贝共享附件 ID，流式消息结算为 `stopped`）。 | `sessionStore.ts`, `store.ts`, `compaction.ts`, `backup.ts`, `MessageList.tsx` -> `reply.ts`, `utils/id.ts` |
| `chat-demo/src/services/chat/compaction.ts` | `resolveActiveCompactions`, `selectCarriedAttachmentsBySpan`, `extractPlainTextFromWordXml`, `projectContextItems`, `toCompactionMessagePair`, `inspectContextStats`, `selectAutoCompactionTargets`, `selectBatchCompactionTargets`, `generateCompactionSpan`, `buildSessionHandoffText`, `recallRelevantHistory`, `cacheCompactionDocText`, `clearCompactionDocTextCache` | 非破坏性阶段记忆压缩与 V1 本地零延迟 IDF 回溯引擎；支持创作/通用双场景提示词、静态规则原文锚定（`verbatimRuleDocCache`，最新 3 份 / `16,000` 非空白字符、`collectSupersededRuleFileIds`、`anchorTokens` 计入统计与口头规则去重）、规则附件保活、`.docx` XML 纯文本提取、前部空洞扫描、封装后负收益拒收（`noGain`）及跨新对话交接文本拼装。 | `compactionCoordinator.ts`, `attachmentDelivery.ts`, `providerMessages.ts`, `streamReply.ts`, `sessionStore.ts`, `ContextStatus.tsx` -> `api/client.ts`, `memoryIndex.ts`, `textExcerpt.ts`, `reply.ts` |
| `chat-demo/src/services/chat/compactionAttachments.ts` | `compactionDocumentText`, `compactionDocumentSource` | 压缩阶段本地 `.docx`（带 ZIP 条目/字节上限防炸弹）与纯文本附件的双窗口 UTF-8 安全摘录提取及完整原文读取（`compactionDocumentSource` 仅向静态规则锚定提供无省略完整全文）；二进制控制字符与 PDF/RTF 伪装文件一律短路拦截不外发。 | `compactionCoordinator.ts`, `streamReply.ts` -> `openaiFiles.ts`, `compaction.ts`, `history/zipReader.ts` |
| `chat-demo/src/services/chat/compactionConsent.ts` | `compactionScope`, `needsCompactionConsent`, `mayAutoCompact`, `setPlatformCompactionEnabled`, `canSendCompaction`, `watchCompactionConsent` | 非 RankAI 免费渠道对话外发至平台代付压缩服务的隐私授权指纹绑定、`WeakMap<AbortSignal>` 单次授权与切号实时中止看门狗。 | `api/client.ts`, `compactionCoordinator.ts`, `ContextStatus.tsx` -> `credentialTag.ts`, `settings.ts` |
| `chat-demo/src/services/chat/compactionCoordinator.ts` | `stopCompaction`, `compactSession`, `updateCompactionSummary`, `deleteCompactionSpan`, `clearSessionCompactions`, `restoreDisabledCompactions`, `startHandoffSession`, `setSessionAutoCompact`, `disableAllAutoCompact`, `clearAllHistoryCompactions`, `inspectAllSessionsCompaction` | 会话记忆整理并发编排器；`<=3` 块严格串行、`>3` 块先锚定开篇首块再 3 路并发追赶，413/超长输入自动二分拆分（强制子块字节严格递减），异常即熔断并持久化 `compactionReport`，支持软停用无损秒恢复。 | `streamReply.ts`, `ContextStatus.tsx`, `CompactionCard.tsx`, `SettingsDialog.tsx` -> `compaction.ts`, `compactionConsent.ts`, `compactionAttachments.ts`, `sessionStore.ts`, `drafts.ts`, `db.ts` |
| `chat-demo/src/services/chat/describe.ts` | `Notice`, `describeReply` | 助手回复错误、流中断、`refusal` 拒绝与导入历史 `TEMPLATE_RESPONSE` 片段的统一展示模型转换，对 401/402 自动挂载 `apiKey`/`topUp` 恢复动作。 | `AssistantMessage.tsx`, `history/toArchive.ts` -> `i18n/index.ts`, `api/errors.ts` |
| `chat-demo/src/services/chat/drafts.ts` | `useDrafts`, `getDraft`, `setDraftText`, `addDraftFiles`, `readDraftPhoto`, `retryDraftAttachment`, `prepareDraftMessage`, `removeDraftAttachment`, `clearSentDraft`, `restoreUnsentDraft`, `clearDraft`, `clearAllDrafts` | 按会话 ID 隔离的输入框内存草稿管理；整批文件校验通过后生成 `ObjectURL` 并触发预上传，管理原生相册异步读取锁 `pendingPhotos`，精确控制 `URL.revokeObjectURL` 与上传取消策略。 | `ChatInput.tsx`, `compactionCoordinator.ts`, `store.ts`, `sessionStore.ts` -> `attachments.ts`, `openaiFiles.ts`, `settings.ts` |
| `chat-demo/src/services/chat/fileDrop.ts` | `isArchiveDrag` | 区分窗口级 `.zip` 备份归档拖拽与普通聊天附件拖拽（`dragenter` 读 `items` MIME，`drop` 读 `.zip` 扩展名，排除 `.docx` 等 OOXML 容器）。 | `App.tsx`, `DragMask.tsx` -> 浏览器 `DataTransfer` |
| `chat-demo/src/services/chat/latestReminder.ts` | `createLatestReminder` | 按浏览器本地时区构造逗号分隔五元组（日期、星期、地区/省市、`Web`、提示语言）作为随轮次绑定的 `latest_reminder` 快照，保障跨日准确与历史 Prefix Cache 稳定。 | `streamReply.ts` -> `location.ts`, `utils/format.ts`, `i18n/index.ts` |
| `chat-demo/src/services/chat/memoryIndex.ts` | `normalizeRecallText`, `includesIndexedTerm`, `matchIndexedTerms` | 为零延迟本地记忆回溯提供 NFKC 归一化、ASCII 词边界守护与中文专名连续匹配，仅召回近期未压缩窗口（`tail`）未覆盖的索引词。 | `compaction.ts:recallRelevantHistory` -> 纯字符串匹配 |
| `chat-demo/src/services/chat/messageDocument.ts` | `saveMessageDocument` | 清洗消息文档附件单叶文件名并以 `application/octet-stream` 切片强制另存，防止 HTML/SVG 活动文档在 WebView 中作为活动页面执行引发 XSS。 | `MessageFile.tsx` -> `backup.ts:saveExportArchive` |
| `chat-demo/src/services/chat/migrationBridge.ts` | `receiveZipMessage`, `runZipImport`, `hasDeferredMigration`, `subscribeDeferredMigration`, `checkPendingAndroidMigration`, `retryDeferredMigration`, `bindMigrationBridge`, `hasUsedOneClickMigration`, `launchAndroidMigrationBrowser`, `launchIosMigrationBrowser`, `triggerOneClickMigration` | 统一绑定同源扩展 `postMessage`（严检 `event.source === window` 与同源 `origin`）、全局窗口注入钩子、原生待办导出消费队列以及 Android / Web / HarmonyOS 登录授权回跳事件。 | `App.tsx`, `MigrationPromptModal.tsx`, `SettingsDialog.tsx` -> `pendingMigration.ts`, `backup.ts`, `nativeBridge.ts`, `dshAuth.ts`, `settings.ts`, `errorLog.ts` |
| `chat-demo/src/services/chat/pendingMigration.ts` | `PendingMigration` | 合并多路唤醒信号串行排空原生待导入 ZIP 队列；通过持久化 `receipt` 与旧壳 SHA-256 二次校验确保幂等导入与安全清理，确定性 `BackupError` 自动转入 `deferred` 暂停自动弹窗重试。 | `migrationBridge.ts` -> `nativeBridge.ts`, `history/errors.ts` |
| `chat-demo/src/services/chat/providerMessages.ts` | `Request`, `assertNotAborted`, `buildGeminiRequestMessages`, `buildOpenAIRequestMessages` | 为 Gemini 与 OpenAI 兼容协议组装带压缩记忆投影、回溯前缀与多模态预算裁剪的 `MessageParam[]`；当前轮附件无法投递立即抛 `AttachmentDeliveryError`，历史轮次允许优雅降级或纯文本小文件自动内联。 | `streamReply.ts`, `store.ts` -> `api/gemini.ts`, `api/openaiFiles.ts`, `attachments.ts`, `sessionStore.ts`, `compaction.ts`, `reply.ts`, `requestFiles.ts` |
| `chat-demo/src/services/chat/reply.ts` | `applyEvent`, `settleReply`, `getReplyText`, `canContinueReply`, `isUsableReply`, `getContextRounds`, `RequestHistoryItem`, `toRequestMessages`, `getThinkingSeconds` | 不可变归约流式 `MessageStreamEvent`（含 OpenAI 末帧搜索块前插与引用切分）；`refusal` 拒答时清空思考与正文；组装 Anthropic 协议消息序列（省略历史思考，仅回传带签名的 `read_link`）。 | `streamReply.ts`, `sessionStore.ts`, `store.ts`, `compaction.ts`, `backup.ts` -> `api/usage.ts`, `api/openaiFiles.ts`, `api/types.ts` |
| `chat-demo/src/services/chat/requestFiles.ts` | `AttachmentDeliveryError`, `assertFileScope`, `FileMessages`, `sentFileIds`, `invalidatedFileIds`, `assertCurrentFileBlocks`, `resolveBadHistoryImageIds`, `countMediaBlocks` | 校验活跃文件渠道作用域与末轮附件块完整性；仅从最终发包消息提取 `file_id` 集合并通过对象引用相等性精确定位服务端报错的历史坏图下标（兼容 `standard_proxy` 内联 Base64 图像块错误自愈 `RG-29`）。 | `streamReply.ts`, `providerMessages.ts`, `attachmentDelivery.ts` -> `api/client.ts`, `api/errors.ts`, `api/openaiFiles.ts`, `requestPolicy.ts` |
| `chat-demo/src/services/chat/requestPolicy.ts` | `MODEL`, `PROACTIVE_1M_CONTEXT_TOKENS`, `serverTools`, `is32kInputLimitError`, `MAX_SKIPPED_BAD_IMAGES`, `historyImageKey`, `parseUnsupportedImageError`, `MAX_REQUEST_IMAGES`, `countRequestImages`, `parseTooManyImagesLimit`, `limitRequestImages`, `stripRejectedImages` | 管理扩展工具声明、32K 输入超限判定、600 张请求级图片预算裁剪与历史坏图剔除（支持 `file_id` 与 Base64 内联块双轨跳过 `RG-29`，仅针对 400/413/422 确定性输入拒绝，空轮次填充 `[图片]` 占位块）。 | `streamReply.ts`, `store.ts`, `requestFiles.ts` -> `api/client.ts`, `api/types.ts`, `types.ts` |
| `chat-demo/src/services/chat/sessionGroups.ts` | `groupSessions` | 将已排序的会话摘要单趟划分为「置顶 / 今天 / 昨天 / 7 天内 / 30 天内 / 按月（`YYYY-MM`）」侧边栏时间线分组。 | `Sider.tsx` -> `i18n/index.ts`, `utils/format.ts`, `types.ts` |
| `chat-demo/src/services/chat/sessionStore.ts` | `useChatStore`, `compactionControllers`, `titleRequests`, `ImportProgress`, `historyEpoch`, `trimSessionCache`, `updateSession`, `updateReply`, `sessionWrites`, `persist`, `retrySaveSessions`, `loadMessageFile`, `bindChatPersistence`, `initChat`, `replaceHistory`, `mergeHistory`, `importSingleSession`, `newChat`, `selectSession`, `branchSession`, `renameSession`, `togglePinSession`, `setSessionsPinned`, `removeSession`, `applySessionMaintenance`, `loadLocalFileBlob`, `syncStreamKeepAlive` | 聊天全局 Zustand Store 与生命周期中枢：管理热目录摘要、LRU 会话详情缓存、`historyEpoch` 世代栅栏、`SessionWrites` 队列、全量替换/增量合并/单会话分支克隆、历史替换/删除同步清扫 `clearCompactionDocTextCache()`（`RG-30`）与原生流保活。 | `store.ts`, `streamReply.ts`, `compactionCoordinator.ts`, `backup.ts`, React UI -> `db.ts`, `sessionWrites.ts`, `history/operations.ts`, `drafts.ts`, `branches.ts`, `compaction.ts`, `nativeBridge.ts` |
| `chat-demo/src/services/chat/store.ts` | `restoreExcludedImages`, `stopReply`, `sendMessage`, `regenerateReply`, `editMessage`, `selectMessageVersion`, `continueReply`, `retryUpload` (+ 重导出) | 聊天交互门面：校验草稿与上传任务，执行非破坏性树分支追加（发送、重生成、编辑提问、切换版本、截断续写、上传失败原地重试）并触发 `streamReply`。 | `App.tsx`, `ChatInput.tsx`, `MessageList.tsx`, `UserMessage.tsx`, `AssistantMessage.tsx`, `Sider.tsx` -> `sessionStore.ts`, `streamReply.ts`, `drafts.ts`, `branches.ts`, `attachments.ts` |
| `chat-demo/src/services/chat/streamReply.ts` | `streamReply` | 流式对话核心编排引擎：在 `prepareFiles` 与 `selectCompactionTarget` 前先调用 `primeCompactionRuleDocCache` 预热完整规则原文（`RG-07`），串联附件补传、发送前自动压缩、零延迟记忆回溯、32K/1M 通道迟滞切换、首轮发送失败回滚清理幽灵新会话与孤儿 Blob（`RG-04`）、SSE 帧合并渲染及未出字前多协议有界降级重试。 | `store.ts` -> `api/client.ts`, `attachmentDelivery.ts`, `compactionCoordinator.ts`, `compaction.ts`, `providerMessages.ts`, `reply.ts`, `requestFiles.ts`, `requestPolicy.ts`, `sessionStore.ts` |
| `chat-demo/src/services/chat/textExcerpt.ts` | `headAndTail` | 在字符预算内按前 70% + 后 30% 截取长文本并避开 UTF-16 高低代理对中间切分点，保障压缩提示词首尾信息兼顾且无孤立代理项。 | `compaction.ts` -> 无外部依赖 |
| `chat-demo/src/services/chat/types.ts` | `FileAttachment`, `UserMessage`, `ThinkingPart`, `TextPart`, `ReplyBlock`, `ReplyStatus`, `AssistantMessage`, `Message`, `CompactionSpan`, `CompactionReport`, `Session`, `SessionSummary`, `sameSummary`, `toSessionSummary` | 聊天全领域核心数据结构（消息树分支指针、附件渠道作用域 `serverIdScope`、内容块、非破坏性压缩区间、回溯缓存快照 `recalledMemory`）及摘要投影纯函数。 | 全仓 `chat-demo` 模块 -> `i18n/index.ts`, `api/client.ts`, `api/types.ts` |
| `chat-demo/src/services/chat/view.ts` | `Source`, `ToolStatus`, `Step`, `ReplyView`, `getSiteName`, `buildReplyView`, `getTotalThinkingSeconds`, `getAreaTitle` | 纯函数将原始 `ReplyBlock[]` 派生为思考/工具时间线步骤、去重编号来源表与带 `[citation:N]` 的正文（将非代码块内的裸 `[N]` 角标原地转换并在朗读/复制纯文本中剔除）。 | `useReplyView.ts`, `ReplyArea.tsx`, `AssistantMessage.tsx`, `markdown/parse.ts` -> `i18n/index.ts`, `api/types.ts`, `types.ts` |

### 3.7 存储引擎与单飞写队列层（Storage Core — 物理位于 `src/services/chat/`，无独立 `src/services/storage/` 目录，2 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/services/chat/db.ts` | `StoredFile`, `flushPendingVaultMirrors`, `retryVaultCleanup`, `loadSessionSummaries`, `loadSession`, `saveSession`, `insertSession`, `renameSession`, `setSessionPinned`, `deleteSession`, `saveFiles`, `loadFile`, `hasFile`, `clearStaging`, `addStagingSessions`, `commitStaging`, `mergeStaging`, `bulkUpdateSessions`, `searchSessionIdsByContent` | IndexedDB（`'chat-demo'` `DB_VERSION = 12`）+ Android Native Vault 双写容灾存储引擎；维护 `sessionSummaries`（含 `fileIds` 多值引用计数索引）与 `sessions` 同事务原子同步、`vaultDeletes` 墓碑防删除复活、80ms 事务外防抖镜像、两阶段 `*Staging` 暂存与 N/D 无损分叉合并、以及中点切分双区间自适应全文检索。 | `sessionStore.ts`, `sessionWrites.ts`, `backup.ts`, `compactionCoordinator.ts`, `exportArchive.ts`, `importArchive.ts`, `Sider.tsx` -> `idb`, `devicePerf.ts`, `nativeBridge.ts`, `history/merge.ts` |
| `chat-demo/src/services/chat/sessionWrites.ts` | `SessionWrites` | 按会话 ID 折叠高频状态快照与待落盘附件 `Blob[]` 的单飞异步写队列；失败按 `1s / 2.5s / 5s` 退避重试 3 次，落盘确认前锁定内存原件引用以供预览、分支克隆与归档导出读己之写兜底。 | `sessionStore.ts` -> `db.ts:saveSession` |

### 3.8 `src/services/chat/history/` — Format v3 历史归档、ZIP64 流式引擎、树合并与跨标签锁（17 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/services/chat/history/errors.ts` | `BackupError`, `fail` | 绑定 `TranslationKey` 的导入导出结构化业务异常类与快捷抛错辅助函数。 | `importArchive.ts`, `toLocal.ts`, `toArchive.ts`, `schema.ts`, `backup.ts` -> `i18n/index.ts` |
| `chat-demo/src/services/chat/history/exportArchive.ts` | `exportArchiveToNativeAndroid`, `exportArchive` | Format v3 历史归档低内存流式 ZIP 打包引擎；增量拼接 `chat_session_index.json`、两阶段按需读取附件 Blob，Android 端走 `192K` 字符（避让 UTF-16 代理对切分点）与 `384 KiB` 二进制分片直写原生 `ZipOutputStream` 零 OOM。 | `chat/backup.ts`（动态 `import()`） -> `chat/db.ts`, `toArchive.ts`, `paths.ts`, `zipWriter.ts`, `nativeBridge.ts` |
| `chat-demo/src/services/chat/history/format.ts` | `EXPORT_FORMAT_VERSION` (`3`), `Manifest`, `SessionIndexEntry`, `SessionFile`, `ChatMessage`, `Fragment` | 官方 `deepseek_data-*.zip` Format v3 兼容暨 `nuwa_*` 扩展压缩记忆字段的归档 JSON 类型契约。 | `exportArchive.ts`, `toArchive.ts`, `importArchive.ts`, `toLocal.ts`, `schema.ts` -> `chat/types.ts` |
| `chat-demo/src/services/chat/history/importArchive.ts` | `checkArchiveFormat`, `importArchive` | 校验 ZIP 头部与首条 `manifest.json` 版本，按协议优先级流式读取会话 JSON、索引与原件并分批刷入 `*Staging` 暂存表；单附件/单会话上限 64 MiB，同 ID 跨会话原件强制逐字节核验一致性。 | `backup.ts` -> `zipReader.ts`, `schema.ts`, `toLocal.ts`, `sessionIndex.ts`, `merge.ts`, `db.ts` |
| `chat-demo/src/services/chat/history/importShareLink.ts` | `extractDeepSeekShareId`, `extractHttpUrl`, `importFromShareLink`, `importFromLink`, `ImportFromLinkResult` | 统一识别公开分享链接、裸分享 ID 或数据导出远程 ZIP 下载链接（OBS 签名链接/短链）；原生端通过插件绕过 CORS 并追踪重定向，自动分流为单会话分享入库或整包增量归档导入。 | `SettingsDialog.tsx` -> `nativeBridge.ts`, `shareSession.ts`, `store.ts`, `backup.ts` |
| `chat-demo/src/services/chat/history/memory.ts` | `readArchiveMemory`, `restoreMemory`, `archiveMemory` | 白名单容错解析与导出 `nuwa_compactions` 记忆扩展字段；基于迭代式 Euler Tour DFS 区间序号在 O(1) 内校验起止锚点祖先关系，跨机导入 `nuwa_auto_compact: true` 时强制置位 `autoCompactNeedsConsent: true`。 | `schema.ts`, `toLocal.ts`, `toArchive.ts` -> `types.ts`, `format.ts` |
| `chat-demo/src/services/chat/history/merge.ts` | `planHistoryMerge`, `sameFileContents` | 构建不依赖数字消息 ID 的父路径+完整语义字典，对同 ID 会话规划 `skip` / `extend` / `fork` 无损合并策略；提供事务外 1 MiB 分块逐字节 `Blob` 比对（严禁在 IDB 写事务内调用）。 | `db.ts:mergeStaging`, `importArchive.ts` -> `branches.ts`, `types.ts` |
| `chat-demo/src/services/chat/history/operations.ts` | `HistoryOperations`, `historyOperations` | 串行化所有涉及 `*Staging` 暂存区或改变历史目录结构的操作；在支持 Web Locks API 的环境中请求 `'nuwa-history-staging'` 跨标签页互斥锁，单任务抛错不阻塞后续队列。 | `sessionStore.ts`, `backup.ts` -> `navigator.locks` |
| `chat-demo/src/services/chat/history/paths.ts` | `MANIFEST_PATH`, `USER_PATH`, `INDEX_PATH`, `isSessionId`, `sessionPath`, `sessionFilesDir`, `parseSessionPath`, `imagePath` | 定义导出 ZIP 固定条目路径常量、校验会话 ID 安全性（禁止 `.`/`..`/分隔符/空字符/孤立代理项），并将归档内路径统一归一化为 Unicode NFC 且单文件名片段限长 180 码点。 | `history/*` 读写与校验模块 -> 纯字符串/正则逻辑 |
| `chat-demo/src/services/chat/history/schema.ts` | `parseValidatedIsoTime`, `checkManifest`, `readSessionIndexEntry`, `readSessionIndex`, `readSessionFile` | 零依赖白名单校验归档容器、索引与会话结构，产出无原型污染的纯净对象；实现零对象分配纯整数 ISO-8601 UTC 日历校验与毫秒换算；单个未知 `Fragment` 局部跳过不阻断整条消息恢复。 | `importArchive.ts`, `sessionIndex.ts`, `toLocal.ts` -> `errors.ts`, `format.ts`, `memory.ts`, `paths.ts` |
| `chat-demo/src/services/chat/history/sessionIndex.ts` | `visitIndex` | 流式 UTF-8（`fatal: true`）扫描 `chat_session_index.json` 顶层数组，仅按单条顶层对象边界拼接与 `JSON.parse`，将 30 万会话索引的内存峰值约束在单个分块内。 | `importArchive.ts` -> `schema.ts`, `errors.ts`, `zipReader.ts` |
| `chat-demo/src/services/chat/history/shareSession.ts` | `ShareMessage`, `buildSessionFromShare` | 将分享接口返回的扁平消息与 `fragments` 转换为分配全新 UUID 的本地 `Session`，穿透中间 `SYSTEM`/`TOOL` 节点重建父子链、`selectedChildId` 与兜底标题。 | `importShareLink.ts` -> `utils/id.ts`, `types.ts` |
| `chat-demo/src/services/chat/history/toArchive.ts` | `ExportImage`, `toSessionFile`, `toIndexEntry` | 将本地树状 `Session` 迭代拓扑重编号为 `1..n`（保证 `parent_id < id`，18,000 层深树不爆栈）并序列化为归档 `SessionFile`；剥离残留 `[citation:N]`，将错误/拒答固化为不进上下文的 `TEMPLATE_RESPONSE`。 | `exportArchive.ts` -> `branches.ts`, `describe.ts`, `memory.ts`, `paths.ts`, `errors.ts` |
| `chat-demo/src/services/chat/history/toLocal.ts` | `LocalSession`, `toLocalSession` | 将归档 `SessionFile` 还原为本地 `Session` 分支树及待提取附件路径表；所有外部链接严格限制为 `http:`/`https:`，`CONTENT_FILTER` 拒答消息强制标记 `stopReason: 'refusal'` 并剔除模型正文与思考。 | `importArchive.ts` -> `schema.ts`, `memory.ts`, `paths.ts`, `errors.ts` |
| `chat-demo/src/services/chat/history/zipFormat.ts` | `ArchiveError`, `invalid`, `updateCrc32`, `ZIP_SIZE_LIMIT`, `checkExtra`, `archiveDirectory`, `archiveFooter` | 实现 4KiB 查表 Slice-by-4 CRC32 校验、ZIP64 Extra Field（`0x0001`）解析及单卷 ZIP32/ZIP64 EOCD 交叉核验与 98B ZIP64 尾部生成；支持 `>65,534` 条目大库同时锁定单包 `< 4 GiB`。 | `zipReader.ts`, `zipWriter.ts` -> 纯 `DataView` / 位运算 |
| `chat-demo/src/services/chat/history/zipReader.ts` | `ArchiveError`, `ArchiveLimits`, `ArchiveEntry`, `isZipFile`, `readArchive`, `readEntryText`, `readEntry`, `skipEntry` | 基于 256 KiB 滑动窗口读取中央目录（双 `Uint32Array` 紧凑偏移表），逐条核对本地头、Data Descriptor、膨胀上限与全量 CRC32；按协议优先级稳定重排乱序条目。 | `importArchive.ts`, `compactionAttachments.ts` -> `fflate`, `devicePerf.ts`, `zipFormat.ts` |
| `chat-demo/src/services/chat/history/zipWriter.ts` | `ArchiveLimitError`, `ArchiveParts`, `writeArchive` | 采用 STORE 无压缩直通封装导出 ZIP；利用 `ArchiveParts` 将小记录合并进 256 KiB `Blob` 分片、大附件零拷贝直挂，64 分桶集合精确防重名并每 16ms 让出主线程。 | `exportArchive.ts` -> `devicePerf.ts`, `paths.ts`, `zipFormat.ts` |

### 3.9 `src/services/speech/`、`src/services/markdown/` 与顶层公共服务（18 Files）

#### 3.9.1 `src/services/speech/` — 跨端语音朗读（TTS）与 16kHz 录音重采样（4 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/services/speech/readAloud.ts` | `ReadAloudStatus`, `useReadAloud`, `stopReadAloud`, `describeReadAloudError`, `toggleReadAloud` | 全局单消息互斥朗读控制器：云端模式流式拉取 24kHz 16-bit PCM 经 `AudioContext` 零间隙排程播放并驱动 Android 通知栏估算歌词；原生/HarmonyOS 模式剥离 Markdown 后驱动系统 TTS。 | `ReadAloudButton.tsx`, `ChatInput.tsx`, `ContextStatus.tsx` -> `utterance.ts`, `api/speech.ts`, `nativeBridge.ts`, `settings.ts` |
| `chat-demo/src/services/speech/recorder.ts` | `SAMPLE_RATE` (`16000`), `MAX_SECONDS` (`120`), `Recording`, `startRecording` | 采集麦克风音频流，串联 `AnalyserNode` 与 `ScriptProcessorNode` 实时重采样至 16kHz 单声道，结束封装标准 RIFF WAV `Blob` 并幂等释放所有音轨与 `AudioContext`。 | `useVoiceInput.ts` -> `resample.ts`, `nativeBridge.ts` |
| `chat-demo/src/services/speech/resample.ts` | `createResampler` | 跨音频帧保留窗口积分余数（`filled` / `sum`）的线性时间窗口重采样器，消除非整除长录音分块边界舍入导致的时长漂移。 | `recorder.ts` -> 无外部依赖 |
| `chat-demo/src/services/speech/utterance.ts` | `createUtteranceGate` | 缓存绑定前最多 16 条乱序 `dsapp:tts-state` 原生广播事件，在 `speakText` 返回 `utteranceId` 绑定后精准回放归属本轮的状态并永久锁定终态。 | `readAloud.ts` -> 无外部依赖 |

#### 3.9.2 `src/services/markdown/` — AST 解析缓存与按需沙箱渲染加载器（4 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/services/markdown/highlight.ts` | `getHighlightLang`, `isHighlightLoaded`, `loadHighlight` | 基于 `Object.hasOwn` 安全映射语言别名，并通过 `after` 组合子按语法依赖拓扑顺序动态 `import()` 懒加载 35+ 种 PrismJS 语言分包。 | `CodeBlock.tsx` -> `prismjs` 核心与按需异步语言包 |
| `chat-demo/src/services/markdown/katex.ts` | `Katex`, `createKatexLoader`, `ensureKatex`, `currentKatex` | 单飞（Single-flight）并发合并懒加载 `katex`、`mhchem` 化学扩展与样式表；成功后支持 `currentKatex()` 同步直读，失败释放 `pending` 允许断网恢复后重试。 | `main.tsx`, `MathFormula.tsx` -> `katex` 异步 chunk |
| `chat-demo/src/services/markdown/mermaid.ts` | `mermaidFrameDocument`, `renderMermaid` | 动态加载 `mermaid.min.js?source` 源码包，在带随机 `nonce` 强 CSP（`default-src 'none'`）与 `sandbox="allow-scripts"` 的离屏不透明源 `iframe` 内通过一次性 `MessageChannel` 串行渲染 SVG（20s 超时自毁）。 | `MermaidDiagram.tsx` -> `mermaid/dist/mermaid.min.js?source` |
| `chat-demo/src/services/markdown/parse.ts` | `CitationNode`, `SafeInlineHtmlTag`, `InlineHtmlSpanNode`, `clearMdAstCache`, `toMdAst` | 解析 GFM + LaTeX 公式语法树，替换 `[citation:N]` 角标节点，折叠安全成对/流式未闭合行内 HTML 标签（`<u>`/`<sup>` 等），并对无动态引用文本提供双上限（48 条 / 18 万字符）LRU AST 缓存。 | `Markdown.tsx`, `sessionStore.ts`（低内存清理） -> `mdast-util-*`, `micromark-extension-*`, `chat/view.ts` |

#### 3.9.3 `src/services/*.ts` — 顶层公共服务（鉴权偏好、附件队列、原生桥、更新、日志与地区，10 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/services/appUpdate.ts` | `getWebAppVersion`, `getCurrentAppVersion`, `compareVersions`, `fetchLatestAppUpdate`, `fetchReleaseHistory`, `useAppUpdateStore`, `startAppUpdateWatcher` | SemVer 版本语义比较、远端 `dl.rankchord.com` 发布源轮询与 Android 原生 APK 下载安装；前台 10 分钟节流、后台 30 分钟静默缓存、关闭弹窗 6 小时同版本静默期。 | `App.tsx`, `AppUpdateModal.tsx`, `SettingsDialog.tsx` -> `nativeBridge.ts`, `toastState.ts` |
| `chat-demo/src/services/attachments.ts` | `validateFiles`, `normalizeImageForUpload`, `blobToDataUrl`, `useUploads`, `uploadAttachment`, `markAttachmentLocalReady`, `cancelUpload`, `describeUploadError`, `describeUploadFailure`, `onUploadNotice` | 附件白名单/分渠道体积校验、前 16B 魔数嗅探、`>4096px` 长图 Canvas 转码缩放、3 路并发上传队列、无 Files API 端点平滑内联降级及 `sk-***`/`Bearer ***` 报错脱敏。 | `App.tsx`, `drafts.ts`, `attachmentDelivery.ts`, `DragMask.tsx`, `FileCard.tsx` -> `api/client.ts`, `api/openaiFiles.ts`, `api/errors.ts`, `providerSession.ts`, `uploadExts.ts` |
| `chat-demo/src/services/errorLog.ts` | `AppLogLevel`, `AppLogEntry`, `AppDeviceInfo`, `IssueReportResult`, `ISSUE_TYPE_OPTIONS`, `recordAppLog`, `getAppLogs`, `clearAppLogs`, `setupErrorLogging`, `collectDeviceInfo`, `submitIssueReport` | 拦截全局未捕获异常与 `console.error/warn`，密钥脱敏后维护 150 条 `localStorage` 环形日志缓冲，并支持采集设备画像上报问题诊断单。 | `main.tsx`, `ErrorBoundary.tsx`, 各核心服务、`FeedbackReportPage.tsx` -> `appUpdate.ts`, `nativeBridge.ts`, `settings.ts` |
| `chat-demo/src/services/externalLink.ts` | `safeExternalUrl`, `openExternalUrl`, `handleExternalAnchorClick`, `prewarmExternalUrls` | 过滤非 `http(s):` 或含内嵌账号密码（`username`/`password`）的危险 URL；Android 原生壳接管左键点击走 Custom Tabs / MiCT 秒开并维护 80 条 LRU 链接预热。 | `Link.tsx`, `SourceCard.tsx`, `SiteLogo.tsx`, `AssistantMessage.tsx`, `RankChordAuthForm.tsx` -> `nativeBridge.ts` |
| `chat-demo/src/services/location.ts` | `regionCodes`, `provinces`, `UserLocation`, `getRegionName`, `normalizeLocation` | 派生中国省市二级级联字典树，结合 `Intl.DisplayNames` 与港澳台固定覆盖名称解析本地化地区名，严格白名单校验 `UserLocation` 层级合法性。 | `settings.ts`, `latestReminder.ts`, `SettingsDialog.tsx` -> `locationData.ts` |
| `chat-demo/src/services/locationData.ts` | `provinceNames`, `cityNames`, `regionCodes`, `regionNameOverrides` | 存储中国省级与地市级六位行政区划代码表、ISO 3166-1 国家/地区代码全集及标准中英文地区名覆盖常量。 | `location.ts` -> 纯静态常量 |
| `chat-demo/src/services/nativeBridge.ts` | `DeepSeekMigrationPlugin`, `DeepSeekMigration`, `isNativeAndroid`, `isNativeIos`, `setNativeStreamKeepAlive`, `saveSessionToNativeVault`, `deleteSessionFromNativeVault`, `clearNativeVaultSessions`, `listNativeVaultSessionIds`, `readSessionFromNativeVault`, `getChromeMajorVersion`, `isLegacyWebView`, `getHarmonySpeechBridge`, `createHarmonySpeechId` | 集中封装 Capacitor `DeepSeekMigration` 原生桥插件契约、平台与老版本 WebView 探测、Android 原生会话保险库 CRUD（删除/清空强校验确认回执）及 HarmonyOS 语音桥接协议。 | 全端业务服务与跨端 UI 组件 -> `@capacitor/core` |
| `chat-demo/src/services/rankChordSession.ts` | `RankChordSession`, `SIGNED_OUT`, `SESSION_KEY`, `createRankChordStorage`, `perSessionFlight` | 将 RankChord 账号、登录会话 ID（`rcLoginId`）、Access/Refresh 令牌对与个人托管 RankAI Key 聚合至单一 `localStorage['rankchord:session']` 键原子提交，兼容旧散键单次迁移；例行令牌轮换保持 `rcGeneration` 不误杀兄弟标签在途请求并复用新 Token（`RG-05`），按世代单飞锁防止跨标签跨账号串写。 | `settings.ts`, `api/rankchordAccount.ts` -> `localStorage` |
| `chat-demo/src/services/settings.ts` | `Locale`, `ThemePreference`, `ChatFontSize`, `ApiProtocol`, `ApiProvider`, `AuthMode`, `SpeechEngine`, `API_PROFILE_KEY`, `useSettings`, `isRankChordSignedIn`, `hasPersonalRankAIKey`, `getActiveSecret`, `saveVerifiedApiKey`, `setDeepSeekAccountAuth`, `setRankChordAuth`, `updateRankChordTokens`, `isCurrentProvider` | 全局客户端偏好与三渠道鉴权中心（`deepseek-account` / `rankai-free` / `api-key`）；通过单键原子 JSON `API_PROFILE_KEY`（`commitApiProfile`）彻底消除多键撕裂写与跨标签误退登（`RG-06`），单渠道退登严禁自动激活其他付费凭据，变更自定义网关前先解绑旧 `apiKey` 防跨站泄露，监听 `storage` 同步多标签切号/退登与世代失效。 | 全应用 UI 与 API/Chat/Speech 服务 -> `rankChordSession.ts`, `location.ts`, `nativeBridge.ts` |
| `chat-demo/src/services/uploadExts.ts` | `ACCEPT_FILE_EXTS`, `GEMINI_MEDIA_EXTS` | 定义常规通道支持的近千种文档/代码/图片扩展名白名单，以及仅在 Gemini 原生多模态通道额外开放的音视频与 HEIC/HEIF 扩展名列表。 | `attachments.ts`, `api/gemini.ts` -> 纯静态常量 |

### 3.10 `src/components/` — React 表现层组件树（按 10 个子域分组，84 Files）

#### 3.10.1 `src/components/base/` — 基础原语、视口锚定浮层、全局弹窗返回栈与轻提示（14 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/base/anchored.ts` | `VIEWPORT_PADDING`, `Side`, `Align`, `AnchoredPosition`, `useAnchoredPosition`, `useDismiss`, `useDelayedOpen` | 为挂载到 `document.body` 的 `position: fixed` 浮层提供 `useLayoutEffect` 首帧同步几何测量、视口翻转、滚动/缩放跟随（`ResizeObserver` + 捕获阶段 `scroll`）、外部点击/Esc 关闭及悬停延迟调度；坐标未变复用旧状态引用防重绘。 | `Menu.tsx`, `Select.tsx`, `Tooltip.tsx`, `HoverCard.tsx` -> React DOM, `ResizeObserver` |
| `chat-demo/src/components/base/Button.module.css.d.ts` | `styles` (`button`, `l`, `m`, `s`, `block`, `primary`, `outlined`, `danger`, `dangerOutlined`) | `Button.module.css` 的只读类名 TypeScript 编译期契约。 | `Button.tsx` -> `Button.module.css` |
| `chat-demo/src/components/base/Button.tsx` | `Button` | 通用语义按钮组件；默认显式 `type="button"` 防止表单误提交，支持 4 种语义变体、3 档尺寸与 `block` 通栏模式。 | 全站弹窗/引导/设置/消息操作按钮 -> `clsx`, `Button.module.css` |
| `chat-demo/src/components/base/ExportActionModal.tsx` | `ExportActionModal` | 导出目标选择弹窗（系统分享 `share` vs 保存到本机 `save`）；`busy` 导出期间锁定遮罩关闭与按钮点击，按 `activeMode` 动态显示导出进度态。 | `SessionItem.tsx`, `Sider.tsx`, `SettingsDialog.tsx` -> `Modal.tsx`, `Button.tsx`, `chat/backup.ts` |
| `chat-demo/src/components/base/IconButton.tsx` | `IconButton` | 纯图标按钮（`xs` 28px / `m` 34px / `xl` 44px）；剔除原生 `title` 避免双提示叠加，并将 `tooltip` 自动桥接为桌面端 `Tooltip` 与无障碍 `aria-label`。 | 顶栏、侧栏、消息底栏、弹窗关闭按钮 -> `Tooltip.tsx`, `IconButton.module.css` |
| `chat-demo/src/components/base/icons.tsx` | `IconCheckOutline16`, `IconThinkOutline16`, `IconSearchOutline16`, `IconMicOutline16`, `NewChatIcon` 等 66 个导出 SVG 组件 | 全局纯函数矢量图标库，统一采用 `currentColor` 跟随父级文本色与深浅色主题，零第三方运行时图标库体积开销。 | 全站所有 UI 模块 -> React JSX SVG |
| `chat-demo/src/components/base/ImagePreviewModal.tsx` | `ImagePreviewModal`, `AspectKind` | 应用内全屏 Portal 图片预览器；替代 `<a target="_blank">` 解决移动端 WebView `blob:` 页面无法回退问题，按 1.6 倍宽高比自动判定 `normal`/`tall`/`wide` 放大滚动模式并注册全局返回栈。 | `MessageFile.tsx` -> `registerModalBackHandler` (`Modal.tsx`), `createPortal` |
| `chat-demo/src/components/base/Menu.tsx` | `Menu`, `MenuOption` | 支持受控/非受控双模式的锚定上下文菜单，通过 Render Props 绑定触发元素并在 `document.body` Portal 渲染 `role="menu"` 列表。 | `SessionItem.tsx` -> `useAnchoredPosition`, `useDismiss`, `createPortal` |
| `chat-demo/src/components/base/Modal.tsx` | `Modal`, `registerModalBackHandler`, `handleTopModalBack` | 模态对话框与全局 LIFO 返回栈（`openModals`）协调器；叠放多层弹窗时确保 `Escape` 与 Android 物理返回键仅消费最顶层浮层；遮罩使用 `onMouseDown` 且核验 `target === currentTarget` 防拖拽误关。 | 全站模态弹窗与底部抽屉 -> `createPortal`, `IconButton.tsx`, `i18n/index.ts` |
| `chat-demo/src/components/base/Select.module.css.d.ts` | `styles` (`trigger`, `inline`, `open`, `placeholder`, `arrow`, `menu`, `option`) | `Select.module.css` 的只读类名 TypeScript 编译期契约。 | `Select.tsx` -> `Select.module.css` |
| `chat-demo/src/components/base/Select.tsx` | `Select`, `SelectOption` | 泛型单选下拉框（支持 `pill` 胶囊与 `inline` 右对齐无边框内联双形态）；开启 `captureEscape: true` 在捕获阶段消费 Esc，避免误关父级 `Modal`。 | `OnboardingScreen.tsx`, `SettingsDialog.tsx` -> `useAnchoredPosition`, `useDismiss`, `icons.tsx` |
| `chat-demo/src/components/base/Toast.tsx` | `Toast` | 全局顶部轻提示视图；以自增 `id` 为 `key` 强制重播入场动画，标记 `role="status"` 支持无障碍播报，支持错误图标与外链跳转。 | `App.tsx` -> `toastState.ts`, `i18n/index.ts`, `icons.tsx` |
| `chat-demo/src/components/base/toastState.ts` | `useToast`, `showToast` | 单通道互斥轻提示 Zustand Store 与命令式触发器；新消息覆盖旧消息并重置定时器（普通消息 3000ms，带外链消息 5000ms）。 | 全站业务服务与 UI 组件 -> `zustand`, `i18n/index.ts` |
| `chat-demo/src/components/base/Tooltip.tsx` | `Tooltip`, `TooltipPlacement` | 桌面端悬停 100ms 延迟气泡提示；外层 `display: contents` 不破布局（开启 `measureFirstChild: true`），移动端与页面滚动时自动抑制/收起。 | `IconButton.tsx`, `ChatInput.tsx`, `VoiceButton.tsx`, `DraftAttachments.tsx`, `MessageFile.tsx`, `ReplyArea.tsx` -> `anchored.ts`, `viewport.ts` |

#### 3.10.2 `src/components/chatInput/` — 聊天输入合成器、附件抽屉、拖拽遮罩与多端语音输入（7 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/chatInput/ChatInput.module.css.d.ts` | `styles` (`wrapper`, `composerRoot`, `textarea`, `mirror`, `attachDrawer`, `recentPhotosRow` 等) | `ChatInput.module.css` 的只读类名 TypeScript 编译期契约。 | `ChatInput.tsx`, `DraftAttachments.tsx` -> `ChatInput.module.css` |
| `chat-demo/src/components/chatInput/ChatInput.tsx` | `ChatInput`, `Input`, `base64ToFile` | 核心多模态输入栏；以 `sessionId` 为 `key` 隔离录音与临时 DOM 状态，`.mirror` 镜像层驱动 `<textarea>` 自适应撑高，支持深度思考/联网搜索开关、粘贴/拖拽/选择器上传、原生最近相册抽屉双向勾选、紧凑手表模式及附件全部上传就绪门禁。 | `Welcome.tsx`, `SessionView.tsx` -> `drafts.ts`, `attachments.ts`, `chat/store.ts`, `useVoiceInput.ts`, `DraftAttachments.tsx`, `DragMask.tsx`, `nativeBridge.ts` |
| `chat-demo/src/components/chatInput/DraftAttachments.tsx` | `DraftAttachments`, `AttachmentItem` | 草稿区待发送附件列表；外层 `memo` 隔离打字重绘，每项按 `item.id` 独立订阅 `useUploads`，区分图片缩略图与 `FileCard` 以及可重试/不可重试失败态。 | `ChatInput.tsx` -> `attachments.ts`, `FileCard.tsx`, `Tooltip.tsx`, `icons.tsx` |
| `chat-demo/src/components/chatInput/DragMask.tsx` | `useFileDrop`, `DragMask` | 全局文件拖拽监听钩子与全屏引导遮罩；通过 `depth` 计数消除跨子元素抖动，排除归档备份拖拽冲突（`isArchiveDrag`），按当前激活渠道动态展示配额说明。 | `ChatInput.tsx` -> `chat/fileDrop.ts`, `attachments.ts`, `createPortal` |
| `chat-demo/src/components/chatInput/Spectrum.tsx` | `Spectrum`, `buildRanges` | 录音实时频谱柱组件；`ResizeObserver` 自适应柱数（最多 60 根），覆盖 100–4000Hz 人声对数频段并做 +4dB/oct 倾斜补偿，60fps `requestAnimationFrame` 直接写 DOM `transform: scaleY` 零 React 重绘；无 `AnalyserNode` 时回退 `getLevel()` 波纹合成。 | `ChatInput.tsx` -> Web Audio `AnalyserNode` / 原生 RMS 电平 |
| `chat-demo/src/components/chatInput/useVoiceInput.ts` | `useVoiceInput`, `VoiceInputStatus` | 多端语音输入状态机（`idle` / `recording` / `transcribing`）；统一编排 HarmonyOS 桥接、Capacitor Android/iOS 原生识别与 Web 16kHz WAV 录音 + 云端 `transcribe`，用 `operationRef` 隔离过期回调并在账号/历史导入变更时自动取消。 | `ChatInput.tsx` -> `nativeBridge.ts`, `speech/recorder.ts`, `api/speech.ts`, `settings.ts`, `toastState.ts` |
| `chat-demo/src/components/chatInput/VoiceButton.tsx` | `VoiceButton` | 语音输入三态按钮与左侧录音计时器；非安全上下文用 `aria-disabled` 保留悬停提示「需要 HTTPS」，录音态展示双层呼吸光圈动效。 | `ChatInput.tsx` -> `Tooltip.tsx`, `i18n/index.ts`, `icons.tsx` |

#### 3.10.3 `src/components/files/` — 通用文档附件卡片与扩展名着色图标（3 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/files/FileCard.module.css.d.ts` | `styles` (`card`, `clickable`, `editable`, `failed`, `spinner`, `caption`, `subCaption`, `remove` 等) | `FileCard.module.css` 的只读类名 TypeScript 编译期契约。 | `FileCard.tsx` -> `FileCard.module.css` |
| `chat-demo/src/components/files/FileCard.tsx` | `FileCard` | 文档附件卡片；统一承载草稿态（上传中旋转圈、失败红框点击重试、右上角移除）与历史消息态（点击导出保存原件）。 | `DraftAttachments.tsx`, `MessageFile.tsx` -> `FileIcon.tsx`, `attachments.ts`, `i18n/index.ts` |
| `chat-demo/src/components/files/FileIcon.tsx` | `FileIcon` | 按大写文件扩展名分流渲染图片（紫）、PDF（红）、表格（绿）、PPT（橙）与通用文档（蓝）五种 28×28 折角 SVG 图标。 | `FileCard.tsx` -> React JSX SVG |

#### 3.10.4 `src/components/markdown/` — 自适应流式节流与 GFM / KaTeX / Prism / Mermaid 渲染管线（7 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/markdown/CodeBlock.tsx` | `CodeBlock`, `CodeInfoRow` | 围栏代码块与 Mermaid 双视图容器；按需懒加载 Prism 语言包，按设备性能档位对超大流式/静态代码自动降级为纯文本 `<pre>` 防主线程卡顿。 | `MarkdownAstRenderer.tsx` -> `services/markdown/highlight.ts`, `MermaidDiagram.tsx`, `utils/clipboard.ts`, `app/devicePerf.ts` |
| `chat-demo/src/components/markdown/Link.tsx` | `Link`, `ImageAsLink`, `sanitizeUrl` | Markdown 链接与图片外链安全清洗组件；白名单放行安全协议阻断 `javascript:` XSS，页内锚点与 `mailto:` 降级纯文本，图片降级为纯链接防追踪像素与高度跳变。 | `MarkdownAstRenderer.tsx` -> `services/externalLink.ts` |
| `chat-demo/src/components/markdown/Markdown.tsx` | `Markdown` | Markdown 渲染顶层门面；串联 `useThrottleMarkdownRender` -> `toMdAst` -> `MarkdownAstRenderer`，以 `cacheKey` 隔离消息块内部状态并在排版后触发 `useScrollToBottom`。 | `AssistantMessage.tsx`, `ReplyArea.tsx` -> `useThrottleMarkdownRender.ts`, `services/markdown/parse.ts`, `MarkdownAstRenderer.tsx`, `scrollContext.ts` |
| `chat-demo/src/components/markdown/MarkdownAstRenderer.tsx` | `MarkdownAstRenderer`, `MarkdownBlockContentOrDefinitionContent`, `MarkdownPhrasingContent`, `Table`, `List`, `Html`, `TextContent` | 递归遍历 `mdast.Root` 渲染语义 HTML；原始 HTML 仅放行 `<br>` 其余全量转义防 XSS，自动聚合连续相邻 `citation` 节点为 `groupSources`，在 `useLayoutEffect` 提交后触发吸底回调。 | `Markdown.tsx` -> `CodeBlock.tsx`, `Link.tsx`, `MathFormula.tsx`, `CitationLink.tsx` |
| `chat-demo/src/components/markdown/MathFormula.tsx` | `MathBlock`, `InlineMath`, `useMathHtml` | 按需懒加载 KaTeX 渲染行内/块级公式；断网恢复 `online` 时自动重试加载，流式半截 TeX 编译抛错时暂留 `previousResultRef` 上次成功 HTML 防闪烁。 | `MarkdownAstRenderer.tsx` -> `services/markdown/katex.ts` |
| `chat-demo/src/components/markdown/MermaidDiagram.tsx` | `MermaidDiagram` | 流式增量 Mermaid 图表渲染器；流式期以 100ms 轮询合并 Token，末行不完整时自动回退编译前置完整行，产出 SVG 封装为 `data:image/svg+xml` 交由 `<img>` 沙箱渲染杜绝 SVG 脚本执行。 | `CodeBlock.tsx` -> `services/markdown/mermaid.ts`, `app/theme.ts` |
| `chat-demo/src/components/markdown/useThrottleMarkdownRender.ts` | `useThrottleMarkdownRender` | 渲染耗时自适应节流钩子；测量上次 React 提交耗时并乘以倍率（常规 2x，低配设备 3x 且下限 64ms，上限 2000ms）推迟下次 AST 解析，流式结束后零延迟直出终态文本。 | `Markdown.tsx` -> `app/devicePerf.ts` |

#### 3.10.5 `src/components/messages/` — 双向虚拟窗口消息列表、思考工具时间线、多分支、TTS 与单轮计费（20 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/messages/AssistantMessage.module.css.d.ts` | `styles` (`message`, `waiting`, `notice`, `summary`, `recalledBadge`, `compactingStatus`, `bottom` 等) | `AssistantMessage.module.css` 的只读类名 TypeScript 编译期契约。 | `AssistantMessage.tsx` -> `AssistantMessage.module.css` |
| `chat-demo/src/components/messages/AssistantMessage.tsx` | `AssistantMessage` | 助手单条回复总装组件；处理记忆召回徽标、`ReplyArea`、主回复 `Markdown`、上下文压缩进度、`stopReason === 'refusal'` 安全拒答丢弃、外链预热、省略历史图片恢复、网页搜索汇总条及底部分支/复制/朗读/计费/重试/续写操作栏。 | `MessageList.tsx` -> `useReplyView.ts`, `ReplyArea.tsx`, `Markdown.tsx`, `BranchSwitcher.tsx`, `CopyButton.tsx`, `ReadAloudButton.tsx`, `ReplyBillingModal.tsx`, `chat/store.ts` |
| `chat-demo/src/components/messages/BranchSwitcher.module.css.d.ts` | `styles` (`switcher`, `previous`, `count`) | `BranchSwitcher.module.css` 的只读类名 TypeScript 编译期契约。 | `BranchSwitcher.tsx` -> `BranchSwitcher.module.css` |
| `chat-demo/src/components/messages/BranchSwitcher.tsx` | `BranchSwitcher`, `SelectMessageVersion` | 同级消息多分支左右翻页器；单版本自动隐藏，点击时测量自身 `getBoundingClientRect().top` 并写入 `data-message-version` 供外层列表切换后精确补偿视口滚动位置。 | `UserMessage.tsx`, `AssistantMessage.tsx` -> `IconButton.tsx`, `chat/branches.ts` |
| `chat-demo/src/components/messages/CompactionCard.module.css.d.ts` | `styles` (`wrapper`, `dividerRow`, `pill`, `panel`, `summaryText`, `editor`, `actions` 等) | `CompactionCard.module.css` 的只读类名 TypeScript 编译期契约。 | `CompactionCard.tsx` -> `CompactionCard.module.css` |
| `chat-demo/src/components/messages/CompactionCard.tsx` | `CompactionCard` | 时间线内联上下文压缩折叠条；默认单行胶囊，展开支持阅读、手工修订保存摘要（拦截全空输入）与无损撤销恢复原对话轮次。 | `MessageList.tsx` -> `chat/compactionCoordinator.ts`, `toastState.ts` |
| `chat-demo/src/components/messages/CopyButton.tsx` | `CopyButton` | 消息复制按钮；复制成功后切换对勾图标 1 秒并防重复点击，卸载时自动清理定时器。 | `UserMessage.tsx`, `AssistantMessage.tsx` -> `utils/clipboard.ts`, `IconButton.tsx`, `toastState.ts` |
| `chat-demo/src/components/messages/MessageFile.module.css.d.ts` | `styles` (`image`, `imageThumb`, `failedIcon`, `retryImage`, `overlay`, `retryOverlay`, `spinner`, `spin`) | `MessageFile.module.css` 的只读类名 TypeScript 编译期契约。 | `MessageFile.tsx` -> `MessageFile.module.css` |
| `chat-demo/src/components/messages/MessageFile.tsx` | `MessageFile`, `useFileUrl`, `useUploadState` | 已发送用户消息附件渲染器；从 IndexedDB 读取二进制原件并为图片生成/销毁 `ObjectURL`，展示历史失效附件补传进度/重试蒙层，支持应用内 `ImagePreviewModal` 看图及文档导出保存。 | `UserMessage.tsx` -> `chat/sessionStore.ts`, `chat/messageDocument.ts`, `attachments.ts`, `ImagePreviewModal.tsx`, `FileCard.tsx` |
| `chat-demo/src/components/messages/MessageList.module.css.d.ts` | `styles` (`container`, `scroll`, `column`) | `MessageList.module.css` 的只读类名 TypeScript 编译期契约。 | `MessageList.tsx` -> `MessageList.module.css` |
| `chat-demo/src/components/messages/MessageList.tsx` | `MessageList`, `getUploadRetryId` | 双向增量窗口消息流容器（每批 40 条 / 低配 20 条）；实现 40px 阈值智能吸底、顶部 prepend 高度差 `scrollTop` 无感补偿、双击顶栏切换 `anchor: 'top'` 瞬时跳顶、分支切换视口锚定恢复及响应式滚动层迁移。 | `SessionView.tsx` -> `UserMessage.tsx`, `AssistantMessage.tsx`, `CompactionCard.tsx`, `scrollContext.ts`, `chat/branches.ts`, `chat/compaction.ts` |
| `chat-demo/src/components/messages/ReadAloudButton.tsx` | `ReadAloudButton` | 助手回复朗读开关；精准匹配 `state.messageId === messageId` 隔离重绘，切换静态播放图标与 `ReadingBars` 动态波形。 | `AssistantMessage.tsx` -> `speech/readAloud.ts`, `ReadingBars.tsx`, `IconButton.tsx` |
| `chat-demo/src/components/messages/ReadingBars.tsx` | `ReadingBars`, `usePrefersReducedMotion` | 朗读 `loading` 扫光与 `playing` SMIL 四柱波形 SVG 动效；保持常驻 `<svg>` 并调用 `unpauseAnimations()` 兼容 WebKit，响应系统 `prefers-reduced-motion` 切换静态帧。 | `ReadAloudButton.tsx` -> SVG SMIL, `ReadingBars.module.css` |
| `chat-demo/src/components/messages/ReplyArea.module.css.d.ts` | `styles` (`area`, `title`, `shimmer`, `withLine`, `content`, `row`, `tool`, `page`, `chip` 等) | `ReplyArea.module.css` 的只读类名 TypeScript 编译期契约。 | `ReplyArea.tsx` -> `ReplyArea.module.css` |
| `chat-demo/src/components/messages/ReplyArea.tsx` | `ReplyArea`, `StepItem`, `SearchRow`, `OpenRow`, `FindRow`, `ReadLinkRow` | 深度思考链与工具步骤可折叠时间线；1s 计时刷新思考秒数、2s 轮播并行检索词，思考草稿禁用外链点击（`disableLink`），搜索与多网页浏览联动打开 `SearchPanel`。 | `AssistantMessage.tsx` -> `chat/view.ts`, `Markdown.tsx`, `SiteLogo.tsx`, `searchPanelState.ts`, `Tooltip.tsx` |
| `chat-demo/src/components/messages/ReplyBillingModal.tsx` | `ReplyBillingButton`, `ReplyBillingDrawer` | 单轮回复 Token 计费估算按钮与可下滑关闭底部抽屉；按峰谷时段、缓存命中/未命中与模型档位拆解人民币费用及 1M 上下文占用迷你环，免费渠道展示「免费」角标。 | `AssistantMessage.tsx` -> `chat/billing.ts`, `settings.ts`, `Modal.tsx`, `IconButton.tsx` |
| `chat-demo/src/components/messages/scrollContext.ts` | `ScrollToBottomContext`, `useScrollToBottom` | 将 `MessageList` 的条件吸底回调跨层级注入深层 `Markdown` 节点的 React Context。 | `MessageList.tsx` -> `Markdown.tsx` |
| `chat-demo/src/components/messages/useReplyView.ts` | `useReplyView`, `sameSource` | 派生 `ReplyView` 并对未发生元数据变化的 `sources` 数组做深比较引用复用，防止流式每帧新数组击穿 `Markdown` 的 `useMemo` 解析节流。 | `AssistantMessage.tsx` -> `chat/view.ts` |
| `chat-demo/src/components/messages/UserMessage.module.css.d.ts` | `styles` (`container`, `isFirst`, `files`, `bubble`, `bottom`, `actions`, `editor`, `textarea` 等) | `UserMessage.module.css` 的只读类名 TypeScript 编译期契约。 | `UserMessage.tsx` -> `UserMessage.module.css` |
| `chat-demo/src/components/messages/UserMessage.tsx` | `UserMessage` | 用户提问卡片与分叉重编辑组件；渲染附件网格与文本气泡，原地展开封顶 202px 的自适应 `<textarea>`，提交编辑自动创建新消息分支。 | `MessageList.tsx` -> `MessageFile.tsx`, `CopyButton.tsx`, `BranchSwitcher.tsx`, `chat/store.ts`, `settingsDialogState.ts` |

#### 3.10.6 `src/components/onboarding/` — 首次接入鉴权引导屏与历史数据迁移提示（4 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/onboarding/MigrationPromptModal.module.css.d.ts` | `styles` (`modal`, `body`, `logo`, `description`, `actions`) | `MigrationPromptModal.module.css` 的只读类名 TypeScript 编译期契约。 | `MigrationPromptModal.tsx` -> `MigrationPromptModal.module.css` |
| `chat-demo/src/components/onboarding/MigrationPromptModal.tsx` | `MigrationPromptModal` | 历史数据一键迁移或本地 ZIP 备份恢复提示弹窗；触发任一路径或点击「稍后」后立即调用 `dismissMigrationPrompt()` 持久化关闭提示。 | `App.tsx` -> `chat/migrationBridge.ts`, `settings.ts`, `Modal.tsx` |
| `chat-demo/src/components/onboarding/OnboardingScreen.module.css.d.ts` | `styles` (`screen`, `topBar`, `hero`, `bottom`, `pillButton`, `formGroup`, `inputPill` 等) | `OnboardingScreen.module.css` 的只读类名 TypeScript 编译期契约。 | `OnboardingScreen.tsx` -> `OnboardingScreen.module.css` |
| `chat-demo/src/components/onboarding/OnboardingScreen.tsx` | `OnboardingScreen`, `OnboardingView` | 多渠道初始接入全屏向导（RankChord 通行证、DeepSeek 开放平台账号、官方 Key、OpenAI/Anthropic/Gemini 第三方接口）；低版本 WebView 隐藏不兼容入口，Web 无原生登录桥时平滑回退至 API Key 向导。 | `App.tsx` -> `RankChordAuthForm.tsx`, `useApiKeyForm.ts`, `api/dshAuth.ts`, `settings.ts`, `Select.tsx`, `Modal.tsx` |

#### 3.10.7 `src/components/search/` — 引用数字角标、跨缝悬停卡片与双态搜索来源面板（8 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/search/CitationLink.tsx` | `CitationLink` | 正文引用数字角标；桌面端悬停弹 `HoverCard` 预览当前单卡，点击拦截外跳并在 `SearchPanel` 展开单条或连续相邻聚合 `groupSources` 列表。 | `MarkdownAstRenderer.tsx` -> `HoverCard.tsx`, `SourceCard.tsx`, `searchPanelState.ts` |
| `chat-demo/src/components/search/FallbackImage.tsx` | `FallbackImage` | 无样式三态（`loading` 骨架 / `loaded` 原图 / `error` 兜底节点）图片组件，视觉完全由调用方类名决定。 | `SiteLogo.tsx` -> React DOM `<img>` |
| `chat-demo/src/components/search/HoverCard.tsx` | `HoverCard`, `HoverCardTrigger` | 移入 300ms 弹出、移出 100ms 缓冲关闭的可跨缝移入 Portal 浮层预览卡片。 | `CitationLink.tsx` -> `anchored.ts`, `createPortal` |
| `chat-demo/src/components/search/SearchPanel.tsx` | `SearchPanel` | 搜索来源详情面板；桌面端右侧停靠 `<aside>`，移动端渲染带阻尼遮罩渐变、下拉 `>90px` 关闭与 220ms 退场动画的底部 Portal 抽屉并注册全局返回栈。 | `App.tsx` -> `searchPanelState.ts`, `SourceCard.tsx`, `viewport.ts`, `Modal.tsx` |
| `chat-demo/src/components/search/searchPanelState.ts` | `useSearchPanel`, `toggleSearchPanel`, `closeSearchPanel` | 搜索面板全局 Zustand 状态；同 `entry` 二次点击收起，异 `entry` 点击无缝替换 `sources`。 | `CitationLink.tsx`, `ReplyArea.tsx`, `AssistantMessage.tsx`, `MessageList.tsx`, `SearchPanel.tsx`, `App.tsx` -> `zustand` |
| `chat-demo/src/components/search/SiteLogo.tsx` | `SiteLogo`, `SiteThumbnails` | 经 `safeExternalUrl` 清洗后的站点 Favicon 图标与最多前 4 站点的重叠缩略图组；以 `url` 为 `key` 自动重置 `FallbackImage`。 | `SourceCard.tsx`, `ReplyArea.tsx`, `AssistantMessage.tsx` -> `FallbackImage.tsx`, `externalLink.ts`, `icons.tsx` |
| `chat-demo/src/components/search/SourceCard.module.css.d.ts` | `styles` (`anchor`, `card`, `meta`, `siteIcon`, `siteName`, `date`, `indexBadge`, `title`, `snippet`) | `SourceCard.module.css` 的只读类名 TypeScript 编译期契约。 | `SourceCard.tsx` -> `SourceCard.module.css` |
| `chat-demo/src/components/search/SourceCard.tsx` | `SourceCard`, `formatPublishedAt` | 搜索结果详情卡片（站点图标/名称、日期、可选序号角标、标题、摘要），整卡包裹安全 `<a>` 并接入 `handleExternalAnchorClick` 原生 Custom Tabs 秒开。 | `CitationLink.tsx`, `SearchPanel.tsx` -> `SiteLogo.tsx`, `externalLink.ts`, `utils/format.ts` |

#### 3.10.8 `src/components/session/` — 会话主工作区、移动端顶栏、欢迎页与 1M 上下文压力/记忆管理（6 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/session/ContextStatus.module.css.d.ts` | `styles` (`trigger`, `ring`, `levelGreen`..`levelRed`, `modal`, `memoryList`, `roundList`, `undoBanner` 等) | `ContextStatus.module.css` 的只读类名 TypeScript 编译期契约。 | `ContextStatus.tsx` -> `ContextStatus.module.css` |
| `chat-demo/src/components/session/ContextStatus.tsx` | `ContextStatus`, `SessionSettingsModal`, `SelectiveRoundsExportModal`, `getSessionPressureLevel`, `ContextPressureLevel` | 1M 窗口四色压力进度环、会话级综合设置弹窗（TTS 静音、自动/手动压缩与平台代付知情同意确认、会话接力 Handoff、记忆片段编辑/撤销/恢复）及按轮次勾选导出 Markdown/ZIP 弹窗。 | `SessionView.tsx`, `MobileHeader.tsx` -> `chat/compaction.ts`, `chat/compactionCoordinator.ts`, `chat/compactionConsent.ts`, `chat/backup.ts`, `Modal.tsx` |
| `chat-demo/src/components/session/MobileHeader.tsx` | `MobileHeader` | 移动端三段式对称顶栏（左展开侧栏、中带上下文压力圆点的标题/会话设置胶囊、右新建对话）；中心胶囊用 260ms 时间窗消歧单击（开会话设置）与双击（滚回顶部）。 | `Welcome.tsx`, `SessionView.tsx` -> `mobileSiderState.ts`, `chat/sessionStore.ts`, `ContextStatus.tsx` |
| `chat-demo/src/components/session/SessionView.tsx` | `SessionView` | 活动会话页视图；串联桌面标题栏（400ms 双击回顶 + 折叠侧栏避让）或 `MobileHeader`、`ContextStatus`、`MessageList` 与吸底 `ChatInput`。 | `App.tsx` -> `MobileHeader.tsx`, `ContextStatus.tsx`, `MessageList.tsx`, `ChatInput.tsx` |
| `chat-demo/src/components/session/Welcome.module.css.d.ts` | `styles` (`container`, `welcome`, `greeting`, `welcomeLogo`) | `Welcome.module.css` 的只读类名 TypeScript 编译期契约。 | `Welcome.tsx` -> `Welcome.module.css` |
| `chat-demo/src/components/session/Welcome.tsx` | `Welcome` | 新对话空白首页（Logo 问候语 + `ChatInput(sessionId=null)`），桌面端垂直居中、移动端顶栏+输入框吸底布局。 | `App.tsx` -> `MobileHeader.tsx`, `ChatInput.tsx`, `viewport.ts` |

#### 3.10.9 `src/components/settings/` — 多级设置中心、账号认证、RankAI 账单、自更新与诊断上报（10 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/settings/ApiKeyField.tsx` | `useApiKeyEditor`, `ApiKeyField`, `ApiKeyConfirm` | API Key 星号掩码只读态与密码输入编辑态切换组件；确认按钮 `onMouseDown` 阻止失焦保焦点，协议/地址变更时强制重输对应密钥。 | `SettingsDialog.tsx` -> `useApiKeyForm.ts`, `settings.ts`, `Button.tsx`, `IconButton.tsx` |
| `chat-demo/src/components/settings/AppUpdateModal.module.css.d.ts` | `styles` (`modal`, `body`, `meta`, `notes`, `progressWrap`, `progressTrack`, `progressBar`, `actions`) | `AppUpdateModal.module.css` 的只读类名 TypeScript 编译期契约。 | `AppUpdateModal.tsx` -> `AppUpdateModal.module.css` |
| `chat-demo/src/components/settings/AppUpdateModal.tsx` | `AppUpdateModal` | 新版本提示与 Android 原生 APK 下载进度/调起安装弹窗；`downloading` 期间锁定遮罩关闭与按钮防中断。 | `App.tsx` -> `services/appUpdate.ts`, `nativeBridge.ts`, `Modal.tsx`, `Button.tsx` |
| `chat-demo/src/components/settings/FeedbackReportPage.tsx` | `FeedbackReportPage` | 官方反馈 QQ 群拉起/复制与脱敏诊断日志上报子页；支持问题分类、日志/设备 JSON 载荷透明预览及提交成功后返回定位记录码 `reportCode`。 | `SettingsDialog.tsx` -> `services/errorLog.ts`, `nativeBridge.ts`, `Button.tsx` |
| `chat-demo/src/components/settings/RankAIBalancePage.tsx` | `RankAIBalancePage`, `BalanceContent` | RankAI 五标签账单控制台（资产总览/每日签到/PDF 对账单、套餐兑换与超额开关、资金流水、游标分页调用明细、多模态分时/阶梯价目表）；以 `rcGeneration` 为 `key` 隔离账号切换，非首屏标签按 `shouldLoadBalanceTab` 懒加载。 | `SettingsDialog.tsx` -> `api/rankaiAccount.ts`, `api/rankchordAccount.ts`, `api/balanceLoad.ts`, `api/balance.ts` |
| `chat-demo/src/components/settings/RankChordAuthForm.tsx` | `RankChordAuthForm` | RankChord 邮箱验证码登录/注册、密码登录及 TOTP/邮箱双因子 MFA 认证状态机；含独立倒计时、数字清洗与临时凭证过期自动回退。 | `OnboardingScreen.tsx`, `SettingsDialog.tsx` -> `api/rankchordAccount.ts`, `externalLink.ts`, `toastState.ts` |
| `chat-demo/src/components/settings/Settings.module.css.d.ts` | `styles` (`dialog`, `sheetHeader`, `groupCard`, `groupRow`, `cell`, `apiKey`, `switchTrack` 等) | `Settings.module.css` 的只读类名 TypeScript 编译期契约。 | `SettingsDialog.tsx`, `ApiKeyField.tsx` -> `Settings.module.css` |
| `chat-demo/src/components/settings/SettingsDialog.tsx` | `SettingsDialog`, `SettingsContent`, `RankChordAccountSetting`, `DeepSeekAccountSetting`, `ApiProviderSettings`, `OneClickMigrateSetting`, `ShareLinkImportSetting`, `ImportHistory`, `ExportHistory`, `GlobalCompactionManagement`, `IcloudAutoBackup`, `ReleaseNotesPage` | 多级分组设置中心（`root`/`account`/`balance`/`data`/`changelog`/`feedback`）；外层持有 `useHistoryImport` 跨开关保留后台导入任务，移动端支持速度/位移双阈值跟手下滑关闭，子页按返回键优先退回 `root`。 | `App.tsx` -> `Modal.tsx`, `Select.tsx`, `ApiKeyField.tsx`, `RankChordAuthForm.tsx`, `RankAIBalancePage.tsx`, `FeedbackReportPage.tsx`, `chat/backup.ts`, `chat/migrationBridge.ts` |
| `chat-demo/src/components/settings/settingsDialogState.ts` | `useSettingsDialog`, `openSettings`, `closeSettings`, `ensureApiKey`, `SettingsSection` | 设置弹窗全局路由状态与发送前鉴权门禁；监听 `useSettings` 在登出失去有效凭据时自动关闭复位设置弹窗。 | `Sider.tsx`, `ChatInput.tsx`, `UserMessage.tsx`, `AssistantMessage.tsx`, `SettingsDialog.tsx` -> `zustand`, `settings.ts` |
| `chat-demo/src/components/settings/useApiKeyForm.ts` | `useApiKeyForm` | API 提供商草稿隔离与在线 `verifyApiKey` 探活钩子；未保存的 `apiBaseUrl` 绝不接触线上活跃密钥防跨站泄露，配合 `AbortController` + `watchActiveProvider` 消除并发竞态。 | `OnboardingScreen.tsx`, `ApiKeyField.tsx` -> `api/client.ts`, `api/providerSession.ts`, `settings.ts` |

#### 3.10.10 `src/components/sider/` — 侧边栏双阶段检索、时间分组、批量多选与移动端推拉抽屉（5 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/src/components/sider/CollapsedSider.tsx` | `CollapsedSider` | 桌面端侧栏收起后左上角悬浮的「展开侧栏」与「新建对话」快捷按钮组。 | `App.tsx` -> `settings.ts`, `chat/sessionStore.ts`, `IconButton.tsx` |
| `chat-demo/src/components/sider/mobileSiderState.ts` | `useMobileSider`, `openMobileSider`, `closeMobileSider`, `setMobileSiderDrag` | 移动端侧边栏抽屉开关与边缘手势跟手归一化进度（`dragProgress`）Zustand Store。 | `MobileHeader.tsx`, `Sider.tsx`, `SessionItem.tsx`, `App.tsx` -> `zustand` |
| `chat-demo/src/components/sider/SessionItem.tsx` | `SessionItem` | 单条会话项；支持移动端 450ms 长按震动呼出菜单、桌面右键菜单、原地重命名、置顶、派生分支副本（`branchSession`）、单会话导出与批量多选勾选。 | `Sider.tsx` -> `Menu.tsx`, `ExportActionModal.tsx`, `chat/sessionStore.ts`, `chat/backup.ts`, `mobileSiderState.ts` |
| `chat-demo/src/components/sider/Sider.module.css.d.ts` | `styles` (`sider`, `top`, `searchWrap`, `list`, `section`, `bottom`, `settings`, `profileBalance`, `drawer` 等) | `Sider.module.css` 的只读类名 TypeScript 编译期契约。 | `Sider.tsx`, `CollapsedSider.tsx` -> `Sider.module.css` |
| `chat-demo/src/components/sider/Sider.tsx` | `Sider`, `MobileSider`, `getSiderBatchSize` | 主侧边栏与移动端底层抽屉；双阶段检索（标题同步过滤 + 180/200ms 防抖 IDB 正文流式扫描）、跨午夜自动刷新的自然日分组、每批 60/30 条滚动增量加载、批量置顶/导出/删除及底部账户余额栏。 | `App.tsx` -> `SessionItem.tsx`, `chat/db.ts`, `chat/sessionGroups.ts`, `api/balance.ts`, `ExportActionModal.tsx`, `Modal.tsx`, `settingsDialogState.ts` |

### 3.11 `android/` — Capacitor Android 原生宿主桥接、会话保险库与系统能力层（12 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/android/app/src/androidTest/java/com/getcapacitor/myapp/ExampleInstrumentedTest.java` | `ExampleInstrumentedTest`, `useAppContext` | Capacitor 自动生成的 Android 设备端 Instrumentation 测试模板。 | Gradle `connectedAndroidTest` -> `InstrumentationRegistry` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/DeepSeekMigrationPlugin.java` | `DeepSeekMigrationPlugin`, `StreamingZipSession`, `openExportBrowser`, `consumePendingExport`, `clearPendingExport`, `startPlatformAuth`, `consumePendingPlatformAuth`, `logoutPlatformAuth`, `startSpeechRecognition`, `speakText`, `downloadAndInstallApk`, `setStreamKeepAlive`, `vault*`, `exportZip*`, `getRecentPhotos`, `readRecentPhoto`, `rankChordRequest` | Android 核心 Capacitor 原生桥插件（JS 名 `DeepSeekMigration`）：整合官方历史迁移队列消费、开放平台 PKCE 登录、OEM 多引擎 ASR 容灾切换与分句 TTS 朗读、APK 自更新、流式生成前台保活、原生沙盒会话保险库、64KB 恒定内存流式 ZIP 导出、最近相册读取（24MB 上限）、外链预热及严格域名白名单原生 HTTPS 请求代理。 | 前端 `nativeBridge.ts` -> `MigrationWebViewActivity`, `PlatformAuthActivity`, `PendingMigrationExports`, `SessionVault`, `StreamKeepAliveService`, `OemSpeechHelper`, `FlymeLyricsMediaHelper`, `InAppBrowserHelper` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/FlymeLyricsMediaHelper.java` | `FlymeLyricsMediaHelper`, `startOrUpdate`, `stop`, `destroy`, `postNotificationInternal`, `resolveFlymeNotificationFlag` | AI 朗读锁屏/通知栏 `MediaStyle` 媒体控制卡片与魅族 Flyme 状态栏歌词（`FLAG_ALWAYS_SHOW_TICKER` / `FLAG_ONLY_UPDATE_TICKER`）协调器：主线程 380ms 节流合并字幕刷新，私有广播（`RECEIVER_NOT_EXPORTED`）与 `MediaSession.Callback` 联动停止朗读。 | `DeepSeekMigrationPlugin` -> `MediaSession`, `NotificationManager` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/InAppBrowserHelper.java` | `InAppBrowserHelper`, `init`, `getMode`, `getProviderPackage`, `prepareUrls`, `openUrl`, `tryInitXiaomiMict`, `resolveBestCustomTabsPackage` | 应用内外链预热与即时浏览器启动器（单例）：容量 64 的同步 LRU 去重集合、单批最多预热 4 条 `http(s)` URL；小米机型优先反射调用 MiCT SDK，其余回退至按品牌优选的 AndroidX Custom Tabs 与系统 `ACTION_VIEW`。 | `MainActivity.onCreate`, `DeepSeekMigrationPlugin` -> MiCT / `CustomTabsClient` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/MainActivity.java` | `MainActivity`, `onCreate`, `setupBackNavigation`, `onResume`, `onTrimMemory`, `applySystemBarsStyle`, `setStreamKeepAliveUi`, `enableHighRefreshRate`, `configureWebView`, `sanitizeFileChooserParams` | Capacitor Android 主宿主 Activity：注册 `DeepSeekMigrationPlugin`；开启高刷与沉浸式全面屏；`<=4.6GB` RAM/旧系统/低核数机型关闭 `OffscreenPreRaster` 并注入 `data-perf-tier="low"`；接管返回键回调 `window.__NUWA_HANDLE_BACK__`；渲染进程崩溃 3s 冷却自愈 `recreate()`；清洗 `onShowFileChooser` 扩展名防旧 WebView 崩溃。 | Android Launcher -> `BridgeActivity`, `DeepSeekMigrationPlugin`, `InAppBrowserHelper`, 前端 `dsapp:native-resume` & `dsapp:low-memory` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/MigrationWebViewActivity.java` | `MigrationWebViewActivity`, `ExportDownloadListener`, `MigrationJsBridge`, `switchAccount`, `clearDeepSeekSession`, `checkLoginState`, `runAutoExportScript`, `downloadHttpFile`, `isZipMagic`, `isZipComplete`, `finishWithFile` | 官方网页历史一键导出辅助浏览器：轮询登录态后注入 700ms 定时状态机脚本自动执行导出与下载；支持换号清会话；接管 `blob:` 与 HTTP（最多 5 跳重定向、Range 断点续传与 3 次重试）下载；双重校验 `PK\x03\x04` 魔数与 `ZipFile` 中央目录完整性后原子入队。 | `DeepSeekMigrationPlugin.openExportBrowser` -> 内嵌 `WebView` (`chat.deepseek.com`), `PendingMigrationExports.publish` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/OemSpeechHelper.java` | `OemSpeechHelper`, `Brand`, `detectBrand`, `isHyperOs`, `isFlyme`, `getRankedAsrCandidates`, `getRankedTtsEngines`, `buildRecognizerIntent`, `selectBestVoice` | 主流 OEM 品牌识别及 ASR/TTS 引擎评分排序器：覆盖小米澎湃/MIUI、ColorOS、OriginOS、荣耀/华为、Flyme、三星与 Google；过滤会话期黑名单 ASR 组件并追加默认兜底，放宽静音断句阈值至 2400ms，按离线优先与音色偏好挑选最佳 TTS 发音人。 | `DeepSeekMigrationPlugin`, `FlymeLyricsMediaHelper`, `InAppBrowserHelper` -> Android `PackageManager`, `SpeechRecognizer`, `TextToSpeech` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/PendingMigrationExports.java` | `PendingMigrationExports`, `staging`, `publish`, `displayName`, `latest`, `clear` | 持久化待导入导出包队列管理器（`filesDir/pending_migrations/<UUID>.zip`）：下载期同卷 `.part` 暂存，`publish` 原子 `renameTo` 提交；全方法 `synchronized` 串行化；`clear` 强制核验标准小写 UUID 格式与预期绝对路径一致后才允许物理删除。 | `MigrationWebViewActivity`, `DeepSeekMigrationPlugin` -> 应用内部存储 `filesDir` & `SharedPreferences` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/PlatformAuthActivity.java` | `PlatformAuthActivity`, `platformWireLocale`, `applyPlatformClientHeaders`, `startPkceInit`, `handleIntercept`, `exchangeCode`, `postPlatform` | DeepSeek 开放平台 OAuth2 PKCE 原生授权页：生成 32B 随机 `verifier` + `state`（S256），校验 `authorize_url` 前缀白名单；拦截回环 `http://127.0.0.1:<port>/oauth/callback` 换取 `token` 并同步 `SharedPreferences.commit()` 落盘；中途退出自动补发 `auth_cancel`。 | `DeepSeekMigrationPlugin.startPlatformAuth` -> `https://platform.deepseek.com/auth-api/v0/dsh/*` |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/SessionVault.java` | `SessionVault`, `getInstance`, `toSafeKey`, `enqueueSave`, `deleteSync`, `clearSync`, `listKeysSync`, `readSync`, `writeAtomicGzip` | Android 原生沙盒会话保险库（`filesDir/nuwa_vault/sessions/<key>.json.gz`）：独立于 WebView IndexedDB，合并同会话高频连续写，在单线程守护执行器中按「`.tmp` + `fsync` + `ATOMIC_MOVE`/`renameTo`」原子落盘；读操作优先命中内存未刷盘最新快照，异常键名退化为 SHA-256 前缀防路径穿越。 | `DeepSeekMigrationPlugin.vault*` -> 应用内部沙盒文件系统 + GZIP 流 |
| `chat-demo/android/app/src/main/java/com/rankchord/nuwa/StreamKeepAliveService.java` | `StreamKeepAliveService`, `start`, `stop`, `promoteToForeground`, `acquireWakeLock`, `releaseWakeLock`, `onTimeout`, `onTaskRemoved` | AI 流式生成与上下文压缩后台保活前台服务：提升进程为 `FOREGROUND_SERVICE_TYPE_DATA_SYNC` 并持有上限 10 分钟的非引用计数 `PARTIAL_WAKE_LOCK`；Android 12+ 后台受限启动静默降级，超时或任务划除时幂等释放唤醒锁并撤销通知。 | `DeepSeekMigrationPlugin.setStreamKeepAlive` -> Android `PowerManager` & `NotificationManager` |
| `chat-demo/android/app/src/test/java/com/getcapacitor/myapp/ExampleUnitTest.java` | `ExampleUnitTest`, `addition_isCorrect` | Capacitor 自动生成的宿主机本地 JVM JUnit4 冒烟单元测试模板。 | Gradle `test` -> `org.junit.Assert` |

### 3.12 `ios/` — Capacitor iOS 原生宿主桥接、模态控制器与 SPM 清单（7 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/ios/App/App/AppDelegate.swift` | `AppDelegate`, `application(_:didFinishLaunchingWithOptions:)`, `application(_:configurationForConnecting:options:)` | iOS 应用程序主入口委托（`@UIApplicationMain`）：维护进程级生命周期钩子，并将新连接的 `UISceneSession` 绑定至 `SceneDelegate`。 | UIKit App Launch -> `SceneDelegate` |
| `chat-demo/ios/App/App/DeepSeekMigrationPlugin.swift` | `DeepSeekMigrationPlugin`, `setStreamKeepAlive`, `startPlatformAuth`, `consumePendingPlatformAuth`, `logoutPlatformAuth`, `openExportBrowser`, `consumePendingExport`, `clearPendingExport`, `startSpeechRecognition`, `speakText`, `saveFileToDocuments`, `icloudStatus`, `icloudBackupNow`, `fetchShareContent`, `downloadRemoteFile`, `getRecentPhotos`, `readRecentPhoto` | iOS 端 `DeepSeekMigration` Capacitor 插件：提供 PKCE 模态授权、官方历史迁移模态页与队列消费、`SFSpeechRecognizer` + `AVAudioEngine` 实时语音识别、`AVSpeechSynthesizer` 分块朗读、`UIBackgroundTask` 流式回复后台短时保活、文档选择器/分享导出、iCloud Ubiquity Container 自动备份原子覆盖写，以及相册最近照片（含 HEIC 自动转 0.88 JPEG）读取。 | 前端 `nativeBridge.ts` -> `PlatformAuthViewController`, `MigrationWebViewController`, `PendingMigrationExports`, `Speech`, `AVFoundation`, `Photos`, `FileManager` |
| `chat-demo/ios/App/App/MigrationWebViewController.swift` | `PendingMigrationExports` (`@MainActor`), `MigrationWebViewController`, `checkLoginState`, `runAutoExportScript`, `blobClickHookJs`, `fetchBlobUrl`, `download(_:decideDestinationUsing:suggestedFilename:)`, `userContentController(_:didReceive:)` | iOS 端 `@MainActor` 串行化待导入导出包队列（`Application Support/PendingMigrationExports/<UUID>.zip`，排除系统备份）与内嵌 `WKWebView` 自动辅助导出控制器：通过 `atDocumentStart` 点击钩子 + `decidePolicyFor` 接管 `blob:` 下载，`WKDownloadDelegate` 接管 HTTP 下载，落盘后原子移入持久队列。 | `DeepSeekMigrationPlugin` -> `WKWebView` (`chat.deepseek.com`) & `FileManager` |
| `chat-demo/ios/App/App/PlatformAuthViewController.swift` | `PlatformAuthViewController`, `startPkceInit`, `webView(_:decidePolicyFor:decisionHandler:)`, `exchange`, `postPlatform`, `finish` | iOS 端 DeepSeek 开放平台 PKCE 模态授权控制器：`SecRandomCopyBytes` + `CryptoKit.SHA256` 构造 S256 挑战，校验 `authorize_url` 前缀后加载清洗过 `; wv` UA 的 `WKWebView`，拦截回环回调换取令牌并通过 `onResult` 回传；中途取消自动后台补发 `auth_cancel`。 | `DeepSeekMigrationPlugin.startPlatformAuth` -> `https://platform.deepseek.com/auth-api/v0/dsh/*` |
| `chat-demo/ios/App/App/SceneDelegate.swift` | `SceneDelegate`, `scene(_:willConnectTo:options:)`, `scene(_:openURLContexts:)`, `scene(_:continue:)` | iOS 主窗口场景代理：创建 `UIWindow` 与 `CAPBridgeViewController`，显式访问 `.view` 初始化 `CapacitorBridge` 后注册 `DeepSeekMigrationPlugin()` 实例，并向 `SceneDelegateProxy` 转发 URL Scheme 与 Universal Links。 | `AppDelegate` -> `CAPBridgeViewController`, `DeepSeekMigrationPlugin`, `SceneDelegateProxy` |
| `chat-demo/ios/App/CapApp-SPM/Package.swift` | `package` (`CapApp-SPM`, iOS 15+, `capacitor-swift-pm` `8.6.2`) | Capacitor CLI 托管的本地 Swift Package 清单：首行固定 `// swift-tools-version: 5.9`，精确锁定 `capacitor-swift-pm` `8.6.2` 并导出 `Capacitor` 与 `Cordova` 产物。 | Xcode `App.xcodeproj` -> `capacitor-swift-pm` |
| `chat-demo/ios/App/CapApp-SPM/Sources/CapApp-SPM/CapApp-SPM.swift` | `isCapacitorApp` | `CapApp-SPM` 聚合包的最小 Swift 源码编译单元占位符。 | `CapApp-SPM` Target -> 宿主 `App` Target |

### 3.13 `tests/` — 全链路离线单测矩阵与 30 万会话 Chromium 低内存基准压测（26 Files）

| Relative Path | Core Types / Functions | Responsibility & Key Invariants | Upstream -> Downstream |
| :--- | :--- | :--- | :--- |
| `chat-demo/tests/anthropic.test.mjs` | Anthropic 官方直连 vs 兼容网关测试套件 | 验证 `isOfficialAnthropic` 精确 HTTPS 源判定、`buildAnthropicBody` 隐藏思考块剔除与 `latest_reminder` 折叠、`redirect: 'error'` 防重定向泄密、以及 `/v1` 与 `/anthropic/v1` 路径/请求头差异。 | `node --test` -> `api/anthropic.ts`, `api/client.ts`, `api/speech.ts`, `api/balance.ts` |
| `chat-demo/tests/archiveMemory.test.mjs` | 备份隐私边界与畸形压缩锚点防御测试套件 | 验证仅全量备份包含非图文档原件与 `nuwa_compactions`（单会话公开导出全部剥离）、恢复后强制 `autoCompactNeedsConsent = true`、跨会话非法 `export_path` 拒绝回滚，以及越界/兄弟分支畸形记忆锚点绝不遮蔽原始对话。 | `node --test` -> `chat/backup.ts`, `history/exportArchive.ts`, `history/toArchive.ts`, `history/toLocal.ts`, `chat/compaction.ts` |
| `chat-demo/tests/archiveOrdering.test.mjs` | 文件名碰撞隔离、重打包容错与跨锁并发导出测试套件 | 验证共享前缀/控制字符/孤立代理项附件在逆序重打包 ZIP 中无损往返、缺 `manifest.json` 或多出未登记会话立即拒绝、`navigator.locks` 保护在途导出的未缓存原件，以及增量合并（`extend`）保留手改摘要。 | `node --test` -> `chat/backup.ts`, `history/exportArchive.ts`, `history/merge.ts`, `chat/store.ts` |
| `chat-demo/tests/archiveScale.test.mjs` | ZIP64 格式安全、流式索引解析与批量导入回滚测试套件 | 覆盖 65,535 条目子进程往返、ZIP64 扩展头与 64 位数据描述符篡改拦截、Deflate 尾随膨胀字节检测、单字节分片 UTF-8 流式 JSON 解析、Unicode NFC/NFD 碰撞隔离、384 会话中途 `AbortError`/`QuotaExceededError` 零残留回滚与 18,000 节点逆序树迭代导出。 | `node --test` -> `zip64RoundTrip.mjs`, `history/zipFormat.ts`, `history/zipReader.ts`, `history/zipWriter.ts`, `history/sessionIndex.ts` |
| `chat-demo/tests/attachments.test.mjs` | 多模态附件策略、过期重传与流中止测试套件 | 验证仅 `done`/`stopped` 有效轮次重放附件、坏图精确定位绝不误删当前轮、RankAI 50MiB 文档与 `/files` 20MiB 缩图上限、`serverId` 账号作用域与 `expires_at` 隔离、预检失败保草稿零发包、410 精确单文件重传（413 禁重传）及切密钥立即中止流。 | `node --test` -> `attachments.ts`, `api/openaiFiles.ts`, `chat/requestFiles.ts`, `chat/store.ts`, `chat/drafts.ts` |
| `chat-demo/tests/authSessions.test.mjs` | RankChord 会话原子存储、单飞刷新与压缩授权测试套件 | 验证旧散键单次迁移与抗配额撕裂写、按登录代数单飞轮换刷新、登出/同 ID 重登作废所有在途旧请求、非激活凭证零回退借用，以及第三方/本地网关调用平台压缩的作用域授权与即时撤销。 | `node --test` -> `rankChordSession.ts`, `settings.ts`, `api/rankchordAccount.ts`, `api/rankaiAccount.ts`, `chat/compactionConsent.ts` |
| `chat-demo/tests/backup.test.mjs` | iCloud 自动备份门控、挂起原件兜底与原生流式 ZIP 中止测试套件 | 验证冷启动异常/空表/残缺列表/导入中绝不覆盖 iCloud 备份、Web Lock 异常后自愈、`files` 表配额溢出时内存挂起原件仍支持预览与 Web/iOS/Android 全变体导出、以及写流前图片消失时 Android 触发 `exportZipAbort`。 | `node --test` -> `chat/backup.ts`, `history/exportArchive.ts`, `chat/store.ts`, `chat/db.ts` |
| `chat-demo/tests/compaction.test.mjs` | 批量上下文压缩质量准入、熔断脱敏与 413 拆分测试套件 | 验证正收益摘要准入、部分失败仅重试缺口、并发乱序 Worker 不覆盖人工编辑、401/计费异常首败熔断且错误日志零敏感信息泄露、仅明确输入超长才二分拆分且子请求字节严格递减、以及自动压缩批次关联与缓存 Token 去重。 | `node --test` -> `chat/compaction.ts`, `chat/compactionCoordinator.ts`, `chat/sessionStore.ts`, `errorLog.ts` |
| `chat-demo/tests/compactionDocuments.test.mjs` | 压缩文档头尾摘录、1M 模式保持与关键词召回测试套件 | 验证二进制/排除文件零磁盘短路拒绝、超长 Emoji 文本与 DOCX `word/document.xml` 有界无损代理对截取、富文档保持 1M 模式、前 6 图携带预算、创作/陪伴场景识别、中英词组召回（近期已出现时抑制）及 Gemini 续写消息结构。 | `node --test` -> `chat/compaction.ts`, `chat/compactionAttachments.ts`, `chat/textExcerpt.ts`, `api/gemini.ts` |
| `chat-demo/tests/deviceRecovery.test.mjs` | 音频重采样、录音异常释放、原生朗读门控与分支隔离测试套件 | 验证非整除块流式重采样精确输出 16kHz PCM、录音器初始化失败释放麦克风与 `AudioContext`、`createUtteranceGate` 处理早于绑定的原生 TTS 事件、分支克隆封口未完思考计时器且不污染源会话、以及拖拽 `.zip` vs `.docx` 路由区分。 | `node --test` -> `speech/resample.ts`, `speech/recorder.ts`, `speech/utterance.ts`, `chat/branches.ts`, `chat/fileDrop.ts` |
| `chat-demo/tests/fixtures.mjs` | `native`, `attachment`, `conversation`, `memory` | 全测试套件公共离线沙盒基座：注入 `fake-indexeddb/auto`、断网抛错 `globalThis.fetch`、内存 `localStorage` 与 `Capacitor` 原生桥（`SessionVault` + `setStreamKeepAlive`）故障注入桩，提供消息树与压缩记忆标准构造器。 | 所有 `tests/*.test.mjs` & `zip64RoundTrip.mjs` -> `fake-indexeddb` & `@capacitor/core` |
| `chat-demo/tests/history.test.mjs` | 串行写队列、字节级附件碰撞去重与保险库墓碑测试套件 | 验证 `SessionWrites` 跨故障保留最新会话与全部附件并在合并前强刷、同尺寸不同字节附件合并时重分配 ID 或自动分叉、摘要索引损坏自愈、`SessionVault` 删除失败保留墓碑防冷启动幽灵复活、以及同源 `postMessage` 迁移桥脱敏回复。 | `node --test` -> `chat/sessionWrites.ts`, `chat/db.ts`, `history/merge.ts`, `chat/migrationBridge.ts` |
| `chat-demo/tests/historyTransactions.test.mjs` | 分享树折叠、冷启动门控与多表/跨页回滚事务测试套件 | 验证公开分享跳过 `SYSTEM`/`TOOL` 重连父子链、冷启动失败门控与恢复后排队可见性、单会话冲突整单回滚、`clearHistory` 与 `branchSession` 任意交错零残留、`replaceHistory` 失败回滚及跨标签页锁保护清理暂存表、批量停用自动压缩尾部失败全量回滚。 | `node --test` -> `history/shareSession.ts`, `history/operations.ts`, `chat/db.ts`, `chat/store.ts`, `chat/backup.ts` |
| `chat-demo/tests/manual/archive-browser.cjs` | `launch`, `verify`, `search`, `restore`, `withApp`, `run` | 300,000 会话真实浏览器离线全链路基准压测：在 96MB V8 堆上限（`CHAT_LOW=1`）下驱动无头 Chromium 验证 300k ZIP 导入、中途关闭取消零残留回滚、跨进程冷启动首屏耗时、全表逐页结构核验、末尾稀有词检索打开及 98B ZIP64 导出哈希校验。 | 手工离线基准 CLI -> `playwright-core` + `chat-demo/dist` |
| `chat-demo/tests/manual/search-browser.cjs` | `launch`, `database`, `exercise`, `run` | 300,000 会话（600,000 消息）真实浏览器离线全文检索压测：双进程隔离灌库与冷启动核验，帧级监控高频词首屏即现（不等待全表扫完）以及 24 次快速输入改词抖动期间零错配（`wrong === 0`）与零假空态（`falseEmpty === 0`）。 | 手工离线基准 CLI -> `playwright-core` + `chat-demo/dist` |
| `chat-demo/tests/modelSelectionPersistence.test.mjs` | 单键原子绑定模型切换持久化回归套件 | 验证 `setApiModel` 切换自定义网关模型时原子写回单键 JSON `API_PROFILE_KEY`（绝不写入已废弃的分散键 `chat-demo:api-model`），确保页面刷新后正确恢复最新所选模型。 | `node --test` -> `settings.ts` (`API_PROFILE_KEY`, `saveVerifiedApiKey`, `setApiModel`) |
| `chat-demo/tests/pendingMigration.test.mjs` | 原生待导入队列协调器与相册读图草稿锁测试套件 | 验证 iOS 直接回调 + `focus` + `resume` 合并为单次真实导入且提交后才清理、新包先到不误删、损坏包跨重启暂缓不阻塞旧好包、清理失败仅重试清理、旧固定路径壳字节复检，以及原生异步读图期间锁死发送且切会话/清草稿/切账号自动作废旧回调。 | `node --test` -> `chat/pendingMigration.ts`, `chat/migrationBridge.ts`, `chat/drafts.ts` |
| `chat-demo/tests/protocolRecovery.test.mjs` | 多协议流解析、用量合并、MIME 推断与安全策略测试套件 | 验证开放平台 HTTPS 授权 URL 白名单、余额单次加载防风暴、SemVer 预发布排序、Anthropic/OpenAI 用量合并与缓存扣除、`stream_options` 单次 400 协商、Gemini 音视频/HEIC 内联 MIME 推断、图片裁剪不改原消息及匿名网页工具稳定配对 ID。 | `node --test` -> `chat/requestPolicy.ts`, `api/dshAuth.ts`, `api/openai.ts`, `api/gemini.ts`, `api/parseEvent.ts` |
| `chat-demo/tests/providerSelection.test.mjs` | 多供应商认证隔离、登出休眠与草稿端点原子验证测试套件 | 验证缺失免费会话或多凭证并存时保持休眠不越权发包、兄弟标签页登出立即阻断请求并取消在途上传、编辑网关地址仅用草稿探测且配额溢出时先解绑旧密钥防跨站泄露、空地址禁回退默认网关。 | `node --test` -> `settings.ts`, `rankChordSession.ts`, `api/providerSession.ts`, `settingsDialogState.ts` |
| `chat-demo/tests/remediation.test.mjs` | 规则原文完整性、多根分享树与口头规则最新优先去重回归套件 | 验证含大量空白但全文可读的规则文档以完整原文进入静态锚定缓存（绝不缓存带省略标记截断稿）、多根分享载荷全量可见及口头规则去重只保留最新有效块。 | `node --test` -> `chat/compactionAttachments.ts`, `chat/compaction.ts`, `chat/branches.ts`, `history/shareSession.ts` |
| `chat-demo/tests/renderAndSpeech.test.mjs` | 安全渲染沙盒与云端流式语音播放生命周期测试套件 | 验证文档卡片强制 `application/octet-stream` 单叶文件名下载防 XSS、外链拦截非 HTTP(S) 与内嵌凭证 URL、KaTeX 失败共享与重试转同步、Mermaid `default-src 'none'` + Nonce 沙盒、云端语音严禁借用非激活凭证，以及 5 种流/播放结束时序精确关闭一次 `AudioContext`。 | `node --test` -> `externalLink.ts`, `chat/messageDocument.ts`, `markdown/katex.ts`, `markdown/mermaid.ts`, `speech/readAloud.ts` |
| `chat-demo/tests/resumerAuth.test.mjs` | `RG-05` / `RG-06` 令牌轮换不误杀与单键原子配置回归套件 | 验证 RankChord 例行刷新保持 `rcGeneration` 不误杀兄弟标签在途流并复用新 Token（`RG-05`），以及 `API_PROFILE_KEY` 单键原子 JSON 写入与跨标签有效重登不误退登（`RG-06`）。 | `node --test` -> `rankChordSession.ts`, `settings.ts`, `api/rankchordAccount.ts`, `api/providerSession.ts` |
| `chat-demo/tests/round2Regression.test.mjs` | 第二轮与 `RG-04/07/28/29/30` 跨标签切号、规则锚定与代理投递回归套件 | 验证兄弟标签切换 `chat-demo:auth-mode` 立即失效本页旧渠道、纯规则旧摘要去重不保留重复副本且不重放已覆盖轮次、标准 Anthropic 代理超预算 PDF 走 Files API / Base64 坏图自愈（`RG-29`）、首轮失败清理幽灵会话与孤儿附件（`RG-04`）、`primeCompactionRuleDocCache` 前置（`RG-07`）、`docTypes` 合并重映射（`RG-28`）与缓存清理（`RG-30`）。 | `node --test` -> `settings.ts`, `chat/compaction.ts`, `chat/streamReply.ts`, `chat/store.ts`, `chat/db.ts`, `history/merge.ts` |
| `chat-demo/tests/search.test.mjs` | 分页目录自愈与大规模双区间并发全文搜索测试套件 | 验证冷启动跨页摘要核对自愈（低配档页长 `<=512`）、全文搜索跳过标题命中/模板/思考块、4130 条规模按侧边栏顺序点查首屏无闪烁预览、中点切分双有界区间并发扫描与慢页自动缩窗、取消/读错双路急停及复杂 Unicode 大小写折叠命中。 | `node --test` -> `chat/db.ts` (`loadSessionSummaries`, `searchSessionIdsByContent`) |
| `chat-demo/tests/streamDelivery.test.mjs` | 流式回复有界降级守卫、坏图偏移定位与流连接释放测试套件 | 验证未发送字段报错不重发、Gemini/OpenAI 精确剥离或转换被拒字段、重传返回相同过期 `file_id` 立即终止、扣除 `latest_reminder` 与图片上限裁剪偏移后仅跳过单张历史坏图（绝不删当前轮或续写轮图片）、429/504 禁降级重试、尾随 SSE 错误保留半截文本标 `error` 及 `[DONE]` 后主动释放未关连接锁。 | `node --test` -> `chat/streamReply.ts`, `api/openai.ts`, `chat/store.ts` |
| `chat-demo/tests/zip64RoundTrip.mjs` | `consume`, `source`（独立子进程 ZIP64 校验器） | 在独立 Node 进程验证 65,534（22B EOCD）与 65,535（98B ZIP64 尾部）切换边界、`<=256KiB` 独立读取窗口（总 `slice` `< 200` 次）、无 Locator 经典 65,535 回退读取及 13 处尾部比特翻转拒绝。 | `archiveScale.test.mjs` (`execFile`) -> `history/zipFormat.ts`, `history/zipWriter.ts`, `history/zipReader.ts` |

---

## 4. 核心跨层调用链与关键工程边界速查

1. **多模态发送 -> 前置自动压缩 -> 零双计费协议降级 -> 帧合并落盘主链路**：
   - `ChatInput.tsx:send` -> `settingsDialogState.ts:ensureApiKey` -> `chat/store.ts:sendMessage`（校验 `drafts.ts:prepareDraftMessage`、追加 `[UserMessage, AssistantMessage(pending)]` 分支并调用 `clearSentDraft`） -> `chat/streamReply.ts:streamReply`。
   - **流前准备期（`preparing = true`）**：绑定 `watchActiveProvider(controller)` 与 `syncStreamKeepAlive()` -> `attachmentDelivery.ts:prepareFiles` 补齐当前渠道 `serverIdScope` 下的附件 `serverId`（失败则 `restoreUnsentDraft` 无损恢复草稿，零模型请求发出） -> 按需触发 `compactionCoordinator.ts:compactSession('auto')` 落盘阶段摘要 -> `compaction.ts:recallRelevantHistory` 执行本地 0ms IDF 专名回溯并将 `<recalled_memory>` 固化进 `reply.recalledMemory.blockText` 维持后续轮次 Prefix Cache 命中。
   - **三协议请求与流前有界自愈**：经 `reply.ts:toRequestMessages`（Anthropic + 31K/27K 迟滞 1M 通道）或 `providerMessages.ts:buildOpenAIRequestMessages` / `buildGeminiRequestMessages` 组装负载 -> `api/client.ts:streamMessage`（`redirect: 'error'` + `sse.ts:ServerSentEventDecoder`）。**仅在 `!receivedContent` 未收到首帧内容且命中 400/413/422 确定性输入拒绝时**，允许执行有界单步降级（剥离不支持的 `thinking`/`tools`/`stream_options`、切换 `deepseek-flat`/`openai-nested`/内联文件块、收紧 `imageCap`、剔除单张历史坏图或调用 `reuploadInvalidatedFiles` 重传过期 `file_id`）；一旦请求发出后断网或已产出任何 token，严禁自动重发二次计费请求。
   - **帧合并与双写持久化**：流式增量按页面可见性与 `isLowPerfDevice()` 以 `rAF` / `48ms` / 后台直刷合并更新 `useChatStore`，再结合 `useThrottleMarkdownRender`（2x/3x 提交耗时自适应节流）渲染 AST；流结束经 `reply.ts:settleReply` 投入 `sessionWrites.enqueue` 串行刷入 IDB `sessions` + `sessionSummaries` 并在 80ms 防抖后镜像至 Android `SessionVault`。
2. **30 万会话低内存流式归档导入/导出与 Capacitor 双壳协同链路**：
   - **导入**：本地文件 / 扩展同源 `postMessage` / 远程链接 `importFromLink` / 原生 `MigrationWebViewActivity` & `MigrationWebViewController` 自动导出的 `PendingMigrationExports` 队列 -> `historyOperations.run` 获取 `'nuwa-history-staging'` Web Lock -> `zipReader.ts` 256KiB 滑窗读取中央目录并按协议优先级重排 -> `importArchive.ts` 流式校验 `manifest.json`（Format v3）、`visitIndex` 逐项流式核对索引并分批写入 `*Staging` -> 事务外 `sameFileContents` 1MiB 分块比对同 ID 附件 -> 单一 `mergeStaging` 写事务内按 `planHistoryMerge` 执行 `skip / extend / fork`（`N分支·` / `D分支·`）无损合并。
   - **导出**：`backup.ts` 在 Web Lock 保护下快照 `sessionWrites` 未落盘会话，其余由 `exportArchive.ts` 逐条从 IDB 流式生成；Web/iOS 端经 `zipWriter.ts` 256KiB 分片 + 大附件 `Blob` 零拷贝直挂封装 ZIP32/ZIP64（iOS 空闲期每小时门控覆盖 iCloud `deepseek_data-latest.zip`），Android 端经 `exportZipBegin/OpenEntry/WriteChunk/CloseEntry/Finish` 直写原生 64KB 缓冲流输出至 `MediaStore.Downloads`。
