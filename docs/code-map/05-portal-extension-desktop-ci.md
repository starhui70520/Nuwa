# Nuwa 外围生态与基础设施全景架构与全量代码地图（Portal / Chrome Extension / Desktop-Qt / CI-CD，120 Files）

- **覆盖子系统与工程目录**：
  1. **官方发布门户与诊断中心（`portal/`，`60` 个文件）**：Express `4.21` + MinIO `8.0`（S3 ETag CAS 乐观并发、60s 分布式租约锁与 `absentSince`/`withdraw` 清理栅栏）+ React `18.3` / Vite `6.1` / Tailwind CSS `v4` 公开门户与统一管理后台 SPA（`113` 项离线回归用例全绿）。
  2. **Chrome 历史迁移浏览器扩展（`extension/`，`5` 个文件）**：Manifest V3（`v0.2.0`）Service Worker + 隔离世界 Content Script，自动拦截或手动分片传输 DeepSeek 官方导出 ZIP 至 Nuwa 客户端（`19` 项沙箱用例全绿）。
  3. **Qt 6 原生桌面客户端（`desktop-qt/`，`26` 个文件）**：CMake `NuwaPC v0.3.3` / `C++20` / `Qt6`（`Core` / `Gui` / `Widgets` / `Network` / `Sql` / `Test`）静态核心库 `NuwaCore`，内置双 SQLite `DELETE` 原子回滚日志（`ATTACH studio` 跨库原子事务、FTS4 知识库 + FTS5 历史检索）、Windows DPAPI 凭据加密保护（`CredentialProtector`）与两阶段群像导演流式编排器。
  4. **跨平台构建、300k 云端真机压测与商店发布流水线（`.github/` & `scripts/ci/`，`29` 个文件）**：覆盖 Android APK、HarmonyOS HAP/APP（华为 AGC）、iOS IPA（App Store Connect TestFlight）、Web GitHub Pages 及 Firebase Test Lab 30 万会话极限压测与跨代 4GB 降级巡检矩阵（`67` 项 Node/Python 契约与静态审计用例全绿）。
- **全量代码地图覆盖规模**：**`120 / 120` 个文件（`portal/` `60` + `extension/` `5` + `desktop-qt/` `26` + `.github/` `27` + `scripts/ci/` `2`，100% 完整索引，零遗漏、零重复）**

---

## 1. 外围生态与基础设施四大子系统架构全景图

Nuwa 外围生态与持续交付基础设施围绕“**零信任编译签名隔离、无数据库中间件的 S3 条件写强一致分发、跨上下文零落盘隐私迁移、以及纯本地 BYOK 桌面双库并发持久化**”四大工程支柱构建：

```mermaid
flowchart TD
    subgraph SUB_CI["④ 跨平台构建、300k 云测与发布基础设施 (.github/workflows & .github/scripts & scripts/ci)"]
        CI_VER["resolve-release-version.mjs & ios-release-policy.mjs (X.Y.Z 语义版本派生 / 十进制 versionCode / 分支与 Tag 门禁)"]
        CI_BUILD["零 Secrets 编译与离线回归阶段 (build-apk / build-hap / build-ipa / pages / KVM android-simulator & ios-simulator)"]
        CI_SIGN["隔离签名与双端校验阶段 (sign-android-apk.sh / sign-harmony-hap.sh & verify-harmony-hap.py / sign-ios-archive.py 临时 Keychain)"]
        CI_STORE["商店自动分发管线 (publish-android-portal.sh / upload-ios-testflight.sh & distribute-testflight-external.mjs / upload-huawei-test-package.mjs)"]
        CI_FTL["Firebase Test Lab 300k 极限压测矩阵 (scalelab 零 INTERNET 校验 / Android 真机矩阵 / iOS Tier1 8GB -> Tier2 & Tier3 4GB 阶梯降级 / 脱敏指标归因)"]
    end

    subgraph SUB_PORTAL["① 官方发布门户、研究专栏与诊断上报中心 (portal/)"]
        P_SPA["React 18 公开门户与统一管理台 SPA (PublicPortal / HomePage / ResearchPage DOMPurify / AdminPanel 内存态 Token / AdminBuilds & Articles & Reports)"]
        P_API["Express 4 安全接入与业务路由层 (access.ts SHA-256 timingSafeEqual & 8192-IP 限流 / releases / downloads / articles / media 12B 魔数沙箱 / reports)"]
        P_TX["两阶段事务与崩溃自愈层 (ReleaseStorage pendingPackages 预登记与 SHA-256 回读 / StorageService reports 脏标记前滚对账与两键墓碑删除)"]
        P_LOCK["双驱动并发控制与 CAS 原语层 (StorageBackend 单源绑定 / conditionalObjects If-Match ETag CAS / minioGuard 60s 租约 20s 续期 / 256 分桶 package-xx 锁)"]
        P_STORE["私有存储与容器边界 (MinIO 127.0.0.1 非 root 容器或 Local 原子 rename / requirePrivateBucket 禁匿名策略 / downloadSigner 公网单对象预签名隔离)"]
    end

    subgraph SUB_EXT["② Chrome MV3 DeepSeek 导出拦截与分片迁移扩展 (extension/)"]
        EXT_SRC["双源输入与同源门禁 (chrome.downloads 监听 chat.deepseek.com 官方导出 file:/// 流 / popup.js 手动选包与动态最小 host_permissions 授权回收)"]
        EXT_SW["MV3 Service Worker 编排器 (background.js / transfer.js: 192KiB Base64 分片 / 512MiB 硬上限 / 零 chrome.storage 字节落盘 / transferPhase 防重放状态机)"]
        EXT_CS["隔离世界桥接脚本 (content.js 顶层 frameIds:0 注入 / DSAPP_PROBE 500ms 握手 -> BEGIN -> CHUNK -> COMMIT 120s 确认 / window.postMessage 同源投递)"]
        NUWA_WEB["目标 Nuwa Web / 本地客户端接收端 (dsapp:import-probe IndexedDB 就绪回执 / dsapp:import-zip 流式归档导入与结果确认)"]
    end

    subgraph SUB_QT["③ Qt 6 / C++20 原生桌面客户端 (desktop-qt/ NuwaPC & NuwaCore)"]
        QT_UI["Qt Widgets 主工作台与模态工坊 (NuwaMainWindow / 64 条视口分页 / MessageTextLabel 16384 UTF-16 折叠门控 & 8192 分段阅读器 / 四大业务 Dialogs)"]
        QT_AUTH["纯 API Key 凭据隔离与零自更新边界 (AppSettings 零网页 OAuth 会话 / 切 Base URL 或协议自动清空 Key / QSaveFile 原子配置与读损坏写熔断 / 零内置 WinSparkle 或 Sparkle)"]
        QT_AI["多协议 SSE 流式与两段式导演编排 (AiOrchestrator / SseStreamSession: OpenAI & Anthropic & Gemini 归一化 / 同源重定向 / OpenAI thinking 400 自动降级 / Director Pass1 -> 3 角色隔离演绎 -> Pass2)"]
        QT_DB["双 SQLite DELETE 原子回滚与混合检索引擎 (ChatDatabase SHA-256 ChatRevision 乐观锁 & ChangedSuffix 增量写 / ATTACH studio 跨库 RAII 事务 / DPAPI CredentialProtector / KnowledgeDatabase FTS4 三层检索与信息迷雾 / History 独立线程 FTS5 十六进制词元索引)"]
    end

    CI_VER --> CI_BUILD
    CI_BUILD --> CI_SIGN
    CI_SIGN --> CI_STORE
    CI_VER --> CI_FTL
    CI_BUILD --> CI_FTL

    CI_STORE -->|"Bearer CI_DEPLOY_TOKEN (HTTPS 禁重定向上传 APK)"| P_API
    P_SPA -->|"fetch / XHR 进度上传与 AbortSignal"| P_API
    P_API --> P_TX
    P_TX --> P_LOCK
    P_LOCK --> P_STORE

    EXT_SRC --> EXT_SW
    EXT_SW -->|"chrome.tabs.sendMessage (锁定 documentId)"| EXT_CS
    EXT_CS -->|"同源 window.postMessage (dsapp:import-zip)"| NUWA_WEB

    QT_UI --> QT_AUTH
    QT_UI --> QT_AI
    QT_UI --> QT_DB
    QT_AUTH --> QT_AI
    QT_AUTH --> QT_DB
    QT_AI -->|"retrieveKnowledge (角色受限视角 vs 导演全局视角)"| QT_DB
```

---

## 2. 各子系统核心状态、锁与安全边界矩阵

### 2.1 `portal/` — MinIO 60s 分布式 CAS 租约锁、两阶段发布与问题日志墓碑不变量矩阵

Portal 服务端摒弃外部关系型数据库与 Redis 依赖，完全依托**对象存储 S3 条件写（`If-Match` / `If-None-Match`）或本地 POSIX 原子重命名**构建强一致并发与崩溃自愈状态机：

