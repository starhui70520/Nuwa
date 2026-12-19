# 07 — 四端本地持久化存储、30 万会话分页懒加载与全文检索全流程说明

本文档系统阐述 Nuwa 四端客户端（**Android 原生**、**iOS 原生**、**HarmonyOS 原生 ArkTS**、**Web / Capacitor 混合端**）在本地优先（Local-First）架构下的持久化存储拓扑、**300,000 会话（600,000+ 消息）与千轮长篇连载（>3 MB 单会话 JSON + 400+ 多模态附件）**规模下的有界内存分页懒加载机制、无内容（Contentless）FTS4 / 自适应时间片全文检索引擎、并发读写一致性保障以及端到端代码走查发现的风险边界。

---

## 1. 架构设计总览与核心工程目标

面对移动端（尤其是 `<= 4 GB` RAM 设备与 WebView 96 MB V8 堆约束）海量对话历史与多智能体角色工坊（Character Studio）高频并发读写，四端存储层共同遵循以下五项核心工程不变量：

1. **目录热数据与正文冷数据物理隔离**：冷启动首屏仅读取轻量级会话摘要目录（标题、时间戳、置顶位、绑定归属），绝不解码任何会话完整消息树（`messages`）或压缩记忆跨度（`compactions`），将 30 万会话冷启动内存占用控制在常数页窗口或轻量句柄数组内。
2. **有界内存驻留与超大会话即时泄洪**：运行期仅允许当前激活会话（或极少数 LRU 缓存槽位）驻留完整消息树；任何处于流式回复、上下文压缩或挂起写队列中的脏会话受严格引用保护，而已落盘干净大对话在切走或收到系统内存告警时立即退化为仅元数据态（`hasLoadedMessages = false` / `unloaded === true`）。
3. **写前日志（WAL）快照隔离与单写通道线性化**：所有增删改均通过单线程持久化协调器或异步串行队列提交，消除多线程写锁争用；流式中途崩溃检查点受单调递增代际/序列号（`commitSeq` / `savedRevisions`）栅栏保护，严禁迟到的旧检查点回滚新回合或用未加载空壳覆写既有正文。
4. **物理分库下的最终一致预写日志与两阶段级联删除**：为避免跨库 `ATTACH` 破坏 SQLite WAL 并发性能并保护文件沙箱，主会话库、全文检索库、角色工坊库与本地附件目录保持物理独立；跨存储关联（新会话角色绑定、批量删除与孤儿附件 GC）统一由主库同事务落盘的持久化日志驱动幂等重放。
5. **零双倍存储膨胀与零假阳性毫秒级全文检索**：原生三端均采用 SQLite 无内容倒排虚拟表（`FTS4 content=""` + `order=desc` 最新优先遍历），索引库不冗余保存消息原文，召回候选后结合单会话原文流式扫描做精确子句二次核验；Web 端采用双有界区间并发自适应时间片扫描，避免在 IndexedDB 中构建数倍体积的 JS 倒排表触发配额爆满。

### 1.1 四端持久化存储与检索引擎全景对比

| 架构维度 | Android 原生 (`android-native/`) | iOS 原生 (`ios/Nuwa/`) | HarmonyOS 原生 (`harmony/entry/`) | Web & Capacitor (`chat-demo/`) |
| :--- | :--- | :--- | :--- | :--- |
| **主会话存储** | SQLite WAL `nuwa_native_preview.db` (`sessions` + `session_catalog` + `history_row_counts`) | SQLite WAL `sessions.sqlite3` (`sessions` + 触发器维护 `session_catalog`) | 分片目录 `filesDir/nuwa-native-history/` (`index.json` v2 + `session-<uuid>.json` SHA-256 校验分片) | IndexedDB `chat-demo` v12 (`sessions` + `sessionSummaries` 多值索引) + Android `SessionVault` `.json.gz` 双写 |
| **全文检索索引** | 独立 SQLite WAL `nuwa_search_index.db` (`content=""` FTS4 + CJK 2-gram / 跨脚本边界词) | 独立 SQLite WAL `nuwa_search_index.sqlite3` (`content=""` FTS4 + CJK 1/2/3-gram + `sqlite3_interrupt`) | `@kit.ArkData` RDB `nuwa_search_index.db` (`content=""` FTS4 + UTF-16 码元 `u<base36>` 位置短语) | 零索引膨胀：内存摘要瞬时过滤 + 首屏侧栏序点读 + 31 抽样中位数双区间并发时间片扫描 |
| **角色与世界书库** | 独立 SQLite WAL `nuwa_knowledge.db`（逻辑工坊库 `nuwa_studio.db`，含 `knowledge_fts`） | 独立 SQLite WAL `nuwa_knowledge.sqlite3` (`SQLITE_OPEN_FULLMUTEX` + `knowledge_fts`) | 沙箱原子快照 `nuwa-character-studio/studio-state.json` (`<=32 MiB`，`512K` 分批解析绑定) | *(Web 纯聊天端暂不内置本地工坊库)* |
| **附件与媒体物理仓** | `filesDir/nuwa_attachments/` + `character_avatars/` (`HistoryMediaIndex` 反向引用表) | `Application Support/Nuwa/files/` + `character_avatars/` (`LockedState` 在途保护) | `nuwa-chat-attachments/` + `nuwa-history-images/` + `avatars/` (三集合引用追踪) | IndexedDB `files` 表 (`Blob` + `revision`)，`sessionSummaries.fileIds` 多值索引引用计数 |
| **目录分页与内存上限** | `session_catalog` **256 条/页**双范围稳定游标；时间线滑窗 **40~120 条消息** | 冷启动双核分批解码轻量目录；**单驻留时间线泄洪**（非活跃干净会话全部卸载，`timelineCache <= 3`） | 冷启动仅建 `unloaded === true` 壳；`NativeConversationCache` 常规 **5** / 低配 **2**（`>=400` 消息切走即卸） | 启动仅读 `sessionSummaries`；`sessionCache` LRU 常规 **5** / 低配 **2** / 低内存告警 **1** |
| **并发写协调与防损** | `SessionPersistenceCoordinator` 单写线程 + 单调 `commitSeq` + `DurableDatabase` 16B 魔数护航 | `ChatStore.persistenceQueue` 串行队列 + 8B `savedRevisions` 增量对比 + `StreamCheckpoint` | `pendingStorage` 全局串行队列 + `NativeRestoreJournal` (`restore.pending`) + 头部流式替换 | `HistoryOperations` (`navigator.locks` 跨标签互斥) + `SessionWrites` 单会话折叠退避队列 + `historyEpoch` |

### 1.2 四端存储与全文检索分层架构图

