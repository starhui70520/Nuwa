# Nuwa iOS 原生客户端架构全景与全量代码地图（146 Swift Files）

本文档覆盖 `ios/` 目录下全部 **146** 个 Swift 源文件（主应用 `Nuwa`、跨进程共享模块 `Shared`、系统分享扩展 `NuwaShareExtension`、单元与集成测试 `NuwaTests`、大规模压测 `NuwaUITests` 以及跨进程崩溃恢复测试 `NuwaRecoveryUITests`），系统梳理 iOS 端的分层架构、跨进程通信边界、并发隔离拓扑、持久化与低内存保护矩阵，以及逐模块全量代码索引。

---

## 1. iOS 原生架构分层与跨进程边界

### 1.1 全局架构分层与跨进程数据流图

```mermaid
flowchart TD
    subgraph EntryLayer["应用入口与系统环境层 (App & Design)"]
        NuwaApp["NuwaApp / NuwaRootView (@main 生命周期 / UIWindow 主题同步 / 内存告警级联清理)"]
        MemoryBudget["ChatMemoryBudget (物理内存小于 5 GiB 受限设备分档)"]
        DesignSys["Design 系统 (GlassModifier Liquid Glass & Smooth 双档 / IOS15Compatibility)"]
    end

    subgraph ViewLayer["SwiftUI 声明式视图与原生排版层 (Views)"]
        OnboardingUI["OnboardingView / RankChordLoginView (多渠道引导 / 登录 / 迁移提示)"]
        ChatWorkspace["ChatView / ChatTimelineView / ChatComposerView (虚拟化时间线 / 底部液态玻璃输入栏)"]
        MarkdownTex["MarkdownMessageView / LatexRendererView / ReplyProcessView (零 WebView 流式 AST + CoreGraphics TeX)"]
        DrawerSettings["SessionDrawerView / SettingsView / RankAIBalanceView (120 行窗口化抽屉 / 账单控制台)"]
        StudioSheets["CharacterCreationSheets / CompactionCardView / ContextStatusView (角色工坊 / 信息迷雾沙盒 / 压缩卡片)"]
        MediaAurora["HoldToTalkAuroraView / InlineCameraTrayView / CameraPickerView (20Hz 极光声波 / 实时取景附件抽屉)"]
    end

    subgraph MainActorStores["@MainActor 状态编排与响应式解耦层 (Reactive Stores)"]
        ChatStoreNode["ChatStore (单驻留会话懒加载 / 30fps 自适应流式合并 / 双阶段导演编排 / 分享消费)"]
        SubChatStores["SessionListStore + LiveReplyStore + DraftStore (侧边栏快照 / 流式气泡 / 按键草稿四源解耦)"]
        SettingsStoreNode["SettingsStore (providerGeneration & rankChordGeneration 凭据代际围栏 / 视觉与语音路由)"]
        StudioStoreNode["CharacterStudioStore (角色卡 / 剧组项目 / 会话绑定 / 防历史磨损双轨记忆触发)"]
        MediaLogStores["RecentPhotosStore + SpeechMeterStore + AppLogStore + AppUpdateMonitor"]
    end

    subgraph DomainEngines["核心领域服务与后台并发引擎层 (Services)"]
        AIClientNode["AIClient + AttachmentPolicy + StreamFrameReader + StreamRecovery (Anthropic / OpenAI / Gemini 多协议 SSE 与前置自愈)"]
        CompactionNode["ContextCompaction + SponsoredCompactionWorker + MemoryRouting (分块无损压缩 / 0ms 端侧 IDF 历史召回 / Vision OCR)"]
        KnowledgeNode["KnowledgeDatabase + CharacterCreationService + DirectorTurn (亚 2ms 三层知识检索 / 角色信息迷雾 / call_character 遮罩)"]
        SpeechNode["SpeechService + SpeechCapture (云端 WAV / 原生 SFSpeechRecognizer 双路由 ASR & TTS)"]
        ArchiveNode["DeepSeekZipImporter + DeepSeekZipExporter + ArchiveImportStaging + SessionTreeMerge (ZIP64 流式编解码 / 四态树合并)"]
        AuthBillingNode["RankChordAccountService + RankChordRefreshCoordinator + RankAIBalanceService + ReplyBilling (单飞刷新 / 托管 Key 兑换)"]
    end

    subgraph BoundaryLayer["持久化落盘、安全沙箱与跨进程边界层 (Storage / WebKit / Extension)"]
        SQLiteCluster["SQLite3 三库物理隔离: sessions.sqlite3 (WAL + 触发器目录) / nuwa_search_index.sqlite3 (无内容 FTS4) / knowledge.sqlite (无内容 FTS4)"]
        KeychainNode["KeychainStore + CredentialVault (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly 原子双令牌与渠道档案)"]
        LocalFS["Application Support (files / character_avatars / stream_checkpoints / NuwaImport 暂存池) & iCloud Ubiquity 快照"]
        NativeWebNode["NativeWeb WKWebView: PlatformAuthViewController (.nonPersistent PKCE OAuth) & MigrationWebViewController (512KB 背压 blob 落盘)"]
        AppGroupInbox["App Group (group.com.rankchord.nuwa / ShareInbox / handoff.json 上限 2 MiB + nuwa://share 深链)"]
        ShareExtNode["独立扩展进程 NuwaShareExtension / ShareViewController (~120MB Jetsam 限制 / 流式拷贝与 ImageIO 降采样)"]
    end

    NuwaApp --> MemoryBudget
    NuwaApp --> DesignSys
    NuwaApp --> OnboardingUI
    NuwaApp --> ChatWorkspace
    DesignSys --> ChatWorkspace

    OnboardingUI --> SettingsStoreNode
    ChatWorkspace --> MarkdownTex
    ChatWorkspace --> DrawerSettings
    ChatWorkspace --> StudioSheets
    ChatWorkspace --> MediaAurora

    ChatWorkspace --> ChatStoreNode
    ChatWorkspace --> SubChatStores
    DrawerSettings --> SubChatStores
    DrawerSettings --> SettingsStoreNode
    StudioSheets --> StudioStoreNode
    MediaAurora --> MediaLogStores

    ChatStoreNode --> SubChatStores
    ChatStoreNode --> StudioStoreNode
    ChatStoreNode --> AIClientNode
    ChatStoreNode --> CompactionNode
    ChatStoreNode --> ArchiveNode
    StudioStoreNode --> KnowledgeNode
    DrawerSettings --> AuthBillingNode
    ChatWorkspace --> SpeechNode
    SettingsStoreNode --> AuthBillingNode

    AIClientNode --> LocalFS
    CompactionNode --> AIClientNode
    KnowledgeNode --> SQLiteCluster
    KnowledgeNode --> LocalFS
    ChatStoreNode --> SQLiteCluster
    ArchiveNode --> LocalFS
    ArchiveNode --> SQLiteCluster
    AuthBillingNode --> KeychainNode
    SettingsStoreNode --> KeychainNode

    DrawerSettings --> NativeWebNode
    OnboardingUI --> NativeWebNode
    NativeWebNode --> ArchiveNode
    NativeWebNode --> SettingsStoreNode

    ShareExtNode --> AppGroupInbox
    AppGroupInbox --> ChatStoreNode
```

### 1.2 核心架构设计原则

1. **多源 `@Published` 响应式高频解耦（零按键掉帧与零全树重绘）**：
   - **输入解耦（`DraftStore`）**：底部输入栏逐字键入与相册/文档预上传状态仅读写 `DraftStore.drafts[sessionKey]`（辅以行内重编辑组件局部 `@State`），绝不触发 `ChatView`、虚拟化消息时间线或侧边栏重计算。
   - **流式输出解耦（`LiveReplyStore`）**：SSE Token 增量先进入内存缓冲，按设备档位以 `30~72ms` 自适应节拍合并刷新至 `LiveReplyStore.message`；结合 `MarkdownMessageView` 的稳定前缀 AST 缓存与 `ReplyProcessView` 的 `144pt` 高度锁定实时思考预览，消除长文流式输出时的布局抖动。
   - **30 万会话目录解耦（`SessionListStore`）**：侧边栏抽屉仅消费不可变版本化快照 `SessionDrawerSnapshot`（以 `(listRevision, studioRevision)` 联合定界）与 `SessionSearchSnapshot`，按 `120` 行增量分页渲染。
   - **20Hz 语音波形解耦（`SpeechMeterStore`）**：长按说话期间 `20Hz` 分贝采样与 `1Hz` 计时仅发布至 `SpeechMeterStore`，由 `HoldToTalkAuroraView` 独立订阅，不污染主会话视图树。
2. **双代际令牌围栏（`providerGeneration` & `rankChordGeneration`）**：
   - `SettingsStore` 在每次切换服务商、修改 Base URL/API Key、登录或退出账号时单调递增 `providerGeneration`（`UUID`）与 `rankChordGeneration`（`UInt64`）。
   - 所有跨异步挂起点的在途请求——包括 `StreamRequestScope`（流式回答与计费归属）、`DraftStore`（预上传队列与语音转写票据）、`SpeechCaptureSession`（长按录音上传）、`CharacterCardImporter`（单次授权 AI 视觉识卡）、`SponsoredCompactionWorker`（后台压缩任务）与 `RankChordRefreshCoordinator`（401 令牌刷新与套餐兑换）——在落盘或回写 UI 前均强制复核代际令牌，彻底阻断 `A -> B -> A` 跨账号串写与旧响应覆盖新状态。
3. **单驻留按需懒加载（Single-Resident Session Hydration）**：
   - 冷启动仅从 `sessions.sqlite3` 的 `session_catalog` 表批量解码轻量目录项（`hasLoadedMessages == false`），300,000 会话规模下无需反序列化任何消息正文。
   - 用户切换至目标会话时，`ChatStore.loadActiveSessionIfNeeded()` 按需加载该会话完整分支树并写入有界 `timelineCache`（受限设备上限 `2` 个、常规设备 `3` 个），同时通过 `evictCleanNonActiveSessions()` 将已落盘的非活跃历史会话卸载回 `metadataOnly` 形态。
4. **宿主单元测试零副作用隔离（`NuwaApp.isUnitTestHost`）**：
   - XCTest 注入宿主进程启动时，`NuwaApp` 检测到测试环境即挂载纯空白 `Color.clear` 场景，严禁启动在线 Store、自动检查更新、账号签到同步或消费 App Group `ShareInbox`，确保单元测试具备 100% 确定性沙箱边界。

---

## 2. 并发隔离、存储落盘与低内存保护矩阵

### 2.1 并发隔离拓扑矩阵（`@MainActor` vs 后台串行/限流队列 vs 锁保护域）

iOS 客户端遵循“**UI 状态单源主线程串行化、重度磁盘/编解码后台有界化、跨线程同步临界区无挂起锁化**”的三层并发模型：

| 隔离域层级 | 核心组件 / 队列标识 | 并发原语与 QoS | 职责边界与线程安全不变量 |
| :--- | :--- | :--- | :--- |
| **`@MainActor` 主线程状态层** | `ChatStore`, `SessionListStore`, `LiveReplyStore`, `DraftStore`, `SettingsStore`, `CharacterStudioStore`, `SpeechService`, `SpeechMeterStore`, `RecentPhotosStore`, `AppLogStore`, `AppUpdateMonitor`, `CharacterCardImporter`, `ExportPresenter`, `RankChordRefreshCoordinator` | `@MainActor` 隔离类 + 结构化 `Task` 句柄管理 | 所有 `@Published` UI 状态唯一合法读写域；`RankChordRefreshCoordinator` 在 `@MainActor` 上按 `(generation, refreshToken)` 复用在途刷新 `Task` 实现单飞（Single-Flight）合并，仅在 400/401/403 终端鉴权拒绝时清理登录态，网络抖动/5xx 保留本地令牌。 |
| **会话持久化串行队列** | `ChatStore.persistenceQueue` (`com.rankchord.nuwa.persistence`) | 串行 `DispatchQueue` (`.utility`) | 串行化冷启动历史加载、会话按需水合、8 字节修订号增量保存、流中检查点强制刷盘（`forcedDirtyIDs`）与归档导入批量提交，严禁主线程直接阻塞等待重度 SQLite 写盘。 |
| **大规模目录快照队列** | `SessionListStore.syncQueue` (`com.rankchord.nuwa.sessionListSync`) | 串行 `DispatchQueue` (`.userInitiated`) | 当会话总数 `> 512` 时，自动将目录排序、时间分桶（置顶/今天/昨天/7天/30天/年月）与项目分组偏移计算卸载至后台，完成后校验修订号回跳主线程发布。 |
| **全文检索写队列与中断门控** | `SearchIndexStore.writeQueue` (`com.rankchord.nuwa.search.index.write`) + `SearchCancellationToken` | 串行 `DispatchQueue` (`.utility`) + `NSLock` + `sqlite3_interrupt` | 后台事务化增量构建无内容 FTS4 索引（任一单行失败整批回滚含时间戳）；用户输入新搜索词时在 `180ms` 防抖窗口外通过 `SearchCancellationToken` 直接触发 `sqlite3_interrupt` 终止旧查询。 |
| **角色工坊 I/O 队列** | `CharacterStudioStore.ioQueue` (`com.rankchord.nuwa.studio.io`) | 串行 `DispatchQueue` (`.userInitiated`) | 严格按写事务在 `ioQueue` 上的提交顺序回推 UI 快照；维护 `removedSessionIds` 墓碑集合拦截已删会话的延迟绑定回写。 |
| **网页迁移流式写盘队列** | `MigrationBlobStreamWriter.ioQueue` (`com.rankchord.nuwa.migration.blob`) | 串行 `DispatchQueue` (`.utility`) | 将 WebView JS 桥传入的 `512 KiB` Base64 分片按 `64 KiB` 子块包裹在 `autoreleasepool` 中流式解码写盘，每块落盘确认后才回调 `__dsappResumeBlob` 释放背压。 |
| **受限并发缩略图解码池** | `AttachmentStore.thumbnailDecodeQueue` (`com.rankchord.nuwa.thumbnailDecode`) | `OperationQueue` (`.utility`, 并发上限 `2` 或 `4`) + `CancellableDecodeGate` | 限制并发 `ImageIO` 缩略图解码线程数（受限设备 `2`、常规设备 `4`）；通过 `NSLock` 保护的 `CancellableDecodeGate` 桥接 Swift `Task` 取消与 `Operation.cancel()`，保证 `CheckedContinuation` 精确恢复一次。 |
| **分块压缩有界并发池** | `ChatStore.compactSession` + `SponsoredCompactionWorker` | `openingAnchorBarrier` + 最大 `3` 并发 `Task` | 当待压缩块数 `> 3` 时，强制先串行跑完首块（开篇人设/世界观规则锚点）生成 `previousSummaries`，随后才放开最多 `3` 并发 Worker 并行摘要，落盘前经 `ContextCompaction.canCommit` 做乐观并发校验。 |
| **实时相机控制队列** | `InlineCameraTrayView.sessionQueue` (`com.rankchord.nuwa.inlineCameraQueue`) | 串行 `DispatchQueue` (`.userInitiated`) | 隔离 `AVCaptureSession.startRunning()` / `stopRunning()` 硬件阻塞调用，防止展开内联附件托盘时卡死主线程手势动画。 |
| **无挂起同步锁保护域** | `LockedState<Value>`, `ChatHistoryPersistence`, `KnowledgeDatabase`, `AvatarFiles`, `StreamRequestScope` | `Foundation.NSLock` | 在不可引入 `async` 挂起点的同步跨线程边界提供微秒级互斥保护：包括 SQLite 连接句柄互斥、`AvatarFiles` 在途暂存头像防并发 GC 误删集合、以及 `StreamRequestScope` 已发送规范化请求体防 `A->B->A` 振荡重放集合。 |