| 状态域 / 安全边界 | 核心实现位置 | 锁协议、TTL 契约与持久化结构 | 崩溃一致性与安全防护不变量（Fail-Closed Invariants） |
| :--- | :--- | :--- | :--- |
| **启动期条件写探活与单数据源绑定** | `storageBackend.ts` (`connect`), `conditionalObjects.ts` (`verifyWriteConditions`), `privateStorage.ts` (`requirePrivateBucket`) | 启动时对 `metadata/write-conditions.json` 连续执行 `If-None-Match: *` 与随机 UUID `If-Match` 双重冲突探针；单进程终身绑定 `minio` 或 `local` 单一驱动 | 1. **拒绝弱语义网关**：若底层 S3 网关静默忽略条件写请求头未返回 `412 PreconditionFailed`，服务直接拒绝启动。<br>2. **绝不跨源降级**：MinIO 故障时严格返回脱敏 `503`（`StorageFailure('unavailable')`），绝不回退读写本地磁盘造成脑裂。<br>3. **私有桶强制审计**：检测到匿名或通配符 `*` Bucket Policy 立即阻断启动；`metadata/initialized.json` 哨兵防止 `releases.json` 意外丢失时误将生产库重置为空种子库。 |
| **清单乐观并发 CAS (`manifest` 域)** | `conditionalObjects.ts` (`readObject`, `conditionalPut`), `releaseStorage.ts` (`mutateManifest`), `storageLocks.ts` (`retryConflicts`) | MinIO 模式不加锁文件，通过 `WeakMap<StoredManifest, string \| null>` 绑定单次 `GET` 响应 `ETag`；`makeRequestAsyncOmit` 绕过 SDK 分片阈值强制单请求带 `If-Match` 条件 `PUT` | 并发写遇 HTTP `412`（`StaleObject`）时由 `retryConflicts` 带随机抖动指数退避重跑纯函数 `mutateManifest`（最多 `12` 次）；大体积（500 MB）安装包字节传输期间**绝不持有** `manifestQueue` 互斥锁，确保公开下载与文章读取零阻塞。 |
| **MinIO 60s 分布式租约锁与 256 分桶隔离** | `storageLocks.ts` (`LEASE_MS = 60_000`, `minioGuard`, `localGuard`, `packageScope`), `storageBackend.ts` (`AsyncLocalStorage`) | 锁对象 `metadata/locks/<scope>.json` 记录 `{ owner: UUID, until: now + 60000 }`；后台 `.unref()` 定时器每 **`20s`（`LEASE_MS / 3`）** CAS 续期；安装包按 SHA-256 前缀划分为 `package-00`..`package-ff` 共 **256 个分桶作用域** | 1. **贯穿式失锁熔断**：`AsyncLocalStorage` 追踪当前协程持有的全部 `Guard` 与每键 `ETag`，每次落盘前调用 `checkGuards()` 校验租约未超时，释放锁时携带自身 `version` ETag 置 `until: 0`，杜绝过期旧主覆盖新主锁。<br>2. **本地跨进程锁租约栅栏**：`local` 驱动通过非空目录 `.portal-locks/<scope>/<pid>-<uuid>` 原子 `rename` 抢锁，配合 `utimes` 租约续期栅栏（`RG-25`）、本地 `link()` 原子安装包发布（`RG-26`）与 Windows/macOS 大小写不敏感 `realpath` 比对（`RG-41`），并支持对已退出进程（`ESRCH`）的死锁自动回收。 |
| **安装包两阶段预登记发布与撤回 GC** | `releaseStorage.ts` (`publishRelease`, `withdrawRelease`, `retryPackageCleanup`), `downloads.ts` (`mountDownloads`) | `manifest.pendingPackages` 持久化 `{ id, objectKey, sha256, action: 'upload' \| 'withdraw', absentSince? }` 事务票据；上传上限 **`500 MB`** | 1. **先记票后传包再核哈希 + `withdraw` ETag 栅栏**：先写入 `upload` 票据 -> 流式上传对象 -> 回读全量字节计算 `packageDigest` 核对 SHA-256 -> 二次 CAS 提交移除票据并原子切换同平台 `isLatest`；后台清理孤儿 `upload` 票据时经 `absentSince` 宽限期并在物理 `deletePackage` 前先经清单 CAS 切换为 `withdraw` 推进 ETag 封锁迟到上传者（`RG-24`），遇瞬态错误按有界退避重试（`RG-40`）。<br>2. **引用安全延迟回收**：撤回版本时仅当无其他版本共享该 `objectKey` 且哈希匹配时才物理删除；若分桶锁忙或存储抖动，保留 `withdraw` 票据返回 `202 { cleanupPending: true }` 并调度 `LEASE_MS + 100ms` 自动重试。<br>3. **公私网下载隔离**：`privateStorage.ts` 拦截 RFC1918 / CGNAT / 回环 / 容器主机名泄露，公网 HTTPS 走离线单对象 GET 预签名 `302`，内网走流式代理（客户端断连即 `source.destroy()`），`HEAD` 探测零计数副作用。 |
| **问题日志提交真相源与两键墓碑对账** | `storage.ts` (`saveReport`, `deleteReportDetail`, `reconcileReportsIndex`), `storageSchemas.ts` (`ReportRemoval`), `reports.ts` | 单条详情 `reports/NW-XXXXXX.json` 为**唯一提交点（Commit Point）**；`metadata/reports-state.json` 记录 `{ dirty, revision, stored, removing }`；`metadata/reports-index.json` 仅投影最新 **`1,000` 条**脱敏摘要 | 1. **配额硬保护与隐私脱敏**：单 IP 限流 `15 次 / 10 分钟`（IPv6 按 `/64` 聚合防轮换绕过），日志截断末尾 `200` 条；总容量达 `REPORT_CAPACITY`（默认 **`10,000` 条**）时严格返回 HTTP `503` 绝不驱逐旧报告；公开索引剔除 `clientIp`、`deviceInfo` 与 `logs`。<br>2. **两阶段墓碑防复活**：删除时先覆写严格两键墓碑 `{ _deleted: true, code }` 并更新索引，再物理移除对象（`reclaimed` 墓碑幂等记账 `RG-39`）；任一步骤进程猝死（如 `exit(71)`），下次读请求或冷启动检测到 `dirty !== false` 即在 `reports` 锁内扫描全量文件前滚重建索引并重放物理删除。 |
| **管理端会话、代理链与媒体魔数沙箱** | `access.ts` (`configureAccess`, `AdminSessions`, `RequestWindow`), `media.ts` (`imageType`, `mountMedia`), `AdminPanel.tsx`, `articleEditorState.ts` | `TRUSTED_PROXIES` CIDR 校验（拒绝 `/0` 全网信任）；口令与 `CI_DEPLOY_TOKEN` 经定长 SHA-256 `timingSafeEqual` 比对且 `CI_DEPLOY_TOKEN` 最小权限限定 `/api/admin/releases`；内存仅存令牌摘要（有效期 **`8h`**，上限 **`128`** 会话）；限流窗口上限 **`8,192` IP**（IPv6 `/64` 归并） | 1. **零持久化管理凭证与草稿隔离**：前端 `AdminPanel.tsx` 仅在 React 内存态持有 `token`（启动即清除遗留 `localStorage`），并以 `revision` 世代号消除 `keepalive` 登出竞态；文章编辑台通过纯 reducer 状态机 `articleEditorState.ts` 严格按当前 `editingId` 隔离迟到异步回调。<br>2. **双端 12 字节图像魔数与 CSP 沙箱**：配图（`<= 20 MB`）在上传入库与 `GET /api/media/:objectKey` 读取双端核验前 12 字节二进制魔数（仅允许 PNG/JPEG/GIF/WebP/AVIF，阻断 SVG/HTML 伪装），响应强制附加 `Content-Security-Policy: default-src 'none'; sandbox` 与 `nosniff`，前端文章经 `DOMPurify` 白名单消毒。 |

### 2.2 `extension/` — Chrome MV3 主机权限最小化、分片体积门控与单次提交边界矩阵

| 边界维度 | 核心实现位置 | 权限 / 协议配额参数 | 安全性与状态一致性约束 |
| :--- | :--- | :--- | :--- |
| **MV3 最小主机权限与动态源回收** | `extension/manifest.json`, `transfer.js` (`appAddress`, `hostPermission`, `approvedApp`, `matchesAppUrl`), `popup.js` (`changeAddress`), `background.js` (`finalizePendingApp`) | 默认仅声明 `http://localhost/*` 与 `file:///*`；远程自定义地址走 `optional_host_permissions` | 1. **非回环强制 HTTPS 与同步用户手势双门禁**：除 `localhost` / `127.0.0.1` 外，自定义 Nuwa 接收端强制要求 `https:` 协议；`popup.js` 采用 DOM 二次确认并在点击手势内同步调用 `chrome.permissions.request`（`RG-27`），同时在 `background.js` 监听 `permissions.onAdded` 补齐 `pendingAppUrl` 授权状态。<br>2. **SPA 路由兼容与切换即撤权**：`matchesAppUrl` 兼容 SPA Hash/子路径避免重复建标签；`popup.js` 验证手动选包为合法 `.zip`（`RG-43`），切换地址后自动调用 `chrome.permissions.remove` 撤销旧远程源主机权限。 |
| **官方下载三元同源校验与路径防护** | `transfer.js` (`isOfficialExport`, `localFileUrl`), `background.js` (`download`) | 仅匹配 `deepseek_data*.zip`；`fetch(file:///, { redirect: 'error' })` | 同时校验下载项的 `url`、`finalUrl` 与 `referrer` 三者均严格同源 `https://chat.deepseek.com`（阻止恶意站点诱导下载同名 ZIP 触发自动导入）；`localFileUrl` 严禁 UNC 网络共享路径（`\\server\share`）、相对路径与 `..` 目录穿越。 |
| **分片流控、内存硬上限与零存储落盘** | `transfer.js` (`CHUNK = 192 KiB`, `MAX_BYTES = 512 MiB`, `receiver`, `sendChunks`) | 单包硬上限 **`512 MiB`**（`536,870,912 B`）；Base64 分片步长 **`192 KiB`**；接收端看门狗 **`60s`** | 1. **隐私数据零扩展落盘**：用户聊天导出包全程仅在内存 `Blob`/`File` 中流转，严禁将任何 ZIP 字节写入 `chrome.storage.local`。<br>2. **多文档流隔离**：后台与内容脚本的 `receiver` 严格校验 `sender.documentId` 与单调递增字节偏移 `offset`，超时 60s 无新分片自动清空缓冲释放内存。 |
| **顶层注入、握手机制与防重放提交边界** | `background.js` (`connect`, `deliver`, `restored`), `content.js` (`NuwaImportReceiver`, `replyToPage`) | 仅注入 `frameIds: [0]`；探针重试 `20 * 150ms`（单次超时 **`500ms`**）；导入确认超时 **`120s`** | 1. **防中途导航劫持**：每片 `DSAPP_CHUNK` 发送前均调用 `checkTarget` 复核目标标签页 URL 与 `documentId` 未漂移，`content.js` 仅接受同窗口同源且 `requestId` 精确匹配的 `window.postMessage` 回执（错误原因按白名单脱敏）。<br>2. **MV3 Worker 重启零重放**：`chrome.storage.local` 仅持久化 `transferPhase`（`'sending'` -> `'committing'`）；一旦发出 `DSAPP_COMMIT` 后通道中断或 Service Worker 被浏览器挂起重启，`restored()` 统一置为 `unconfirmed` 提示用户在 Nuwa 核对结果，绝不重复提交。 |

### 2.3 `desktop-qt/` — Qt 6 / C++20 双 SQLite `DELETE` 原子回滚（FTS4 + FTS5）、DPAPI 凭据保护与更新边界矩阵

`desktop-qt/` 采用纯 C++20 静态核心库 `NuwaCore`（仅链接 `Qt6::Core`、`Gui`、`Widgets`、`Network`、`Sql`；Windows 下额外链接 `crypt32`），无内嵌 Chromium/WebEngine 依赖：