```mermaid
flowchart TD
    subgraph Android["Android 原生三库物理 WAL 架构"]
        A_Coord["SessionPersistenceCoordinator (单写线程 + commitSeq)"]
        A_ChatDB["nuwa_native_preview.db (sessions + session_catalog + SearchJournal + HistoryCleanup)"]
        A_FtsDB["nuwa_search_index.db (contentless FTS4 + writeGeneration 栅栏)"]
        A_StudioDB["nuwa_knowledge.db / 逻辑 nuwa_studio.db (角色/记忆槽/世界书 + knowledge_fts)"]
        A_Join["StudioHistory (只读 :memory: ATTACH 临时视图)"]
        A_Coord --> A_ChatDB
        A_ChatDB -->|"SearchJournal 单调 seq 票据"| A_FtsDB
        A_ChatDB -->|"SessionBindingJournal / HistoryCleanup"| A_StudioDB
        A_Join -.->|"query_only=ON 联合分页"| A_ChatDB
        A_Join -.->|"query_only=ON 联合分页"| A_StudioDB
    end

    subgraph iOS["iOS 原生三库物理 WAL 架构"]
        I_Queue["ChatStore.persistenceQueue (单驻留泄洪 + 8B savedRevisions)"]
        I_ChatDB["sessions.sqlite3 (sessions + 触发器维护 session_catalog + history_cleanup)"]
        I_FtsDB["nuwa_search_index.sqlite3 (CJK 1/2/3-gram contentless FTS4 + sqlite3_interrupt)"]
        I_StudioDB["nuwa_knowledge.sqlite3 (KnowledgeWriteTransaction + knowledge_fts)"]
        I_Queue --> I_ChatDB
        I_Queue -->|"增量修订同步"| I_FtsDB
        I_ChatDB -->|"retryHistoryCleanup 跨库级联"| I_StudioDB
    end

    subgraph Harmony["HarmonyOS 分片目录 + RDB FTS4 架构"]
        H_Queue["NativeChatStorage (pendingStorage 串行队列 + NativeConversationCache)"]
        H_Files["nuwa-native-history/ (index.json v2 + session-uuid.json 分片 + restore.pending)"]
        H_FtsDB["ArkData RDB nuwa_search_index.db (UTF-16 u-base36 位置编码 FTS4)"]
        H_Studio["nuwa-character-studio/studio-state.json (512K 绑定分批解析 + avatars)"]
        H_Queue --> H_Files
        H_Queue -->|"SHA-256 digest 校验增量回填"| H_FtsDB
        H_Queue -.->|"分区映射"| H_Studio
    end

    subgraph Web["Web / Capacitor IndexedDB 多表架构"]
        W_Coord["SessionWrites 防抖队列 + HistoryOperations (Web Locks 跨标签锁)"]
        W_IDB["IndexedDB chat-demo (sessionSummaries / sessions / files / *Staging / vaultDeletes)"]
        W_Vault["Android SessionVault (nuwa_vault/sessions/*.json.gz 80ms 防抖镜像)"]
        W_Search["searchSessionIdsByContent (首屏预览 + 31 抽样双区间自适应时间片扫描)"]
        W_Coord --> W_IDB
        W_IDB -->|"墓碑防复活 + 异步容灾双写"| W_Vault
        W_Search -.->|"8ms 短只读事务切片"| W_IDB
    end
```

---

## 2. Android 原生端：三库物理隔离、256 条稳定游标分页与无内容 FTS4 检索

### 2.1 三个物理隔离 SQLite WAL 数据库与防静默删库设计

在 Android SQLite 实现中，若在活跃读写连接上长期 `ATTACH` 多个数据库文件，会阻碍独立 WAL 检查点推进并在跨库事务中破坏非阻塞并发读。因此，`HistoryStorage`（进程级唯一单例容器，严禁持有 UI / ViewModel 引用）在物理磁盘上维护三个完全独立的 SQLite WAL 数据库：

1. **主会话库 `nuwa_native_preview.db`（`ChatDatabase.kt`，Schema v3）**：
   - 继承自 `DurableDatabase` / `PreserveDatabase`（`PreserveDatabase.kt`）：打开前预读文件首部 16 字节校验 `SQLite format 3\0` 魔数（兼容“0 字节主库 + 非空 `-wal`”正常恢复态）；一旦检测到头部物理损坏，立即抛出 `SQLiteDatabaseCorruptException` 并**原样保留磁盘字节**，彻底阻断 Android `DefaultDatabaseErrorHandler` 默认静默 `unlink` 删库建空表导致用户永久失去抢救机会。
   - 连接参数：`enableWriteAheadLogging()`、`PRAGMA busy_timeout = 8000`、`PRAGMA synchronous = NORMAL`。
   - 核心表结构：
     - `sessions(id PRIMARY KEY, title, pinned_at, updated_at, payload_json)`：权威会话正文表；
     - `session_catalog(id PRIMARY KEY, title, is_pinned, pinned_at, created_at, updated_at, auto_compact)`：侧边栏轻量目录缓存表；
     - `history_row_counts`（`CatalogCounts.kt`）：触发器同步的单例计数表，避免 300k 冷 B-tree 启动执行全表 `COUNT(*)`；
     - `pending_history_index` 与 `history_identity`（`SearchJournal.kt`）：FTS 待建索引单调票据队列与 128 位库身份标识；
     - `pending_session_bindings`（`SessionBindingJournal.kt`）：首轮新会话角色绑定跨库投递预写日志；
     - `pending_history_cleanup`（`HistoryCleanup.kt`）：跨三库与附件目录的两阶段删除预写日志；
     - `media_refs` 与 `media_retired`（`HistoryMediaIndex.kt`）：会话全分支本地附件反向引用表与待回收队列。
2. **无内容 FTS4 全文检索库 `nuwa_search_index.db`（`SearchIndexDatabase.kt`，Schema v4）**：
   - 启用 WAL、`synchronous = NORMAL`、`temp_store = MEMORY`、`cache_size = -8000`（8 MiB 页缓存）。
   - 核心表结构：`indexed_sessions`（记录会话标题哈希、活跃文档数与 `body_updated_at` 正文认证水位）、`search_docs`（单条消息/标题的 `doc_id AUTOINCREMENT`、`round_num`、`content_hash` 与 `active` 软存活位）、`search_fts USING fts4(tokens, content="", tokenize=simple, order=desc)` 以及 `history_coverage`（绑定主库 128 位 `uid` 的全库回填完成凭证）。
   - 并发隔离：使用独立 `private val writeLock = Any()` 保护索引写事务，防止大批量分词期间占用 `SQLiteOpenHelper` 内置监视器锁死并发 WAL 搜索读线程；通过 `@Volatile var writeGeneration` 代际栅栏在删除/清空瞬间作废一切在途旧索引写入与旧搜索游标。
3. **角色与世界书工坊库 `nuwa_knowledge.db`（逻辑工坊库 `nuwa_studio.db`，代码实现类 `KnowledgeDatabase.kt`）**：
   - 同样继承 `DurableDatabase` 防静默删库；承载 `characters`、`character_memories`（支持不可变事件与可变 `slot_key` 状态槽原地覆写）、`creation_groups`、`worldbook_entries`（含 `ALL_CHARACTERS` / `SPECIFIC_CHARACTERS` / `DIRECTOR_ONLY` 三级信息迷雾可见域）、`session_creation_bindings`、`message_character_calls` 及无内容 `knowledge_fts` + `knowledge_fts_docs`。
   - 升级安全：严格按“建缺失表 -> `PRAGMA table_info` 动态补齐缺失列 -> 建索引”三步序执行（防止旧版库缺 `slot_key` 列时先建索引直接崩溃）。
   - **跨库只读联合分页（`StudioHistory.kt`）**：侧边栏划分“普通对话 / 创作项目章节 / 角色专属私聊”时，每次打开一个用完即弃的独立 `:memory:` SQLite 连接，在 `PRAGMA query_only = ON` 只读保护下同时 `ATTACH` `nuwa_native_preview.db` 与 `nuwa_knowledge.db`，创建临时视图 `TEMP VIEW visible_bindings`（合并工坊已提交 `session_creation_bindings` 与主库未投递 `pending_session_bindings`，同时扣除 `pending_history_cleanup` 待删墓碑），实现零主连接池污染的跨库一致分页。

### 2.2 `session_catalog` 256 条稳定游标分页与时间线有界滑窗

1. **冷启动对账与 O(1) 行数读取**：
   - 冷启动调用 `ChatDatabase.prepareCatalog()` 读取 `CatalogCounts.read()`；若 `sessions` 与 `session_catalog` 计数失配，触发 `reconcileCatalog()` 仅清理孤儿目录行并按 128 条键集游标补齐缺失目录行（即使某行 `payload_json` 已损坏不可解码，仍保留目录元数据行供用户查看或手动删除，绝不抹除原正文）。
2. **双范围 `INDEXED BY` 归并稳定游标（`HistoryCatalog.kt`）**：
   - 固定页长 **256 条**（`PAGE_SIZE = 256`）。由于历史遗留数据中可能存在 `is_pinned = 0` 但 `pinned_at IS NOT NULL` 的记录，单条复合 SQL `ORDER BY` 在 30 万行规模下会导致 SQLite 退化为临时 B-tree 排序。
   - `HistoryCatalog.page(anchor, CatalogDirection)` 将置顶区（按 `(pinned_at DESC, updated_at DESC, id DESC)`）与非置顶区拆分为精确命中 `idx_catalog_sort` 与部分索引 `idx_catalog_unpinned_time` 的双有界范围查找并在内存归并，支持 `OLDER` / `NEWER` 双向翻页。在 300,000 会话（正反各 1,172 页，含同毫秒并列时间戳）实机压测中保证零重复、零漏项、零深翻页延迟退化。
   - 工坊侧边栏项目采用 `ProjectHistoryController`（`ProjectHistoryController.kt`）独立控制，限制最多同时展开分组数并按 `30~48` 条窗口分页，防止十万章节项目撑爆 UI 状态树。