### 2.2 存储落盘架构与跨进程事务一致性矩阵

| 存储介质 / 边界 | 物理路径 / 标识符 | 核心配置与落盘格式 | 事务一致性、安全性与生命周期不变量 |
| :--- | :--- | :--- | :--- |
| **主会话数据库 (`ChatHistoryPersistence`)** | `Application Support/Nuwa/sessions.sqlite3` | `PRAGMA journal_mode = WAL`；`busy_timeout = 5000ms`；包含 `sessions`、`session_catalog`、`history_cleanup` 三表 | 1. **触发器目录缓存**：`sessions` 上的 `AFTER INSERT/UPDATE/DELETE` 触发器自动失效对应 `session_catalog` 行，冷启动通过 `json_remove` 仅补齐缺失行的无消息元数据，单行损坏跳过并可从原 `payload` 抢救。<br>2. **两阶段附件删除日志**：删除会话时在同一 `BEGIN IMMEDIATE` 事务内删 `sessions` 行并写 `history_cleanup` 清单；提交后扫描全库无损坏且合并当前存活草稿引用集 `preserving`，仅清理无引用 `.typeRegular` 常规文件（拒绝对软链或子目录递归删除）。<br>3. **检查点修订隔离**：流式输出每 `1.5~3s` 通过 `forcedDirtyIDs` 刷写崩溃保护快照，但刻意不推进 `savedRevisions`，确保流正常结束时的最终提交永不被跳过。 |
| **物理隔离全文检索库 (`SearchIndexStore`)** | `Application Support/Nuwa/nuwa_search_index.sqlite3` | `PRAGMA journal_mode = WAL`；`synchronous = NORMAL`；`cache_size = -8000`；**无内容 FTS4** `search_fts USING fts4(tokens, content="", tokenize=simple, order=desc)` | 1. **零正文冗余存储**：`content=""` 无内容倒排表仅存 `SearchTokenizer` 生成的 CJK 单字 + 二元词组（Bigram）及 ASCII 归一化词元，杜绝双份存储百兆小说正文。<br>2. **软删除与原子批次**：`search_docs` 通过部分唯一索引 `WHERE active = 1` 管理文档生命周期；独立库文件损坏可随时安全重建而不伤及 `sessions.sqlite3`；跳转命中时支持零全会话 `JSONDecoder` 的流式片段提取。 |
| **角色与世界书知识库 (`KnowledgeDatabase`)** | `Application Support/Nuwa/knowledge.sqlite` | `PRAGMA journal_mode = WAL`；`busy_timeout = 5000ms`；`KnowledgeWriteTransaction` RAII `BEGIN IMMEDIATE`；**无内容 FTS4** `knowledge_fts USING fts4(tokens, content="", tokenize=simple, order=desc)` | 1. **越权篡改防护**：`KnowledgeWriteTransaction.requireOwner` 在写事务内强制核验记忆与世界书条目的所属角色/项目归属，所有文本绑定强制 `SQLITE_TRANSIENT` 并检查 `sqlite3_total_changes` 与延迟外键约束，异常确定性 `ROLLBACK`。<br>2. **`< 2ms` 三层检索与信息迷雾**：Tier 1 常驻规则与最新 8 条状态槽位 -> Tier 2 关键词精确触发与 1-Hop 关联扩展 -> Tier 3 `knowledge_fts` 召回（上限 96 条）+ 平滑本地 IDF 重排；全程经 `WorldbookEntry.isVisibleToCharacter` 物理拦截 `.directorOnly` 与未授权角色设定。 |
| **钥匙串安全凭据库 (`KeychainStore` / `CredentialVault`)** | Keychain Service: `com.rankchord.nuwa.credentials` | `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (`ThisDeviceOnly`)；v2 原子 JSON 信封（`ProviderProfile` & 双旋转令牌 `RankChordSession`） | 1. **防跨设备泄露与后台续流兼顾**：`AfterFirstUnlockThisDeviceOnly` 确保设备重启首次解锁后，后台保活（`beginNetworkKeepAlive`）网络流仍能读取凭据，同时严格禁止凭据随 iCloud Keychain 或备份迁移至其他设备。<br>2. **瞬时锁屏与损坏防护**：`KeychainStore.readResult` 严格区分 `errSecItemNotFound` 与保护数据暂不可读（`.unavailable`），锁屏态冷启动绝不误抹 `authMode` 踢回引导页；v2 原子记录损坏时严格失败闭合，严禁复活旧版遗留单键。 |
| **App Group 跨进程收件箱 (`NuwaShareGroup`)** | App Group: `group.com.rankchord.nuwa` -> `ShareInbox/<36位UUID>/` | `handoff.json`（硬上限 `<= 2 MiB`）+ 同级常规附件文件；深链 `nuwa://share?token=<UUID>` | **六阶段交接生命周期**：<br>① 扩展启动分配 36 字符 UUID 目录并异步清扫 `> 3600s`（1 小时）陈旧项；<br>② 扩展在 `~120MB` Jetsam 预算内优先走 `fileURL` / `loadFileRepresentation` 流式拷贝（普通文件 `<= 64 MiB`、归档包 `<= 512 MiB`），非 PNG/非超长图经 `ImageIO` 降采样至 `<= 3072px`，`> 64 KiB` 文本溢写为独立 `.txt`；<br>③ 原子写入 `handoff.json`；<br>④ 经响应者链唤起宿主 `nuwa://share`（若被系统拦截，宿主下次回前台 `scenePhase == .active` 自动巡检兜底）；<br>⑤ 宿主 `NuwaShareGroup.handoff` 校验无路径分隔符、无软链、无大小写重名后按 `.import` / `.chat` / `.ask` 分发；<br>⑥ 成功消费后调用 `removeHandoff` 物理移除暂存目录。 |
| **归档磁盘暂存与流式检查点 (`ArchiveImportStaging` & `StreamCheckpoint`)** | `Application Support/Nuwa/NuwaImport-<UUID>/` & `stream_checkpoints/` | 顺序记录文件 `records`（带 CRC32 切片偏移）+ SHA-256 去重 `images/`；原子 JSON 流式检查点 | 1. **百万消息低内存导入**：`DeepSeekZipImporter` 解压期间将完整会话刷入 `ArchiveImportStaging` 磁盘池，主线程仅传递轻量 `metadataOnly`；发布图片前经 `withJournaledFiles` 预写清理日志，四阶段任一点断电重启均可无损收敛且不误伤同名既有文件。<br>2. **网页导出文件保护**：`MigrationBlobStreamWriter` 对落盘临时 ZIP 强制设置 `NSFileProtectionCompleteUnlessOpen` 与 `isExcludedFromBackup = true`。 |

### 2.3 低内存保护与资源配额分档矩阵（`ChatMemoryBudget.isConstrainedDevice`）

iOS 端在 `NuwaApp.swift` 中通过 `ChatMemoryBudget.isConstrainedDevice`（判定条件：`ProcessInfo.processInfo.physicalMemory < 5 * 1024 * 1024 * 1024`，覆盖 `<= 4GB RAM` 的 iPhone SE / 基础款 iPad 等受限内存机型，对应跨端架构中的 `isLowMemoryDevice` 低内存保护策略）在编译与运行时实施全链路内存削峰：

> **关于多模态图片与附件配额的精确代码边界**：在跨端低内存设计（如 `isLowMemoryDevice` 12 图预算模型）基础上，iOS 端针对 4GB 统一内存设备的 Jetsam 阈值做了更细粒度的协议级与采集级收紧——**OpenAI / Gemini 单次请求内联图片上限（`AIClient.maxOpenAIInlineImages`）在受限设备上收紧至 `8` 张（标准设备 `16` 张）**；压缩摘要本地文本提取单文件上限为 **`12 MiB`**（`AttachmentStore.swift:454`）；群像导演流式前置自愈最大重试上限为 **`12` 次**（`DirectorTurn.swift:60`）；跨压缩区间保留参考规则图上限为 **`6` 张 + `4` 份规则文档**；系统相册单次多选上限为 **`9` 张**（后台串行逐张 `autoreleasepool` 归一化，杜绝 9 张原图同时驻留 RAM）；单草稿总附件上限为 **`50` 个**；已上传远端 `file_id` 的 Anthropic/DeepSeek 引用图片初始上限为 `600` 并随服务端 `tooManyImages` 报错单调下调 `imageCap`。

| 资源维度 / 子系统 | 受限内存设备 (`isConstrainedDevice == true`, `< 5 GiB` RAM) | 标准 / 旗舰设备 (`isConstrainedDevice == false`, `>= 5 GiB` RAM) | 关键实现位置与防 OOM 机制说明 |
| :--- | :--- | :--- | :--- |
| **单请求内联图片配额 (`maxOpenAIInlineImages`)** | **`8` 张**（自近向远扣减预算） | **`16` 张**（Gemini 另受 `18 MiB` 总内联预算约束） | `AIClient.swift:1533`；`> 512 KiB` JSON 请求体与 Multipart 上传一律溢写临时文件走 `httpBodyStream` 流式发送。 |
| **默认视觉渲染档位 (`NuwaVisualTier`)** | **`.smooth`**（零离屏高斯模糊、关闭时间线软边缘遮罩、24fps 思考星光） | **`.visual`**（iOS 26 原生 Liquid Glass / Material 毛玻璃 + 渐进模糊） | `GlassModifier.swift:151`、`SettingsStore.swift:277`（低电量模式或“降低透明度”开启时亦自动降级 `.smooth`）。 |
| **会话时间线驻留缓存 (`maxCachedTimelines`)** | **`2` 个会话**（切换会话立即将干净旧会话卸载为 `metadataOnly`） | **`3` 个会话** | `ChatStore.swift:385`；300,000 会话冷启动仅驻留目录摘要。 |
| **SQLite 目录冷启动解码并发 (`CatalogConcurrency`)** | **`.serial`**（单工串行分批解码，抑制峰值临时堆） | **`.paired`**（双线程并行分批解码，`>= 2` 核启用） | `ChatHistoryPersistence.swift:42-45`。 |
| **流式 UI 刷新节拍 (`LiveReplyStore` 帧间隔 / 最小步长)** | **`42 ~ 72 ms`**（约 14~24fps），最小推进步长 `6` 字符 | **`30 ~ 48 ms`**（约 21~33fps），最小推进步长 `3` 字符 | `ChatStore.swift:2112, 2168-2172`；随生成长度动态放宽间隔，降低主线程排版功耗。 |
| **附件缩略图缓存 (`AttachmentStore.thumbnailCache`)** | **`40` 张 / `8 MiB`**，解码队列最多 **`2` 并发** | **`120` 张 / `32 MiB`**，解码队列最多 **`4` 并发** | `AttachmentStore.swift:77-88`；全程使用 `CGImageSourceCreateThumbnailAtIndex` 禁止全尺寸位图解码。 |
| **大图灯箱与内联相机尺寸上限** | 灯箱 **`2048 px`**；内联相机上传 **`2048 px`** / 预览 **`1080 px`**；系统相机 **`3072 px`**；近期相册缩略图 **`168 px`** | 灯箱 **`3072 px`**；内联相机上传 **`2560 px`** / 预览 **`1440 px`**；系统相机 **`4096 px`**；近期相册缩略图 **`216 px`** | `AttachmentStore.swift:267`、`InlineCameraTrayView.swift:396-397`、`CameraPickerView.swift:43`、`RecentPhotosStore.swift:101`。 |
| **ZIP 单条目解压硬上限 (防压缩炸弹)** | **`160 MiB`**（超限立即中止流式 Inflate） | **`320 MiB`**（v3 归档总附件预算 `8 GiB`） | `DeepSeekZipImporter.swift:687`。 |
| **Markdown / 代码高亮 / 角标气泡缓存** | AST **`80` 条 (`2 MiB`)**；代码块 **`192` 条 (`512 KiB`)**；角标 **`32` 条 (`1 MiB`)** | AST **`220` 条 (`8 MiB`)**；代码块 **`512` 条 (`2 MiB`)**；角标 **`128` 条 (`4 MiB`)** | `MarkdownMessageView.swift:61-69, 903-904`。 |
| **LaTeX 公式排版缓存 & Token 估算缓存** | 块级公式 **`64` 条 (`1 MiB`)** / 行内 **`128` 条 (`256 KiB`)**；Token 缓存 **`2048` 条** | 块级公式 **`256` 条 (`4 MiB`)** / 行内 **`384` 条 (`1 MiB`)**；Token 缓存 **`4096` 条** | `LatexRendererView.swift:127-135`、`ContextCompaction.swift:251`。 |
| **系统内存告警级联泄洪 (`didReceiveMemoryWarning`)** | 收到 `UIApplication.didReceiveMemoryWarningNotification` 时，`NuwaRootView` 立即同步清空：① 附件缩略图 `NSCache` ② Markdown AST 与语法高亮缓存 ③ LaTeX 公式缓存 ④ 上下文 Token 估算缓存 ⑤ `URLCache.shared` 响应缓存 ⑥ `ChatStore.handleMemoryWarning()` 卸载全部非活跃已加载会话与多余时间线缓存。 | 同左（全机型统一响应系统级内存压力通知） | `NuwaApp.swift:87-94`。 |

---

## 3. 全量 146 个 Swift 文件逐模块完整代码地图

> **完整性校验说明**：以下 10 个一级模块分组（其中 `Services/` 按领域细分为 6 个子表）精确收录 `shard-05_files.txt`（45 个）、`shard-06_files.txt`（65 个）与 `shard-07_files.txt`（36 个）中的全部 **146 / 146** 个 Swift 文件，无遗漏、无重复。