| 子系统边界 | 核心实现位置 | 存储配置、索引结构与运行时阈值 | 核心工程不变量与跨端差异边界 |
| :--- | :--- | :--- | :--- |
| **乐观并发聊天库 (`nuwa_chat.db`) 与跨库原子事务** | `ChatDatabase.cpp`, `DatabaseInternal.h` (`Storage::configureAtomicRollbackJournal`, `Storage::WriteTransaction`) | `PRAGMA journal_mode = DELETE`；`synchronous = FULL`；`busy_timeout = 5000ms`；`BEGIN IMMEDIATE` 按需 `ATTACH` `nuwa_knowledge.db` 为 `studio`（支持可写便携 `data/` 优先、只读安装目录自动回退 `QStandardPaths::AppLocalDataLocation`） | 1. **跨库原子回滚日志与乐观锁（`ChatRevision`）**：为支持 `ATTACH studio` 双库主日志跨库原子提交而统一使用 `DELETE` 模式 + `busy_timeout=5000`；落盘前在 `IMMEDIATE` 写锁内重算数据库当前全量消息 SHA-256 摘要与内存 `session.revision` 比对；若外部进程或另一窗口已修改会话，立即回滚置 `m_sessionWriteConflict = true`，并通过 `MainWindow::savePendingTurnAsNew` 无损另存为新 UUID 会话（`closeEvent` 亦拦截未保存退出）。<br>2. **公共前缀增量后缀写（`ChangedSuffix`）**：发消息预落盘时计算未变前缀 `kept`，仅增量 `INSERT` 新增尾部消息；冷启动预取受 **`<= 64` 条消息且 `<= 512 KiB`** 门控。 |
| **知识工坊库 (`nuwa_knowledge.db`) 与 FTS4 三层检索** | `KnowledgeDatabase.h/.cpp` (`retrieveKnowledge`, `scoreDocumentsByIdf`) | `PRAGMA journal_mode = DELETE`；`synchronous = FULL`；`busy_timeout = 5000ms`；**SQLite FTS4** 无内容虚表 `knowledge_fts` + CJK 二元分词 `tokenizeForFtsIndex` | **三层知识召回与角色信息迷雾隔离**：<br>① Tier 1 常驻设定与近期记忆 -> ② Tier 2 关键词匹配与 Lorebook `1-hop` 关联扩展 -> ③ Tier 3 `knowledge_fts` 候选召回 + 本地平滑 IDF 混合打分。<br>导演规划阶段（`forCharacter = std::nullopt`）可见 `DirectorOnly` 全局机密；子角色独立演绎阶段严格过滤 `DirectorOnly` 与非授权角色条目，并**物理清空主会话上下文**防止剧本剧透。 |
| **线程隔离历史检索与 FTS5 十六进制词元引擎** | `History.h/.cpp` (`HistoryConnection`, `readHistoryPage`, `updateHistoryIndex`), `MainWindow.cpp` (`m_historyWorkers`) | 每次调用在工作线程独立建连（`QSQLITE_BUSY_TIMEOUT = 100ms`）；**SQLite FTS5** `contentless_delete=1` 虚表；UTF-16 4 位十六进制词元 + `z` 分隔符 | 1. **全 Unicode 精确字面检索**：将小写 UTF-16 代码单元编码为 4 位十六进制 token 写入 FTS5 短语索引，彻底消除标点/Emoji/罕见字分词盲区；同一只读快照内合并 FTS5 命中与 `dirty IN (1, 2)` 未索引会话原文扫描。<br>2. **自愈与熔断保护**：单会话词元超 **`4 MiB`** 自动标为 `dirty = 2` 熔断跳过建索引防内存尖峰；写前 `prepareHistoryWrite` 检测到 FTS5 表残缺时自动摘除触发器保障主聊天写入不中断，且自动规避外部异构同名表冲突。 |
| **DPAPI 静态加密凭据保护与原子配置保护** | `CredentialProtector.h/.cpp`, `Models.h` (`AppSettings`), `Dialogs.cpp` (`SettingsDialog`), `ChatDatabase.cpp` (`loadSettings`, `saveSettings`) | **零网页 OAuth 登录会话**（纯个人 API Key BYOK 模式）；Windows 经当前用户 DPAPI（`CryptProtectData`/`CryptUnprotectData` + `SecureZeroMemory`）落盘 `protected_api_key`/`protected_rankai_api_key`，非 Windows 安全降级拒写明文；`QSaveFile` 原子写 `settings.json` | 1. **零明文落盘与防凭据跨通道误发**：Windows 平台禁止在 `settings.json` 保留明文 API Key；修改 `Base URL` 或切换协议时**立即清空自定义 API Key 输入框**；读取旧版配置若含 `api_key` 但缺 `base_url` 自动置空端点防密钥泄露至默认地址。<br>2. **配置损坏 Fail-Closed**：`loadSettings` 遇 JSON 截断或未知枚举值时激活 `m_settingsReadFailed = true` 写熔断锁，严禁覆盖原文件直至手动修复重载。 |
| **多协议 SSE 流式与 UI 超长文本有界渲染** | `AiOrchestrator.h/.cpp`, `MessageText.h/.cpp`, `Theme.cpp` | `SameOriginRedirectPolicy` 同源重定向锁定；`QLabel` 富文本渲染上限 **`16,384` UTF-16 单元**；分页阅读器每页 **`8,192` 单元** | 1. **协议完成态严格核验与降级**：严格校验 OpenAI `[DONE]`/`finish_reason`、Anthropic `message_stop`、Gemini `candidates` 完成标志防截断假成功；OpenAI 协议在 DeepSeek/RankAI 端点因 `thinking` 参数遇 HTTP 400/422 且零输出时自动剥离 `thinking` 重试一次；导演回合最多调度 **`3` 个** `<call_character>` 子角色且流式实时遮蔽半截 XML 标签。<br>2. **防排版卡死与防 HTML 注入**：`> 16,384` UTF-16 单元的超长消息自动折叠为 `512` 字符代理对安全摘要并提供独立分段纯文本弹窗；`markdownToHtml` 先执行 `toHtmlEscaped()` 再转换受控语法。 |
| **自动更新（WinSparkle / Sparkle）与进程外联边界** | `desktop-qt/CMakeLists.txt`, `src/main.cpp` | **零内置 `WinSparkle` / `Sparkle` 自动更新框架**；零后台遥测或静默自更新线程 | 桌面端显式不链接 `WinSparkle`（Windows）或 `Sparkle`（macOS）任何第三方自动更新动态库，仅在用户主动触发对话或手动同意费用弹窗提取角色记忆时向所配模型端点发起 HTTPS/HTTP 请求，版本分发统一收敛至官方 `portal/` 门户下载。 |

### 2.4 `.github/` & `scripts/ci/` — 编译签名密钥隔离、CI 部署令牌与 300k 云测安全边界矩阵

| 流水线安全域 | 涉及工作流与核心脚本 | 权限与密钥隔离拓扑 | 关键校验门禁、幂等性与防泄露不变量 |
| :--- | :--- | :--- | :--- |
| **两阶段零信任编译/签名物理隔离** | `android-apk.yml`, `harmony-hap.yml`, `ios-ipa.yml`, `test_release_workflows.py` | Stage 1 `build-*` Job：`contents: read`，**零 `secrets.*` 注入**，产出未签名产物；Stage 2 `publish-*` / `testflight` Job：独立 Runner 按标签/分支门禁注入签名密钥 | 1. **防构建期供应链窃密**：单测、模拟器测试、Gradle/Hvigor/Xcode 编译期间 Runner 环境中不存在任何签名证书或商店 API 私钥（由 `test_release_workflows.py` 静态 AST 审计强制守护）。<br>2. **签名前后双向包体审计**：Android 经 `apkanalyzer` 两次断言正式包名与 `debuggable == false` 且禁 `androiddebugkey`；HarmonyOS 经 `verify-harmony-hap.py` 双重校验 ZIP CRC 与 `module.json`（`buildMode == release`、`debug is False`）；iOS 在 `umask 077` 随机密码临时 Keychain 中归档并执行 `codesign --verify --deep --strict` + `Info.plist` 三元核对，`ExitStack` + `SIGTERM` 确保异常必毁私钥。 |
| **Portal CI 部署令牌与传输层锁定** | `android-apk.yml` (`publish-apk`), `publish-android-portal.sh`, `portal/server/access.ts` (`CI_DEPLOY_TOKEN`) | `NUWA_PORTAL_TOKEN` 通过标准输入管道（`printf 'Authorization: Bearer %s\n' ... \| curl --header @-`）传入；服务端以 SHA-256 `timingSafeEqual` 校验 `CI_DEPLOY_TOKEN` | 1. **进程参数零密钥残留**：严禁在 `curl -H` 命令行参数中直接拼接 Token（防止 `/proc/<pid>/cmdline` 或报错日志泄露）。<br>2. **HTTPS 强锁定与禁重定向**：强制 `--proto '=https' --tlsv1.2` 且不启用 `--location`，阻断 HTTP 降级或 30x 跨域重定向窃取 Authorization 头；响应体直接丢弃至 `/dev/null` 防止服务端异常回显敏感信息。 |
| **App Store Connect 与华为 AGC 商店幂等提审** | `ios-release-policy.mjs`, `upload-ios-testflight.sh`, `distribute-testflight-external.mjs`, `huawei-test-upload.yml`, `upload-huawei-test-package.mjs` | iOS：ES256 JWT（10 分钟轮换）+ 作业私有 `private_keys/AuthKey_<ID>.p8`；华为 AGC：`huawei-test` 保护环境 + PS256 JWT + `openAsBlob` 流式上传（上限 **`4 GiB`**） | 1. **写冲突回读验真（零盲目重放）**：App Store Connect 客户端仅对幂等 `GET` 退避重试，写操作遇 HTTP `409` 或超时通过回读远端资源状态确认是否已生效；外部测试组要求请求集合**精确全集匹配**。<br>2. **预签名 Host 头保护与零内存暴涨**：华为 OBS 传输使用 `node:https` 原生流保留预签名 `Host` 头并流式计算 SHA-256，全程屏蔽上游原始响应体防凭据回显。 |
| **Firebase Test Lab 300k 压测离线封锁与脱敏归因** | `firebase-test-lab.yml`, `firebase-history.py`, `firebase-ios-metrics.py`, `firebase-regression.py`, `emulator-regression.py`, `android-simulator-tests.sh`, `ios-simulator-tests.sh` | `scalelab` APK 编译后强制 `aapt dump permissions` 断言**零 `INTERNET` 权限**、`allowBackup=false`、`largeHeap=false`；托管 KVM 模拟器安装前断网离线化 | 1. **100% 用例真值集闭环**：静态扫描源码全部 `@Test` 方法真值集与 JUnit XML / `INSTRUMENTATION_STATUS_CODE` 比对，杜绝 `0 tests` 假绿或静默跳过；GCS 拉取强制锁定单一执行目录防历史脏产物混入。<br>2. **iOS 8GB -> 4GB 跨代降级门禁与 PII 脱敏**：串行推进 `Tier 1 (iPhone 16 Pro 8GB)` -> `Tier 2 (iPhone SE 3 4GB / iOS 18.4)` -> `Tier 3 (iPhone SE 3 4GB / iOS 26.3)` 核验 300,000 会话冷启动/分页/重开指标；诊断输出仅提取白名单崩溃信号与源码行号，彻底剥离设备日志原文。 |

### 2.5 深度走查识别的关键跨链路工程关注点摘要

在全量 120 个文件的逐行代码注释、2026-12-18/19 修复复核与端到端边界审计中，以下跨层交互细节需在后续演进中重点关注（已修复的前期问题——如 Portal 鸿蒙直装门户/CI 令牌最小权限/IPv6 限流/`RG-24..26,39..41`、Extension SPA 路由/DOM 确认/`RG-27,43`、Desktop-Qt `busy_timeout=5000`/可写数据目录回退及 `.github/` 诊断前缀对齐——均已同步归档至上表）：
- **`portal/` 反向代理编码约束**：`media.ts` 与 `downloads.ts` 使用单段路由编码 `%2F` 传递含斜杠 `objectKey`，前置 Nginx/Apache 反向代理时需禁止自动解码 `%2F`（如 Nginx `merge_slashes off` 与无尾斜杠 `proxy_pass`）。
- **`desktop-qt/` 跨库 `ATTACH` 同步级别与发布前待办**：`DatabaseInternal.h` 对 `ATTACH studio` 执行 `PRAGMA synchronous = FULL` 仅作用于 `main` 而非 `studio` schema（需显式加 `PRAGMA studio.synchronous = FULL`），且第二轮审计指出的 `RG-19..23, 35..38`（如 `ATTACH` 表存在性/跨库主键幂等与凭据迁移边界）在 PC 端正式发版前需统一补齐。

---

## 3. 全量 120 个文件逐子系统完整代码地图

> **完整性校验说明**：以下 8 个子系统分组（3.1 ~ 3.8）精确对应并完整收录 `portal/`（`60`）、`extension/`（`5`）、`desktop-qt/`（`26`）、`.github/`（`27`）与 `scripts/ci/`（`2`）中的全部 **`120 / 120`** 个相对文件路径，无任何遗漏、多余或路径变形。

### 3.1 `portal/server` — Express 服务端与 MinIO/Local 双驱动存储引擎（17 个文件）