3. **单会话内部 O(1) 双向消息滑窗（`ChatHistoryWindow.kt`）**：
   - 打开数千轮长篇会话后，UI 层 `ChatHistoryWindowState` 每次仅向 Compose `LazyColumn` 投影最多 **120 条**静态消息（初始 `HISTORY_PAGE_SIZE = 40` 条），支持贴底跟随、双击顶栏飞跃首尾及以搜索命中消息为中心的 O(1) 居中切片，彻底消除巨型会话重组卡顿。

### 2.3 `64 KiB` 热/冷 `payload_json` 分离与 `simpleQueryForString()` 单快照按需解码

1. **防空壳覆写铁律（`ChatDatabase.saveSingleSessionInTx`）**：
   - 侧边栏加载的会话对象均标记 `hasLoadedMessages = false`。当仅发生重命名或置顶切换时，若 `loadSession(id)` 因底层 JSON 损坏返回 `null` 但 `hasSessionRow(db, id)` 为真，`ChatDatabase` **仅执行 `UPDATE sessions SET title=?, pinned_at=?, updated_at=?`** 更新索引列，严禁用空 `messages=[]` 覆写 `payload_json`。
2. **`64 KiB` 热/冷读取分界**：
   - **热快筛路径（`<= 64 KiB`）**：全文检索扫描尚未被后台 FTS 线程消费的 `SearchJournal` 最新 8 条会话时，调用 `ChatDatabase.pendingSearchSession(id)` -> `readSessionPayload(id, maxChars = 64 * 1024)`，底层执行 `SELECT substr(payload_json, 1, 65537) FROM sessions WHERE id = ?`（利用 `+1` 哨兵字符检测是否超长）。若会话超过 `64 KiB`，立即返回 `null` 并向 UI 标记 `HistorySearchNotice.INDEX_PENDING`（提示后台索引追赶中），**绝不把数兆未索引小说同步拉入搜索线程或解码截断 JSON**。
   - **批量小载荷预取与冷大载荷隔离**：批量导入/导出（`ChatDatabase.smallPayloads`）仅通过 `length(CAST(payload_json AS BLOB)) BETWEEN 1 AND EXPORT_PAYLOAD_BYTES` 批量预取小型会话（单批上限 `<= 1 MiB`），超大冷会话一律回退至单主键点读。
3. **`simpleQueryForString()` 绕过 `CursorWindow` 与防跨快照撕裂（`HistorySql.kt`）**：
   - Android 标准 `SQLiteCursor` 受限于 `2 MB` `CursorWindow` 共享内存上限（单行超 2 MB 直接抛 `SQLiteBlobTooBigException`）；而若改用循环 `SELECT substr(payload_json, offset, chunk)` 分片拼接且未显式开启只读事务，并发流式回复落盘会导致前后两次 `substr` 读到不同 WAL 快照，拼出语法错乱的撕裂 JSON。
   - `SQLiteDatabase.readSessionPayload` 统一采用 `compileStatement("SELECT payload_json FROM sessions WHERE id = ?").simpleQueryForString()`：在 SQLite C 层单一语句与同一 WAL 读快照内一次性构造完整 Java `String`（经 `SessionPayloadReadDeviceTest` 验证：>3 MB 含 32 万个四字节 Emoji 会话及 40 读 x 36 写等长并发覆写下零截断、零跨版本拼接）。
   - **零 DOM 写入去重（`FastJsonWriter`）**：序列化落盘时直接向预估容量的 `StringBuilder` 流式写出 JSON，剥离已被 `ReplyBlock` 完整表达的冗余顶层 `content` / `reasoning` 字段，解码时零拷贝共享同一 `String` 引用（体积与峰值堆内存降低约 3 倍）。

### 2.4 单写线程协调器 `SessionPersistenceCoordinator` 与 `SearchJournal` 中断重放

1. **单调 `commitSeq` 与防旧检查点回滚（`SessionPersistenceCoordinator.kt`）**：
   - 所有写入收敛至 `Dispatchers.IO.limitedParallelism(1)`。正式回合开始/结束调用 `enqueueCommit(session)` 推进全局 `commitSeq`；流式生成期间 `LiveReplyDelivery`（每 `>=3s` 或新增 `>=600` 字符且 `>=1.5s`）调用 `enqueueCheckpoint(session, expectedCommitSeq)`（将流式状态安全转为 `STOPPED` 并在角色原位重试未完成前通过 `durableSnapshot()` 保护磁盘原回复）。一旦 `latestCommitSeq` 或删除墓碑 `deletedThrough` 已超越 `expectedCommitSeq`，迟到的检查点被原子丢弃。
   - 瞬态落盘失败的快照保留在 `retryBuffer` 按 `400ms..6000ms` 指数退避重试；在此期间 `peekLatestSession(id)` 以 O(1) 向 UI 提供最新未落盘内存副本（Read-Your-Writes）。`MainActivity.onPause`（非阻塞）与 `onStop`（最多阻塞等待 `4500ms`）调用 `flush()` 排空队列并对三大数据库执行 `PRAGMA wal_checkpoint(PASSIVE / TRUNCATE)`。
2. **`SearchJournal` 单调票据与进程强杀幂等恢复（`SearchJournal.kt` -> `HistoryIndexer.kt`）**：
   - 主库 `sessions` 表上的 SQLite 触发器在每次非检查点提交时向 `pending_history_index` 写入单调递增 `seq` 票据。
   - `HistoryStorage.enqueueIndex` 通过 `WeakReference<ChatSession>` 合并同一会话连续高频编辑，投递给单线程 `searchWriter` 执行 `HistoryIndexer.indexCommitted` -> `SearchIndexDatabase.indexSessionsIncremental`（比对单消息 `SearchTokenizer.historyHash` 仅增量写入变更消息，旧 `doc_id` 标记 `active = 0`）。
   - 索引落盘成功后调用 `SearchJournal.acknowledge(id, exactSeq)`——**仅当表中当前票据仍等于 `exactSeq` 时才核销**，绝不误删并发产生的新编辑票据。即便进程在主库提交后或 FTS 落盘后未核销前遭遇 `SIGKILL`，下次冷启动 `HistoryIndexer.backfill` 重放残留票据仍保持 100% 幂等、零漏词、零重复命中。
3. **双脚本边界分词与四源融合检索（`SearchTokenizer.kt` + `HistorySearch.kt`）**：
   - `SearchTokenizer.tokenizeForHistory` 同时生成重叠 CJK 2-gram、句末尾字、ASCII 词与 2-gram 中缀、私有区符号词（`\uE000` 前缀，支持标点/Emoji 检索）、跨语种紧邻边界词（`\uE001` 前缀，秒级拦截中英数字未相邻假阳性）以及超 `8,192` 唯一词时的 `OVERFLOW_TERM` 溢出哨兵。
   - `HistorySearch.find(query, CancellationSignal)` 依次串联：① 当前活跃内存会话实时匹配；② `SearchJournal` 最新 8 条 `<= 64 KiB` 未建索引会话直读核验；③ `SearchIndexDatabase.search` 按 `docid DESC` 动态倍增分页（`128 -> 1024`）召回并通过 `extractMessageTextFromSessionJson` 零全量 DOM 扫描定点提取目标消息原文做精确子句二次核验（单槽 `LastSessionJson` 缓存防多会话驻留 OOM）；④ `HistoryCatalog.matchingTitles` 未索引标题兜底。

### 2.5 两阶段跨库删除清理队列（`HistoryCleanup` + `HistoryMediaIndex`）