### 3.1 `App & Shared` — 应用入口与跨进程共享协议（2 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/NuwaApp.swift` | `ChatMemoryBudget`, `NuwaRootView`, `NuwaApp`, `NuwaWindowStyleApplier` | `@main` 应用入口与全局生命周期编排器；定义 `< 5 GiB` RAM 受限内存判定；监听 `scenePhase`、内存警告、`onOpenURL` 与凭据代际变更；`isUnitTestHost` 下挂载 `Color.clear` 隔离单测副作用；在 `@MainActor` 递归同步所有 `UIWindow` 明暗模式。 | iOS Scene -> `ChatStore`, `SettingsStore`, `SpeechService`, `AppUpdateMonitor`, `RankChordAccountService` |
| `ios/Shared/NuwaShareGroup.swift` | `NuwaShareGroup`, `ActionMode`, `HandoffManifest`, `handoff(forToken:in:)`, `cleanupStaleInboxEntries` | 主应用与 `NuwaShareExtension` 共用的 App Group (`group.com.rankchord.nuwa`) `ShareInbox` 交接契约；强制 36 字符 UUID 令牌、`handoff.json <= 2 MiB`、常规文件属性校验，严禁路径分隔符、符号链接与大小写重名文件。 | `ShareViewController` -> `ChatStore.handleIncomingURL` / `consumePendingAppGroupShares` |

### 3.2 `Models/` — 领域模型与只读视图投影（3 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Models/CharacterCreationModels.swift` | `CharacterAvatarPreset`, `CharacterMemoryEntry`, `CharacterCard`, `LoreActivationMode`, `LoreVisibilityScope`, `WorldbookEntry`, `CreationGroup`, `SessionCreationBinding`, `CharacterInvocationRecord`, `KnowledgeRetrievalResult`, `StudioPackagePayload`, `ImportedCharacterDraft` | 角色工坊、世界书与群像剧场全套 `Sendable` 领域模型；`WorldbookEntry.isVisibleToCharacter` 强制隔离 `.directorOnly` 与未授权角色机密；`CharacterMemoryEntry.isMutableStateCategory` 区分只读事件与可覆写状态槽位。 | `CharacterStudioStore`, `CharacterCreationService`, `KnowledgeDatabase` -> 工坊与聊天视图 |
| `ios/Nuwa/Models/ChatModels.swift` | `ApiProtocol`, `AccountBalance`, `RankChordAccountUser`, `FileAttachment`, `DraftEntry`, `ReplyBlock`, `CompactionSpan`, `MessageTokenUsage`, `ChatMessage`, `ChatSession`, `NuwaBackupArchive` | 聊天核心模型与有向无环分支消息树（`rootMessageId` / `parentId` / `selectedChildId`）；解码时自动将遗留 `.streaming`/`.pending` 收敛为 `.stopped`；`MessageTokenUsage.measuredInput` 严格保持单次窗口测量值而不被双阶段累加污染。 | `ChatStore`, `ChatHistoryPersistence`, `AIClient`, `ContextCompaction` -> 全局聊天 UI |
| `ios/Nuwa/Models/ReplyPresentation.swift` | `ReplyPresentation`, `Search`, `Page`, `Step`, `convertInlineNumericCitations` | 将 `ChatMessage.blocks` 投影为只读思考/检索步骤流与带引用角标正文（对齐 Web `view.ts`）；按 `toolUseId` 原位配对乱序工具结果；裸 `[N]` 转 `[citation:N]` 时严格跳过代码围栏、行内反引号、数组下标与 Markdown 链接。 | `ChatMessage` -> `ChatTimelineView`, `ReplyProcessView`, `MarkdownMessageView`, TTS 朗读 |

### 3.3 `Design/` — 视觉设计系统与跨版本兼容层（3 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Design/GlassModifier.swift` | `Color.nuwa*`, `NuwaFont`, `NuwaTactileButtonStyle`, `NuwaGlassModifier`, `NuwaPillSurfaceModifier`, `NuwaGlassGroup`, `ProgressiveEdgeBlur` | 定义跨端对齐的动态明暗语义色板、随 `nuwaFontScale` 缩放的字阶、零 Combine 分配触感缩放按钮，以及 `.visual`（iOS 26 Liquid Glass / Material）与 `.smooth`（零离屏模糊）双档自适应玻璃表面。 | `NuwaRootView` 环境注入 -> 全局视图组件 |
| `ios/Nuwa/Design/IOS15Compatibility.swift` | `NuwaLegacyGrid`, `NuwaLegacyGridCell`, `nuwaOnChange`, `NuwaUnevenRoundedRectangle`, `NuwaLegacyMultilineTextField`, `NuwaLegacyPhotoPicker` | iOS 15–26 跨代 API 兼容封装；`UITextView` 封装保护中文拼音 `markedTextRange` 预编辑态并以 `lastDrivenFocus` 阻断焦点乒乓；`PHPicker` 在后台 `autoreleasepool` 中逐张串行流式降采样照片防 4GB 设备 OOM。 | `ChatComposerView`, `MarkdownMessageView`, `CharacterCreationSheets` -> `AttachmentStore`, `PhotoSelection` |
| `ios/Nuwa/Design/TextInputPrompt.swift` | `View.nuwaTextPrompt` | 单行文本输入确认弹窗修饰器；iOS 16+ 使用原生 `alert` 内嵌 `TextField`，iOS 15 自动降级为带取消/确认工具栏的 `NavigationView` + `Form` Sheet。 | 会话重命名 / 快捷输入交互 -> SwiftUI Alert / Sheet |

### 3.4 `NativeWeb/` — 原生 WebKit OAuth 授权与一键历史迁移（3 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/NativeWeb/MigrationWebViewController.swift` | `WeakMigrationScriptMessageHandler`, `MigrationWebViewController` | DeepSeek 网页端一键导出迁移控制器；支持清会话换号、DOM 自动巡检点击导出、拦截 `blob:` URL 按 `512 KiB` 分片背压流式落盘、以及 `WKDownload` 断点续传（最多 3 次）与 ZIP 魔数校验；使用弱引用 ScriptHandler 打破循环引用。 | `DeepSeekMigrationSheet` -> `MigrationPolicy`, `MigrationBlobStreamWriter` -> `ChatStore` |
| `ios/Nuwa/NativeWeb/NativeWebSheets.swift` | `DeepSeekAuthSheet`, `MigrationLaunchOptions`, `DeepSeekMigrationSheet` | OAuth 登录与一键迁移控制器的 SwiftUI `UIViewControllerRepresentable` 包装器；在 `dismantleUIViewController` 中强制触发 `handleExternalDismissIfNeeded()`，确保用户手势下拉关闭 Sheet 时及时销毁 WebKit 进程并回调取消。 | `OnboardingView`, `SettingsView` -> `PlatformAuthViewController`, `MigrationWebViewController` |
| `ios/Nuwa/NativeWeb/PlatformAuthViewController.swift` | `PlatformAuthViewController`, `startPkceInit`, `exchange`, `postPlatform` | DeepSeek 开放平台 PKCE (S256) OAuth 控制器；强制使用 `.nonPersistent()` 隔离站点数据，拦截 `http://127.0.0.1:<随机端口>/oauth/callback` 校验唯一 `state`/`code` 后换取 API Token，中途取消时异步通知服务端 `auth_cancel`。 | `DeepSeekAuthSheet` -> `AuthPresentation`, `AppLogStore` |

### 3.5 `NuwaShareExtension/` — 系统分享扩展独立进程（1 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/NuwaShareExtension/ShareViewController.swift` | `ShareViewController`, `ShareModeChooserView`, `extractProviders`, `downsampleSharedImageIfNeeded` | iOS 系统分享扩展主控制器；在 `~120MB` 扩展 Jetsam 内存红线内优先按 `fileURL`/文件流拷贝附件（普通文件 `<= 64 MiB`、归档 `<= 512 MiB`），用 `ImageIO` 降采样非 PNG/非超长图至 `<= 3072px`，`> 64 KiB` 文本溢写为 `.txt`；支持 Siri 快捷意图直达与 ZIP/JSON“对话 / 导入”双选面板。 | 系统 `NSExtensionContext` -> `NuwaShareGroup` (`ShareInbox`) -> `nuwa://share` 唤起宿主应用 |

### 3.6 `Services/` — 核心业务服务层（共 77 个文件，按 6 大子域分组）

#### 3.6.1 Networking & Streaming（多协议传输、流式帧解析与前置自愈，10 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Services/AIClient.swift` | `AIStreamEvent`, `AIClientError`, `AIClient`, `StreamParams`, `streamChat`, `uploadFile`, `fetchBalance`, `contextRounds` | 统一多协议 AI 传输引擎（Anthropic/DeepSeek Messages、OpenAI 兼容、Google Gemini 原生 SSE）；300s 单帧空闲 / 3600s 总超时；按 `providerScope` 隔离远端 `file_id`；`> 512 KiB` JSON 请求体与 Multipart 上传全走磁盘文件流避免内存翻倍。 | `ChatStore`, `DraftStore`, `CharacterCreationService`, `SponsoredCompactionWorker` -> 上游模型端点 |
| `ios/Nuwa/Services/AIClient+AttachmentDelivery.swift` | `AIClient.uploadStoredFile`, `prepareDraft`, `validateCurrentTurn`, `buildCurrentAnthropicTurn`, `buildOpenAIUserTurn`, `buildGeminiUserParts` | 多协议附件预上传与多模态请求块序列化扩展；当轮附件严格失败闭合（保草稿），历史不可达附件降级统计 `.historyAttachmentsOmitted`；控制 Gemini `18 MiB` 内联预算与 OpenAI `8 / 16` 张内联图配额。 | `ChatStore`, `AIClient.streamChat` -> `AttachmentPolicy`, `AttachmentStore` |
| `ios/Nuwa/Services/AttachmentPolicy.swift` | `AttachmentDeliveryError`, `AttachmentPolicy`, `AttachmentRequestContext`, `AttachmentUploadKey`, `AttachmentRecovery` | 分渠道附件字节配额（验证通过的 `api.rankai.rankchord.com` HTTPS 常规文档放宽至 `50 MiB`，视觉展开上限 `20 MiB`）、明确拒收归因（仅明确拒收才允许恢复草稿）与 `AttachmentUploadKey` 四元组精确 `serverId` 回写。 | `ChatStore`, `DraftStore`, `AIClient` -> `AttachmentStore` |
| `ios/Nuwa/Services/HistoryImageRejection.swift` | `HistoryImageRejection`, `resolve`, `eligible` | 解析 Anthropic/DeepSeek HTTP 400/422 图像报错中的唯一 `messages[mi].content[bi]` 坐标（计入 `latest_reminder` 与文档块偏移），严格区分当轮坏图（退回草稿）与单次请求内自动剥离的唯一历史坏图。 | `AIClient.streamAnthropic`, `DirectorAttempt` -> `AttachmentDeliveryError`, `StreamRecovery` |
| `ios/Nuwa/Services/ProviderRouting.swift` | `ProviderEndpoint`, `ProviderKeyDraft`, `ProviderRouting` (`baseURL`, `endpoint`, `isOfficialDeepSeekBaseURL`, `isOfficialRankAIBaseURL`) | 服务商协议路由与规范化 URL 解析器；防 URL `userinfo` 域名欺骗；将未验证的自定义 Key 编辑草稿 `ProviderKeyDraft` 绑定至 `(api, baseURL, providerGeneration)` 防跨协议误复用。 | `SettingsStore`, `AIClient`, `MemoryRouting`, `OnboardingView`, `SettingsView` -> `ApiProtocol` |
| `ios/Nuwa/Services/ReplyStreamState.swift` | `ReplyStreamState` (`apply(_:)`, `message(id:timestamp:model:stopped:)`, `recoverableMessage`) | 纯值类型 SSE 增量归约器（Reducer）：按序累积正文、深度思考块、联网搜索查询/结果、网页阅读状态、Token 账单与 `billingSource`，生成可渲染快照与可恢复检查点消息。 | `ChatStore`, `StreamCheckpoint`, `StreamRecovery` -> `ChatModels` |
| `ios/Nuwa/Services/StreamCheckpoint.swift` | `StreamCheckpoint`, `StreamCheckpointStore` (`overlay`) | 抗进程强杀的流式磁盘检查点原子读写器；支持在流式保存期间叠加置顶/重命名等会话元数据变更而不回退已流出的思考与正文内容。 | `ChatStore`, `StreamRecovery` -> `FileManager`, `ReplyStreamState` |
| `ios/Nuwa/Services/StreamFrameReader.swift` | `StreamFrameLimitError`, `StreamFrameReader` | 带单帧硬字节上限的增量 UTF-8 行/SSE 帧累积器，防止恶意或异常上游返回无换行符超长流撑爆客户端内存，并统一识别异常 `finish_reason`。 | `AIClient` -> `URLSession.AsyncBytes` |
| `ios/Nuwa/Services/StreamRecovery.swift` | `StreamRecovery` | 流式传输前置自愈预算与冷启动检查点对账协调器：仅在实际发出请求、尚未产出任何可见输出且重试预算充足时允许降级重试；启动时将未提交的残留检查点收敛为 `stopped` 消息。 | `ChatStore`, `DirectorAttempt`, `PublicationRecoveryTestScene` -> `StreamCheckpointStore` |
| `ios/Nuwa/Services/StreamRequestScope.swift` | `StreamRequestScope` | 请求级不可变围栏与规范化请求体去重作用域：捕获发送瞬间的会话/消息/凭据代际，维护临时流文件清理生命周期，并阻止多步降级重试发生 `A -> B -> A` 相同 JSON 请求体死循环重放。 | `ChatStore`, `AIClient`, `DirectorAttempt` -> `SettingsStore` |