| 相对路径 | 核心类型与函数入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `portal/server/types.ts` | `Platform`, `IosStatus`, `HarmonyStatus`, `ReleaseItem`, `IosConfig`, `HarmonyConfig`, `ArticleItem`, `PortalManifest`, `StorageInfo`, `ReportStatus`, `ReportLogEntry`, `ReportDeviceInfo`, `IssueReportSummary`, `IssueReportDetail` | 服务端核心领域模型与 JSON 持久化契约；严格在类型层隔离脱敏列表摘要 `IssueReportSummary` 与含 `clientIp`/`logs`/`deviceInfo` 的完整详情 `IssueReportDetail`。 | 全量 `portal/server/*.ts` 模块共享类型契约 |
| `portal/server/storageErrors.ts` | `errorCode`, `StorageFailure`, `assertMetadata` | 脱敏受控存储异常原语：`StorageFailure` 仅对外暴露 4 种枚举 `reason`（`configuration` / `unavailable` / `invalid-data` / `cleanup-pending`），`assertMetadata` 实现元数据损坏时的 Fail-Closed 熔断。 | `conditionalObjects.ts`, `privateStorage.ts`, `storageLocks.ts`, `storageBackend.ts` |
| `portal/server/storageSchemas.ts` | `PackageCleanup`, `StoredManifest`, `ReportRemoval`, `ReportRecord`, `parseManifest`, `parseReportIndex`, `parseReport`, `summarizeReport`, `projectReports` | 运行时 Schema 强校验、旧归档缺省字段渐进补齐（合并 `seedArticles.json`）、严格两键删除墓碑 `{ _deleted: true, code }` 识别及最新 1,000 条脱敏摘要投影。 | `releaseStorage.ts`, `storage.ts` -> `storageBackend.ts`, `seedArticles.json` |
| `portal/server/conditionalObjects.ts` | `StaleObject`, `readObject`, `conditionalPut`, `verifyWriteConditions` | S3/MinIO 乐观并发原语：单次 `GET` 流同步绑定 ETag，通过 `makeRequestAsyncOmit` 绕过分片阈值强制单次签名条件 `PUT`（`If-None-Match: *` / `If-Match`），并在启动期对 `metadata/write-conditions.json` 探活条件写强制力。 | `storageLocks.ts`, `storageBackend.ts` -> `minio.Client`, `storageErrors.ts` |
| `portal/server/privateStorage.ts` | `requirePrivateBucket`, `internalEndpoint`, `downloadSigner` | 存储桶私有策略审计与预签名隔离：拒绝匿名/通配符 Bucket Policy，拦截 RFC1918/CGNAT/回环/容器内网主机名泄露，并为公网 HTTPS `MINIO_PUBLIC_URL` 构造离线单对象 GET 签名客户端。 | `storageBackend.ts`, `downloads.ts` -> `minio.Client`, `storageErrors.ts` |
| `portal/server/storageLocks.ts` | `AsyncMutex`, `Guard`, `packageScope`, `localGuard`, `LEASE_MS`, `minioGuard`, `acquireGuard`, `retryConflicts` | 多级并发控制引擎：进程内 FIFO 互斥锁、本地跨进程原子非空目录重命名锁（带死进程 PID 探活回收）、MinIO 60s 分布式 ETag CAS 租约锁（20s 自动续期与失锁熔断）、256 分桶 `package-xx` 作用域与 CAS 冲突退避重试。 | `storageBackend.ts`, `releaseStorage.ts`, `storage.ts` -> `conditionalObjects.ts` |
| `portal/server/storageBackend.ts` | `reportKey`, `validObjectKey`, `StorageBackend` (`connect`, `guarded`, `readVersioned`, `writeJson`, `uploadPackage`, `packageDigest`, `deletePackage`, `getDownloadUrl`, `getMediaStream`) | 双驱动（`minio` / `local`）统一抽象基类：单实例终身绑定单一数据源绝不跨源降级；经 `AsyncLocalStorage` 贯穿校验锁租约与 ETag 版本；本地 JSON 采用 `wx` 临时文件 + `fsync` + `rename` 原子落盘并回读校验软链与 `realpath`。 | `releaseStorage.ts`, `media.ts`, `downloads.ts` -> `storageLocks.ts`, `conditionalObjects.ts`, `privateStorage.ts` |
| `portal/server/releaseStorage.ts` | `ReleaseStorage` (`initManifest`, `readManifest`, `mutateManifest`, `publishRelease`, `withdrawRelease`, `retryPackageCleanup`) | 版本与文章清单事务层：`metadata/initialized.json` 防止清单丢失时误引导空库；两阶段预登记 `pendingPackages` 上传与 SHA-256 全量回读核验；提交超时回查防误删；无共享引用且哈希匹配的单对象撤回清理。 | `storage.ts` -> `storageBackend.ts`, `storageSchemas.ts`, `storageLocks.ts` |
| `portal/server/storage.ts` | `StorageService` (`init`, `withReportsLock`, `storedReportCount`, `saveReport`, `deleteReportDetail`, `reconcileReportsIndex`) | 存储统一门面与问题日志崩溃恢复引擎：以单条 `reports/<CODE>.json` 为提交真相源，配合 `metadata/reports-state.json` 脏标记实现跨进程前滚对账、两阶段墓碑删除与 10,000 条全量配额计数。 | `index.ts` -> `releaseStorage.ts`, `storageSchemas.ts` |
| `portal/server/http.ts` | `Routes`, `asyncRoute`, `sanitizeFileName`, `isStoreUrl` | Express 4 异步 Promise 异常捕获包装器、176 字符跨平台安全 ASCII 文件名清洗器（剥离尾点与首尾空格）及无凭据 HTTP(S) 商店 URL 校验器。 | `index.ts`, `releases.ts`, `downloads.ts`, `articles.ts`, `media.ts`, `reports.ts` |
| `portal/server/access.ts` | `clientAddress`, `RequestWindow`, `AdminSessions`, `configureAccess` | 管理端安全接入边界：严格校验 `TRUSTED_PROXIES`（拒绝 `/0`），定长 SHA-256 `timingSafeEqual` 比对管理员口令与 `CI_DEPLOY_TOKEN`，维护仅存摘要的 8h 内存会话（上限 128）与有界（8,192 IP）滑动窗口限流。 | `index.ts`, `reports.ts` -> `node:crypto`, `node:net` |
| `portal/server/articles.ts` | `mountArticles` | 研究文章公开列表/详情 API（强制过滤 `published === true`）与管理端 CRUD API（支持 Slug/ID 双向唯一下标生成与 HTTP 409 冲突拦截）。 | `index.ts` -> `StorageService.mutateManifest`, `http.ts` |
| `portal/server/media.ts` | `imageType`, `mountMedia` | 文章配图上传（20 MB 上限）与公开流式读取：上传与读取双端核验前 12 字节二进制魔数（仅限 PNG/JPEG/GIF/WebP/AVIF），强制下发 `Content-Security-Policy: default-src 'none'; sandbox` 并在客户端断连时即时销毁上游流。 | `index.ts` -> `StorageService`, `multer`, `http.ts` |
| `portal/server/releases.ts` | `mountReleases` | 客户端构建公开查询（二次清洗商店外链）与管理端 500 MB 安装包上传发布、元数据 `PATCH`、撤回 `DELETE`（支持 202 `cleanupPending`）及 iOS/HarmonyOS 商店跳转配置更新。 | `index.ts` -> `downloads.ts`, `StorageService`, `http.ts` |
| `portal/server/downloads.ts` | `publicDownloadBase`, `mountDownloads` | 安装包下载分发路由：区分 `HEAD` 无副作用探测、`?mode=json` 链接协商、公网预签名 `302` 跳转、内网 MinIO 流式代理及本地驱动受控文件传输，原子累加 `downloads` 下载计数。 | `releases.ts` -> `StorageService`, `privateStorage.ts`, `http.ts` |
| `portal/server/reports.ts` | `mountReports` | 客户端诊断日志公开上报（单 IP 15 次/10min 限流、末尾 200 条日志清洗、`REPORT_CAPACITY` 满额 503 保护、`NW-XXXXXX` 全局去重发码）及管理端检索、分诊更新与墓碑删除。 | `index.ts` -> `StorageService`, `access.ts`, `http.ts` |
| `portal/server/index.ts` | `createPortalApp` | Express 应用装配与 CLI 启动主入口：同步初始化并探活存储后端、挂载全局安全响应头与业务路由、提供脱敏 `/api/health` 探针、生产模式按分级缓存托管 `dist/client` SPA 并统一脱敏全局错误响应。 | CLI / `tests/fixtures.mjs` -> 全量 `portal/server/*.ts` |

### 3.2 `portal/src` — React 公开门户与统一管理后台 SPA（22 个文件）