- **阶段一（主库事务原子登记）**：删除单条/多条会话、删除角色全部私聊或执行全量清空（`ChatDatabase.deleteSessions` / `deleteCharacterHistory` / `clearAll`）时，在同一个主库 WAL 事务内按 `CLEANUP_PAGE_SIZE = 384` 分页删除 `sessions` 与 `session_catalog`、擦除 `SessionBindingJournal` 未投递绑定、精确扣减 `CatalogCounts`，并将受影响会话 ID、角色删除意图及待检附件名原子写入 `pending_history_cleanup` 表，同时递增 `SearchIndexDatabase.writeGeneration` 封锁旧索引批次。
- **阶段二（后台从属幂等回收）**：`HistoryCleanup.recover` 与 `HistoryMediaMaintenance.recover` 依次清理 `KnowledgeDatabase` 中的孤儿绑定/子角色调用记录与 `SearchIndexDatabase` 中的活跃文档标记，并将可能失去引用的附件推入 `media_retired`。物理删文件完全从属于 `SessionPersistenceCoordinator`（存在待写或失败写任务时立即退让）与 `MediaCleanupQueue`（存在活跃草稿读取/流式回合时挂起），且 `HistoryMediaIndex.advance()` 必须确认全库会话的所有分支（含未选中的隐藏兄弟分支）均已完成反向引用回填且零损坏 JSON 行（任一保留会话 JSON 损坏无法解析即返回 `Step.BLOCKED` 保守保留文件），确认零引用后才物理删除沙箱附件。

---

## 3. iOS 原生端：物理三库隔离、触发器目录维护、单驻留泄洪与 CJK 多元 FTS4

### 3.1 物理三库拓扑（`Application Support/Nuwa/`）

1. **主会话库 `sessions.sqlite3`（`ChatHistoryPersistence.swift`）**：由 `ChatStore` 专用串行队列 `persistenceQueue` 独占访问（开启 `PRAGMA journal_mode = WAL`）；首次启动（`user_version == 0`）自动检测旧版 `sessions.json`，整组解码失败时降级至 `salvageLegacySessionsArray` 逐元素抢救并按 UUID 保留最新 `updatedAt` 升迁至 v1 表结构。
2. **独立倒排全文检索库 `nuwa_search_index.sqlite3`（`SearchIndexStore` in `ChatHistoryPersistence.swift`）**：与主库物理隔离，零主库锁竞争；支持通过 `SearchCancellationToken` 直接调用 SQLite C API `sqlite3_interrupt` 在毫秒级打断慢查询。
3. **角色与世界书工坊库 `nuwa_knowledge.sqlite3`（`KnowledgeDatabase.swift`）**：通过 `NSLock` + `SQLITE_OPEN_FULLMUTEX` + `busy_timeout = 5000ms` 线程安全封装，所有写操作经 RAII `KnowledgeWriteTransaction`（`BEGIN IMMEDIATE` + `SQLITE_TRANSIENT` 绑定 + `requireOwner` 跨角色/跨项目归属校验）原子提交，配套 `AvatarFiles`（`LockedState<Set<String>>` 保护在途暂存 `avatar_<UUID>.jpg` 不被并发 GC 误删）。

### 3.2 SQLite 触发器维护 `session_catalog` 与双线程有界并发解码

- **触发器自动失效与 SQLite C 层 JSON 投影**：
  `sessions(id TEXT PRIMARY KEY, payload BLOB)` 表上安装有 `AFTER INSERT`、`AFTER UPDATE`、`AFTER DELETE` 三个触发器 `invalidate_catalog_*`，一旦正文变更即自动删除旧 `session_catalog` 缓存行。冷启动（以及增量 `write(..., updateCatalog: true)`）通过 `LEFT JOIN` 找出缺失 `rowid`，直接在 SQLite 引擎内执行：
  `json_set(json_remove(CAST(payload AS TEXT), '$.messages', '$.compactions', '$.compactionsUpdatedAt', '$.compactionRetry', '$.autoCompact'), '$.messages', json('[]'))`
  在 C 层剥离庞大的消息树与压缩跨度生成轻量元数据 BLOB（单行损坏仅局部 `catch` 跳过并写入 `AppLogStore` 告警，不阻断整库打开）。
- **分档并发解码（`CatalogDecoding` & `CatalogBatch`）**：
  读取 `session_catalog` 时按 `maxRows = 1,024` / `maxBytes = 512 KiB` 分批：在 `< 5 GiB` RAM 受限设备（`ChatMemoryBudget.isConstrainedDevice`）或单核设备上采用 `.serial` 串行解码；在多核高配设备上通过 `CatalogBatch`（`DispatchQueue.concurrentPerform(iterations: 2)` + 独立 `JSONDecoder` + `autoreleasepool`）有界双核并行经 `SessionCatalogDecoder` 快速还原为 `metadataOnly` 会话数组。侧边栏 UI 由不可变快照 `SessionDrawerSnapshot` 驱动，按 `120` 行增量窗口渲染时间分桶与每个企划组的章节列表。

### 3.3 单驻留内存时间线泄洪机制与 8 字节修订号增量保存

1. **四状态源渲染隔离**：将聊天状态拆离为 `ChatStore`（当前会话编排）、`SessionListStore`（侧边栏摘要，>512 会话移交后台 `syncQueue` 排序分桶）、`LiveReplyStore`（30~72ms 自适应节流刷新的流式单消息）与 `DraftStore`（输入框草稿与预上传队列），保证 50k~300k 目录规模下打字与流式输出零全树重绘。
2. **单驻留泄洪（`ChatStore.evictCleanNonActiveSessions`）**：
   切换激活会话（`selectSession` -> `loadActiveSessionIfNeeded`）、后台落盘确认（`markPersistedAndEvict`）或收到 iOS `didReceiveMemoryWarning` 时，立即将所有非当前激活、无在途流式/压缩任务且修订号已确认落盘的会话卸载为 `metadataOnly`（释放全部消息节点与块数组），同时将预构建的 `timelineCache` 严格限制在 2~3 个槽位内。
3. **零双倍副本的 8 字节修订号追踪（`savedRevisions`）**：
   `ChatHistoryPersistence` 不在内存中保留已加载千轮大对话的“已保存完整副本”，而是仅维护 `savedMetadata: [UUID: SavedMetadata]` 与每会话 8 字节的 `savedRevisions: [UUID: UInt64]`，彻底消除 4GB 设备保存对比时的 2x 内存尖峰。流式生成期间每 `1.5~3s` 同时写入磁盘崩溃恢复文件 `StreamCheckpointStore`（下次启动由 `StreamRecovery` 对账收敛为 `stopped`）与 SQLite `forcedDirtyIDs` 检查点（写盘后故意清空对应 `savedRevisions`，确保流结束 `DONE` 终态必定触发最终落盘）。
4. **两阶段删除清理（`history_cleanup`）**：`ChatStore.beginDeletion` 在 `sessions.sqlite3` 同一事务内删行并写入 `history_cleanup` 清单；提交后由 `retryHistoryCleanup()` 跨库清理工坊绑定与 FTS 索引，并在确认全库 JSON 无损坏且合并存活草稿保护集 `preserving` 后，调用 `HistoryCleanup.removeFiles(in:preserving:)` 仅删除目标目录下一级无引用的常规文件（`.typeRegular`，绝不跟随软链）。

### 3.4 `SearchIndexStore` CJK 单元/二元/三元分词与 `content=""` FTS4

- **分词策略（`SearchTokenizer`）**：针对中文无空格特性，对连续 CJK 序列同时提取单字（1-gram）、二元词组（2-gram）与三元词组（3-gram），配合小写化 ASCII/数字词项写入 `nuwa_search_index.sqlite3` 的 `search_fts USING fts4(tokens, content="", tokenize=simple, order=desc)`。
- **增量更新与可中断查询**：保存会话后后台调用 `indexSessionIncrementalAsync`，通过比对消息级内容哈希仅对新增或编辑过的消息插入新 `doc_id` 并将旧行置 `active = 0`。侧边栏搜索框经 `180ms` 防抖触发查询，新输入到来时旧任务通过 `SearchCancellationToken` 触发 `sqlite3_interrupt` 即刻中止底层游标，召回匹配的 `session_id` 后读取单会话原文计算 `SessionSearchHit`（含 UTF-16 `highlightStart..<highlightEnd` 高亮偏移）并经 `listStore.revision` 校验版本一致性后上屏。