#### 3.6.2 Store, Drafts & History（核心状态源、SQLite 持久化、FTS4 搜索、归档导入导出与迁移，24 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Services/ChatStore.swift` | `SessionListStore`, `LiveReplyStore`, `ChatStore` | 聊天核心主状态源：编排单驻留会话懒加载、30fps 自适应流式显示队列、每 1.5~3s 流中检查点、后台保活、自动/手动分块压缩、四态分支树合并导入、App Group 分享消费、iCloud 自动快照与双阶段群像导演回合。 | `NuwaRootView`, `ChatView` -> 全部聊天、持久化、压缩、工坊与网络服务 |
| `ios/Nuwa/Services/DraftStore.swift` | `PhotoSelection`, `DraftStore` | 按会话隔离的 `@MainActor` 输入草稿与预上传管理器；异步读文件前同步 `beginFileRead` 锁住发送防漏发附件；一次性语音输入票据防跨会话串写；支持按 `sourcePhotoAssetId` 联动移除同源切片。 | `ChatStore`, `ChatComposerView` -> `AttachmentStore`, `AttachmentPolicy`, `AIClient.uploadFile` |
| `ios/Nuwa/Services/AttachmentStore.swift` | `AttachmentStore`, `AttachmentThumbnail`, `normalizeImageForUpload`, `thumbnail`, `readTextForCompaction` | 本地聊天附件存储（`Application Support/Nuwa/files`）、`ImageIO` 流式 JPEG 转码与 `<= 4096px` 缩放、受限并发（`2 / 4`）可取消 `NSCache` 缩略图解码队列，以及供上下文压缩读取的 `<= 12 MiB` 文本/`.docx` 头尾有界提取。 | `ChatStore`, `DraftStore`, `AIClient`, `ContextCompaction`, 消息气泡 -> `ImageIO`, `DeepSeekZipImporter` |
| `ios/Nuwa/Services/ChatHistoryPersistence.swift` | `ChatHistoryPersistence`, `SearchTokenizer`, `SearchCancellationToken`, `SearchIndexStore` | 双 SQLite WAL 持久化引擎：主库 `sessions.sqlite3`（含 `session_catalog` 失效触发器、`history_cleanup` 两阶段文件删除日志与 8B 修订号增量落盘）与物理隔离检索库 `nuwa_search_index.sqlite3`（无内容 FTS4 倒排索引 + CJK 二元分词 + 零全量解码跳读）。 | `ChatStore` -> SQLite3 C API, `SessionCatalogDecoder`, `HistoryRecord` |
| `ios/Nuwa/Services/HistoryCleanup.swift` | `HistoryCleanup`, `removeFiles(in:preserving:)` | 待清理会话与本地附件清单模型；重放清理时仅删除目标目录下一级、不在大小写不敏感 `preserving` 保护集中且确认为 `.typeRegular` 的常规文件，绝不跟随软链或清空目录。 | `ChatHistoryPersistence`, `ChatStore.retryHistoryCleanup` -> `FileManager` |
| `ios/Nuwa/Services/HistoryRecord.swift` | `HistoryRecord` | 会话 SQLite JSON 编码包装器：在保持旧版整秒 ISO-8601 字段向后兼容的同时，通过 `nuwaPreciseDates` 扩展字典无损持久化毫秒级亚秒时间戳（读取时校验整秒一致才采纳小数位）。 | `ChatHistoryPersistence`, `ArchiveImportStaging` -> `ChatSession` |
| `ios/Nuwa/Services/LegacyConversation.swift` | `LegacyConversation`, `LegacyConversationEntry`, `LegacyAttachmentDecoder` | SQLite 化之前的早期 `UserDefaults` / `sessions.json` 历史记录与附件数组容错解码器，单条损坏附件自动跳过而不丢弃整条历史消息。 | `ChatHistoryPersistence` 旧版迁移 -> `ChatModels` |
| `ios/Nuwa/Services/SessionCatalogDecoder.swift` | `SessionCatalogRow`, `SessionCatalogDecoder` | 高吞吐 SQLite `session_catalog` 元数据快速解码器：支持 UTF-8 字节扫描快路径与 Codable 回退，按设备内存分档使用 `.serial` 或 `.paired` 批量恢复目录并防御跨行 ID 错位。 | `ChatHistoryPersistence`, `SessionListStore` -> `SessionDrawerSnapshot` |
| `ios/Nuwa/Services/SessionDrawerSnapshot.swift` | `SessionRowBucket`, `SessionDrawerSnapshot` (`Revision`, `ProjectRows`, `prepare`) | 以 `(listRevision, studioRevision)` 定界的不可变侧边栏索引快照：零结构体复制地将 30 万目录切分为普通时间分桶偏移、各创作项目内按 `updatedAt` 排序的偏移及角色最近直聊会话指针。 | `SessionListStore`, `SessionDrawerView` -> `SessionCreationBinding` |
| `ios/Nuwa/Services/SessionSearchSnapshot.swift` | `SessionSearchHit`, `SessionSearchSnapshot` (`build`, `rows(in:)`, `hit(for:)`) | 带修订号校验的全文与标题搜索结果快照，支持快速字节扫描标题匹配（对齐 `SearchTokenizer` 语义）、正文命中优先排序、时间分桶分页及 UTF-16 高亮区间定位。 | `SessionListStore`, `SessionDrawerView` -> `SearchIndexStore` |
| `ios/Nuwa/Services/SessionTransferService.swift` | `NuwaShareTypes`, `NuwaSingleSessionPayload`, `NuwaNearbyTransferActivity`, `SessionTransferService` | 单会话 `.nuwasession` / JSON 打包分享与 AirDrop / iOS 17+ 隔空投送（`UIActivityItemsConfiguration`）服务，支持附件内联水合与防冲突会话/消息 UUID 重映射。 | `ChatView`, `SessionDrawerView`, `SettingsView` -> `ChatModels`, UIKit Share Sheet |
| `ios/Nuwa/Services/SessionTreeMerge.swift` | `SessionTreeMerge` (`compare`, `merge`) | 确定性有向分支消息树四态比较与合并算法（相等/本地领先/导入严格扩展/双侧分叉）：增量导入备份时保留本地既有 UUID、本地编辑、记忆排除标记与压缩锚点，分叉时安全拆分为兄弟会话。 | `ChatStore.mergeSessions`, `DeepSeekZipImporter` -> `ChatSession` |
| `ios/Nuwa/Services/ArchiveAttachments.swift` | `ArchiveAttachments` (`path(for:session:used:)`, `normalizedPath`, `validateRegularFile`) | Nuwa v3 归档包内 `chat_sessions/<id>_files/` 路径规范化与安全守卫；导出文件名做 NFC 归一化并截断至 `<= 205` UTF-8 字节；总附件预算 `8 GiB`，严防路径穿越与软链夹带。 | `DeepSeekZipExporter`, `DeepSeekZipImporter`, `ArchiveImportStaging` -> `FileManager` |
| `ios/Nuwa/Services/ArchiveImportStaging.swift` | `ArchiveImportBatch`, `ArchiveImportStaging`, `Prepared`, `withJournaledFiles` | 归档导入顺序磁盘暂存池（`NuwaImport-<UUID>/records` + CRC32 偏移表 + `images/`）与预写日志四阶段原子文件发布器；冷启动自动清扫未关联的中断暂存工作区。 | `DeepSeekZipImporter`, `ChatStore.commitImportedSessions` -> `ChatHistoryPersistence` |
| `ios/Nuwa/Services/ArchiveZipDirectory.swift` | `ArchiveZipDirectory` (`Bounds`, `EntrySizes`, `bounds`, `entrySizes`, `footer`) | 单卷经典 ZIP 与 ZIP64 中央目录定位、扩展字段（`0x0001`）按序边界解析与尾部 EOCD/ZIP64 Locator 生成器；兼容超过 65,535 条目的 16-bit 计数回绕并拒绝多卷或有符号溢出畸形包。 | `DeepSeekZipImporter`, `DeepSeekZipExporter` -> ZIP 二进制流 |
| `ios/Nuwa/Services/DeepSeekZipExporter.swift` | `DeepSeekZipExporter` (`exportSessionsToZipFile`, `writeIcloudSnapshotFile`) | 流式 v3 ZIP 归档导出器：`manifest.json` 置首、非递归父优先消息拓扑编号（防万级长链递归爆栈）、旁路磁盘 `ScratchStream` 缓冲中央目录、同目录 `rename` 原子替换发布及 iCloud 自动备份快照写出；明确区分公开分享包与 `includePrivateData` 完整私密备份。 | `ChatStore`, `SettingsView` -> `ArchiveAttachments`, `ArchiveMemory`, `ArchiveZipDirectory`, `CloudBackupPolicy` |
| `ios/Nuwa/Services/DeepSeekZipImporter.swift` | `DeepSeekZipError`, `DeepSeekZipImporter` (`probeArchiveData`, `prepareArchive`, `extractFilesForChat`, `archiveSessionID`) | 跨端（Android/Harmony/iOS/Web/DeepSeek 官方）ZIP 与 JSON 归档导入引擎：魔数识别 HTML 错误页/RAR/7z/包裹 ZIP、支持截断归档本地头抢救、单条目 `160 / 320 MiB` 解压上限 + CRC32 校验、SHA-256 附件去重、跨端确定性外部会话 UUID 派生及遗留 `mapping` 图环路消除。 | `ChatStore`, `AttachmentStore`, `ShareLinkImporter` -> `ArchiveZipDirectory`, `ArchiveImportStaging`, `ArchiveMemory` |
| `ios/Nuwa/Services/ShareLinkImporter.swift` | `ShareLinkImportError`, `ShareLinkImportResult`, `ShareLinkImporter` | DeepSeek 分享口令/链接（`chat.deepseek.com/share/...`）与官方导出下载直链解析导入器，提取 SSR/Next.js 会话负载或流式下载临时 ZIP 转交归档导入器。 | `ChatStore`, `SettingsView` -> `URLSession`, `DeepSeekZipImporter` |
| `ios/Nuwa/Services/MigrationBlobStreamWriter.swift` | `MigrationBlobWriteError`, `MigrationBlobStreamWriter` (`prepareFile`, `appendBase64Chunk`, `isValidZipArchive`) | WebView 一键迁移专用 Base64 流式落盘器（`64 KiB` `autoreleasepool` 子块解码、`NSFileProtectionCompleteUnlessOpen`、`isExcludedFromBackup = true`），校验 ZIP 魔数并防止未完成流覆盖已成功归档。 | `MigrationWebViewController` -> `MigrationPolicy`, `FileManager` |
| `ios/Nuwa/Services/MigrationPolicy.swift` | `WebLinkPolicy`, `MigrationPolicy`, `MigrationTransfer` | WebView 导航与外链安全白名单策略（限制 `https://*.deepseek.com:443`、主帧 JS 桥与 `blob:` 同源校验，聊天外链拦截 `file://` 与内部深链）及单飞分片背压确认状态机（`8 GiB` 总上限、`512 KiB` 分片、`8 MiB` 单消息）。 | `MigrationWebViewController`, `MarkdownMessageView`, `ReplyProcessView`, `DirectorEvidence` -> `MigrationBlobStreamWriter` |
| `ios/Nuwa/Services/CloudBackupPolicy.swift` | `CloudBackupPolicy` (`configuredContainer`, `container`, `resolve`) | 校验 `Info.plist` 中已展开的 `iCloud.*` 容器标识符与系统 `ubiquityIdentityToken` 登录态，在后台线程安全解析 iCloud Ubiquity 备份根目录（严禁主线程阻塞 IPC）。 | `DeepSeekZipExporter`, `SettingsView` -> `FileManager` Ubiquity API |
| `ios/Nuwa/Services/TurnContext.swift` | `TurnContext` | 单轮对话瞬态上下文提醒组装器：按 Token 预算注入本地时间戳、可选用户地理位置提示（`LocationCatalog`）、活跃角色人设、唤醒的历史记忆切片与触发的世界书设定，保证全协议仅精确注入一次。 | `ChatStore`, `AIClient` -> `LocationCatalog`, `KnowledgeRetrievalResult` |
| `ios/Nuwa/Services/PublicationRecoveryTestScene.swift` | `PublicationRecoveryTestScene` | 受启动参数门控的离线发布崩溃恢复测试场景，驱动 `ArchiveImportStaging.withJournaledFiles` 在四个精确检查点暂停并输出状态无障碍标记供 `PublicationRelaunchUITests` 跨进程核验。 | 测试启动钩子 -> `ArchiveImportStaging`, `ChatHistoryPersistence` |
| `ios/Nuwa/Services/ScaleHistoryFixture.swift` | `ScaleHistoryFixture` | 大规模历史基准测试数据生成器（支持构建 `300,000` 会话稀疏 `300k` / 密集 `600k` 消息 SQLite 目录与 FTS4 索引），供 `ScaleHistoryUITests` 验证冷重开、分页与正文跳读延迟。 | `-NUWA_SCALE_RUN` 启动钩子 -> `ChatHistoryPersistence` |

#### 3.6.3 Compaction & Memory（无损分块上下文压缩、0ms 端侧 IDF 召回与赞助压缩工作流，6 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Services/ContextCompaction.swift` | `ContextCompaction`, `ContextStats`, `projectContextItems`, `selectAutoCompactionTargets`, `buildSessionHandoffText`, `recallRelevantHistory` | 1:1 对齐 `compaction.ts` 的无损上下文压缩与记忆引擎：UTF-8 字节级 CJK 加权 Token 估算、分支感知的活跃跨度解析、跨区间规则文档（`<= 4`）与参考图（`<= 6`，保护开篇规则图）留存、`32K <-> 1M` 长窗口回滞切换、`36K` 字接力草稿生成及 `0ms` 端侧平滑 IDF 历史原文唤醒。 | `ChatStore`, `AIClient`, `ContextStatusView`, `CompactionCardView` -> `CompactionRules`, `CompactionValidation` |
| `ios/Nuwa/Services/CompactionRules.swift` | `CompactionRules`, `RecallIndex`, `excerpt`, `balancedCount`, `imageText` | 压缩确定性规则集：按 `Character` 边界前 7 后 3 保留文末结论摘录、防尾部碎块均衡切分（如 50 轮拆为 `[36, 6]` + 8 轮保护尾）、文学创作/情感陪伴文风中性提示词检测、经单独授权的 Apple `Vision` 端侧离线图片 OCR，以及整词/短语召回匹配器。 | `ContextCompaction`, `AttachmentStore`, `SponsoredCompactionWorker` -> Apple `Vision` |
| `ios/Nuwa/Services/CompactionValidation.swift` | `CompactionRejection`, `CompactionRequestLimit`, `CompactionRetryState`, `CompactionRecovery`, `ContextCompaction.validateSummary`, `canCommit` | 压缩摘要质量与并发门禁：强制校验模型正常 `stop`/`end_turn` 结束、剥离 `<think>` 与 `KEYWORDS` 后非空且包装后 `wrapped < original` 实现正净节省；维护持久化 `UUID` 断点重试状态；执行修订号乐观并发校验及 HTTP 413 折半拆分（`.resize`）/ 5xx 暂停队列 / 401-403 熔断分流。 | `ChatStore.compactSession`, `SponsoredCompactionWorker`, `AIClient` -> `ContextCompaction` |
| `ios/Nuwa/Services/ArchiveMemory.swift` | `ArchiveMemory` (`restore`, `encode`, `merge`) | Nuwa v3 归档内压缩跨度（`nuwa_compactions`）的十进制线序号锚点编解码与同分支拓扑校验；单条损坏或跨分支跨度独立丢弃不影响会话导入；导入的 `nuwa_auto_compact` 存入 `archiveAutoCompact` 绝不擅自开启本机自动压缩。 | `DeepSeekZipImporter`, `DeepSeekZipExporter`, `SessionTreeMerge` -> `ChatSession` |
| `ios/Nuwa/Services/MemoryRouting.swift` | `CompactionCredential`, `MemoryRouting` (`compactionCredential`, `allowsAutomaticCharacterMemory`) | 压缩与自动角色记忆提炼的隐私授权路由器：严格隔离外部赞助压缩授权、图片离线 OCR 注入授权与角色自动记忆提炼授权，任何渠道或账号切换时强制重置未绑定的外部记忆传输许可。 | `ChatStore`, `SponsoredCompactionWorker`, `CharacterStudioStore`, `SettingsView` -> `ProviderRouting`, `SettingsStore` |
| `ios/Nuwa/Services/SponsoredCompactionWorker.swift` | `SponsoredCompactionWorker` | 平台赞助/自定义渠道分块压缩执行器：在对半拆分与剥离 `previousSummaries` 重试时通过 `CompactionRequestLimit` 在发包前强制校验序列化 JSON 字节数严格单调递减（`< parentBytes`），并对发包前/收包后撤销权限即时返回 `.cancelled`。 | `ChatStore.compactSession` -> `MemoryRouting`, `CompactionValidation`, `AIClient` |