| 相对路径 | 核心类型与组件入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `portal/src/types.ts` | `Platform`, `ReleaseItem`, `ArticleItem`, `StorageInfo`, `PublicReleasesResponse`, `AdminReleasesResponse`, `IssueReportSummary`, `IssueReportDetail` | 前端 API 响应与组件状态类型契约，与 `portal/server/types.ts` 保持严格序列化结构对齐。 | 全量 `portal/src/*.ts(x)` 模块 |
| `portal/src/utils.ts` | `formatBytes`, `formatDate`, `DetectedOS`, `detectClientOS`, `getPlatformLabel`, `readResearchSlug`, `safeStoreLink` | 前端纯工具函数集：字节与日期格式化、UA 客户端系统识别（优先匹配 HarmonyOS / ArkWeb）、容错百分号路由解码与商店外链二次安全校验。 | `App.tsx`, `PublicPortal.tsx`, `HomePage.tsx`, `ResearchPage.tsx`, 各管理标签页 |
| `portal/src/researchContent.ts` | `renderArticle` | Markdown 文章正文同步转 HTML 并经 `DOMPurify` 严格标签/属性白名单消毒（禁用表单、内联样式、`data-*`/`aria-*` 与一切可执行脚本）。 | `ResearchPage.tsx` -> `marked`, `dompurify` |
| `portal/src/publicData.ts` | `PublicDataError`, `parseArticles`, `parseReleases`, `loadPublic` | 公开 API 数据拉取与运行时结构校验：明确区分合法空列表与损坏/网关错误响应，自动补齐历史文章缺省 `slug` 与 `tags`。 | `usePublicData.ts`, `AdminConsole.tsx`, `client.test.mjs` |
| `portal/src/adminApi.ts` | `AdminError`, `adminMessage`, `reportAdminFailure`, `readAdminResponse`, `adminRequest`, `takeFile`, `sendBuild` | 管理端通信封装层：统一 `fetch` 与 `XHR` 响应解码契约（拦截非 JSON 代理网关报错、统一分流 401 自动退登与 202/503 `cleanupPending`），支持 500 MB 安装包上传进度监听与 `AbortSignal` 取消。 | `AdminPanel.tsx`, `AdminConsole.tsx`, `useAdminActions.ts`, `useReportList.ts`, 各管理面板 |
| `portal/src/main.tsx` | `createRoot(...).render` | 浏览器 DOM 挂载入口：引入全局样式 `index.css` 并在 React `StrictMode` 下挂载根组件 `App`。 | `portal/index.html` -> `App.tsx` |
| `portal/src/App.tsx` | `App` | 顶层导航外壳与 History API 无刷新路由容器：动态联动 `document.title` 与 RankChord/Nuwa 品牌图标，隔离吸顶 `backdrop-blur` 渲染移动端抽屉，桥接管理后台变更与公开数据缓存刷新。 | `main.tsx` -> `usePublicData.ts`, 公开页面组件与 `AdminPanel.tsx` |
| `portal/src/components/usePublicData.ts` | `usePublicData` | 并行独立拉取 `/api/releases` 与 `/api/articles`，各自维护独立 `AbortController` 与错误态以实现局部故障隔离。 | `App.tsx` -> `publicData.ts` |
| `portal/src/components/useReportList.ts` | `useReportList` | 问题日志列表加载 Hook：关键词输入 250ms 防抖、主动刷新零延迟直发，且仅在无过滤条件的全量视图下更新顶部报告总数徽章。 | `AdminReportsTab.tsx` -> `adminApi.ts` |
| `portal/src/components/useAdminActions.ts` | `AdminActions`, `useAdminActions` | 管理端异步变更执行器：按操作键维护 `busy` 集合防并发连点、令牌切换自动 `abort` 在途请求，并统一分流 `cleanupPending` 与 401 会话过期。 | `AdminBuilds.tsx`, `AdminArticles.tsx`, `AdminReportsTab.tsx` -> `adminApi.ts` |
| `portal/src/components/ArticleStatus.tsx` | `ArticleStatusProps`, `ArticleStatus` | 文章列表与详情页共享的无障碍加载态（`role="status"`）与错误重试（`role="alert"`）反馈组件。 | `HomePage.tsx`, `ResearchPage.tsx` |
| `portal/src/components/AboutPage.tsx` | `AboutPage` | RankChord 关于我们页面：展示 Chord A1、OpenPivot、Nuwa 三大核心研发方向，提供顶栏下拉菜单锚点跳转目标。 | `App.tsx` |
| `portal/src/components/NuwaPrivacyPage.tsx` | `NuwaPrivacyPage` | 《Nuwa 隐私政策》中英文双语合规披露页（涵盖本地优先 BYOK 存储、系统权限最小化、iOS Share Extension App Group 即读即删及第三方服务数据流向）。 | `App.tsx` |
| `portal/src/components/ResearchPage.tsx` | `ResearchListPage`, `ResearchDetailPage` | 研究专栏列表页（动态聚合标签过滤）与文章详情页（支持 `slug`/`id` 双路由匹配及 `renderArticle` 消毒富文本渲染）。 | `App.tsx` -> `researchContent.ts`, `ArticleStatus.tsx`, `utils.ts` |
| `portal/src/components/HomePage.tsx` | `HomePage` | RankChord 官网首页：大图预加载 + 5s 自动轮播（悬停暂停）、最新 3 篇研究文章卡片与团队使命介绍。 | `App.tsx` -> `ArticleStatus.tsx`, `utils.ts` |
| `portal/src/components/PublicPortal.tsx` | `PublicPortal`, `StoreCard` | Nuwa 客户端官方下载门户：访问设备系统自动识别高亮、Android 直装包下载与 `QRCodeSVG` 扫码弹窗、HarmonyOS/iOS 安全商店卡片、特性截图灯箱与历史更新日志折叠面板。 | `App.tsx` -> `qrcode.react`, `utils.ts` |
| `portal/src/components/AdminPanel.tsx` | `AdminPanel` | 管理后台认证门卫组件：仅在 React 内存态持有 `token`（启动主动清理历史遗留 `localStorage`），并以 `revision` 世代号保护登出 `keepalive` 请求免受竞态污染。 | `App.tsx` -> `AdminConsole.tsx`, `adminApi.ts` |
| `portal/src/components/AdminConsole.tsx` | `AdminConsole` | 统一管理控制台主框架：并行拉取构建、文章与问题日志三路后台数据（非 401 错误局部降级展示、401 全局退登），通过 `hidden` 属性保活未提交的构建与文章编辑草稿。 | `AdminPanel.tsx` -> `AdminBuilds.tsx`, `AdminArticles.tsx`, `AdminReportsTab.tsx` |
| `portal/src/components/AdminBuilds.tsx` | `AdminBuilds` | 应用分发管理面板：500 MB 安装包 XHR 实时进度上传、iOS/鸿蒙商店外链与状态配置、版本上下架/`Latest` 切换及已撤回安装包物理清理重试。 | `AdminConsole.tsx` -> `useAdminActions.ts`, `adminApi.ts`, `utils.ts` |
| `portal/src/components/AdminArticles.tsx` | `AdminArticles` | 研究文章管理面板：Markdown 文章新建/编辑/草稿发布切换/删除，驱动纯 reducer 状态机 `articleEditorState.ts` 隔离异步回调，集成封面图与正文插图直传（通过 `editingBusy` 组合互斥锁防止上传中途提交）。 | `AdminConsole.tsx` -> `articleEditorState.ts`, `useAdminActions.ts`, `adminApi.ts`, `utils.ts` |
| `portal/src/components/articleEditorState.ts` | `ArticleEditorState`, `EMPTY_ARTICLE_EDITOR`, `ArticleEditorAction`, `articleEditorReducer` | 管理后台文章编辑器纯状态机：将 `editingId` 与全部草稿字段收敛在同一状态对象中，异步上下架、删除、保存复位与媒体上传回填严格对照最新 `state.editingId`，彻底杜绝切文后的迟到回调串改。 | `AdminArticles.tsx`, `tests/adminArticles.test.mjs` -> `src/types.ts` |
| `portal/src/components/AdminReportsTab.tsx` | `AdminReportsTab` | 问题日志分诊面板：关键词检索与 `NW-XXXXXX` 记录码回车直达详情（突破 1,000 条列表投影窗口）、设备快照与分级彩色终端日志阅读器、排查备注保存、JSON 一键复制及墓碑清理重试。 | `AdminConsole.tsx` -> `useReportList.ts`, `useAdminActions.ts`, `adminApi.ts` |

### 3.3 `portal/tests & config` — 容器编排构建配置与故障注入测试套件（21 个文件）

| 相对路径 | 核心导出与测试套件 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `portal/package.json` | `nuwa-release-portal` 脚本与依赖清单 | 定义前后端并发开发（`dev`）、双端构建（`build`）、类型检查（`typecheck`）与 Node 测试入口（`test`），声明 Express / MinIO / React / Vite / DOMPurify 锁定版本。 | `pnpm` / Docker 构建 -> `server/index.ts`, `vite.config.ts`, `tests/*.test.mjs` |
| `portal/docker-compose.yml` | `services.minio`, `services.portal`, `volumes.minio_data` | 生产容器安全编排：MinIO 强制 `1000:1000` 非 root 运行并绑定 `127.0.0.1` 回环地址；Portal 强制 `node` 用户与 `no-new-privileges:true`；全部核心凭据使用 `:?` 缺失即阻断启动断言。 | `docker compose` -> `portal/Dockerfile`, `deployment.test.mjs` |
| `portal/pnpm-workspace.yaml` | `onlyBuiltDependencies` | 供应链生命周期脚本白名单：仅放行 `esbuild` 与 `@tailwindcss/oxide` 执行原生构建脚本，阻断任意传递依赖 postinstall 代码执行。 | `pnpm install` / Docker 构建 -> `node_modules` |
| `portal/vite.config.ts` | `defineConfig` | React + Tailwind CSS v4 前端打包配置：构建产物固定输出至 `dist/client`，开发服务器 `:5173` 将 `/api` 请求代理转发至 `http://localhost:3100`。 | `pnpm dev:client` / `pnpm build:client` -> `portal/src/main.tsx` |
| `portal/tests/fixtures.mjs` | `fault`, `detail`, `MemoryMinio`, `fixture`, `replace` | 隔离测试夹具底座：支持 TypeScript 源码与 `PORTAL_TEST_DIST=1` 编译产物双模式运行，提供带 ETag 条件写语义的内存 `MemoryMinio`、含诱饵凭据的故障注入器 `fault()` 与回环 Express 测试客户端。 | 全量 `portal/tests/*.test.mjs` -> `server/index.ts`, `server/storage.ts` |
| `portal/tests/minioLoopback.mjs` | `minioLoopback` | `127.0.0.1:0` 内存 S3 HTTP 协议桩服务器：驱动真实 `minio` 官方 SDK 验证 XML 分页列举、离线预签名校验以及 `If-Match` / `If-None-Match` HTTP `412` 冲突计数。 | `concurrency.test.mjs`, `downloads.test.mjs` -> `minio.Client` |
| `portal/tests/restart-child.mjs` | CLI crash worker | 独立 OS 子进程硬崩溃演练器：将 `writeReportsIndex` 桩化为 `process.exit(71)`，精确模拟权威详情或墓碑文件落盘后、派生索引更新前进程猝死。 | `restart.test.mjs` -> `fixtures.mjs` |
| `portal/tests/writer-child.mjs` | CLI IPC worker (`pause`) | 多进程并发写与上传后猝死（`process.exit(74)`）辅助子进程，通过父子 IPC 同步栅栏制造确定性跨进程 ETag CAS 竞争与孤儿锁租约。 | `concurrency.test.mjs` -> `fixtures.mjs` |
| `portal/tests/deployment.test.mjs` | 2 项容器与配置静态审计测试 | 静态审计 `docker-compose.yml`、`.env.example`、`Dockerfile` 与 `.dockerignore` 的本地回环绑定、非 root 权限、`--frozen-lockfile` 及敏感环境文件排除规则。 | `pnpm test` -> `portal/docker-compose.yml`, `portal/Dockerfile` |
| `portal/tests/client.test.mjs` | 5 项前端契约单元测试 | 离线验证前端 `readResearchSlug` 容错解码、`loadPublic`/`parseArticles` 损坏负载拦截、`readAdminResponse`、`reportAdminFailure` 与 `takeFile` 交互契约。 | `pnpm test` -> `src/utils.ts`, `src/publicData.ts`, `src/adminApi.ts` |
| `portal/tests/access.test.mjs` | 10 项安全与访问控制测试 | 覆盖空密码禁用会话、8h 令牌生命周期、受信任代理链 CIDR 边界、限流池防恶意驱逐、问题配额满额 503、商店 URL 协议校验及配图双端魔数拦截。 | `pnpm test` -> `fixtures.mjs`, `server/access.ts`, `server/media.ts`, `server/http.ts` |
| `portal/tests/concurrency.test.mjs` | 9 项多进程并发与租约测试 | 验证 `minio`/`local` 双驱动多进程并发写零丢失、上传猝死孤儿包待 60s 租约过期自动回收、大包哈希校验期间清单无阻塞读写、客户端超时不重放及迟到报告 PUT 被 ETag 拦截。 | `pnpm test` -> `fixtures.mjs`, `minioLoopback.mjs`, `writer-child.mjs` |
| `portal/tests/downloads.test.mjs` | 9 项下载分发与桶策略测试 | 验证匿名桶策略拒绝启动、忽略条件写网关拒绝启动、公网单对象 HTTPS 预签名、HEAD 零计数副作用、内网流式代理计数及客户端断连即时销毁上游流。 | `pnpm test` -> `fixtures.mjs`, `minioLoopback.mjs` |
| `portal/tests/metadata.test.mjs` | 13 项元数据损坏熔断测试 | 验证底层读故障、损坏 JSON、已初始化库清单丢失均严格 Fail-Closed 不覆盖原数据、MinIO 失败绝不穿透写本地目录、半流截断防误判及 HTTP 503 全局错误脱敏。 | `pnpm test` -> `fixtures.mjs` |
| `portal/tests/releases.test.mjs` | 15 项版本全生命周期测试 | 验证两阶段 `pendingPackages` 预登记与 `isLatest` 原子切换、提交后超时防误删、共享对象引用保护、哈希篡改拒发拒删、越界票据拦截及双实例并发发布序列化。 | `pnpm test` -> `fixtures.mjs`, `server/releaseStorage.ts` |
| `portal/tests/reports.test.mjs` | 12 项问题日志持久性测试 | 验证冷启动脏标记对账自愈、中断 `PATCH` 读前修复、两键墓碑删除重启不复活、写前故障双视图完好、读写锁隔离及 1,000 条列表窗口截断不丢底层历史详情。 | `pnpm test` -> `fixtures.mjs`, `server/storage.ts` |
| `portal/tests/restart.test.mjs` | 1 项六轮跨进程崩溃恢复测试 | 编排 `insert(exit 71) -> restore -> delete(exit 71) -> removed` 六轮真实 OS 子进程重启，端到端证明磁盘脏标记与墓碑前滚恢复闭环。 | `pnpm test` -> `restart-child.mjs`, `fixtures.mjs` |
| `portal/tests/adminArticles.test.mjs` | 管理后台文章编辑器竞态回归套件 | 按真实交互顺序驱动 `articleEditorReducer`，验证编辑 A 期间切至 B 后，A 的迟到上下架、删除、保存复位与媒体上传回填严格返回原状态引用且零串改 B 草稿。 | `pnpm test` -> `src/components/articleEditorState.ts` |
| `portal/tests/rgRegression.test.mjs` | `RG-24/25/26/39/40/41` 定向回归套件 | 覆盖上传票据清理前先切 `withdraw` 推进 ETag 封锁迟到 `If-Match` 提交（`RG-24`）、`localGuard` `utimes` 租约栅栏（`RG-25`）、本地 `link()` 原子发布（`RG-26`）、`reclaimed` 墓碑幂等（`RG-39`）、瞬态清理退避重试（`RG-40`）与大小写不敏感 `realpath`（`RG-41`）。 | `pnpm test` -> `fixtures.mjs`, `server/storageLocks.ts`, `server/conditionalObjects.ts`, `server/releaseStorage.ts` |
| `portal/tests/round2Regression.test.mjs` | 第二轮 IPv6 限流与 CI 令牌隔离回归套件 | 覆盖客户端 IPv6 `/64` 限流归并、IPv4-mapped IPv6 归一化，以及 `CI_DEPLOY_TOKEN` 最小权限限定 `/api/admin/releases`（访问工单与文章管理严格返回 401）。 | `pnpm test` -> `fixtures.mjs`, `server/access.ts` |
| `portal/tests/round2ReleaseUpload.test.mjs` | MinIO 慢上传跨租约接管回归套件 | 模拟慢 `fPutObject` 跨 60s 租约过期后对端清理先运行，验证旧上传者迟到完成后主动回收孤儿对象、崩溃残留 `upload` 票据在 `absentSince` 宽限期后精确单次清理且零无限重试。 | `pnpm test` -> `fixtures.mjs`, `server/storageLocks.ts`, `server/releaseStorage.ts` |