---

## 4. HarmonyOS 原生端：v2 分片 JSON 懒加载、位置编码 FTS4 与低内存保护

### 4.1 目录摘要索引 `index.json` + 按会话 JSON 分片懒加载（`unloaded === true`）

HarmonyOS 原生端（`NativeChatStorage.ets`）摒弃了早期 v1 单文件全量 JSON（`nuwa-native-chat.json`，首次启动自动平滑迁移至 v2），采用**沙箱目录摘要索引 + 独立会话快照分片**架构（`filesDir/nuwa-native-history/`）：

1. **大目录流式编解码与变长头部原地替换（`index.json` + `NativeCatalogPayload.ets`）**：
   - `index.json` 记录 `{ version: 2, activeId, sessions: [{ metadata, file: "session-<uuid>.json", digest: "<64hex-sha256>" }] }`。
   - 当会话数超过 `512`（`CATALOG_BLOCK_ROWS`）或文件超过 `2 MiB`（`LARGE_CATALOG_BYTES`）时，写入按 512 行分块流式刷盘并计算整文件 SHA-256 存入 `NativeCatalogPayload`；读取走 `readLargeIndex`（128 KiB 缓冲 + `TextDecoder(..., { fatal: true })` 按 `},{"metadata":` 边界流式切片解析，每 256~512 行耗时 `>=12ms` 自动调用 `yieldNativeTurn()` 让出主线程）。
   - **纯会话切换 O(1) 目录更新（`captureSelection` -> `NativeCatalogPayload.replaceHeader`）**：在 30 万会话库中仅切换当前激活会话 `activeId` 时，无需重新序列化 30 万条 `sessions` 数组，而是先向 `.tmp` 写入新 JSON 头部，再按 512 KiB 分块边校验旧 `index.json` 全文件 SHA-256 边跳过旧头部直接流式拷贝剩余正文、`fsync` 回读核验并比对原文件 `ino/size/mtime/ctime` 未变后原子 `rename`。
2. **`unloaded === true` 按需懒加载与 SHA-256 强校验**：
   - 冷启动 `loadConversations(context, summariesOnly = true)` 仅为每条索引项构造 `unloadedConversation`（`unloaded: true, messages: []`）并发布单调递增的 `catalogGenerations` 目录令牌。
   - 点击会话时调用 `loadSelectedConversation`（若当前队列仅处于纯 `activeId` 切换窗口 `selectionCheckpoint` 且目标会话 `<= 8` 条消息、`<= 64 KiB`，允许受控并发快读），读取对应 `session-<uuid>.json`，强制核对整文件 SHA-256 等于 `entry.digest` 且消息树父子拓扑完整（`validateConversation`），并将遗留 `pending`/`streaming` 消息收敛为 `stopped`（`recoverInterruptedConversation`）。
   - **崩溃安全恢复日志（`NativeRestoreJournal.ets` + `NativeRestoreCatalog.ets`）**：空库流式恢复或首次迁移前先持久化 `restore.pending` 标记并分配带 28 位事务前缀的文件名；若在最终 `index.json.tmp -> index.json` 原子 `rename` 前崩溃，重启后 `rollback()` 仅按 `REMOVE_CONCURRENCY = 12` 精确清除该事务前缀下的半成品快照、图片与 `.avif-preview.png` 侧车文件。
3. **创作工坊大绑定表分片存储（`NativeCharacterStudioStorage.ets`）**：
   - 状态保存在 `filesDir/nuwa-character-studio/studio-state.json`（硬上限 `32 MiB`），遵循严格的“先成功 `load()` 获租约后才允许 `save()`，且分批加载 `reading` 期间拒绝并发盲写覆盖”约束；当拥有数十万章节 `bindings`（`>1 MiB`）时，`readLargeBindings` 先剥离 `bindings` 空壳做往返规范性校验，再按 `512K` 字符批次切分解析并穿插 `yieldNativeTurn()`。

### 4.2 低内存保护与 `NativeConversationCache` 超大会话即时释放

- **驻留配额与巨型会话特权逐出（`NativeConversationCache.ets`）**：
  仅当会话对象已被 `confirm()` 记入 `saved`（`WeakSet<NativeConversation>`，证明当前内存引用已完整落盘）且不在 `protectedIds`（当前选中会话、活跃流式生成或压缩会话）中时才允许卸载回 `unloaded: true`。常规设备保留最多 **5 个**已加载会话，`NativeDevicePerf` 判定的低性能/低内存设备缩减为 **2 个**；同时对**消息总数 `>= 400`（`GIANT_SESSION_MESSAGE_THRESHOLD`）的非活跃长篇对话执行无条件即时强制卸载**，绝不让千轮小说滞留 ArkTS 堆。
- **两遍低内存删除引用扫描（`NativeHistoryDeletion.ets`）**：
  单删或批删前，`collectDeletionReferences` 仅在内存中保留附件 UUID 集合，按需逐条流式读取未打开会话后立即释放正文引用；若保留会话中存在 `unreadable` 损坏快照无法证明某物理文件零引用，立即清空待删候选集保守保留全部附件。

### 4.3 ArkData RDB 位置编码 FTS4 增量索引与三阶段视口水合检索

1. **UTF-16 码元位置编码分词（`NativeSearchText.ets` + `NativeSearchIndex.ets`）**：
   - 使用 `@kit.ArkData` `relationalStore` 维护独立的 `nuwa_search_index.db`（`indexed_sessions` + `search_docs` + `search_fts USING fts4(tokens, content="", tokenize=simple)`，仅追加 `AUTOINCREMENT doc_id` 避免 FTS4 行删除开销）。
   - `tokenizeForSearchIndex` 对经大小写与全半角 ASCII 宽度等长归一化后的文本（单消息上限 `MAX_INDEXED_UNITS = 32,768` 码元），将**每一个非空白 UTF-16 码元**按顺序编码为不去重的 `u<base36>` 词项（如 `'A' -> u1u`），查询串被 `parseSearchQuery` 解析为最多 8 个连续 `u<base36>` FTS4 双引号短语（最多 128 码元），从而在标准 `simple` 分词器上实现任意汉字、英文中缀、标点与 Emoji 序列的**零二元跨距假阳性精确短语匹配**。
   - 写入每批封顶 `MAX_INSERT = 40` 行（规避 SQLite 999 绑定变量上限）；读取在 API 26+ 使用 `queryByStep` 流式游标、API <26 回退至主键/rowid 键集游标，并通过单一整数 `verifiedGeneration` 在目录未变时以 O(1) 跳过 30 万行 `indexed_sessions` 覆盖率比对。
2. **三阶段无跳动搜索与视口延迟水合（`NativeHistorySearch.ets`）**：
   - **阶段一（`firstSearchPage` 首屏顺序快筛）**：在 `1000ms` 预算内严格按侧边栏分组从头检查短会话（`<= 8` 条消息且文件 `<= 64 KiB`）；一旦遇到无法即时判定的大对话或潜在标题匹配立即停止投机，确保完整 FTS 结果返回时首屏已有条目绝不在用户手指下发生插入跳动。
   - **阶段二（FTS4 规划与 `deferred: true` 视口水合）**：调用 `index.plan()` 获取匹配表；对已确认 `digest` 一致且无需超长复核的离屏命中仅生成 `{ deferred: true, snippet: '' }` 轻量占位，**仅对首屏 `previewLimit`（60 行）或用户滚动进入视口的条目调用 `hydrateSearchPage` 加载会话正文提取高亮片段**。
   - **阶段三（未覆盖快照增量回退与后台 `backfillSearchIndex`）**：索引缺失、摘要已过期或超 32,768 码元需复核（`needsVerification`）的会话进入 `pending` 队列逐条读取复核（每 `200ms` 增量推送进度）。日常空闲时，`backfillSearchIndex` 将新建短会话按最多 **20 条/事务**批量建索引，并在流式生成期间通过 `hooks.paused()` 自动退让。

---