#### 3.6.4 Character Studio & Worldbook（角色工坊、三层本地知识库、信息迷雾与群像导演编排，13 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Services/CharacterStudioStore.swift` | `CharacterStudioStore` | 独立于 `ChatStore` 的 `@MainActor` 角色工坊状态源；通过串行 `ioQueue` 驱动写库与顺序发布；`bindingsAvailable` 故障安全标志防止表读取失败把项目会话误降级为普通白板聊天；`removedSessionIds` 墓碑拦截已删会话绑定复活。 | `NuwaApp`, `ChatStore`, `CharacterCreationSheets`, `SessionDrawerView` -> `KnowledgeDatabase`, `AvatarFiles`, `CharacterCreationService` |
| `ios/Nuwa/Services/CharacterCreationService.swift` | `CharacterLLMConfig`, `CharacterCreationService`, `splitStreamingCharacterBubbles`, `invokeCharacterDialogue`, `receiveDirectorResponse`, `extractNewCharacterMemories` | 角色对话与群像导演核心服务：构建角色/导演 System Prompt、保护代码围栏的微信式多气泡流式切分、实时遮罩 `<call_character>` XML 标签并截断幻觉后缀（上限 4 次调用）、视角隔离的子角色演绎调用，以及防历史磨损双轨记忆提炼（硬性拦截对只读 `事件`/`偏好` 的覆写，可变 `状态` 按 `slotKey` 去重更新）。 | `ChatStore`, `CharacterStudioStore`, `CharacterCardImporter` -> `KnowledgeDatabase`, `AIClient` |
| `ios/Nuwa/Services/DirectorTurn.swift` | `DirectorContext`, `DirectorAttempt`, `DirectorEvidence` | 群像导演双阶段回合编排辅助器：`DirectorContext.dialogue` 仅提取该角色在当前可见分支上的最近 4 次已完成演绎记录（防跨角色串戏）；`DirectorAttempt` 封装输出前自愈降级并在次轮合成切换非思考模型且继承收缩后的 `imageCap`；`DirectorEvidence` 聚合最多 8 条安全检索信源传入合成阶段。 | `ChatStore.executeCreationDirectorTurn`, `CharacterCreationService` -> `StreamRecovery`, `WebLinkPolicy` |
| `ios/Nuwa/Services/KnowledgeDatabase.swift` | `KnowledgeDatabase` (`retrieveKnowledge`, `importStudioPackage`, `saveCharacterEdit`, `upsertCharacterMemories`, `loadAllSessionBindings`, `reclaimAvatars`) | 线程安全（`NSLock` + WAL）SQLite 角色工坊存储与 `< 2ms` 三层本地知识检索引擎（常驻规则 + 关键词/1-Hop 联想 + 无内容 FTS4 倒排索引与本地平滑 IDF 重排）；在检索入口执行角色级信息迷雾过滤并记录 `blockedSecretTitles` 供沙盒审计；维护按项目公平窗口防大项目饿死小项目。 | `CharacterStudioStore`, `ChatStore` -> SQLite3 C API, `KnowledgeWriteTransaction`, `StudioImportPlan` |
| `ios/Nuwa/Services/KnowledgeWriteTransaction.swift` | `KnowledgeSQLValue`, `KnowledgeEntryKind`, `KnowledgeOwnerConflictError`, `KnowledgeWriteError`, `KnowledgeWriteTransaction` | `KnowledgeDatabase` 专用 RAII `BEGIN IMMEDIATE` 写事务封装：强制 `SQLITE_TRANSIENT` 绑定、`requireOwner` 跨角色/跨项目越权覆写拦截、受影响行数校验及异常自动回滚。 | `KnowledgeDatabase` -> SQLite3 C API |
| `ios/Nuwa/Services/AvatarFiles.swift` | `AvatarFiles` (`name`, `stageJPEG`, `relinquish`, `reclaim`) | 角色自定义头像（严格限定白名单格式 `avatar_<UUID>.jpg`）原子暂存与引用计数垃圾回收；使用 `LockedState<Set<String>>` 保护尚未提交入库的在途头像，且同时扫描角色卡与历史 `CharacterInvocationRecord` 引用，严禁跟随外部路径或软链。 | `CharacterStudioStore`, `KnowledgeDatabase`, `CharacterCardImporter` -> `Application Support/Nuwa/character_avatars` |
| `ios/Nuwa/Services/CharacterCardImageCodec.swift` | `CharacterCardImageCodec` (`extractPngCardJson`, `parseCharxBytes`, `parseCharacterCardJson`, `parseAiVisionCardJson`, `inflateZlibBounded`) | SillyTavern V1/V2/V3 PNG（跳过 `IDAT` 像素块以 O(1) 内存扫描 `tEXt`/`zTXt`/`iTXt`，有界解压 `<= 4 MiB`，`ccv3` 优先于 `chara`）、`.charx` ZIP V3、JSON 角色卡与内嵌世界书编解码器，以及单次授权 AI 视觉识卡解析器。 | `CharacterCardSource`, `ChatStore`, `CharacterCreationService`, `StudioPackageCodec` -> `ImportedCharacterDraft` |
| `ios/Nuwa/Services/CharacterCardImporter.swift` | `CharacterCardImporter` (`EditorState`, `Confirmation`, `select`, `approve`) | `@MainActor` 角色卡导入与隐私计费确认状态机：离线 JSON/内嵌元数据卡零网络直导；纯图片必须先展示披露渠道、Origin（不含个人路径/文件名）与模型名的单次确认框，审批与上传全程绑定凭据代际与编辑器快照，取消或失效时立即清理临时文件与暂存头像。 | `CharacterCreationSheets` -> `CharacterCardSource`, `CharacterCreationService`, `CharacterStudioStore` |
| `ios/Nuwa/Services/CharacterCardSource.swift` | `CharacterCardSource` (`read`, `inspect`) | 离线角色卡源文件嗅探与图像净化器：当 PNG/图片不含酒馆元数据时，强制使用 `ImageIO` 将第 0 帧重绘为纯净 PNG 字节流，彻底剥离容器尾部夹带数据、EXIF GPS 隐私信息与原始文件名。 | `CharacterCardImporter` -> `CharacterCardImageCodec`, `ImageIO` |
| `ios/Nuwa/Services/StudioDrafts.swift` | `CharacterCardEditorState`, `StudioLoreDraft`, `StudioMemoryDraft`, `StudioProjectDraft`, `StudioSubmission` | 工坊表单幂等提交与乐观并发票据跟踪器：拦截连击重复保存，并在异步 SQLite 写库返回时校验用户是否已在编辑框内继续修改了关键词、角色或设定正文，防止迟到回调清空用户新输入。 | `CharacterCreationSheets` -> `CharacterCreationModels` |
| `ios/Nuwa/Services/StudioImportPlan.swift` | `StudioImportConflictError`, `StudioImportPlan` (`init`, `localEdit`) | 工坊资产包导入冲突消解与重映射规划器：支持定向导入项目（`overrideGroupId`）时为碰撞角色、记忆、世界书及 `allowedCharacterIds` 派生全新 ID 并剥离外部不可信 `avatarUri`，全量备份冲突时自动分叉保留私有剧组，本地编辑严格校验既有归属。 | `KnowledgeDatabase` -> `StudioPackagePayload` |
| `ios/Nuwa/Services/StudioPackageCodec.swift` | `StudioPackageCodec` | Nuwa Studio 全量资产备份包、单项目世界书包与酒馆角色卡 JSON 的统一序列化/反序列化编解码器（严格校验包结构，拒绝将普通聊天历史备份误识别为工坊包）。 | `CharacterStudioStore`, `KnowledgeDatabase`, `CharacterCreationSheets` -> `StudioPackagePayload` |
| `ios/Nuwa/Services/StudioScaleFixture.swift` | `StudioScaleFixture` | `-NUWA_STUDIO_LAB` 门控的角色工坊超大规模基准夹具：在 `300,000` 会话库上注入 `32` 个创作项目与 `270,000` 条会话角色绑定（`240k` 项目会话 + `30k` 角色直聊），验证 `SessionDrawerSnapshot` O(1) 窗口切片与内存上界。 | `-NUWA_STUDIO_LAB` 启动钩子 -> `KnowledgeDatabase`, `LockedState` |

#### 3.6.5 Auth, Billing & Keychain（钥匙串凭据库、多渠道状态机、RankChord 单飞刷新与计费中心，9 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Services/SettingsStore.swift` | `AuthMode`, `ThemePreference`, `VisualEffectMode`, `TtsVoiceOption`, `SpeechEngineOption`, `AccountBalanceInfo`, `SettingsStore` | `@MainActor` 全局配置与多渠道凭据中枢：协调 `UserDefaults` 偏好与 `CredentialVault` 钥匙串机密，维护 `providerGeneration` 与 `rankChordGeneration` 代际令牌、字号缩放、低内存自适应视觉档位及带代际校验的余额刷新。 | 全局视图与服务 -> `CredentialVault`, `ProviderSelection`, `ProviderRouting` |
| `ios/Nuwa/Services/KeychainStore.swift` | `KeychainStoreError`, `KeychainStore` (`read`, `readResult`, `write`, `writeChecked`, `delete`, `clearAll`) | iOS `Security.framework` 钥匙串底层封装（`com.rankchord.nuwa.credentials`）；统一强制 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，并通过 `readResult` 区分确认不存在（`.itemNotFound`）与设备锁屏暂不可读等系统错误。 | `CredentialVault`, `SettingsStore` -> `Security.framework` |
| `ios/Nuwa/Services/CredentialVault.swift` | `ProviderProfile`, `RankChordSession`, `CredentialVault` | 多渠道配置档案与 RankChord 旋转双令牌（Access + Refresh）原子钥匙串存取器：写失败全量回滚内存与偏好；v2 合并记录损坏不可读时严格失败闭合，禁止回退读取旧版遗留单键防幽灵凭据复活。 | `SettingsStore`, `RankChordAccountService` -> `KeychainStore` |
| `ios/Nuwa/Services/ProviderSelection.swift` | `ProviderCredentialReader`, `ProviderChannelState`, `ProviderSelection` (`restore`, `selectSaved`, `hasKey`) | 多渠道凭据启动恢复与显式切换状态机：任一渠道退出登录或 401 刷新被拒时严格收敛至未激活态，绝不静默自动切换至已保存的其它渠道；模糊遗留配置安全迁移至 `.unselected` 等待用户明确选择。 | `SettingsStore` -> `CredentialVault`, `ProviderRouting` |
| `ios/Nuwa/Services/DeepSeekBrowserSession.swift` | `AuthPresentation`, `DeepSeekBrowserSession` | DeepSeek OAuth 登录页“视图已呈现 + 浏览器清理/UA 就绪”双条件乱序汇合单次触发门控器，以及退出账号时彻底清除 DeepSeek 域名 `HTTPCookieStorage` 与 `WKWebsiteDataStore` 残留会话的工具。 | `PlatformAuthViewController`, `SettingsStore` -> `WebKit`, `MigrationPolicy` |
| `ios/Nuwa/Services/RankChordAccountService.swift` | `RankChordApiError`, `RankChordMfaChallenge`, `RankChordAccountService` (`sendEmailOtp`, `verifyEmailOtp`, `loginWithPassword`, `verifyMfa`, `withValidAccessToken`, `exchangeManagedRankAIKey`, `runDailyCheckin`, `uploadAvatar`) | RankChord 统一账号认证与生命周期服务：支持邮箱验证码、密码 + TOTP/邮箱 2FA 登录、兑换个人托管 `rk-...` RankAI 密钥、按北京时间自然日节流的每日签到领券及 `<= 512px` 头像裁剪上传，所有写回前强制校验 `rankChordGeneration` 且绝不污染自定义渠道余额。 | `RankChordLoginView`, `OnboardingView`, `SettingsView`, `NuwaRootView` -> `RankChordRefreshCoordinator`, `SettingsStore` |
| `ios/Nuwa/Services/RankChordRefreshCoordinator.swift` | `RankChordRefreshOutcome`, `RankChordRefreshAction`, `RankChordRefreshFailureAction`, `RankChordRefreshCoordinator` | `@MainActor` 单飞令牌刷新协调器：将同代际同 `refreshToken` 的并发 `POST /api/v1/auth/refresh` 请求合并为单一网络调用；严格区分终端鉴权拒绝（400/401/403 清除当前个人会话）与瞬态网络/5xx 故障（保留会话稍后重试）。 | `RankChordAccountService` -> `SettingsStore` |
| `ios/Nuwa/Services/RankAIBalanceService.swift` | `RankAIWallet`, `RankAISubscription`, `RankAIJournalEntry`, `RankAIInvocationPage`, `RankAIModelPrice`, `RankAIBalanceService` | RankAI 账单与钱包 REST 客户端（余额总览、套餐订阅、兑换码核销、超额自动转按量开关、账单流水、游标分页调用明细、模型单价表与 PDF 对账单下载）；支持同账号透明 401 刷新重试，严禁跨账号重放兑换请求。 | `RankAIBalanceView`, `SettingsStore` -> `RankChordAccountService`, `URLSession` |
| `ios/Nuwa/Services/ReplyBilling.swift` | `ReplyBillingPeriod`, `ReplyBillingModelTier`, `ReplyBillingEstimate`, `ReplyBilling` (`resolvePeriod`, `estimate`, `estimateForMessage`) | 端侧单条回复人民币费用估算引擎（对齐 Web/Android 计费表）：按消息时间戳解析北京时间忙时（`08:30–00:30` UTC+8）与闲时费率、Flash/Pro 模型档位、缓存命中/未命中/输出分项金额、RankAI 免费徽章及 1M 上下文占用比。 | `ChatTimelineView`, `ReplyBillingSheetView` -> `ChatMessage`, `SettingsStore` |