### 3.4 `extension/` — Chrome MV3 历史记录迁移助手与离线沙箱测试（5 个文件）

| 相对路径 | 核心对象与函数入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `extension/transfer.js` | `NuwaTransfer` (`appAddress`, `hostPermission`, `approvedApp`, `isOfficialExport`, `localFileUrl`, `receiver`, `sendChunks`) | 跨扩展上下文（Service Worker / Popup / Content Script）共享协议与安全策略库：`CHUNK = 192 KiB`、`MAX_BYTES = 512 MiB`；非回环地址强制 `https:` + `approvedAppUrl` + `chrome.permissions` 双重校验；拦截 UNC/相对路径；全程禁止将 ZIP 字节落盘至 `chrome.storage`。 | `background.js`, `popup.js`, `content.js` -> Web `URL`/`File`/`Blob` & `chrome.permissions` |
| `extension/background.js` | `openApp`, `checkTarget`, `connect`, `deliver`, `withDelivery`, `download`, `popupMessage`, `restored` | MV3 Service Worker 后台传输编排器：监听 `chat.deepseek.com` 官方导出下载完成自动读取 `file:///` 或接收弹窗分片流，向目标标签页顶层 `frameIds: [0]` 注入脚本并驱动 `PROBE -> BEGIN -> CHUNK* -> COMMIT`；仅持久化 `transferPhase` 投递阶段，Worker 重启遇 `committing` 置 `unconfirmed` 绝不自动重放。 | `chrome.downloads.onChanged` / `popup.js` (`PUSH_ZIP_*`) -> `transfer.js` -> `content.js` (`DSAPP_*`) |
| `extension/content.js` | `NuwaImportReceiver`, `discard`, `renew`, `replyToPage` | 注入目标 Nuwa 页面顶层文档的隔离世界桥接脚本：按递增偏移重组分片为 `File`，通过同源 `window.postMessage`（`dsapp:import-probe` 500ms 超时 / `dsapp:import-zip` 120s 超时）与前端应用交互，错误原因按白名单脱敏。 | `background.js` (`chrome.tabs.sendMessage`) -> `transfer.js` -> 页面主世界 `window.postMessage` |
| `extension/popup.js` | `displayAddress`, `changeAddress`, `fileInput` change handler | 扩展弹窗交互控制器：引导自定义接收地址二次确认与最小 `optional_host_permissions` 申请（切换地址后自动回收旧源权限），并将用户手动所选 ZIP 按 192 KiB 分片流式推送至后台 Worker。 | `extension/popup.html` DOM 事件 -> `transfer.js` -> `background.js` (`chrome.runtime.sendMessage`) |
| `extension/tests/migration.test.mjs` | `load`, `timers`, `content`, `background` + 12 项 `node:test` 用例 | 基于 `node:vm` 隔离沙箱与确定性虚拟时钟的 MV3 扩展端到端离线回归套件，覆盖同源确认、消息监听器零泄漏、防重放、三元下载源校验、`file:///` 编码、冷启动探针重试、多分片往返与 Worker 重启恢复。 | `node --test` -> `extension/transfer.js`, `extension/content.js`, `extension/background.js` |

### 3.5 `desktop-qt/src & tests` — Qt 6 / C++20 桌面客户端核心（`NuwaCore`）、UI 与回归套件（26 个文件）

#### 3.5.1 `desktop-qt/src` — 核心领域模型、DPAPI 凭据保护、双库持久化、多协议流式编排与 Widgets UI（20 个文件）

| 相对路径 | 核心类与函数入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `desktop-qt/src/main.cpp` | `main()` | 桌面端 `NuwaPC` 可执行进程入口：配置 `HighDpiScaleFactorRoundingPolicy::PassThrough`、Fusion 跨平台控件风格与雅黑字体，并以程序同级 `data/` 目录初始化 `NuwaMainWindow`。 | OS 进程启动 -> `NuwaMainWindow` (`MainWindow.h`) |
| `desktop-qt/src/Models.h` | `ApiProtocol`, `AuthMode`, `AppSettings`, `CharacterCard`, `CharacterMemoryEntry`, `WorldbookEntry`, `CreationGroup`, `SessionCreationBinding`, `CharacterInvocationRecord`, `KnowledgeRetrievalResult`, `ChatMessage`, `ChatSession`, `CreationStudioState` | 桌面端全领域值类型模型与凭据路由校验器：无网页登录会话，RankAI 与自定义通道均强制要求个人 API Key；旧配置含 `api_key` 但无 `base_url` 时自动清空地址防凭据误发默认端点。 | 全量 `desktop-qt` 模块 -> Qt Core 值容器 (`QString`, `QJsonObject`, `QUrl`, `QUuid`) |
| `desktop-qt/src/Theme.h` | `NuwaPalette`, `getPalette`, `buildAppStylesheet`, `markdownToHtml`, `splitTags`, `clearLayout`, `makeStyledBox`, `CharacterAvatarWidget`, `ClickableWidget` | 明暗双色主题语义调色板、全局 QSS 样式表构建器、轻量受控 Markdown 转换接口及圆形头像/可点击卡片通用控件声明。 | `MainWindow`, `Dialogs`, `MessageText` -> `Models.h`, Qt Widgets |
| `desktop-qt/src/Theme.cpp` | `getPalette`, `buildAppStylesheet`, `markdownToHtml`, `CharacterAvatarWidget::paintEvent` | 主题与公共控件实现：`markdownToHtml` 强制先对原文执行 `toHtmlEscaped()` 再渲染代码块/标题/引用/列表/粗斜体，彻底阻断恶意 HTML 注入；`clearLayout` 使用 `deleteLater()` 安全回收子部件。 | `Theme.h` 调用方 -> `QPainter`, `QRegularExpression` |
| `desktop-qt/src/MessageText.h` | `TextMatch`, `findMessageText`, `showMessageText`, `MessageTextLabel` | 超长消息有界富文本标签与分段纯文本阅读器声明：限制 `QLabel` 仅对 `<= 16,384` UTF-16 代码单元直接排版，超长文本折叠为 `512` 字符省略预览。 | `MainWindow`, `TestHistory` -> `Theme.h`, Qt Widgets |
| `desktop-qt/src/MessageText.cpp` | `boundary`, `findMessageText`, `showMessageText`, `MessageTextLabel::setMessage` | UTF-16 代理对安全切分边界、零整包小写拷贝的重叠分块搜索（精确修正 `İ` 等 Unicode 大小写长度展开偏移）及每页 `8,192` 单元的独立纯文本阅读弹窗（按值持有原文快照）。 | `MessageText.h` -> `Theme.h`, `QPlainTextEdit`, `QClipboard` |
| `desktop-qt/src/DatabaseInternal.h` | `Storage::configureAtomicRollbackJournal`, `Storage::sqlText`, `Storage::WriteTransaction`, `saveSessionBindingInTx`, `deleteSessionBindingsInTx`, `upsertCharacterCallInTx`, `noSessionRows`, `prepareHistoryWrite` | 跨 `nuwa_chat.db` 与 `nuwa_knowledge.db`（`ATTACH AS studio`）的 `DELETE` 原子回滚日志配置与 RAII 写事务守卫及内部共享 SQL 原语：任何未提交早退自动 `rollback()` + `DETACH`，卸载失败时强制关闭连接防脏复用。 | `ChatDatabase.cpp`, `KnowledgeDatabase.cpp`, `History.cpp` -> `QSqlDatabase` |
| `desktop-qt/src/CredentialProtector.h` | `CredentialProtector`, `systemCredentialProtector` | 桌面端静态 API Key 保护抽象契约：定义平台后端标识 `backendId`、`isAvailable`、`protect` 与 `unprotect`，严禁解密失败或平台不可用时回退明文落盘。 | `ChatDatabase.cpp`, 测试替身 -> Qt Core |
| `desktop-qt/src/CredentialProtector.cpp` | `WindowsDpapiCredentialProtector`, `wipeBytes`, `systemCredentialProtector` | Windows 当前用户作用域 DPAPI（`CryptProtectData` / `CryptUnprotectData` + 固定应用熵值 + `SecureZeroMemory` 清零缓冲）加解密实现；非 Windows 平台返回不可用降级，由持久化层拒绝写明文。 | `CredentialProtector.h` -> Windows `crypt32`, Qt Core |
| `desktop-qt/src/KnowledgeDatabase.h` | `KnowledgeDatabase`, `ChatDatabase`, `estimateTextTokens`, `tokenizeForFtsIndex`, `encodeStringList`, `decodeStringList` | 角色工坊知识库（`nuwa_knowledge.db`）与乐观并发聊天库（`nuwa_chat.db` + `settings.json`）双核心持久化引擎类声明及 CJK 分词工具。 | `MainWindow`, `AiOrchestrator`, 测试套件 -> `Models.h`, `QSqlDatabase` |
| `desktop-qt/src/KnowledgeDatabase.cpp` | `KnowledgeDatabase::retrieveKnowledge`, `seedDemoProject`, `upsertCharacter`, `upsertWorldbookEntry`, `scoreDocumentsByIdf` | 工坊实体 CRUD、FTS4 倒排索引维护、三层本地知识检索引擎（常驻 + Lorebook 关键词与 1-hop 关联扩展 + FTS4/IDF 混合重排 + 角色信息迷雾视角屏蔽）及《长安夜雨 · 诡案录》种子工程初始化；开启 `WAL` 与 `busy_timeout = 5000`。 | `MainWindow`, `AiOrchestrator`, `ChatDatabase` -> `DatabaseInternal.h`, SQLite FTS4 |
| `desktop-qt/src/ChatDatabase.cpp` | `ChatRevision`, `MessageDigest`, `checkRevision`, `ChatDatabase::loadSettings`, `saveSettings`, `loadSession`, `loadAllSessions`, `saveSession`, `renameSession`, `deleteSession` | `QSaveFile` 原子保存设置与未知字段写保护（读损坏激活 `m_settingsReadFailed` 熔断）；基于全消息序列 SHA-256 摘要（`ChatRevision`）的乐观并发冲突检测；冷启动 `64` 条/`512 KiB` 预取门控；`ChangedSuffix` 公共前缀增量后缀写优化。 | `MainWindow`, 测试套件 -> `DatabaseInternal.h`, SQLite `nuwa_chat.db` |
| `desktop-qt/src/History.h` | `HistoryCursor`, `HistoryHit`, `HistoryRow`, `HistoryPage`, `readHistoryPage`, `updateHistoryIndex` | 与完整 `ChatSession` 物理隔离的侧边栏轻量游标分页摘要模型及线程安全全文检索/FTS5 增量建索引接口声明。 | `MainWindow` 后台工作线程, `TestHistory` -> `Models.h` |
| `desktop-qt/src/History.cpp` | `HistoryConnection`, `phrase`, `indexObjects`, `inspectIndex`, `installIndex`, `seedIndex`, `candidates`, `scanCandidates`, `readHistoryPage`, `updateHistoryIndex` | 每次调用在当前工作线程创建独立 SQLite 连接；将小写 UTF-16 单元编码为 4 位十六进制词元 + `z` 消息分隔符存入 FTS5 `contentless_delete=1` 虚表；支持外部异构同名表避让、单会话 `4 MiB` 词元熔断（`dirty = 2`）与稠密/稀疏项目自适应 JOIN。 | `History.h`, `ChatDatabase` (`prepareHistoryWrite`) -> SQLite FTS5 |
| `desktop-qt/src/AiOrchestrator.h` | `ParsedCharacterCall`, `CharacterCreationService`, `replayableHistory`, `SseRequestSpec`, `SseStreamSession`, `ChatTurnController`, `MemoryExtractController` | 多协议 SSE 流式传输会话、角色/导演提示词组装与 `<call_character>` XML 解析服务、两阶段多智能体回合控制器及角色记忆提炼控制器类声明。 | `MainWindow`, `TestCore`, `TestCredentials`, `TestPersistence` -> `KnowledgeDatabase.h`, `QNetworkAccessManager` |
| `desktop-qt/src/AiOrchestrator.cpp` | `SseStreamSession::processSseEvent`, `ChatTurnController::startDirectorPass1`, `runNextCharacterCall`, `startDirectorPass2`, `MemoryExtractController::launch` | OpenAI / Anthropic / Gemini 三协议 SSE 归一化与严格完成态核验；OpenAI `thinking` HTTP 400/422 零输出自动剥离重试；`SameOriginRedirectPolicy` 同源重定向锁定；导演 Pass 1 -> 最多 3 个子角色无主历史隔离演绎 -> 导演 Pass 2 融合输出。 | `AiOrchestrator.h` -> `QNetworkReply`, `KnowledgeDatabase::retrieveKnowledge` |
| `desktop-qt/src/Dialogs.h` | `NewInCreationGroupDialog`, `CharacterStudioDialog`, `CreationGroupWorldbookDialog`, `SettingsDialog` | 企划内新建会话、角色工坊编辑、世界书与信息迷雾沙箱、以及 API 通道设置四大模态对话框声明。 | `MainWindow`, `TestCredentials`, `TestPersistence`, `VerifyUi` -> `Models.h`, `Theme.h` |
| `desktop-qt/src/Dialogs.cpp` | 四大模态对话框实现、草稿记忆管理、世界书三层检索实时沙箱、API Key 跨通道自动擦除 | 实现角色头像导入、人设与状态记忆编辑、世界书触发词与可见域配置、多角色视角实时检索沙箱，以及修改 `Base URL` 或协议时自动清空自定义 `API Key` 输入框。 | `Dialogs.h` -> Qt Widgets 对话框控件与 `MainWindow` 注入回调 |
| `desktop-qt/src/MainWindow.h` | `ComposerTextEdit`, `CharacterInvocationCardWidget`, `AssistantMessageWidget`, `NuwaMainWindow` | 桌面主窗口、回车发送输入器、子角色调用折叠审计卡片及助手复合消息控件类声明。 | `main.cpp`, 测试套件, `VerifyUi` -> `AiOrchestrator.h`, `Dialogs.h`, `History.h`, `KnowledgeDatabase.h` |
| `desktop-qt/src/MainWindow.cpp` | `TranscriptSearchMarker`, `NuwaMainWindow::scheduleHistorySearch`, `refreshSidebar`, `refreshTranscript`, `sendMessage`, `retryPendingSessionWrites`, `savePendingTurnAsNew`, `extractCharacterMemories` | 三段式侧边栏异步游标分页与 FTS5 索引调度（`m_historyGeneration` 代际取消）、64 条消息分页视口、搜索命中滚动定位、发送前增量预落盘、并发写冲突“另存本轮为新对话”无损恢复及手动记忆外发费用确认。 | `MainWindow.h` -> `ChatDatabase`, `KnowledgeDatabase`, `History`, `ChatTurnController`, `MemoryExtractController` |