## 5. Web 端（含 Capacitor 壳）：IndexedDB 多表架构、Web Locks 协调与双区间自适应检索

### 5.1 IndexedDB 多 ObjectStore 冷热分表架构

Web 端存储引擎（`chat-demo/src/services/chat/db.ts`，数据库名 `chat-demo`，演进至 `DB_VERSION = 12`）将架构上的“目录表 / 正文表 / 附件表 / 暂存与容灾层 / 全文检索层”映射为 6 个物理 ObjectStore 与零配额膨胀检索流水线：

| 架构逻辑分层 | `db.ts` 物理 ObjectStore / 模块 | 主键与索引设计 | 核心职责与一致性不变量 |
| :--- | :--- | :--- | :--- |
| **目录摘要表** (`sessions_catalog`) | `sessionSummaries` | `keyPath: 'id'`；多值索引 `fileIds` (`{ multiEntry: true }`) | 仅存 `{ id, title, createdAt, updatedAt, pinnedAt, fileIds[] }`；冷启动分页加载（常规 `8192` / 低配 `512`），若与 `sessions` 主键集失步自动触发 `rebuildSummariesFromSessions` 全量自愈。 |
| **会话正文表** (`session_bodies`) | `sessions` | `keyPath: 'id'` | 存储完整树状 `Session`（消息分支、工具块、`compactions`）；与 `sessionSummaries` 必须在同一 `readwrite` 事务内原子同步。 |
| **去重附件表** (`attachments`) | `files` | `keyPath: 'id'` | 存储 `{ id, blob: Blob, revision }`；分支克隆零拷贝共享 `id`，`deleteSession` 仅当 `sessionSummaries.index('fileIds').count(id) === 0` 时物理删除原件。 |
| **两阶段导入暂存** (`staging`) | `sessionsStaging` / `filesStaging` | `keyPath: 'id'` | ZIP 流式解压期仅写暂存表，全部 CRC 与索引核验通过后在单一 `commitStaging` / `mergeStaging` 事务内原子合入正式表并清空暂存。 |
| **原生容灾墓碑表** (`vault_tombstones`) | `vaultDeletes` | `keyPath: 'id'` (`session:<id>`) | Capacitor Android 双写保护：删会话同事务写入墓碑，直至 `SessionVault`（`filesDir/nuwa_vault/sessions/<id>.json.gz`）确认物理删除才清除墓碑，杜绝冷启动幽灵复活。 |
| **全文检索层** (`fts`) | `db.ts:searchSessionIdsByContent` | 复用 `sessions` 主键 B-tree 有界游标 | 不额外建冗余倒排 ObjectStore（规避 300k 会话双倍磁盘配额溢出），采用内存标题快筛 + 首屏点读 + 双有界区间并发自适应时间片扫描。 |

### 5.2 Web Locks 跨标签页写协调、防抖队列 `SessionWrites` 与连接自愈

1. **跨标签页互斥锁 `HistoryOperations`（`services/chat/history/operations.ts`）与 `historyEpoch`**：
   - 所有涉及 `*Staging` 暂存区读写、全量替换（`replaceHistory`）、增量合并（`mergeHistory`）与启动残留清理的任务均交由 `historyOperations.run()` 串行执行，并在支持的浏览器中申请 `navigator.locks.request('nuwa-history-staging', ...)` 跨标签页互斥锁。
   - 全局破坏性变更前先中止所有在途流式请求与压缩任务，递增 `sessionStore.ts` 中的 `historyEpoch` 世代号，使一切在途 `ensureSessionLoaded` 与旧删除请求返回后自动作废。
2. **按会话折叠写队列 `SessionWrites`（`services/chat/sessionWrites.ts`）与 80ms 镜像防抖**：
   - 高频流式刷帧（常规 rAF / 低配 48ms）与连续编辑调用 `persist(sessionId, newFiles)` 进入 `SessionWrites.enqueue`：同一会话在上一事务未完成前的多次更新自动折叠为最新 `Session` 快照并累加待落盘 `Blob[]`；写盘失败按 `1000ms -> 2500ms -> 5000ms` 阶梯退避重试 3 次，落盘确认前始终在内存中钉住 `Blob` 引用供图片预览、分支克隆与归档导出兜底。
   - Android Capacitor 宿主下，`mirrorSessionToVault` 采用 **80ms 定时器防抖**将大对象 `JSON.stringify` 移出 IndexedDB 事务生命周期外异步投递给原生单线程 `SessionVault`（`.tmp` + `fsync` + `ATOMIC_MOVE`），彻底消除大对话序列化阻塞导致 IDB `TransactionInactiveError` / `TimeoutError`。
   - 页面触发 `visibilitychange(hidden)` 或 `pagehide` 时，同步排空 `streamFlushes`、重入队未完成写任务并立即执行 `flushPendingVaultMirrors()`；息屏恢复后若 WebView 回收了底层 IDB 连接，`withDbReconnect` 捕获 `InvalidStateError` 自动重置 `dbPromise` 静默重连重试一次。
3. **LRU 正文缓存淘汰（`sessionStore.ts:trimSessionCache`）**：
   - `sessionCache` 常规设备上限 **5 条**、`devicePerf.ts` 探测到的低配设备（`<=4GB` RAM / `<=4` 核 / 旧版 WebView）上限 **2 条**；收到原生 `dsapp:low-memory` 信号时进一步紧缩至 **1 条**并清空 Markdown AST 缓存（`clearMdAstCache()`）。凡处于 `activeId`、`streaming`、`compacting`、`sessionWrites.has(id)` 或 `deletingSessions` 的会话一律豁免淘汰。

### 5.3 30 万会话双区间并发自适应时间片检索（`searchSessionIdsByContent`）

1. **小库直读与大库首屏防闪烁预览**：
   - 先对内存常驻的 `sessionSummaries` 完成 0ms 标题大小写折叠匹配（命中 ID 记入 `skipIds` 免扫正文）。
   - 待查候选 `<= 4,096` 条时直接按 8 条/批短只读事务点读；超过 `4,096` 条（如 300,000 会话库）时，由于 IndexedDB 主键字典序与侧边栏“置顶 + 更新时间倒序”不一致，先按侧边栏展示顺序点读前 `preview.limit` 条候选并触发 `preview.show()`，实现首屏零闪烁即时可点（经 `search-browser.cjs` 96MB 堆上限 30 万会话实测零错配、零假空态）。
2. **31 抽样中位数双有界区间并发时间片扫描**：
   - 从 `summaries` 等距抽取 31 个样本 ID 排序取中位数 `pivot`，将全表切分为 `(-∞, pivot)` 与 `[pivot, +∞)` 两个互不重叠的有界 `IDBKeyRange` 并发执行 `scanRange`（后半区命中暂存至 `later[]` 结束后按序合并）。
   - **自适应缩窗与 8ms 写让路**：每个短 `readonly` 事务最多连续读取 4 页（常规初始页长 `24`、低配 `16`）；处理完当页立即 `page.length = 0` 释放大消息树引用。若单页读取耗时 `> 12ms`（遇到数兆长篇小说会话），立即将页长缩减为 `4`；若 `< 4ms` 则按 `+4` 渐进恢复；单事务累计运行满 `8ms` 立即主动退出循环关闭事务，确保后台流式回复持久化写事务永不被全表搜索饿死。

---

## 6. 全链路时序图与四端精确 `文件:函数` 对照表

### 6.1 冷启动分页、按需懒加载、流式落盘与全文检索端到端时序图