#### 3.6.6 Speech, Media, Diagnostics & Utilities（双引擎语音、相机相册、脱敏诊断、版本更新与通用基建，15 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Services/SpeechService.swift` | `SpeechMeterStore`, `SpeechService` (`speak`, `stopSpeaking`, `startRecording`, `finishRecording`, `cancelRecording`) | 双路由 TTS 朗读与长按 ASR 语音输入引擎：仅在官方兼容 DeepSeek API Key 下启用云端 `/audio/speech` 与 16kHz 单声道 WAV `/audio/transcriptions`，其余路由走 iOS 原生 `AVSpeechSynthesizer` 与 `SFSpeechRecognizer`；将 20Hz 音量电平隔离至 `SpeechMeterStore`。 | `NuwaRootView`, `ChatView`, `ChatComposerView`, `HoldToTalkAuroraView` -> `AVFoundation`, `Speech.framework`, `SpeechCapture` |
| `ios/Nuwa/Services/SpeechCapture.swift` | `SpeechRoute`, `SpeechCapture`, `SpeechTranscription`, `CloudAudioCaptureState` | 代际围栏保护的语音采集与转写会话令牌：绑定单次长按录音至 `(id, route, providerGeneration)`，确保录音或云端识别途中切换渠道/取消操作时安全丢弃陈旧结果，并在重启录音 Tap 时物理隔离新旧 PCM 缓冲区。 | `SpeechService` -> `SettingsStore`, `ProviderRouting` |
| `ios/Nuwa/Services/CameraCapture.swift` | `CameraCapture`, `CameraSendIntent` | 相机快门串行曝光状态机（过滤迟到曝光回调，确保单次快门仅终态结算一次）与预览直发意图守卫（严格绑定会话、渠道代际、草稿文本与刚拍照片 `sourcePhotoAssetId`，中途任何变更立即降级为仅保留草稿取消自动直发）。 | `InlineCameraTrayView`, `ChatView` -> `DraftStore`, `ChatStore` |
| `ios/Nuwa/Services/RecentPhotosStore.swift` | `RecentPhotoAsset`, `RecentPhotosStore` (`loadRecentPhotos`, `purgeThumbnails`, `loadFullImageData`) | `@MainActor` PhotoKit 近期相册数据源：后台拉取最新 24 张图片（规避每次耗时 0.5~2s 的 `PHAssetResource` XPC 阻塞），经 `ThumbnailBatch` 35ms 微批合并刷新缩略图，并在导出原图时用 `NSLock` + 布尔守卫保证 `CheckedContinuation` 单次恢复。 | `InlineCameraTrayView`, `ChatComposerView` -> `Photos.framework`, `ThumbnailBatch`, `AttachmentStore` |
| `ios/Nuwa/Services/ThumbnailBatch.swift` | `ThumbnailBatch` | 泛型代数隔离微批缓冲器（`restart` / `enqueue` / `drain`）：将高频涌入的异步缩略图按 35ms 窗口合并发布，并在面板关闭重启代数时确保旧批次定时器无法刷入已重开的视图。 | `RecentPhotosStore` -> SwiftUI `@Published` 缩略图字典 |
| `ios/Nuwa/Services/AppLogStore.swift` | `AppLogLevel`, `AppLogEntry`, `AppDeviceInfo`, `AppLogStore` | `@MainActor` 端侧环形诊断日志（硬上限 `150` 条）与反馈工单上报服务：正则扫描前先做长度截断防超长堆栈阻塞主线程，自动脱敏 `sk-*`/`chd_*`/`rk-*`/`Bearer`/`apiKey`/`dshToken`，并以 `400ms` 防抖落盘。 | 全局模块异常上报、`FeedbackReportView` -> `UserDefaults`, `dl.rankchord.com/api/reports` |
| `ios/Nuwa/Services/ClientDiagnostics.swift` | `ClientDiagnostics` (`request`, `failure`) | 零用户隐私请求与故障分类编码器：仅输出协议路由枚举、HTTP 状态码与有界附件计数，从类型层面杜绝提示词、文件名、响应正文或密钥进入诊断日志。 | `ChatStore`, `AIClient`, `DraftStore`, `MigrationWebViewController` -> `AppLogStore` |
| `ios/Nuwa/Services/AppUpdateService.swift` | `AppUpdateResult`, `AppUpdateMonitor`, `AppUpdateService` | App Store 官方版本更新检查与前后台节流监控器（冷启动检查、回前台 10 分钟节流、后台 30 分钟静默轮询仅写缓存不打断对话、“稍后再说”同版本 6 小时免打扰）。 | `NuwaRootView`, `SettingsView` -> `StorefrontLookup`, StoreKit `Storefront` |
| `ios/Nuwa/Services/StorefrontLookup.swift` | `StorefrontSemver`, `StorefrontLookup` (`country`, `url`) | App Store `Storefront` 三字母国家码到 ISO 两字母区域码映射与 iTunes Lookup URL 构造器（Storefront 优先、系统 Locale 回退，未知区域绝不硬编码默认国家参数）及语义化版本号比较器。 | `AppUpdateService` -> Apple iTunes Lookup API |
| `ios/Nuwa/Services/Localization.swift` | `AppLocale`, `L10n` (`t(_:locale:)`, `count(_:singular:plural:locale:)`) | 编译期静态中英双语（`zh-CN` / `en-US`）词典与 `{count}` 复数格式化工具，具备 `目标语种 -> zh-CN -> 原始键名` 三级无崩溃回退。 | 全局 SwiftUI 视图与服务 -> `SettingsStore.locale` |
| `ios/Nuwa/Services/LocationData.swift` | `RegionItem`, `ProvinceItem`, `LocationCatalog` | 静态全球国家/地区与 34 个中国省级行政区及地级市目录，以及线程安全（`NSLock`）的本地化日期时间与位置上下文提示格式化器。 | `SettingsView`, `TurnContext` -> `SettingsStore` |
| `ios/Nuwa/Services/LockedState.swift` | `LockedState<Value>` (`withLock`) | 轻量级 `@unchecked Sendable` `NSLock` 泛型互斥值容器，供跨并发域非异步临界区安全读写共享状态。 | `AvatarFiles`, `StudioScaleFixture`, `ChatStore` -> `Foundation.NSLock` |
| `ios/Nuwa/Services/MarkdownFence.swift` | `MarkdownFence` (`FenceMarker`, `openingMarker`, `isClosingLine`, `closingFence`) | 严格遵循 CommonMark 规范的代码围栏定界解析器（支持 `` ` `` 与 `~`、`>= 3` 长度、`<= 3` 前导空格、反引号 info-string 禁令及防碰撞动态外层围栏生成），确保正文提及三个反引号绝不吞噬后续段落。 | `MarkdownMessageView`, `CharacterCreationService`, 导出器 -> 纯 Swift 字符串扫描 |
| `ios/Nuwa/Services/WindowsIcon.swift` | `WindowsIcon` (`Decoded`, `decode(_:)`) | 纯 Swift 边界安全二进制 `.ico` / DIB 位图解码器：支持内嵌 PNG 帧及 32/24/8/4/1-bit 自底向上 BGRA 转 RGBA、全零 Alpha 通道不透明回退与传统 1-bit AND 掩码透明通道合成（硬上限 `<= 256x256`）。 | `NuwaFaviconDecoder` (`ReplyProcessView`) -> `CoreGraphics` |
| `ios/Nuwa/Services/UITestStressFixture.swift` | `NuwaUITestMode`, `UITestStressFixture` | `-NUWA_UI_TEST_STRESS` 门控的自动化压力测试夹具：在内存与临时沙箱中生成 1,200 轮富媒体长篇小说主会话（含图片、代码文件、思考块、LaTeX、表格与 12 段压缩跨度）、600 轮副会话、50,000 条侧边栏历史与离线流式发生器。 | `NuwaRootView` / `ChatStore` 测试启动钩子 -> `StressTests` |

### 3.7 `Views/` — SwiftUI 声明式界面与零 WebView 原生排版引擎（21 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/Nuwa/Views/CameraPickerView.swift` | `CameraPickerView` (`UIViewControllerRepresentable`) | 原生 `UIImagePickerController` 系统相机拍照包装器：按设备内存分档限制长边（受限设备 `3072px` / 标准设备 `4096px`）并将 EXIF 方向归一化为正向 JPEG 数据回传输入栏。 | `ChatView`, `InlineCameraTrayView` -> `UIImagePickerController` |
| `ios/Nuwa/Views/CharacterCreationSheets.swift` | `CharacterAvatarBadgeView`, `ActiveCreationComposerStripView`, `CharacterCallTraceListView`, `CharacterStudioSheet`, `CreationGroupWorldbookSheet` | 角色创作工坊与项目世界书全套视图套件：角色名册与编辑器、带单次隐私授权横幅的角色卡导入、未提交暂存头像自动回收、双轨记忆管理面板、世界书信息迷雾可见性矩阵、三层检索实时沙盒，以及时间线内的 `<call_character>` 演绎折叠轨迹条。 | `ChatView`, `ChatComposerView`, `ChatTimelineView`, `SessionDrawerView` -> `CharacterStudioStore`, `CharacterCardImporter`, `StudioDrafts` |
| `ios/Nuwa/Views/ChatComposerView.swift` | `ChatComposerView`, `ComposerAttachmentStrip`, `ComposerTextHeightKey` | 底部液态玻璃聊天输入栏：自适应多行输入框、预上传附件预览条、深度思考与联网搜索胶囊开关、活跃角色/剧组状态条，以及“轻点发送 / 轻点停止 / 长按松手说话”三合一无冲突手势状态机。 | `ChatComposerContainer` (`ChatView`) -> `DraftStore`, `SpeechService`, `IOS15Compatibility` |
| `ios/Nuwa/Views/ChatTimeline.swift` | `ChatTimelineView`, `AssistantTurnRow`, `UserTurnRow`, `TimelineScrollMetrics` | 虚拟化对话时间线容器：渲染用户气泡、附件网格、`CompactionCardView` 记忆分隔卡、角色演绎轨迹、`ReplyProcessView`、流式 `MarkdownMessageView`、`< 1/2 >` 分支切换器、朗读/复制/重试/账单工具栏，以及流式输出期间防抢夺手势的智能吸底滚动。 | `ChatView` -> `MarkdownMessageView`, `ReplyProcessView`, `CompactionCardView`, `ReplyBilling` |
| `ios/Nuwa/Views/ChatView.swift` | `ChatView`, `ChatComposerContainer`, `InlineUserMessageEditor`, `ImageLightboxOverlay`, `IncomingFileActionSheet` | 主聊天工作区根容器：协调跟手弹簧侧边抽屉（`SessionDrawerView`）、顶部导航与上下文圆环、虚拟化时间线、隔离式底部输入容器、长按说话极光浮层、上拉新建对话手势、搜索命中高亮跳读、大图缩放灯箱与外部传入文件分流弹窗。 | `NuwaRootView` -> `ChatStore`, `DraftStore`, `SessionListStore`, `CharacterStudioStore`, `SettingsStore`, `SpeechService` |
| `ios/Nuwa/Views/CompactionCardView.swift` | `CompactionCardView` | 时间线内嵌的上下文压缩记忆分隔条与可展开详情卡片：支持检视结构化阶段摘要、手动编辑记忆正文、一键启停该跨度或无损还原原始对话消息。 | `ChatTimelineView` -> `ChatStore`, `ContextCompaction` |
| `ios/Nuwa/Views/ContextStatusView.swift` | `ContextStatusRingButton`, `ContextStatusSheetView`, `SelectiveRoundsExportSheet` | 顶栏上下文窗口占用进度圆环按钮与上下文管理面板：展示 32K/1M Token 构成明细、一键手动压缩、单会话自动压缩开关、历史附件记忆排除控制，以及按轮次勾选导出 Markdown / JSON / TXT。 | `ChatView` -> `ChatStore`, `ContextCompaction`, `MemoryRouting`, `ExportPresenter` |
| `ios/Nuwa/Views/ExportActionSheetView.swift` | `ExportDestination`, `ExportActionSheetView`, `ExportPresenter` | 通用导出目标选择面板（存储到“文件” / 系统分享 / 完整私密备份）与 `@MainActor` `ExportPresenter`（严格在 SwiftUI Sheet 关闭动画结束后再顺序弹出 UIKit `UIDocumentPickerViewController` 或 `UIActivityViewController` 防演示冲突）。 | `SettingsView`, `ChatView`, `ContextStatusView`, `RankAIBalanceView` -> UIKit Document / Activity Pickers |
| `ios/Nuwa/Views/FeedbackReportView.swift` | `FeedbackCategory`, `FeedbackReportView` | 应用内问题反馈与建议提交页，支持用户自愿勾选附带本地已脱敏的环形诊断日志（`AppLogStore`）及运行环境摘要。 | `SettingsView` (`.feedback`) -> `AppLogStore` |
| `ios/Nuwa/Views/HoldToTalkAuroraView.swift` | `HoldToTalkAuroraView` | 长按说话期间的全屏底部极光波浪与实时分贝声波覆盖层：单独观察 `SpeechMeterStore` 隔离 20Hz 重绘，支持上滑取消阈值检测与触觉震动反馈。 | `ChatView` -> `SpeechMeterStore` (`SpeechService`) |
| `ios/Nuwa/Views/InlineCameraTrayView.swift` | `InlineCameraTrayView`, `LiveCameraPreviewTile` | Telegram/iMessage 风格内联媒体附件抽屉：集成后台 `sessionQueue` 驱动的实时 `AVCaptureSession` 取景砖块（无相机权限时优雅降级图标按钮）、`RecentPhotosStore` 近期照片横向快选条、系统相册与文件选择器入口。 | `ChatView` -> `RecentPhotosStore`, `CameraCapture`, `AVFoundation` |
| `ios/Nuwa/Views/LatexRendererView.swift` | `LatexAstNode`, `LatexParser`, `LatexMathView`, `LatexBlockScrollView` | 零 WebView 纯原生 SwiftUI / CoreGraphics TeX 数学公式排版引擎：支持分式、根式、完整转义 `\left...\right` 动态定界符、矩阵/分段函数（`matrix`/`cases`/`aligned`）、上下限积分求和、重音符、`\textcolor`/`\colorbox`、按内存分档的 LRU AST 缓存及超宽块级公式横向滚动裁剪。 | `MarkdownMessageView` -> `CoreGraphics`, SwiftUI `Layout` |
| `ios/Nuwa/Views/MarkdownMessageView.swift` | `MarkdownMessageView`, `MarkdownParseCache`, `CodeBlockCardView`, `CodeSyntaxHighlighter`, `CitationRichTextView`, `CitationBubbleRenderer` | 原生流式 Markdown AST 解析与富文本渲染器：流式输出期间增量缓存已闭合稳定前缀块、多语言语法高亮与横向滚动代码卡片、GFM 表格、引用块、列表、行内/块级 LaTeX 委托渲染，以及联动信源抽屉的 `[citation:N]` 交互式角标药丸。 | `ChatTimelineView`, `ReplyProcessView` -> `MarkdownFence`, `LatexRendererView`, `WebLinkPolicy` |
| `ios/Nuwa/Views/NuwaThinkingSparklesView.swift` | `NuwaThinkingSparklesView` | 基于单调参考时钟（`Date.timeIntervalSinceReferenceDate`）同步相位的三芒星呼吸摇摆矢量动画组件（`.smooth` 档限制 24fps；静止态或开启“减弱动态效果”时退化为 0% CPU 静态 `Canvas`）。 | `ChatTimelineView`, `ReplyProcessView` -> SwiftUI `Canvas`, `TimelineView` |
| `ios/Nuwa/Views/OnboardingView.swift` | `OnboardingStep`, `OnboardingScreenView`, `MigrationPromptModalView` | 未配置凭据时的首次欢迎引导流（已保存钥匙串渠道一键恢复、RankChord 登录、DeepSeek 开放平台 PKCE 授权、带在线连通性校验的自定义 API Key 配置）及登录成功后的历史记录一键迁移引导弹窗。 | `NuwaRootView`, `ChatView` -> `SettingsStore`, `ChatStore`, `RankChordLoginView`, `NativeWebSheets` |
| `ios/Nuwa/Views/RankAIBalanceView.swift` | `RankAIBalanceTab`, `RankAIPdfRange`, `RankAIBalanceView` | 五标签页原生 RankAI 钱包与计费控制台（余额总览 + 每日签到 + 赠金批次 + PDF 对账单导出、套餐订阅 + 兑换码 + 超额转按量开关、账单流水、游标分页调用记录、已授权模型价格检索）；所有异步操作绑定 `rankChordGeneration` 围栏。 | `SettingsView` (`.balance`) -> `RankAIBalanceService`, `RankChordAccountService`, `ExportPresenter` |
| `ios/Nuwa/Views/RankChordLoginView.swift` | `RankChordAvatarImage`, `RankChordAuthFormView`, `RankChordLoginSheetView`, `RankChordProfileSheetView`, `RankChordPhotoPicker` | 可复用的 RankChord 账号认证与个人资料组件集：支持邮箱验证码、密码及 TOTP/邮箱双因素验证表单（凭据代际变更时自动取消在途提交），以及昵称修改与圆形头像上传弹窗。 | `OnboardingView`, `SettingsView`, `SessionDrawerView` -> `RankChordAccountService`, `SettingsStore` |
| `ios/Nuwa/Views/ReplyBillingSheetView.swift` | `CoinsOutlineIcon`, `ReplyBillingSheetView`, `ReplyBillingSheetDetentModifier` | 单条回复账单明细原生半屏底部弹窗（`380pt` / `.medium` Detent）：展示忙闲时单价档位、缓存命中/未命中/输出 Token 数与人民币分项费用、免费通道徽章及 1M 上下文占用环。 | `ChatView`, `ChatTimelineView` -> `ReplyBilling` |
| `ios/Nuwa/Views/ReplyProcessView.swift` | `ReplyProcessView`, `NuwaFaviconDecoder`, `NuwaFaviconLoader`, `SearchSourcesButton`, `SearchSourcesPanel` | DeepSeek 风格三态深度思考与联网检索过程面板（折叠态 / `144pt` 零抖动实时滚动预览态 / 完整展开态）、仅允许 HTTPS 且带 `.ico` 解码与 120s 负缓存的站点图标加载器，以及带引用高亮定位的参考信源抽屉。 | `ChatTimelineView`, `ChatView` -> `MarkdownMessageView`, `WindowsIcon`, `WebLinkPolicy` |
| `ios/Nuwa/Views/SessionDrawerView.swift` | `SessionDrawerView` | 左侧滑出式导航抽屉：`180ms` 防抖且校验修订号的标题+全文搜索、可折叠“角色直聊”与“创作项目”分级树、按 `120` 行窗口分页的时间分桶会话列表、批量置顶/导出/删除多选模式，以及 100% 不透明防透底的底部账号余额栏。 | `ChatView` -> `SessionListStore`, `CharacterStudioStore`, `SettingsStore`, `SessionDrawerSnapshot`, `SessionSearchSnapshot` |
| `ios/Nuwa/Views/SettingsView.swift` | `SettingsSubpage`, `SettingsView`, `SettingsSelectTrigger` | 全功能设置中心（主菜单、账号与多渠道切换、RankAI 账单、历史迁移与工坊/iCloud 备份、位置上下文、更新日志、问题反馈）：采用 UIKit 坐标探测实现悬浮毛玻璃下拉菜单，内置压缩/图片 OCR/自动角色记忆独立隐私授权开关。 | `ChatView`, `SessionDrawerView` -> `SettingsStore`, `ChatStore`, `RankAIBalanceView`, `FeedbackReportView`, `ExportPresenter` |