#### 3.5.2 `desktop-qt/tests` — 离线网络桩、SQLite 故障注入与 UI 视觉巡检套件（6 个文件）

| 相对路径 | 核心测试类与验证入口 | 模块职责与核心约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `desktop-qt/tests/TestSupport.h` | `Probe`, `MemoryReply`, `Replay`, `message`, `memory`, `offline`, `openEvent` | 离线测试公共底座：独立 SQLite 故障与并发冲突注入连接 `Probe`，以及将后半包数据延迟至 `finished()` 投递以覆盖粘包边界的零套接字内存网络桩 `MemoryReply` / `Replay`。 | `TestCredentials`, `TestPersistence`, `TestHistory` -> `MainWindow.h`, `QtTest` |
| `desktop-qt/tests/TestCore.cpp` | `TestCore`（6 个测试槽） | 核心算法与检索引擎单测：覆盖 `<call_character>` 多块 XML 解析、半截标签流式遮蔽、`shouldCutoverToCharacterExecution`、剧组演员匹配、记忆 JSON 提取及 FTS4 三层检索与角色信息迷雾隔离。 | CTest (`NuwaPCTests`) -> `CharacterCreationService`, `KnowledgeDatabase` |
| `desktop-qt/tests/TestCredentials.cpp` | `ChannelProbe`, `TestCredentials`（9 个测试槽） | 凭据安全边界单测：覆盖未配置 Key 阻断、OpenAI/Anthropic/Gemini 三协议鉴权头互斥与密钥零跨协议残留、历史无地址密钥自动清空端点、UI 切端点自动擦除 Key 及手动记忆定向入库。 | CTest (`NuwaCredentialTests`) -> `AppSettings`, `SettingsDialog`, `ChatTurnController`, `MemoryExtractController` |
| `desktop-qt/tests/TestPersistence.cpp` | `TestPersistence`（13 个测试槽 + 25 组异常流矩阵） | 持久化事务与异常流单测：覆盖空串非 NULL 往返、触发器与延迟外键跨库原子回滚、表损坏/配置截断写熔断与 `reload` 恢复、三协议 SSE 截断/错误帧矩阵、导演多阶段失败及未落盘关闭拦截。 | CTest (`NuwaPersistenceTests`) -> `ChatDatabase`, `KnowledgeDatabase`, `SseStreamSession`, `NuwaMainWindow` |
| `desktop-qt/tests/TestHistory.cpp` | `TestHistory`（18 个测试槽） | 大规模历史分页与 FTS5 一致性单测：覆盖游标分页稳定性、稠密/稀疏项目跨页可达性、FTS5 全 Unicode 字面匹配、索引残缺自愈、外部异构表保留、乐观锁冲突 `recover` 另存、64 条视口分页及分段阅读器代理对边界。 | CTest (`NuwaHistoryTests`) -> `History`, `ChatDatabase`, `MessageText`, `NuwaMainWindow` |
| `desktop-qt/tests/VerifyUi.cpp` | `main()` (`NuwaUiVerify`) | 自动化视觉巡检程序：种入示例企划与多角色导演协同回合，等待后台侧边栏分页与索引就绪后离屏渲染导出欢迎页、导演协同对话页与苏晚晴信息迷雾沙箱三张 PNG 快照。 | 手动或 CI 视觉回归 -> `NuwaMainWindow`, `CreationGroupWorldbookDialog` |

### 3.6 `.github/workflows/` — 多平台构建签名、云端真机 300k 压测与华为分发工作流（7 个文件）

| 相对路径 | 核心 Job 拓扑 | 工作流职责与核心安全不变量 | 触发条件 -> 下游调用脚本 |
| :--- | :--- | :--- | :--- |
| `.github/workflows/android-apk.yml` | `build-apk` -> `publish-apk` | Android 编译与签名物理分离：`build-apk` 零 Secrets 跑单测并构建未签名 Release（或独立包名 Debug）APK；`publish-apk` 仅在 `v*` 标签或 `main` 手动触发时执行离线签名、挂载 GitHub Release 并推送 Nuwa Portal。 | `push` (`main` / `v*`), `workflow_dispatch` -> `resolve-release-version.mjs`, `sign-android-apk.sh`, `publish-android-portal.sh` |
| `.github/workflows/harmony-hap.yml` | `build-hap` -> `publish-hap` | 鸿蒙 HAP 两阶段发布：`build-hap` 安装 OHOS CLI 工具链后固定切换 Node 24，暂存 Markdown/迁移运行时并构建核验未签名 HAP；`publish-hap` 在隔离环境完成 ECDSA 离线签名与证书链验签后挂载 GitHub Release。 | `push` (`main` / `v*`), `workflow_dispatch` (`release_tag`) -> `resolve-release-version.mjs`, `build-harmony-hap.sh`, `sign-harmony-hap.sh` |
| `.github/workflows/harmony-perf-test.yml` | `harmony-perf-and-build` | 鸿蒙性能基准与包体积巡检：运行单特性压测脚本生成 `harmony-perf-report.json` 工件，并在严格 ArkTS 模式下编译 Debug HAP 输出包体积摘要。 | `push` (`main` `harmony/**`), `workflow_dispatch` -> `harmony/scripts/perf-stress-test.mjs`, `hvigorw assembleHap` |
| `.github/workflows/huawei-test-upload.yml` | `upload-test-package` | 华为 AppGallery Connect 测试分发：在 `huawei-test` 保护环境中构建并签名鸿蒙 `.app` 包（或直接提审既有 `versionId`），流式上传至华为 OBS 测试区并按策略创建 89 天邀请测试版本绑定用户组提审。 | `push` (`main` / `v*`), `workflow_dispatch` -> `resolve-release-version.mjs`, `upload-huawei-test-package.mjs` |
| `.github/workflows/ios-ipa.yml` | `build-ipa` -> `testflight` -> `attach-unsigned-ipa` | iOS 构建与 TestFlight 自动外发：`build-ipa` 零 Secrets 跑新建模拟器回归并产出未签名 IPA；`testflight` 核验 7 项签名与 ASC 密钥完整性（`main` 全空优雅跳过）、临时钥匙串归档验签、上传 TestFlight 并按门禁分发外部测试组提审。 | `push` (`main` / `v*`), `workflow_dispatch` -> `resolve-release-version.mjs`, `ios-release-policy.mjs`, `prepare-ios-project.sh`, `ios-simulator-tests.sh`, `sign-ios-archive.py`, `upload-ios-testflight.sh`, `distribute-testflight-external.mjs` |
| `.github/workflows/pages.yml` | `build` -> `deploy` | Web 演示端静态部署：仅允许在 `main` 分支手动触发，对 `chat-demo` 依次执行 `pnpm type`、`pnpm lint`、`pnpm build` 并通过 GitHub OIDC 最小权限部署至 GitHub Pages。 | `workflow_dispatch` (`refs/heads/main`) -> `chat-demo` 构建脚本, `actions/deploy-pages` |
| `.github/workflows/firebase-test-lab.yml` | `device-catalog`, `ios-recollect`, `android-diagnostics`, `android-scale-build`, `android-simulator`, `android-scale`, `build-xcuitest`, `ios-unit-perf-tests`, `tier1-flagship`, `tier2-downgrade-4gb-ios18`, `tier3-extreme-4gb-ios26`, `downgrade-report` | Android/iOS 云端物理真机 300,000 会话极限压测、iPhone 8GB -> 4GB 跨代渐进降级巡检、托管 KVM/iOS 模拟器离线崩溃恢复回归及历史任务脱敏重验总控流水线；测试 APK 强制经 `aapt` 校验无 `INTERNET` 权限。 | `workflow_dispatch`（16 种 `run_mode`） -> `firebase-history.py`, `firebase-regression.py`, `firebase-ios-metrics.py`, `android-simulator-tests.sh`, `ios-simulator-tests.sh` |