```mermaid
sequenceDiagram
    autonumber
    actor User as "用户 / UI 视口"
    participant VM as "状态编排层 (ViewModel / Store)"
    participant Catalog as "轻量目录层 (session_catalog / index.json / sessionSummaries)"
    participant Body as "正文存储层 (sessions / session-uuid.json)"
    participant FTS as "检索引擎层 (nuwa_search_index / searchSessionIdsByContent)"

    Note over User,FTS: 阶段一：30 万会话冷启动（零正文解码）
    User->>VM: 启动应用
    VM->>Catalog: 读取首屏目录页 / 轻量摘要流 (Android 256条游标 / iOS 双核解码 / Harmony index.json / Web 分页对账)
    Catalog-->>VM: 返回仅元数据会话壳 (hasLoadedMessages=false / unloaded=true)
    VM-->>User: 首屏侧边栏就绪，后台异步启动孤儿清理与 FTS 缺口回填 (backfill)

    Note over User,FTS: 阶段二：点击会话按需懒加载与单驻留/LRU 泄洪
    User->>VM: 点击打开目标历史会话 S1
    VM->>VM: 卸载非活跃已落盘干净大对话 (iOS 单驻留泄洪 / Harmony Cache>=400即卸 / Web trimSessionCache)
    VM->>Body: 单快照按需读取 S1 正文 (Android simpleQueryForString / Harmony SHA-256 核验 / Web tx.store.get)
    Body-->>VM: 返回完整消息分支树并收敛遗留 streaming->stopped
    VM-->>User: 投影活跃分支时间线滑窗 (Android <=120条窗口)

    Note over User,FTS: 阶段三：流式生成检查点与异步增量索引
    User->>VM: 发送提问并接收 SSE 流式增量
    loop 每 1.5s~3s 或字数达阈值
        VM->>Body: 单写队列写入流式检查点 (commitSeq / forcedDirtyIDs 保护，暂不触发 FTS 完结票据)
    end
    VM->>Body: 流正常结束 (DONE)，单事务提交正文 + 更新目录 + 生成 SearchJournal 票据 / 刷出 Vault 镜像
    Body--)FTS: 后台索引线程按 content_hash / digest 增量分词更新 contentless FTS4 并精确核销 seq 票据

    Note over User,FTS: 阶段四：可取消多源融合全文检索与段落跳转
    User->>VM: 输入搜索词 (140ms~180ms 防抖，取消上一轮 CancellationSignal / sqlite3_interrupt / AbortSignal)
    VM->>Catalog: 合并当前内存活跃会话 + 未入索引近期短会话 (<=64 KiB) / 首屏短会话快筛
    VM->>FTS: FTS4 order=desc 分页查询 或 Web 双区间 8ms 时间片并发扫描
    FTS->>Body: 按需流式提取命中消息原文做精确子句二次核验 (Harmony 离屏 deferred 延迟至视口水合)
    Body-->>VM: 返回去重会话命中与高亮片段 (snippet + messageId + roundNum)
    User->>VM: 点击搜索结果项
    VM->>Body: 按需加载目标会话，时间线滑窗以 messageId 居中定位并闪烁高亮命中段落
```

### 6.2 四端核心持久化与检索链路精确 `文件:函数` 对照表

| 核心流程环节 | Android 原生 (`android-native/.../nativeapp/`) | iOS 原生 (`ios/Nuwa/`) | HarmonyOS 原生 (`harmony/entry/src/main/ets/`) | Web / Capacitor (`chat-demo/src/services/`) |
| :--- | :--- | :--- | :--- | :--- |
| **数据库初始化与损坏保护** | `data/PreserveDatabase.kt:DatabaseHeader`、`data/HistoryStorage.kt:HistoryStorage.get` | `Services/ChatHistoryPersistence.swift:ChatHistoryPersistence.load`、`Services/KnowledgeDatabase.swift:openLocked` | `native/NativeChatStorage.ets:readIndex`、`native/NativeRestoreJournal.ets:pending` | `chat/db.ts:getDB`、`chat/db.ts:withDbReconnect` |
| **冷启动目录对账与游标分页** | `data/ChatDatabase.kt:prepareCatalog`、`reconcileCatalog`；`data/HistoryCatalog.kt:HistoryCatalog.page`；`data/CatalogCounts.kt:read` | `Services/ChatHistoryPersistence.swift:load` (`invalidate_catalog_*` 触发器 + `CatalogBatch.decode`)；`Services/SessionDrawerSnapshot.swift:prepare` | `native/NativeChatStorage.ets:loadConversations` (`summariesOnly=true` + `readLargeIndex`)；`native/NativeSidebarDirectory.ets:partitionSidebarSessions` | `chat/db.ts:loadSessionSummaries`、`rebuildSummariesFromSessions`；`chat/sessionStore.ts:initChat` |
| **工坊与跨库目录联合查询** | `data/KnowledgeDatabase.kt`；`data/StudioHistory.kt:ordinary` / `project` / `dedicated` (`:memory:` `ATTACH`) | `Services/KnowledgeDatabase.swift:loadAllSessionBindings`；`Services/CharacterStudioStore.swift` | `native/NativeCharacterStudioStorage.ets:load` (`readLargeBindings`)；`native/NativeSidebarDirectory.ets:sidebarProjectPage` | *(无工坊分库)* |
| **单会话按需懒加载与大载荷安全读** | `data/HistorySql.kt:readSessionPayload` (`simpleQueryForString`)；`data/ChatDatabase.kt:loadSession` | `Services/ChatHistoryPersistence.swift:loadSession`；`Services/ChatStore.swift:loadActiveSessionIfNeeded` | `native/NativeChatStorage.ets:loadSelectedConversation`、`readIndexedConversation` (SHA-256 核验) | `chat/db.ts:loadSession`；`chat/sessionStore.ts:selectSession` -> `ensureSessionLoaded` |
| **单写通道、流式检查点与头部快写** | `data/SessionPersistenceCoordinator.kt:enqueueCommit`、`enqueueCheckpoint`、`flush`；`data/ChatDatabase.kt:commitSession` (`FastJsonWriter`) | `Services/ChatStore.swift:scheduleSave`；`Services/ChatHistoryPersistence.swift:save` (`forcedDirtyIDs`)；`Services/StreamCheckpoint.swift` | `native/NativeChatStorage.ets:saveConversations`、`commitHistory`；`native/NativeCatalogPayload.ets:replaceHeader` | `chat/sessionWrites.ts:SessionWrites.enqueue`；`chat/db.ts:saveSession`、`mirrorSessionToVault`；`chat/history/operations.ts:HistoryOperations.run` |
| **有界内存淘汰与泄洪保护** | `ui/screens/ChatHistoryWindow.kt:ChatHistoryWindowState` (120 条滑窗)；`MainActivity.kt:onTrimMemory` | `Services/ChatStore.swift:evictCleanNonActiveSessions` (单驻留泄洪 + 8B `savedRevisions`) | `native/NativeConversationCache.ets:evictable` (常规 5 / 低配 2 / `>=400` 即卸) | `chat/sessionStore.ts:trimSessionCache` (常规 5 / 低配 2 / 告警 1) + `app/devicePerf.ts:onLowMemory` |
| **分词器与无内容 FTS4 增量索引** | `data/SearchTokenizer.kt:tokenizeForHistory`；`data/SearchJournal.kt:tickets` / `acknowledge`；`data/HistoryIndexer.kt:indexCommitted` / `backfill`；`data/SearchIndexDatabase.kt:indexSessionsIncremental` | `Services/ChatHistoryPersistence.swift:SearchTokenizer` (CJK 1/2/3-gram)、`SearchIndexStore.indexSessionIncrementalAsync` | `native/NativeSearchText.ets:tokenizeForSearchIndex` (`u<base36>`)；`native/NativeSearchIndex.ets:NativeSearchIndexStore.indexSessionIncremental`、`indexNewShortSessions`；`native/NativeHistorySearch.ets:backfillSearchIndex` | *(无独立倒排表，零配额膨胀)* |
| **多源全文检索与视口片段提取** | `data/HistorySearch.kt:HistorySearch.find`；`data/ChatDatabase.kt:pendingSearchSession` (`64 KiB` 快筛)；`data/SearchTokenizer.kt:extractMessageTextFromSessionJson` | `Services/ChatHistoryPersistence.swift:SearchIndexStore.search` (`SearchCancellationToken` -> `sqlite3_interrupt`)；`Services/SessionSearchSnapshot.swift` | `native/NativeHistorySearch.ets:searchHistory` (`firstSearchPage` -> `index.plan` -> `hydrateSearchPage`) | `chat/db.ts:searchSessionIdsByContent` (首屏 `preview` + 31 抽样 `pivot` 双区间自适应 `scanRange`) |
| **两阶段级联删除与附件引用计数 GC** | `data/ChatDatabase.kt:deleteSessions` / `clearAll`；`data/HistoryCleanup.kt:enqueue` / `recover`；`data/HistoryMediaIndex.kt:advance`；`data/HistoryMediaMaintenance.kt:recover` | `Services/ChatStore.swift:beginDeletion`、`retryHistoryCleanup`；`Services/HistoryCleanup.swift:removeFiles`；`Services/AvatarFiles.swift:reclaim` | `native/NativeHistoryDeletion.ets:collectDeletionReferences`；`native/NativeBackupFiles.ets:pruneBackupImages`；`native/NativeStudioAvatarFiles.ets:published` | `chat/db.ts:deleteSession` (`fileIds` 多值索引计数 + `vaultDeletes` 墓碑)、`retryVaultCleanup` |