### 3.8 `NuwaTests/` — 单元、协议契约、事务故障注入与微基准测试套件（32 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/NuwaTests/AccountIntegrityTests.swift` | `AccountIntegrityTests`, `FakeVault`, `PausedResponse` | 验证钥匙串原子写失败回滚、登出或切号时在途刷新/托管 Key 兑换/钱包查询/套餐兑换的代际隔离取消、外部压缩与角色记忆独立隐私授权重置、DeepSeek 登出清浏览器会话，以及 `AuthPresentation` 双屏障乱序就绪。 | XCTest -> `SettingsStore`, `CredentialVault`, `RankChordAccountService`, `RankAIBalanceService`, `DeepSeekBrowserSession` |
| `ios/NuwaTests/AppleRenderingTests.swift` | `AppleRenderingTests` | 验证 XCTest 宿主下 `NuwaApp.isUnitTestHost` 抑制在线服务启动、`LatexParser` 完整消费转义 `\left\{...\right\}` 定界符，以及 `NuwaFaviconDecoder` 32-bit DIB `.ico` 转 `CGImage`。 | XCTest -> `NuwaApp`, `LatexParser`, `NuwaFaviconDecoder` |
| `ios/NuwaTests/ArchiveInteroperabilityTests.swift` | `ArchiveInteroperabilityTests` | 跨平台备份导入互操作测试：加载 `android`/`harmony`/`ios`/`web` 四端合成完整 ZIP 夹具，断言 8 节点分支树、毫秒时间戳、压缩跨度、`autoCompact != true` 安全约束、剥离异源 `serverId`、`excludeFromMemory` 过滤及附件 SHA-256 完全一致。 | XCTest -> `DeepSeekZipImporter`, `ArchiveImportStaging`, `AIClient.contextRounds` |
| `ios/NuwaTests/ArchiveReplayTests.swift` | `ArchiveReplayTests` | 验证含歧义兄弟节点的 ZIP 5 次冷重开重放幂等性、状态/原始线状态/毫秒时间/选中分支/图片字节差异强制触发 `.divergent` 分叉、`.extended` 保留本地 UUID，以及同秒内毫秒排序在 SQLite 重开后的稳定性。 | XCTest -> `DeepSeekZipExporter`, `DeepSeekZipImporter`, `SessionTreeMerge`, `ChatHistoryPersistence` |
| `ios/NuwaTests/ArchiveZip64Tests.swift` | `ArchiveZip64Tests` | 验证跨端稳定外部会话 ID 哈希、带作用域的 `D分支·`/`N分支·` 分支定位、`ArchiveDateParser` 有界缓存、ZIP64 `> 65,535` 条目与 64 位偏移恢复、损坏中央目录/CRC 发布前拦截、导出失败清理旁路临时文件及 SQLite 保存取消时的已发布图片回滚。 | XCTest -> `ArchiveZipDirectory`, `DeepSeekZipImporter`, `DeepSeekZipExporter`, `ArchiveImportStaging` |
| `ios/NuwaTests/AttachmentGovernanceTests.swift` | `FixtureSSE` (`URLProtocol`), `AttachmentGovernanceTests` | 三协议（OpenAI/Anthropic/Gemini）附件投递与 SSE 终态契约测试：当轮附件失败闭合、历史缺失附件独立上报、RankAI 50 MiB 文档与 20 MiB 视觉上限、Gemini 18 MiB 组合内联上限、`>1200` 字符填充的 HTTP 410 失效 `file_id` 提取、`AttachmentUploadKey` 防碰撞及 Gemini 前缀续写。 | XCTest -> `FixtureSSE` -> `AIClient`, `AttachmentPolicy`, `CharacterCreationService`, `TurnContext` |
| `ios/NuwaTests/BackupIntegrityTests.swift` | `BackupIntegrityTests` | 验证公开分享包（仅图片、无私密压缩跨度）与 `includePrivateData: true` 完整私密备份的隐私隔离、合并时对本地新轮次/手改摘要/`excludeFromMemory` 的保护、线序号锚点映射及 `ArchiveAttachments` 路径穿越防御。 | XCTest -> `DeepSeekZipExporter`, `DeepSeekZipImporter`, `ArchiveMemory`, `ArchiveAttachments` |
| `ios/NuwaTests/BugfixStressPerfTests.swift` | `BugfixStressPerfTests` | 关键回归与延迟微基准测试：1,000 轮（`>32K` Token）上下文统计延迟（Release `p99 < 25ms`）、300 次重度思考+搜索投影（`p99 < 5ms`）、流中检查点不跳过最终提交、无内容 FTS4 增量重索引 O(0) 与单汉字召回、截断 BOM JSON 抢救及 600KB Word XML 早退提取。 | XCTest -> `ContextCompaction`, `ReplyPresentation`, `ChatHistoryPersistence`, `SearchIndexStore`, `AttachmentStore` |
| `ios/NuwaTests/CaptureIntegrityTests.swift` | `CaptureIntegrityTests` | 验证 `CameraCapture` 快门代际与单次终态回调、`CameraSendIntent` 对会话/渠道/草稿/照片 ID 的严格绑定、`SpeechTranscription` 取消旧云端识别防覆盖新一轮长按，以及 `CloudAudioCaptureState` 重启录音缓冲区隔离。 | XCTest -> `CameraCapture`, `SpeechCapture` |
| `ios/NuwaTests/CharacterCardConsentTests.swift` | `CharacterCardConsentTests`, `Editor` | 验证 `CharacterCardImporter` 隐私授权门控：离线 JSON 永不弹窗请求外发；纯图确认框披露渠道/模型/Origin（剥离路径与文件名）；取消、重选、切号或改表立即作废授权；审批后重编码纯净 PNG 剥离尾部夹带字节且不携带任何聊天历史。 | XCTest -> `CharacterCardImporter`, `CharacterCardSource`, `CharacterCreationService` |
| `ios/NuwaTests/CharacterStudioTests.swift` | `CharacterStudioTests` | 验证知识库读写与双轨记忆防磨损（只读 `事件` 禁 AI 覆写、可变 `状态` 按 `slotKey` 去重且取消置顶）、203 条目三层检索信息迷雾隔离（`p99 < 25ms`）、PNG `ccv3`/`chara` 与 `.charx` 及工坊包往返编解码、多气泡切分保代码围栏及 `<call_character>` 幻觉截断。 | XCTest -> `KnowledgeDatabase`, `CharacterCreationService`, `CharacterCardImageCodec`, `StudioPackageCodec` |
| `ios/NuwaTests/ClientIntegrityTests.swift` | `ClientIntegrityTests` | 验证 `ProviderRouting` 鉴权头与域名防欺骗、`SpeechRoute` 协议选路、时间线差异键、`ThumbnailBatch` 代数隔离、`DraftStore` 一次性语音票据与同源照片切片联动删除、`StorefrontLookup` 无硬编码国家回退及 `CloudBackupPolicy` 容器前提校验。 | XCTest -> `ProviderRouting`, `SpeechCapture`, `ThumbnailBatch`, `DraftStore`, `StorefrontLookup`, `CloudBackupPolicy` |
| `ios/NuwaTests/CompactionGovernanceTests.swift` | `CompactionGovernanceTests` | 验证等 UTF-8 字节长度编辑触发 Token 缓存刷新、摘要正常结束与包装后正净节省校验、`compactionVersion` 门控的独立 `measuredInput`、双阶段合并账单不污染单次窗口测量、`canCommit` 乐观并发拦截、断点重试持久化及保护用户手改过的禁用跨度。 | XCTest -> `ContextCompaction`, `CompactionValidation`, `ChatModels` |
| `ios/NuwaTests/CompactionIntegrityTests.swift` | `CompactionIntegrityTests` | 验证中英整词/短语召回（排除未压缩尾部已出现词）、TXT/DOCX 头尾双保提取、`.docx` 阻止过早退出 1M 长窗口、6 图上限下开篇规则图保护与图片 OCR 单独授权、50 轮均衡切分与拆分继承前序摘要，以及无性别预设的创作/陪伴压缩提示词。 | XCTest -> `ContextCompaction`, `CompactionRules`, `AttachmentStore` |
| `ios/NuwaTests/DirectorIntegrityTests.swift` | `DirectorIntegrityTests` | 验证最多 4 次 `<call_character>` 调用（第 5 次或未闭合标签报错）、`DirectorAttempt` 输出前降级与首字流出后锁定、合成阶段切换非思考模型并继承收缩 `imageCap`、单次失效 `file_id` 刷新、联网信源透传及子角色对话仅读取同一可见分支已完成记录。 | XCTest -> `CharacterCreationService`, `DirectorTurn` |
| `ios/NuwaTests/DurabilityTests.swift` | `DurabilityTests` | 验证 SQLite `session_catalog` 单行损坏时从 `sessions` 原文自动抢救、遗留 `sessions.json` 损坏跳过与 UUID 去重、`metadataOnly` 保存绝不覆盖损坏的原始 `payload`、70% 截断无中央目录 ZIP 抢救，以及 WAL 被动检查点重开后完整保留流式思考与正文。 | XCTest -> `ChatHistoryPersistence`, `DeepSeekZipImporter`, `DeepSeekZipExporter` |
| `ios/NuwaTests/HistoryGovernanceTests.swift` | `HistoryGovernanceTests` | SQLite 触发器故障注入与目录治理大套件：全字段脏检测、`SessionCatalogDecoder` 快路径 UTF-8 对齐与 2,057 行双工恢复、`KnowledgeWriteTransaction` 延迟外键回滚、两阶段 `history_cleanup` 保护共享与重用附件、`StreamCheckpoint.overlay` 流中置顶安全、625 倒排帖公平检索及 FTS 批次异常整批回滚。 | XCTest -> `ChatHistoryPersistence`, `SessionCatalogDecoder`, `KnowledgeDatabase`, `StreamCheckpoint`, `SearchIndexStore` |
| `ios/NuwaTests/HistoryImageRejectionTests.swift` | `HistoryImageRejectionTests` | 验证 `HistoryImageRejection.resolve` 计入提醒与文档块后的精确坐标反查、当轮坏图转 `AttachmentDeliveryError`、拒绝多坐标/重复 ID 猜测、排除作用域仅限单次尝试且自动清理旧版全局 `nuwa_rejected_history_images` 偏好键。 | XCTest -> `HistoryImageRejection`, `AIClient`, `DirectorTurn` |
| `ios/NuwaTests/LegacyIntegrityTests.swift` | `LegacyIntegrityTests` | 验证旧版 DeepSeek `mapping` 节点图 JSON（含 `THINK`/`SEARCH`/`TOOL`/`RESPONSE`/`FILE` 片段、记忆排除标记、重复边 `[1,1]`、数字键及 `2 -> 1` 环路）经 v3 ZIP 往返导入导出后零重复行且无死循环。 | XCTest -> `DeepSeekZipImporter`, `DeepSeekZipExporter` |
| `ios/NuwaTests/MigrationIntegrityTests.swift` | `MigrationIntegrityTests` | 验证 `MigrationPolicy` HTTPS/主帧/默认端口/`blob:` 同源门禁、`WebLinkPolicy` 阻断 `file://` 与内部深链、`NuwaShareGroup` 完整清单与禁软链校验、PNG/超长图免有损压缩保留、`MigrationTransfer` 连续分片确认及防未完成流覆盖既有归档。 | XCTest -> `MigrationPolicy`, `NuwaShareGroup`, `MigrationBlobStreamWriter` |
| `ios/NuwaTests/ProviderSelectionTests.swift` | `ProviderSelectionTests`, `Fixture` | 验证多渠道凭据严格边界：个人账号或 DeepSeek 登出及 401 刷新被拒绝不自动切换至其它已存渠道；503 故障保留个人会话；损坏原子记录不复活旧凭据；`ProviderKeyDraft` 换协议/URL 自动清空密钥；个人签到/钱包绝不刷新自定义渠道余额；`DraftStore` 登出取消上传并拦截 `A->B->A` 迟到回包。 | XCTest -> `ProviderSelection`, `SettingsStore`, `CredentialVault`, `RankChordAccountService`, `DraftStore` |
| `ios/NuwaTests/PublicationIntegrityTests.swift` | `PublicationIntegrityTests` | 进程内磁盘级四阶段发布崩溃恢复测试（`.recorded`、`.moved(1)`、`.moved(2)`、`.committed`）：验证 `pendingCleanup` 回滚未提交文件同时保护共享文件、`removeInterruptedWorkspaces` 仅清理无外链自有 `NuwaImport-<UUID>` 目录，以及异内容同名文件冲突在提交前安全中止。 | XCTest -> `ArchiveImportStaging`, `ChatHistoryPersistence` |
| `ios/NuwaTests/RenderingIntegrityTests.swift` | `RenderingIntegrityTests` | 验证 `MarkdownFence` 在正文提及三个反引号或围栏长度不匹配时绝不吞噬下文、支持引导语后标准围栏与 `~~~~c++`，以及 `WindowsIcon.decode` 32-bit 直通 Alpha、全零 Alpha 不透明回退与 24-bit 传统 AND 掩码透明解码。 | XCTest -> `MarkdownFence`, `WindowsIcon` |
| `ios/NuwaTests/ScriptedStream.swift` | `ScriptedStream` (`URLProtocol`), `Observation`, `Reply` | 面向 `*.test.invalid` 域名的共享可编程 `URLProtocol` 流式测试桩：支持编排连续 HTTP 400 错误队列、连接中断与最终 SSE 帧，同时仅记录脱敏后的请求体字节数与功能标记快照（`Observation`）。 | `SponsoredCompactionWorkerTests`, `StreamBoundaryTests`, `StreamRetryTests` -> `AIClient` |
| `ios/NuwaTests/SessionDrawerSnapshotTests.swift` | `SessionDrawerSnapshotTests` | 验证 `SessionDrawerSnapshot.prepare` 在普通时间分桶、创作项目与角色直聊路由间的精确划分、孤儿绑定不隐藏会话、`300,000` 行（`30k` 普通 + `270k` 项目）按 `120` 行窗口全量可达且顺序稳定，以及任务取消时不发布残缺结果。 | XCTest -> `SessionDrawerSnapshot`, `SessionListStore` |
| `ios/NuwaTests/SessionSearchSnapshotTests.swift` | `SessionSearchSnapshotTests` | 验证 `SessionSearchSnapshot.build` 抽屉字节扫描快路径与 `SearchTokenizer.matchesAllClauses` 在 18 类复杂中英混合查询上的一致性、`300,000` 行标题分页可达性、正文命中优先于标题命中、源列表变更后快照不可变性及取消安全。 | XCTest -> `SessionSearchSnapshot`, `SearchTokenizer` |
| `ios/NuwaTests/SponsoredCompactionWorkerTests.swift` | `SponsoredCompactionWorkerTests` | 验证 `SponsoredCompactionWorker` 发包前严格字节单调缩减守卫（`< parentBytes` 同时覆盖内存体与 `>512 KiB` 文件流、并发附件变大、左半块新增摘要及附件配额重置）、单次剥离前序摘要回退、401/402/403 批次熔断、408/429/504 与 `.incomplete` 暂停队列（区分 `.truncated` 不拆分）及权限撤销丢弃响应。 | XCTest -> `ScriptedStream` -> `SponsoredCompactionWorker`, `CompactionValidation` |
| `ios/NuwaTests/StreamBoundaryTests.swift` | `StreamBoundaryTests` | 验证三协议 SSE 帧边界与错误归因：兼容 `: ping` 与 `{"error":null}`、HTTP 429/504 禁止误触发 32K/图片降级重发、流尾迟到错误帧或畸形 JSON 作废整轮并持久化为 `.error`（从后续 `contextRounds` 排除）、收头前断连不自动重发 POST，以及输出锁死后禁止恢复草稿。 | XCTest -> `ScriptedStream` -> `AIClient`, `StreamFrameReader`, `StreamRecovery` |
| `ios/NuwaTests/StreamRetryTests.swift` | `StreamRetryTests` | 验证多步流式前置自愈的单调收敛性：连续拒收仅单调收窄历史图片且不回填更早旧图、保留全部当轮附件、已关闭的思考/搜索选项不重放相同请求、嵌套兼容重试累加剥离标记、`serverId` 刷新未变时立即停止，以及 `StreamRequestScope` 阻断 `A->B->A` 规范化请求体重放。 | XCTest -> `ScriptedStream` -> `AIClient`, `CharacterCreationService`, `StreamRequestScope` |
| `ios/NuwaTests/StudioEditorIntegrityTests.swift` | `StudioEditorIntegrityTests` | 验证工坊归属约束与 `StudioSubmission` 表单并发：已删项目拒绝迟到世界书写入、跨项目 ID 碰撞整批回滚且错误归属删除不破坏 FTS 索引、写失败保留草稿供重试，以及 `StudioSubmission` 阻断连击与迟到回调清空新编辑内容。 | XCTest -> `KnowledgeDatabase`, `KnowledgeWriteTransaction`, `StudioDrafts` |
| `ios/NuwaTests/StudioGovernanceTests.swift` | `StudioGovernanceTests` | 工坊、抽屉与草稿端到端治理测试：记忆提炼严格筛选相邻成功问答对并在写事务内乐观复核、导演拒绝残缺标签/重名歧义/空合成、派生分支继承项目绑定但不复制演绎记录、缺少绑定表时 `bindingsAvailable == false` 安全保护、旧卡片表单保存不抹除新记忆，以及 `DraftStore` 相册批次读取期间锁住快发。 | XCTest -> `CharacterCreationService`, `CharacterStudioStore`, `KnowledgeDatabase`, `ChatStore`, `DraftStore` |
| `ios/NuwaTests/StudioIntegrityTests.swift` | `StudioIntegrityTests` | 验证工坊资产包导入重映射与头像引用计数 GC：定向导入冲突重分配角色/记忆/世界书 ID 并剥离外部 `avatarUri`、全量备份保留头像并分叉冲突剧组、非法目标导入原子中止、按项目公平 FTS 窗口防饥饿，以及 `AvatarFiles` 防软链穿越与跨角色卡/历史演绎调用的精准回收。 | XCTest -> `KnowledgeDatabase`, `StudioImportPlan`, `StudioPackageCodec`, `AvatarFiles` |