### 3.7 `.github/scripts/` — 版本派生、隔离签名、商店 API 编排、云测采集与契约自测脚本（20 个文件）

| 相对路径 | 核心函数与测试入口 | 脚本职责与核心安全约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `.github/scripts/resolve-release-version.mjs` | `parseVersion`, `resolveReleaseVersion`, `writeVersion` | 跨平台版本单一事实源：严格校验 `X.Y.Z` 并按 `major*1_000_000 + minor*10_000 + patch` 派生 `versionCode`（`<= 2,100,000,000`），全部校验通过后单次原子追加至 `GITHUB_OUTPUT` 防换行注入。 | 各发布与测试 Workflow 及构建脚本 -> `chat-demo/package.json`, `GITHUB_OUTPUT` |
| `.github/scripts/ios-release-policy.mjs` | `resolveIOSPolicy` | iOS 发布门禁决策器：仅信任 `refs/heads/main` 与合法 `refs/tags/vX.Y.Z`；`main` 推送仅上传 TestFlight 内测，`v*` 标签自动开启外部测试组分发。 | `ios-ipa.yml` -> `resolve-release-version.mjs`, `GITHUB_OUTPUT` |
| `.github/scripts/prepare-ios-project.sh` | Bash script | Xcode 环境准备脚本：按 `IOS_RELEASE_RUNNER` 绑定固定 Xcode `27.2` `DEVELOPER_DIR`，执行 `xcodegen generate` 并断言共享 `Nuwa.xcscheme` 生成就绪。 | `ios-ipa.yml` -> `xcodegen` |
| `.github/scripts/sign-ios-archive.py` | `decode_secret`, `install_profile`, `install_keychain`, `main` | iOS 隔离签名归档器：`umask 077` 下从 `os.environ.pop` 提取并立即擦除环境变量密钥，创建随机口令临时 Keychain 与 Provisioning Profile，静默执行 `xcodebuild archive`/`-exportArchive`、`codesign --verify --deep --strict` 及 `Info.plist` 版本三元核对，`ExitStack` + `SIGTERM` 确保必清理。 | `ios-ipa.yml` -> `security`, `xcodebuild`, `ditto`, `codesign` |
| `.github/scripts/upload-ios-testflight.sh` | Bash script | TestFlight 二进制上传器：在作业私有临时目录生成 `private_keys/AuthKey_<ID>.p8` 调用 `xcrun altool --upload-app` 静默上传，`EXIT` trap 无条件销毁 `.p8` 私钥与临时 IPA。 | `ios-ipa.yml` -> `xcrun altool` |
| `.github/scripts/distribute-testflight-external.mjs` | `createAscJwt`, `AscClient`, `mutate`, `waitForValidBuild`, `ensureExportCompliance`, `updateWhatToTest`, `resolveExternalGroups`, `attachBuildToGroups`, `submitBetaAppReview` | App Store Connect REST API v1 自动外发提审编排：ES256 JWT 10 分钟自动轮换；仅 `GET` 退避重试，写请求遇 `409`/超时通过回读远端状态验真绝不盲目重放；外部组要求精确全集匹配；全程屏蔽上游原始错误体。 | `ios-ipa.yml` -> `https://api.appstoreconnect.apple.com/v1/` |
| `.github/scripts/sign-android-apk.sh` | `check_manifest`, Bash signing flow | Android 离线签名与双重包体核验：拒绝 `androiddebugkey` 别名，签名前后两次用 `apkanalyzer` 断言正式包名、版本号与 `debuggable == false`，调用最新 Build-Tools `apksigner` 签名验签后立即 `unset` 凭据并销毁临时 Keystore。 | `android-apk.yml` -> `apksigner`, `apkanalyzer` |
| `.github/scripts/publish-android-portal.sh` | Bash script | Nuwa Portal 自动发布器：从 Git Tag 提取更新说明，通过标准输入管道（`--header @-`）向 `curl` 传入 Bearer Token，锁定 `--proto '=https'` 且禁重定向、丢弃响应体将已签名 APK 上传至 Portal。 | `android-apk.yml` -> `${NUWA_PORTAL_URL}/api/admin/releases` |
| `.github/scripts/build-harmony-hap.sh` | `restore` trap + Node JSON staging + `hvigorw` | 鸿蒙未签名 Release HAP 构建器：备份并在 `EXIT` 时无条件还原 `app.json5` 与 `build-profile.json5`，注入派生版本并剥离 `signingConfig`，调用 `hvigorw` 构建并通过 `verify-harmony-hap.py` 预检。 | `harmony-hap.yml` -> `resolve-release-version.mjs`, `hvigorw`, `verify-harmony-hap.py` |
| `.github/scripts/verify-harmony-hap.py` | `verify_hap` | 鸿蒙 `.hap` 产物完整性审计器：校验 ZIP CRC 无损与唯一 `module.json`（确认 `entry` 模块、`com.rankchord.nuwa`、`buildMode == release`、`debug is False` 及精确整数 `versionCode`）。 | `build-harmony-hap.sh`, `sign-harmony-hap.sh` -> Python `zipfile` |
| `.github/scripts/sign-harmony-hap.sh` | Bash script | 鸿蒙离线 ECDSA 签名器：签名前后双重执行 `verify-harmony-hap.py`，在 `umask 077` 临时目录解码 `.p12`/`.cer`/`.p7b` 调用 `hap-sign-tool.jar` 完成 `SHA256withECDSA` 签名与 `verify-app` 证书链核验。 | `harmony-hap.yml` -> `hap-sign-tool.jar`, `verify-harmony-hap.py` |
| `.github/scripts/upload-huawei-test-package.mjs` | `createServiceToken`, `requestApi`, `readPackage`, `storageRequest`, `transferStorageFile`, `uploadTestPackage`, `submitInviteTestVersion`, `submitExistingInviteTestVersion` | 华为 AppGallery Connect 测试包流式上传与邀请提审器：签发 `PS256` JWT，以 `openAsBlob` 流式计算 SHA-256 并经 `node:https`（保留预签名 `Host` 头）流式 PUT 上传最大 4 GiB `.app` 至华为 OBS，轮询编译状态并可选创建 89 天邀请测试提审。 | `huawei-test-upload.yml` -> `https://connect-api.cloud.huawei.com`, 华为 OBS |
| `.github/scripts/emulator-regression.py` | `suites`, `verify`, `selftest`, `main` | Android 托管模拟器离线回归驱动器：动态发现 `.data` 包及 10 个显式设备测试类的 `@Test` 真值集，逐类调用 `adb shell am instrument` 严格核对完成多重集，失败时仅输出脱敏崩溃信号与源码行号。 | `scripts/ci/android-simulator-tests.sh` -> `firebase-regression.py`, `adb` |
| `.github/scripts/firebase-regression.py` | `expected_tests`, `validate`, `main` | Android 物理真机事务回归校验器：扫描 `.data` 包全部 `@Test` 方法真值集，从 GCS 唯一执行前缀拉取 JUnit XML 断言 100% 通过且零跳过，产出 `scale-metrics/transactions.json`。 | `firebase-test-lab.yml` (`android-regression`) -> `firebase-history.py`, `gcloud storage` |
| `.github/scripts/firebase-history.py` | `matrix`, `extract_markers`, `collect_prefix`, `validate`, `validate_studio`, `validate_scroll`, `validate_timeline`, `inspect_previous_job` | Android FTL 300k 极限压测矩阵生成器与指标闭环校验器：从单一 GCS 执行目录提取 `NUWA_SCALE_METRIC` 标记，全量核验冷重开延迟、PSS 内存峰值、帧率与崩溃恢复不变量，支持历史 Run 脱敏回查。 | `firebase-test-lab.yml` -> `gcloud storage`, `gh api`, `scale-metrics/android.json` |
| `.github/scripts/firebase-ios-metrics.py` | `parse_cases`, `parse_log`, `verify`, `verify_studio`, `verify_benchmarks`, `fetch`, `diagnostics`, `previous_result` | iOS FTL 真机 10 用例压测矩阵与 `Studio 300k` 专项采集校验器：解析 XCTest 日志与性能指标，支持 `--recollect` 历史重采与 `--diagnose` 白名单崩溃信号归因。 | `firebase-test-lab.yml` -> `gcloud storage`, `gh api`, `metrics-*.json` |
| `.github/scripts/release-workflows.test.mjs` | `simulated` + 14 项 `node:test` 用例 | 发布编排脚本离线单测集：覆盖版本号边界解析、iOS 分支/标签发布门禁及 App Store Connect 客户端（GET 重试、超时中止、跨域链接拦截、409 冲突回读验真与错误脱敏）。 | `node --test` -> `resolve-release-version.mjs`, `ios-release-policy.mjs`, `distribute-testflight-external.mjs` |
| `.github/scripts/test_release_workflows.py` | `ReleaseWorkflows`（13 项 `unittest` 用例） | 发布工作流与 Shell/Python 脚本静态安全审计套件：解析全部 YAML 与脚本，校验 `bash -n` 语法、编译/签名 Secrets 严格隔离、防命令注入、禁 Debug 签名回退及配置文件 `trap` 还原。 | Python `unittest` -> `.github/workflows/*.yml`, `.github/scripts/*` |
| `.github/scripts/test_firebase_metrics.py` | `AndroidProfileTest`, `IOSMetricsTest`（29 项 `unittest` 用例） | Android 与 iOS Firebase Test Lab 采集器及本地压测探针全量离线合成契约与 PII 脱敏不变量单元测试。 | `firebase-test-lab.yml` / Python `unittest` -> `firebase-history.py`, `firebase-ios-metrics.py` |
| `.github/scripts/test_firebase_ios_studio.py` | `StudioCollectorTests`（4 项 `unittest` 用例） | iOS `Studio 300k` 独立真机压测用例的路由计数、分页偏移与脱敏失败归因离线契约单测。 | Python `unittest` -> `firebase-ios-metrics.py` |

### 3.8 `scripts/ci/` — GitHub-Hosted 托管 KVM / iOS 模拟器离线回归驱动脚本（2 个文件）

| 相对路径 | 核心执行流程 | 脚本职责与核心安全约束 | 上下游调用链 |
| :--- | :--- | :--- | :--- |
| `scripts/ci/android-simulator-tests.sh` | Bash KVM AVD 生命周期管理 | Android 托管 KVM 模拟器回归入口：强制校验 `RUNNER_ENVIRONMENT == github-hosted` 与 `/dev/kvm` 就绪（API 35 禁用宿主机 Vulkan 防截屏崩溃），创建干净 AVD `NuwaRecoveryCI` 启动后关闭蜂窝与 Wi-Fi 断网离线安装测试包，调用 `emulator-regression.py` 并在 `EXIT` 时销毁模拟器。 | `firebase-test-lab.yml` (`android-simulator`) -> `avdmanager`, `emulator`, `adb`, `.github/scripts/emulator-regression.py` |
| `scripts/ci/ios-simulator-tests.sh` | Bash SimRuntime 动态挑选与双冷启动验证 | iOS 干净模拟器回归入口：动态选取最新可用 iPhone Runtime 新建一次性模拟器，禁代码签名跑完 `NuwaTests`（断言非 0 用例防假绿）；`ios-regression` 模式下加跑 4 个归档发布落盘中断点的跨进程双冷启动恢复 UI 测试与 Release 编译校验，`EXIT` 时彻底删除模拟器。 | `ios-ipa.yml`, `firebase-test-lab.yml` -> `xcrun simctl`, `xcodebuild` |