---

## 7. 并发读写一致性保障与已发现流程风险点

### 7.1 并发读写一致性五大保障机制

1. **快照读与单写通道解耦**：Android（3 个独立 WAL 库 + `simpleQueryForString()` 单语句快照 + `SearchIndexDatabase.writeLock` 分词锁分离）、iOS（`persistenceQueue` + `SearchIndexStore` 独立句柄）、HarmonyOS（`pendingStorage` 串行队列 + `selectionCheckpoint` 短会话不可变快照重叠读 + RDB `operations` 队列）与 Web（`SessionWrites` 按会话合并 + `HistoryOperations` Web Locks 跨标签互斥 + 8ms 搜索短事务让路），确保 30 万规模后台建索引或全表检索期间前台发消息、切会话零锁死。
2. **单调世代栅栏防乱序回滚**：Android `SessionPersistenceCoordinator` 以 `commitSeq` 与 `deletedThrough` 拦截迟到流式检查点，以 `SearchIndexDatabase.writeGeneration` 拦截删后迟到的索引写入；iOS 以 `savedRevisions` + `forcedDirtyIDs` 保障终态必落盘；HarmonyOS 以 `checkCurrent()` 世代回调在最终 `rename` 前复核内存状态未漂移；Web 以 `historyEpoch` 作废跨全量替换/清空的在途旧读取。
3. **跨库/跨层预写日志最终一致**：Android `SessionBindingJournal`、`SearchJournal`、`HistoryCleanup`，iOS `history_cleanup`，HarmonyOS `NativeRestoreJournal`（`restore.pending`），以及 Web `vaultDeletes` 均与主表变更在同一原子事务（或同一 `rename` 提交点前）落盘，任何时刻发生进程强杀重启后均可幂等前滚或回滚。
4. **损坏隔离与防空壳覆写**：四端均严格禁止未加载正文的目录摘要壳覆写底层正文记录；单条会话 JSON 损坏仅标记为 `unreadable` 或跳过该行，绝不触发整库静默清空，且在存在任何 `unreadable` 保留行时自动冻结物理附件垃圾回收（`Step.BLOCKED` / 清空待删候选），遵循“宁留孤儿文件，不删用户原件”的安全底线。

### 7.2 代码走查已发现的存储与检索流程风险点

| 风险等级 | 平台与精确位置 | 隐患机理与触发路径 | 建议演进方向 |
| :--- | :--- | :--- | :--- |
| **Medium-High** | **Web**<br>`chat-demo/src/services/chat/sessionStore.ts:404, 713, 756` | **未缓存会话取消置顶竞态复活旧 `pinnedAt`**：`togglePinSession` / `setSessionsPinned` 取消置顶时执行 `delete next.pinnedAt`（对象上不再存在 `pinnedAt` 自有键）。若此时在途 `ensureSessionLoaded(id)` 刚读出带旧时间戳的 `stored`，第 404 行执行 `{ ...settled, ...summary }` 因 `summary` 无 `pinnedAt` 键而无法覆盖 `settled.pinnedAt`，随后第 407 行 `persist(id)` 将旧置顶状态重新写回 IndexedDB。 | 与 `backup.ts:73` 对齐，显式合并 `pinnedAt: summary.pinnedAt`（或在 `SessionSummary` 中统一使用 `pinnedAt?: number \| undefined` 显式赋 `undefined`）。 |
| **Medium** | **Android**<br>`android-native/.../data/ChatDatabase.kt:524-545` | **遗留 `searchSessionIds()` 无事务逐行写锁与坏行永久饥饿**：`SELECT ... LIMIT 500` 懒回填旧版 `session_search` 表时，在显式事务外循环调用最多 500 次 `upsertSearchRow(wdb, sess)`（绕过 `SessionPersistenceCoordinator` 产生 500 次独立 WAL 自动提交锁）；且遇到无法解码的损坏 JSON 行时直接 `continue` 留空 `ss.id IS NULL`，坏行将永久占据 `LIMIT 500` 配额阻塞后续正常会话回填。 | 主UI检索已迁移至 `HistorySearch` + `SearchIndexDatabase`，应废弃或移除遗留 `searchSessionIds`，或包裹单批非独占事务并为坏行写入空串占位墓碑。 |
| **Medium** | **Android & iOS**<br>`SearchIndexDatabase.kt:160, 234`<br>`KnowledgeDatabase.kt:127-146`<br>`KnowledgeDatabase.swift:188, 999` | **无内容 FTS4（`content=""`）软删除倒排词条长期累积**：SQLite `content=""` FTS4 表不支持不带原词表的常规单行删除，两端在消息/记忆/世界书反复编辑或删除时仅将辅助表 `search_docs` / `knowledge_fts_docs` 置为 `active = 0` 并插入新 `doc_id`。高频改写数万次后，死词条仍在底层倒排链中被 `MATCH` 扫过后再由 `JOIN ... WHERE active = 1` 过滤。 | 增加死文档比例水位检测（如 `COUNT(active=0) > MAX(2000, COUNT(active=1))`），在后台空闲且无前台查询时按批重建 FTS 表。 |
| **Medium** | **Web**<br>`chat-demo/src/services/chat/sessionStore.ts:724-765, 837-856` | **全库维护缺 `historyEpoch` 栅栏 & 批量置顶写事务风暴**：① `applySessionMaintenance` 执行 `db.bulkUpdateSessions` 期间未递增 `historyEpoch`，在途 `ensureSessionLoaded` 返回后可能将维护前旧快照写回缓存；② `setSessionsPinned` 在 `ids.forEach` 内逐条触发 `sortSessions` 状态更新与独立 `db.setSessionPinned` IDB `readwrite` 事务，多选上百会话时引发主线程重复排序与事务排队抖动。 | `applySessionMaintenance` 前递增 `historyEpoch`；为 `db.ts` 增加单事务批量 `setSessionsPinnedBatch(ids, pinnedAt)` 并单次更新 Zustand `sessions`。 |
| **Medium** | **HarmonyOS**<br>`harmony/entry/src/main/ets/native/NativeSearchText.ets:124-142` | **搜索摘要切片边界可能截断 UTF-16 代理对**：`extractSearchSnippet` 按固定码元半径（前 `16`、后 `36`）计算 `rawStart` / `rawEnd` 并逐 `charAt` 拼接，未像 `NativeChatAttachments` 那样避让高低代理项边界；当 Emoji 或 CJK 扩展 B+ 汉字恰好跨窗口边界时会产出孤立代理项（渲染为 `\uFFFD`）。 | 在确定 `rawStart` 与 `rawEnd` 时检查 `charCodeAt` 是否落在 `0xDC00..0xDFFF`（起点后移 1）或 `0xD800..0xDBFF`（终点前移 1）。 |
| **Low-Medium** | **iOS**<br>`ios/Nuwa/Services/AppLogStore.swift:121-124, 221-232` | **清空诊断日志未取消 400ms 防抖保存任务**：`AppLogStore.clear()` 清空了内存数组与 `UserDefaults` 键，但未调用 `pendingSaveTask?.cancel()`；若清空前 400ms 内刚记录过日志，睡眠唤醒的后台任务会将清空前的旧日志快照重新写回磁盘。 | 在 `clear()` 首行调用 `pendingSaveTask?.cancel(); pendingSaveTask = nil`。 |