### 3.9 `NuwaUITests/` — 30 万会话超大规模与真机性能压测套件（3 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/NuwaUITests/ScaleHistoryUITests.swift` | `ScaleHistoryUITests` (`testDiskSearchAndColdReopen300kSessions300kMessages`, `testDenseDiskSearchAndColdReopen300kSessions600kMessages`) | 生产沙箱 `300,000` 会话（`300k` 稀疏 / `600k` 密集消息）建库与 `-NUWA_SCALE_REOPEN` 冷重开 XCUITest：核验 `nuwa.scale.startup` 遥测、30 万标题命中虚拟化限制在 `<= 120` UI 行、高频正文词限制 80 条磁盘命中，以及唯一磁盘正文词精准打开目标会话并滚动定位至可见视口。 | XCTest Runner -> `XCUIApplication (-NUWA_SCALE_RUN)` -> `ScaleHistoryFixture`, `ChatHistoryPersistence`, `SessionDrawerView` |
| `ios/NuwaUITests/StressTests.swift` | `StressTests` (`test01` .. `test08`) | 真机 / Firebase Test Lab 极限折磨与 `XCTClockMetric`/`XCTCPUMetric`/`XCTMemoryMetric` 性能基线套件：覆盖 1,200 轮长篇小说主会话 + 600 轮副会话 + 50,000 历史抽屉的暴力往返滚动、大图灯箱缩放、上拉新建会话、Liquid Glass/字号/明暗主题动态重排、流式并发滚动中断、侧边栏左下角零透底几何校验与 1v1 角色多气泡对话流。 | XCTest Runner -> `XCUIApplication (-NUWA_UI_TEST_STRESS)` -> `UITestStressFixture`, 全局聊天与工坊 UI |
| `ios/NuwaUITests/StudioScaleUITests.swift` | `StudioScaleUITests` (`testStudioDrawer300kSessions270kBindings`) | `-NUWA_STUDIO_LAB` 专项超大规模 XCUITest：在 `300,000` 会话 + `270,000` 角色项目绑定（32 个项目 `240k` 会话 + `30k` 角色直聊 + `30k` 普通聊天）真实落盘与冷重开下，验证角色卡直达最新独立单聊（跳过项目内更新会话与旧置顶单聊）、项目内外第 3 页（`240..<360`）滑动翻页及项目角色正文命中精准跳读。 | XCTest Runner -> `XCUIApplication (-NUWA_STUDIO_LAB -NUWA_SCALE_RUN)` -> `StudioScaleFixture`, `SessionDrawerSnapshot`, `SearchIndexStore` |

### 3.10 `NuwaRecoveryUITests/` — 跨进程冷重启崩溃恢复 UI 测试套件（1 个文件）

| 相对路径 | 核心类型与入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `ios/NuwaRecoveryUITests/PublicationRelaunchUITests.swift` | `PublicationRelaunchUITests` (`testRecordedBeforeFirstMove`, `testFirstFileMoved`, `testAllFilesMovedBeforeCommit`, `testDatabaseCommittedBeforeAcknowledgement`) | 跨进程模拟器冷重启恢复 XCUITest：针对归档附件发布的 4 个精确检查点，在独立 UUID 沙箱上连续驱动 3 次进程冷启动（`interrupt` 强退 -> `recover` 冷启动自愈 -> `verify` 二次重开核验），断言 `nuwa.publication.status` 原子收敛且零孤儿文件残留。 | XCTest Runner -> `XCUIApplication (-NUWA_PUBLICATION_RECOVERY)` -> `PublicationRecoveryTestScene`, `ArchiveImportStaging`, `ChatHistoryPersistence` |

---

## 4. 核心端到端数据流与代码走查关键风险索引

为便于后续维护与跨端对齐，汇总本次全量 146 文件逐行审阅中定位的高优先级流程风险点（完整分析见各分片审计报告）：

1. **跨协议压缩字节限额守卫不对称（`AIClient.swift:1231, 2332` vs `1549`）**：`StreamParams.compactionLimit`（对半拆分后强制 `< parentBytes` 的发包前熔断器）已在 `streamOpenAI` -> `attachStreamingJSONBody` 中严格执行，但在 `streamAnthropic`（直接 `request.httpBody = try scope.encode(...)`）与 `streamGemini`（漏传 `compactionLimit` 参数）中未调用 `admit`，导致 Anthropic/DeepSeek 原生通道与 Gemini 通道下请求体缩减校验旁路。
2. **长按语音累计 120 秒录制阈值未清零（`SpeechService.swift:37, 606-609`）**：`SpeechMeterStore.recordingSeconds` 在每次录音结束或取消时未重置回 `0`，导致单次进程生命周期内多轮语音累计满 120 秒后，后续每次长按说话都会在第 1 秒首个 Timer Tick 误触发 `>= 120` 自动截断结束。
3. **App Group 分享导入瞬时报错后的进程内重试死锁（`ChatStore.swift:3547, 3591`）**：`consumeAppGroupShare` 在导入执行前即将 `token` 插入内存 `consumedShareTokens`；若导入抛错，代码虽保留了磁盘 `ShareInbox/<token>` 目录，但未从 `consumedShareTokens` 回滚该 `token`，导致主应用不冷重启就永不重试，而超过 1 小时后又会被 `cleanupStaleInboxEntries` 当作过期目录清理。
4. **SwiftUI Sheet 与 UIKit 模态关闭竞态不对称（`MigrationWebViewController.swift:998-1002` vs `PlatformAuthViewController.swift:491-493`）**：`PlatformAuthViewController` 已遵循由宿主 SwiftUI 绑定统一关闭 Sheet 的契约，而 `MigrationWebViewController.finish` 仍直接调用 `UIViewController.dismiss(animated: true)` 并在动画完成闭包内投递导出结果回调，存在与 SwiftUI Sheet 状态同步竞争或子弹窗在途时丢失完成回调的风险。
5. **环形日志清空与 400ms 异步防抖写盘竞态（`AppLogStore.swift:121-124` vs `221-232`）**：`AppLogStore.clear()` 移除了 `UserDefaults` 键值但未调用 `pendingSaveTask?.cancel()`，若在日志产生后 400ms 窗口内执行清空，在途后台任务睡眠结束后会将旧日志快照重新写回磁盘。
6. **大文本压缩摘录按字节硬切分与宽松 UTF-8 解码（`AttachmentStore.swift:466-488`）**：`> 64 KiB` 文件头尾字节偏移切片使用 `String(decoding:as: UTF8.self)`，可能劈开多字节中文字符或将 GBK 编码大日志文件解码为大量 `U+FFFD` 替换符注入压缩 Prompt。
7. **文件导出选择器下拉关闭临时文件残留与计费渠道回退（`ExportActionSheetView.swift:220-242`、`ReplyBilling.swift:230-244`）**：`UIDocumentPickerViewController` 未挂载 `presentationController?.delegate` 拦截手势下拉关闭清理临时文件；`ReplyBilling.estimateForMessage` 在旧消息或第三方自定义渠道消息 `billingSource == nil` 时回退读取当前活跃 `settings`，切换至 RankAI/DeepSeek 后会为历史第三方模型回复误展示人民币账单徽章。
