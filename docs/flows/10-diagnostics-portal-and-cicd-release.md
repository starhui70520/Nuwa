# 10 — 客户端脱敏诊断上报、Portal 分发与工单系统、桌面端及全栈 CI/CD 发版全流程规范

> **适用范围**：四端客户端诊断层（`android-native/`、`ios/`、`harmony/`、`chat-demo/`）、Nuwa 官方分发与工单门户（`portal/`）、Qt 6 C++20 桌面客户端（`desktop-qt/`）、GitHub Actions 全栈发布与云端真机压测矩阵（`.github/workflows/`、`.github/scripts/`、`scripts/ci/`）  
> **核心领域**：零 PII 环形诊断日志与 `NW-XXXXXX` 工单闭环、MinIO ETag CAS 分布式租约锁与两阶段发版/墓碑自愈存储、Qt 6 桌面端双 SQLite WAL 乐观并发与多智能体编排、编译与签名零信任隔离的全栈 CI/CD 及 Firebase Test Lab 30 万会话极限真机验证。

---

## 1. 全栈架构与部署拓扑总览

Nuwa 的研发交付与线上运维闭环由**端侧隐私安全诊断**、**Portal 自托管分发与工单中枢**、**跨平台桌面/移动客户端**与**零信任自动化发版及 30 万规模真机云测**四大支柱构成：

```mermaid
flowchart TB
    subgraph Clients["多端客户端运行时 (本地优先 / 零对话正文外泄)"]
        direction LR
        MobileClients["Android / iOS / HarmonyOS / Web 客户端"]
        LogRing["150 条环形日志缓冲 + ClientDiagnostics 脱敏投影"]
        DesktopQt["Qt 6 / C++20 桌面端 (nuwa_chat.db + nuwa_knowledge.db)"]
        MobileClients --> LogRing
    end

    subgraph PortalCluster["Nuwa Portal 生产集群 (portal/docker-compose.yml)"]
        direction TB
        ExpressAPI["Express 服务端 (node 非特权用户 + no-new-privileges)"]
        AccessGuard["access.ts: TRUSTED_PROXIES + timingSafeEqual 口令/CI_DEPLOY_TOKEN + 滑动窗口限流"]
        LockEngine["storageLocks.ts: FIFO 互斥 + 本地目录锁 + MinIO 60s ETag CAS 租约锁 (20s 续期)"]
        MinioStore["MinIO 私有对象存储 (1000:1000 非 root + 127.0.0.1 回环绑定) / Local 原子文件驱动"]
        AdminSPA["React + Tailwind v4 下载门户与统一管理台 (内存态 Token)"]

        AdminSPA --> ExpressAPI
        ExpressAPI --> AccessGuard
        AccessGuard --> LockEngine
        LockEngine --> MinioStore
    end

    subgraph CICD["GitHub Actions 零信任构建、签名分发与真机压测矩阵 (.github/)"]
        direction TB
        VerResolver["resolve-release-version.mjs (X.Y.Z -> 十进制 versionCode)"]
        BuildStage["只读零 Secrets 构建阶段: 单测 / 模拟器回归 / 未签名 APK·IPA·HAP·APP"]
        SignStage["隔离签名与双端清单核验: apksigner / sign-ios-archive.py / hap-sign-tool.jar"]
        HuaweiAGC["华为 AppGallery Connect: PS256 JWT + OBS 流式 PUT + 89 天邀请测试提审"]
        AppleASC["Apple TestFlight: altool 上传 + ES256 JWT 外部组绑定与 Beta 提审"]
        FirebaseFTL["Firebase Test Lab (无 INTERNET 隔离包): Android 真机矩阵 & iOS 8GB->4GB 三阶降级 300k 压测"]

        VerResolver --> BuildStage
        BuildStage --> SignStage
        BuildStage --> FirebaseFTL
        SignStage --> HuaweiAGC
        SignStage --> AppleASC
    end

    LogRing -->|"POST /api/reports (可选设备画像 + 脱敏日志)"| ExpressAPI
    ExpressAPI -->|"分配 NW-XXXXXX 追踪码 / GET /api/releases 自更新清单"| MobileClients
    SignStage -->|"publish-android-portal.sh (stdin Bearer NUWA_PORTAL_TOKEN)"| ExpressAPI
```

---

## 2. 客户端脱敏诊断日志与 `NW-XXXXXX` 反馈工单全链路

### 2.1 四端 `AppLogStore` 环形缓冲与 `ClientDiagnostics` 脱敏投影矩阵

为确保用户在反馈报错时**绝不泄露 API Key、OAuth 令牌、自定义中转网关 URL、上传文件名或任何聊天上下文**，四端均在本地实现了容量严格封顶为 **150 条**（`MAX_LOGS = 150`）的环形持久化日志仓，并按平台编译特性实施多层脱敏：

| 平台 | 本地环形缓冲实现与并发模型 | `ClientDiagnostics` 脱敏机制（密钥 / URL / 混淆类名 / 文件名剥离） | 上报入口与代码定位 |
| :--- | :--- | :--- | :--- |
| **Android Native** | `AppLogStore.kt`：基于私有 `SharedPreferences`（`nuwa_error_logs`），`record()` 与 `clear()` 由 `@Synchronized` 串行化同步更新内存 `StateFlow` 与磁盘，**写入与启动加载双向**强制流经 `ClientDiagnostics.project()`。 | **严格白名单投影 + R8 抗混淆稳定标签（`ClientDiagnostics.kt`）**：<br>1. `failure(Throwable)` 将异常类显式映射为 35 种硬编码协议标签（如 `InterruptedStream`、`InvalidatedFiles`、`SQLiteFullException`），彻底屏蔽 R8 混淆后的无意义短类名及 `Throwable.message` 中的网关回显原文；<br>2. `project(AppLogEntry)` 仅放行白名单 `sources`、`counters`（纯数字）、`flags`（布尔）、8 位十六进制 `run` 与 3 位 HTTP 状态码，**强制将 `detail` 置 `null`**，根除任何文件路径、URL 或提示词落盘可能。 | `data/AppLogStore.kt`<br>`data/ClientDiagnostics.kt`<br>`ui/screens/SettingsSheet.kt:FeedbackReportSubpage` |
| **iOS Native** | `AppLogStore.swift`：`@MainActor` 单例，内存维护 `logs.suffix(150)`，通过 `Task.detached` 延迟 `400ms` 防抖序列化至 `UserDefaults`（`nuwa:error-logs-v1`）。 | **源头零敏感编码 + 前置截断正则掩码**：<br>1. `ClientDiagnostics.swift`（`request` / `failure`）在埋点源头仅输出路由枚举、HTTP 状态码与有界计数器；<br>2. `AppLogStore.sanitize(_:maxLen:)` 先按 `max(maxLen + 256, maxLen * 2)` 前置截断超长 HTML/堆栈（防主线程正则灾难性回溯卡死），再依次掩码替换 `sk-[a-zA-Z0-9_-]{8,}`、`chd_[a-zA-Z0-9_-]{8,}`、`Bearer <token>` 以及 `x-api-key` / `x-dsh-auth-token` / `apiKey` / `dshToken` 键值。 | `Services/AppLogStore.swift`<br>`Services/ClientDiagnostics.swift`<br>`Views/FeedbackReportView.swift` |
| **HarmonyOS Native** | `NativeFeedbackService.ets`：通过单条 `logWrites` Promise 链串行读写 `@kit.ArkData` `Preferences`（`nuwa_native_feedback` / `diagnostics_v1`），底层存储异常静默吞掉不阻断主业务。 | **读写双端清洗 + 历史上传记录专项净化**：<br>1. `redactLog` 擦除 `sk-*`、`chd_*`、`Bearer`/`Basic` 认证头与敏感键名，限制 `source <= 80`、`message <= 800`、`detail <= 2500`；<br>2. `sanitizeLog` 在写入与读取上报前双向执行，针对 `source === 'api.upload'` 的记录强制按正则白名单重写 `message`（仅保留 `POST /files -> HTTP xxx`）与枚举 `detail`，自动擦除旧版本曾写入的本地文件名与网关报错体。 | `native/NativeFeedbackService.ets`<br>`native/NativeFeedbackReport.ets` |
| **Web & Capacitor** | `errorLog.ts`：`setupErrorLogging()` 幂等接管 `window.error`、`unhandledrejection`、`console.error` 与 `console.warn`；写入 `localStorage` 包裹 `try/catch`，无痕或满配额时降级纯内存缓冲防止触发 `console.error` 递归死循环。 | `sanitizeText` 正则掩码 `sk-***`、`chd_***`、`Bearer ***` 与凭据字段；顶层 React `ErrorBoundary.tsx` 捕获白屏渲染崩溃时采用零外部依赖的内联样式自愈面板，支持用户在崩溃页一键附带脱敏日志上报并获取追踪码。 | `services/errorLog.ts`<br>`app/ErrorBoundary.tsx`<br>`components/settings/FeedbackReportPage.tsx` |

### 2.2 用户提交反馈工单与 `NW-XXXXXX` 生成时序

1. **端侧透明预览与组装**：用户在设置页「问题反馈」选择 7 类标准故障分类之一（如 `对话报错 / 无法回复`、`语音或朗读异常`、`一键导入记录失败` 等），填写问题描述（必填，`<= 4000` 字）与选填联系方式（`<= 120` 字）。仅当用户主动开启「附带诊断日志与设备环境」开关（Web/HarmonyOS 提供完整待发 JSON 实时预览）时，客户端才采集**不含任何 URL 与密钥**的 `deviceInfo`（应用版本、平台标识、逻辑屏幕尺寸与 DPR、语言、时区、当前 `apiProtocol` 与 `authMode` 枚举）及本地最多 150 条脱敏日志，通过零重定向 `POST https://dl.rankchord.com/api/reports` 提交。
2. **服务端限流、二次清洗与全局去重发码（`portal/server/reports.ts`）**：
   - 经 `access.ts:clientAddress` 按受信任反向代理链提取真实客户端 IP，通过 `RequestWindow(15, 10 * 60_000)` 实施单 IP 每 10 分钟最多 15 次提交限流；
   - 服务端不盲信客户端载荷，对字段长度及最多末尾 **200 条**日志执行二次结构清洗（`sanitizeDeviceInfo` / `sanitizeLogEntries`）；
   - 进入 `StorageService.withReportsLock` 分布式互斥区，校验当前工单存量 `< REPORT_CAPACITY`（默认 **10,000** 条，满额直接返回 HTTP `503` 保护既有数据），使用去易混字符表随机生成 **`NW-XXXXXX`** 追踪码并通过 `hasReport(code)` 核验在存量详情与删除墓碑中全局唯一，落盘后返回 `{ code: "NW-XXXXXX", createdAt }` 供用户复制留存或联系官方社群定位。

---

## 3. Portal 分发与工单服务端深度架构（`portal/`）

`portal/` 采用 **Express 4 + TypeScript + React 19 / Tailwind CSS v4** 单体全栈架构，底层通过 `StorageBackend` 统一抽象 **MinIO（S3 兼容私有桶）** 与 **Local（本地原子文件系统）** 双存储驱动。

> [!IMPORTANT]
> **Fail-Closed 单数据源终身绑定原则（`storageBackend.ts` & `storageErrors.ts`）**：`StorageBackend.connect()` 在进程启动时严格锁定配置的单一驱动；当 MinIO 不可达、桶策略含匿名公开权限、不支持 HTTP 条件写头或元数据 JSON 校验失败时，服务端**立即拒绝启动或返回脱敏 HTTP 503**，绝不静默穿透降级到本地磁盘目录读写，亦绝不以默认空清单覆盖损坏的远端元数据。

### 3.1 `storageLocks.ts` 多级并发控制与分布式 ETag CAS 租约锁

为在多实例容器部署与本地单机部署下同时保证元数据与二进制对象的一致性，`storageLocks.ts` 构建了四套协同并发机制：

```mermaid
sequenceDiagram
    autonumber
    participant WorkerA as "Portal 实例 A (AsyncLocalStorage 上下文)"
    participant LockObj as "MinIO: metadata/locks/{scope}.json"
    participant DataObj as "MinIO: metadata/* 或 reports/*.json"
    participant WorkerB as "Portal 实例 B (并发竞争者)"

    WorkerA->>LockObj: GET 读取锁对象内容与当前 ETag (record.etag)
    alt 锁不存在 或 previous.until <= Date.now() (租约已过期)
        WorkerA->>LockObj: conditionalPut({ owner: UUID_A, until: now + 60000 }, If-Match: record.etag / If-None-Match: *)
        LockObj-->>WorkerA: 200 OK + 返回权威锁版本 version = ETag_1
    else 租约仍在有效期内
        WorkerA->>WorkerA: 指数退避 + 随机抖动重试直至 acquireGuard 超时
    end

    par 后台每 20s (LEASE_MS / 3) 自动续期守卫
        loop setInterval(20s).unref()
            WorkerA->>LockObj: conditionalPut({ owner: UUID_A, until: now + 60000 }, If-Match: ETag_1)
            alt CAS 续期成功
                LockObj-->>WorkerA: 更新内存 until 与最新 version = ETag_2
            else 网络抖动或被抢占 (412 PreconditionFailed)
                WorkerA->>WorkerA: 立即将本地 until 清零触发失锁熔断!
            end
        end
    and 受保护业务写操作
        WorkerA->>WorkerA: 每次写盘前调用 checkGuards() 校验 Date.now() < until
        WorkerA->>DataObj: readVersioned 记录对象 ETag -> conditionalPut(JSON, If-Match: dataEtag)
        Note over WorkerA,DataObj: 即使租约刚好超时被 WorkerB 接管, 迟到的 JSON PUT 也会因 DataObj ETag 已变被 S3 412 拦截
    end

    WorkerB->>LockObj: 若实例 A 崩溃满 60s, 实例 B 凭过期 until 通过 CAS 合法接管新租约 (ETag_3)
    WorkerA->>LockObj: finally release(): clearInterval + await renewal + conditionalPut(until: 0, If-Match: ETag_2)
    Note over WorkerA,LockObj: 若实例 B 已接管 (ETag_3 != ETag_2), 实例 A 释放失败被安全忽略, 绝不误删实例 B 的活跃锁
```

1. **三类锁作用域物理分离**：
   - **`manifest`（版本与文章清单）**：在 MinIO 驱动下不创建锁文件，直接走纯乐观并发 `GET + ETag WeakMap` -> `conditionalPut(..., If-Match)`（通过 `makeRequestAsyncOmit` 绕过 SDK 分片上传阈值强制单次签名请求），遇 HTTP `412`（`StaleObject`）由 `retryConflicts` 退避抖动重跑纯更新函数最多 12 次；在 Local 驱动下走原子非空目录重命名锁 `.portal-locks/manifest`（记录 `<pid>-<uuid>`，自动通过 `process.kill(pid, 0)` 识别并回收崩溃死进程遗留锁）。
   - **`package-00` .. `package-ff`（256 分桶安装包作用域）**：按 `objectKey` 的 SHA-256 首字节分桶加锁。管理员上传 500 MB 安装包及回读校验 SHA-256 的漫长 I/O 期间**完全不持有 `manifest` 锁**，前台下载计数、文章发布与其他版本上下架零阻塞。
   - **`reports`（工单池与热索引作用域）**：进程内 `AsyncMutex` 排队叠加跨进程 `guarded('reports')` 60s 租约锁。

### 3.2 10,000 容量工单池、1,000 行脱敏热索引与两阶段墓碑清理

`StorageService`（`portal/server/storage.ts` + `storageSchemas.ts`）采用**「单文件权威提交点 + 脏标记跨进程前滚对账 + 脱敏热索引投影」**解决对象存储无多键事务的难题：

- **容量与隐私分层**：系统最多容纳 `REPORT_CAPACITY = 10,000` 份权威工单详情 `reports/NW-XXXXXX.json`（含 `clientIp`、`deviceInfo`、`logs`）；而管理后台高频轮询的列表接口 `GET /api/admin/reports` 仅读取 `metadata/reports-index.json`——该文件由 `projectReports()` 截取最新 **1,000 条**并剥离 `clientIp`/`logs`/`deviceInfo` 投影为轻量 `IssueReportSummary`（管理员在 `AdminReportsTab.tsx` 搜索框输入完整 `NW-XXXXXX` 回车可直接穿透热索引调取 1,000 名之外的历史归档详情）。
- **提交点与崩溃前滚恢复（`saveReport` / `reconcileLocked`）**：
  1. 写前先更新 `metadata/reports-state.json` 置 `{ dirty: true, revision }`；
  2. **唯一提交真相点**：写入 `reports/NW-XXXXXX.json`（若在此之前崩溃，工单未生效；在此之后哪怕写索引前进程被 `SIGKILL` 强杀，如 `restart-child.mjs` `exit(71)` 演练所示，工单已持久化）；
  3. 更新 `metadata/reports-index.json` 并写入 `{ dirty: false, stored, removing }` 检查点。任何后续实例进入 `withReportsLock` 发现 `dirty !== false` 时，自动扫描全量 `reports/*.json` 与内存索引并集，前滚重建精确的 Top-1000 索引与总计数。
- **防复活两阶段墓碑删除（`deleteReportDetail`）**：删除工单时并非直接 `unlink`，而是先置 `dirty: true`，将 `reports/<CODE>.json` **原子覆写为严格两键墓碑 `{ "_deleted": true, "code": "NW-XXXXXX" }`**，更新热索引后再调用 `cleanupReport` 物理移除墓碑对象。即使物理删除中途崩溃或存储瞬时只读（返回 `503 { cleanupPending: true }` 并将 `code` 记入 `removing`），重启对账器识别到两键墓碑后也只会重放物理清理，**绝不会将已删工单幽灵复活**。

### 3.3 多端安装包两阶段发布、`manifest.json`、媒体魔数校验与 `CI_DEPLOY_TOKEN` 鉴权

1. **安装包两阶段预登记与 SHA-256 回读核验（`ReleaseStorage.publishRelease`）**：
   - `metadata/initialized.json` 作为库已初始化哨兵：一旦存在，若主清单 `metadata/releases.json` 意外丢失或损坏，系统立即熔断报错，绝不重新播种 `seedArticles.json` 覆盖生产库。
   - 上传最多 `500 MB` 安装包（`.apk` / `.hap` / `.app`）时：① 流式计算临时文件 SHA-256；② 在 `package-xx` 分桶锁内先通过 `mutateManifest` 向 `pendingPackages` 写入 `{ action: 'upload', objectKey, sha256 }` 预登记票据；③ 上传至对象存储并**重新流式回读远端对象（`packageDigest`）比对 SHA-256 一致**；④ 二次 `mutateManifest` 核销票据、将同平台旧版本 `isLatest` 清零并置顶新版本。若步骤 ④ 发生网络超时，`catch` 分支先回读清单确认是否已实际提交成功，未提交才按哈希精确清理孤儿包；超过租约期的崩溃残留上传票据由后续任务自动回收。
   - **下载分发（`downloads.ts`）**：`HEAD` 请求仅返回大小与文件名头，零流开销且不增加下载量；正式 `GET` 在配置了公网 HTTPS `MINIO_PUBLIC_URL` 时通过离线 `downloadSigner` 签发仅限单对象的 `302` 预签名下载链接（内网模式则流式代理并在客户端断连时即时 `source.destroy()`），同时原子递增 `downloads` 计数。
2. **媒体配图双端 12 字节魔数校验与强沙箱（`media.ts`）**：
   - 文章插图与封面上传（`POST /api/admin/media`，上限 `20 MB`）及公开读取（`GET /api/media/:objectKey`）**双端**读取文件头前 12 字节，通过 `imageType()` 严格匹配二进制魔数（`89 50 4E 47` PNG、`FF D8 FF` JPEG、`GIF87a`/`GIF89a`、`RIFF....WEBP`、`....ftypavif`/`ftypavis`）；任何伪造 MIME 的 SVG、HTML 或脚本文件在上传与读取双关口均被 `415 Unsupported Media Type` 阻断，响应头强制锁定 `Content-Security-Policy: default-src 'none'; sandbox` 与 `X-Content-Type-Options: nosniff`。
3. **管理后台双轨鉴权与 `CI_DEPLOY_TOKEN`（`access.ts` + `AdminPanel.tsx`）**：
   - `configureAccess` 强制校验 `TRUSTED_PROXIES`（严禁配置 `0.0.0.0/0` 或 `::/0` 导致 `X-Forwarded-For` 伪造绕过限流）；
   - **人工控制台会话**：`POST /api/admin/login`（单 IP 10 次 / 15 分钟限流）将输入密码与 `ADMIN_PASSWORD` 分别做 SHA-256 后执行定长 `crypto.timingSafeEqual` 比对，签发 256-bit 随机 Bearer 令牌；服务端 `AdminSessions` 内存仅保存令牌的 SHA-256 摘要（TTL `8 小时`，上限 `128` 会话），前端 `AdminPanel.tsx` 仅保存在 React 内存态（启动主动清除历史 `localStorage` 残留，刷新即需重登）；
   - **CI 无人值守发版通道**：`requireAdmin` 中间件同时支持将 Bearer 令牌与环境变量 `CI_DEPLOY_TOKEN` 执行 SHA-256 `timingSafeEqual` 校验，使 GitHub Actions 无需模拟登录会话即可安全调用 `POST /api/admin/releases` 自动上架新构建。

---

## 4. Qt 6 / C++20 桌面端核心架构与持久化链路（`desktop-qt/`）

`desktop-qt/` 是基于 **C++20 与 Qt 6（Core / Gui / Widgets / Network / Sql / Test）** 构建的原生零 WebView 桌面客户端（静态核心库 `NuwaCore` + 主程序 `NuwaPC` + 4 套离线自动化测试集与 `NuwaUiVerify` 视觉巡检器）。

```mermaid
flowchart LR
    UI["NuwaMainWindow (三段式侧边栏 + 64 条分页消息视口 + 角色 @ 栏)"] -->|"sendMessage() 写前预检"| Settings["AppSettings (RankAI 个人 Key / 自定义三协议 Key 隔离)"]
    UI -->|"1. 乐观并发预落盘 (ChangedSuffix)"| ChatDB["ChatDatabase (nuwa_chat.db WAL + QSaveFile settings.json)"]
    ChatDB -->|"WriteTransaction (BEGIN IMMEDIATE + 按需 ATTACH studio)"| KnowDB["KnowledgeDatabase (nuwa_knowledge.db WAL + FTS4 三层知识检索)"]
    UI -->|"2. 启动回合状态机"| TurnCtrl["ChatTurnController + SseStreamSession (QNetworkAccessManager)"]
    TurnCtrl -->|"普通 / 1v1 角色直聊 / 导演 Pass1 -> <=3 演员 -> Pass2"| Providers["OpenAI / Anthropic / Gemini SSE 网关 (同源重定向锁定)"]
    KnowDB -->|"<2ms 召回 + 信息迷雾隔离"| TurnCtrl
    TurnCtrl -->|"3. finishedTurn 终态落盘 / 冲突暂存 m_pendingSessionWrites"| ChatDB
    UI -->|"单线程池 m_historyWorkers + m_historyGeneration"| HistEngine["History.cpp: readHistoryPage 游标分页 + updateHistoryIndex (FTS5 UTF-16 十六进制短语索引)"]
    HistEngine -.->|"只读快照 ATTACH / 渐进回填"| ChatDB
```

### 4.1 桌面端核心模块职责与关键不变量

1. **凭据隔离与无 OAuth 原型边界（`Models.h`、`Dialogs.cpp`、`ChatDatabase.cpp`）**：
   - 桌面端不内置内嵌浏览器网页登录或平台代付压缩会话，`AuthMode::RankAiFree`（RankAI 个人通道）与 `AuthMode::ApiKey`（OpenAI / Anthropic / Gemini 自定义通道）均强制要求用户配置个人 API Key；
   - **防跨站密钥泄露双保险**：在 `SettingsDialog` 中，用户通过预设或手动修改 `Base URL` / 接口协议的瞬间自动清空 `API Key` 输入框；在 `AppSettings::fromJson` 反序列化旧配置时，若存在非空 `api_key` 但缺失 `base_url` 字段，强制清空默认 `baseUrl` 阻止密钥被误发往默认网关；
   - `settings.json` 通过 `QSaveFile` 原子替换写入；若 `loadSettings()` 发现文件损坏或含未识别的协议/枚举值，立即锁定 `m_settingsReadFailed = true`，拒绝后续覆盖写盘以保护高版本配置。
2. **多协议 SSE 流式传输与两阶段导演编排（`AiOrchestrator.h/.cpp`）**：
   - `SseStreamSession` 基于 `QNetworkAccessManager`（锁定 `SameOriginRedirectPolicy`）统一解析三协议增量流：严格要求收到显式协议完成帧（OpenAI `[DONE]`/`finish_reason: "stop"`、Anthropic `message_stop` + `end_turn`/`stop_sequence`、Gemini `finishReason: "STOP"`）且包含非空可见文本才算成功，任何流内 `error`、工具调用中断或提前断开均判失败；OpenAI 协议在 DeepSeek/RankAI 端点若因 `thinking` 参数返回 HTTP `400`/`422` 且零字节输出，自动无感剥离 `thinking` 重试一次；
   - `ChatTurnController` 构造时先经 `replayableHistory()` 过滤历史，**仅保留相邻且双方均 `status == "done"` 无报错的完整 `user -> assistant` 问答对**；在创作群组会话（`SessionRoleMode::CreationSession`）下自动执行「导演全局视角 Pass 1（`visibleDirectorStreamPrefix` 实时遮蔽 `<call_character` 标签）-> 解析最多 3 个子角色并以角色受限视角 `retrieveKnowledge`（屏蔽 `DirectorOnly` 与他人机密、清空主会话历史）串行独立请求 -> 导演 Pass 2 融合 `<character_response>` 成文」；
   - `MemoryExtractController` 支持从选定互动或近期对话提炼最多 5 条去重角色记忆写入 `nuwa_knowledge.db`。
3. **双 SQLite WAL 跨库事务、SHA-256 乐观并发与 FTS5 十六进制全文索引（`ChatDatabase.cpp`、`DatabaseInternal.h`、`History.cpp`）**：
   - **跨库 RAII 事务守卫（`Storage::WriteTransaction`）**：仅在涉及会话角色绑定或子角色调用审计记录时动态 `ATTACH DATABASE nuwa_knowledge.db AS studio` 并开启 `BEGIN IMMEDIATE`；任何早退自动 `rollback()` + `DETACH`（若回滚/卸载异常则强制 `close()` 连接阻断脏态）；
   - **`ChatRevision` 乐观并发与冲突无损恢复**：每次加载会话时，用带字段长度前缀的 UTF-16 `MessageDigest` 计算全消息序列 + 序号的固定长度 SHA-256 摘要保存在内存 `session.revision`；保存时在写锁内重算数据库摘要，若发现外部并发修改则置 `m_sessionWriteConflict = true` 无损回滚，同时计算未变公共前缀 `kept` 支持 `WriteScope::ChangedSuffix` 仅追加新消息。当流式回复完成遭遇写冲突时，`MainWindow` 将结果暂存在 `m_pendingSessionWrites`，提供一键「另存本轮为新对话」（`savePendingTurnAsNew`）并在窗口关闭 `closeEvent` 时拦截提醒；
   - **零漏检 FTS5 十六进制短语加速器（`History.cpp`）**：后台单线程 `m_historyWorkers` 调用 `phrase()` 将每个小写 UTF-16 码元编码为 4 位十六进制 ASCII 词元（消息间以非十六进制哨兵 `'z'` 分隔）写入 FTS5 `contentless_delete=1` 虚表 `history_fts_v1`，使单字、CJK、标点与 Emoji 搜索均具备 100% 精确子串语义；单会话词元超 `4 MiB` 自动标记 `dirty = 2` 熔断，只读分页查询在同一快照内合并 FTS5 候选与 `dirty IN (1, 2)` 原始行二次复核（修正 `İ` 等大小写长度变化偏移），即使 FTS5 缺失或存在外部同名表冲突也能无缝退化为全表流式扫描。

---

## 5. GitHub Actions 全栈 CI/CD 发布与 30 万历史真机压测矩阵

### 5.1 全栈 CI/CD 零信任流水线与云测拓扑图

```mermaid
flowchart LR
    Trigger["Git Push (main / v* Tag) 或 workflow_dispatch"] --> Matrix{"按变更域与工作流分发"}

    Matrix -->|"pages.yml (main 手动)"| WebPipe["Web 流水线: chat-demo pnpm type + oxlint + rspack build -> OIDC 部署 GitHub Pages"]

    Matrix -->|"android-apk.yml"| AndBuild["build-apk (零 Secrets): resolve-release-version -> testDebugUnitTest -> 未签名 Release / Debug APK"]
    AndBuild -->|"v* Tag 或 main 手动"| AndPub["publish-apk: apkanalyzer 双向验清单 + apksigner 签名 -> GitHub Release + publish-android-portal.sh"]

    Matrix -->|"ios-ipa.yml"| IosBuild["build-ipa (零 Secrets): XcodeGen -> 新模拟器 ios-simulator-tests.sh (含 4 断点双冷启恢复) -> 未签名 IPA"]
    IosBuild -->|"7 项签名密钥完备"| IosTF["testflight: sign-ios-archive.py 临时钥匙串验签 -> altool 上传 -> distribute-testflight-external.mjs 外发提审"]
    IosTF -->|"v* Tag 上传成功"| IosRel["attach-unsigned-ipa: 挂载显式标记 unsigned 的 IPA 至 GitHub Release"]

    Matrix -->|"harmony-hap.yml & harmony-perf-test.yml"| HmyBuild["build-hap / perf: Node 24 暂存 Markdown/迁移资源 + prepare-offline-english.mjs + 8 项 P99 压测 -> hvigorw 未签名 HAP + verify-harmony-hap.py"]
    HmyBuild -->|"v* Tag 或指定 release_tag"| HmyPub["publish-hap: hap-sign-tool.jar ECDSA 签名 + verify-app + 二次校验 module.json -> GitHub Release"]

    Matrix -->|"huawei-test-upload.yml (huawei-test 环境)"| HwApp["assembleApp + 离线签名 .app -> upload-huawei-test-package.mjs: PS256 JWT + OBS 流式 PUT + 轮询包解析 + 89 天邀请测试提审"]

    Matrix -->|"firebase-test-lab.yml (16 种 run_mode)"| FtlSplit{"Android / iOS 真机与模拟器压测"}
    FtlSplit -->|"Android"| FtlAnd["android-scale-build (aapt 强断言无 INTERNET/allowBackup/largeHeap) -> KVM API 27/29/35 模拟器 或 FTL 真机矩阵 -> firebase-history.py 校验 300k 指标"]
    FtlSplit -->|"iOS"| FtlIos["build-xcuitest -> Tier1 (iPhone 16 Pro 8GB) -> Tier2 (SE3 4GB iOS18.4) -> Tier3 (SE3 4GB iOS26.3) -> firebase-ios-metrics.py -> downgrade-report"]
```

### 5.2 各平台流水线核心门禁与供应链安全设计

1. **统一十进制版本编码与编译/签名物理隔离（`resolve-release-version.mjs`）**：
   - Android、iOS、HarmonyOS 共享同一套严格无前导零语义化版本校验器 `parseVersion("X.Y.Z")`，按 **`versionCode = major * 1_000_000 + minor * 10_000 + patch`**（上限 `2,100,000,000`）确定性映射 32 位整数构建号，且在全部正则校验通过后才一次性写入 `GITHUB_OUTPUT`，彻底阻断分支名或手动输入造成 Actions 输出注入。
   - 三大客户端发布工作流均将 **编译测试 Job（`contents: read`，零 Secrets 暴露，禁用 `persist-credentials: false`）** 与 **离线签名发布 Job** 拆分为独立虚拟机阶段，构建脚本（Gradle / Hvigor / Xcode 首次编译）永远接触不到任何发布私钥。
2. **Android R8 构建、双向清单核验与无命令行泄露发布（`android-apk.yml`）**：
   - 非发布推送使用隔离包名 `com.rankchord.nuwa.nativedebug` 构建 Debug 包以便与正式版共存；正式构建产出 R8 压缩混淆的 `app-release-unsigned.apk`；
   - `sign-android-apk.sh` 在 `umask 077` 临时目录解码 Keystore，显式拦截 `androiddebugkey` 调试别名，在 `apksigner sign` **前后两次**调用 `apkanalyzer` 断言 `application-id == com.rankchord.nuwa`、版本号精确匹配且 `debuggable == false`，签名后立即 `unset` 内存密码变量；
   - `publish-android-portal.sh` 通过标准输入管道 `printf 'Authorization: Bearer %s\n' "$NUWA_PORTAL_TOKEN" | curl --header @- --proto '=https'` 上传 APK 至 Nuwa Portal，防止进程参数列表泄露 `CI_DEPLOY_TOKEN`。
3. **iOS 干净模拟器崩溃恢复回归与幂等 TestFlight 外发（`ios-ipa.yml`）**：
   - `scripts/ci/ios-simulator-tests.sh` 动态选取最新 iPhone Runtime 创建全新模拟器实例，执行 `NuwaTests` 并在 `ios-regression` 模式下运行 `PublicationRelaunchUITests`（验证流式落盘 4 个中断点跨两次冷启动的数据恢复完整性）；
   - `sign-ios-archive.py` 启动即从 `os.environ.pop` 擦除传入的 Base64 证书与口令，创建随机密码临时 Keychain 完成归档导出，通过 `codesign --verify --deep --strict` 及主包/ShareExtension `Info.plist` 三元核验，并用 `ExitStack` + `SIGTERM` 信号处理器确保异常中止必删钥匙串；
   - `distribute-testflight-external.mjs` 签发 10 分钟自动轮换的 `ES256`（`ieee-p1363`）App Store Connect JWT，轮询构建进入 `VALID` 后幂等声明出口合规豁免、写入本地化测试说明、精确全集匹配目标外部测试组并提交 Beta 审核；**仅对 `GET` 重试，所有 `POST`/`PATCH` 遇到 `409` 或超时均通过二次 `GET` 回读远端状态验真，绝不盲目重放写操作**。
4. **HarmonyOS 离线语音集成打包与华为 AppGallery Connect 邀请测试流式上传（`harmony-hap.yml`、`harmony-perf-test.yml`、`huawei-test-upload.yml`）**：
   - 在 `ErBWs/setup-ohos` 安装 OHOS CLI（`26.0.0.821`）后显式切换至 **Node.js 24**（保障原生 `node:zlib.crc32` 与 `node:sqlite` 可用），在 `chat-demo` 执行 `pnpm type` + `pnpm lint` 后依次运行 `stage-mermaid/katex/prism/markdown/legacy-migration.mjs` 暂存前端离线渲染引擎，并调用 `prepare-offline-english.mjs` 构建校验 Sherpa-ONNX NAPI HAR 与离线英语模型；
   - `harmony-perf-test.yml` 每次提交自动运行 `perf-stress-test.mjs`（验证 1000 轮上下文统计、250 路工具时间线、400 章冷解析与 2000 次流式 O(tail) 切分、203 条三层迷雾知识检索等 8 项 P99 延迟基准）；
   - `huawei-test-upload.yml` 在受保护的 `huawei-test` Environment 中自动派生 `buildVersion = <run_number>.<run_attempt>`，通过 `hvigorw assembleApp`（`buildAppSkipSignHap = true`）与 `hap-sign-tool.jar` 产出签名 `.app` 包，交由 `upload-huawei-test-package.mjs`：使用服务账号私钥签发 `PS256`（RSA-PSS）JWT -> 申请华为 OBS 5 分钟预签名 PUT 地址 -> 用 `fs.openAsBlob` 流式算 SHA-256 并通过原生 `node:https`（**保留华为预签名必填的 `Host` 与 `x-amz-*` 头，规避标准 `fetch` 改写 `Host` 导致验签 403**）流式上传最大 4 GiB 包体 -> 注册测试区（`distributeMode: 1`）并轮询最多 60 次等待云端包解析通过 -> 在 `v*` 标签或手动开启时自动创建 89 天有效期邀请测试版本（`releaseType: 6, testType: 3`）、绑定测试用户组并提交审核。
5. **Firebase Test Lab 30 万历史真机性能、降级与恢复压测流水线（`firebase-test-lab.yml` & `firebase-history.py` & `firebase-ios-metrics.py`）**：
   - **零网络封闭真机测试包**：`android-scale-build` 编译独立包名 `com.rankchord.nuwa.scalelab` 后，强制用 `aapt` 静态检查 APK **不含 `android.permission.INTERNET`**、`allowBackup == false`、`largeHeap == false` 且 `benchmark` 变体非 `debuggable`，证明 30 万会话压测全程零外部网络依赖且未靠 `largeHeap` 作弊；
   - **多维真机矩阵与 Fail-Closed 证据审计**：Android 覆盖 Pixel 8 至 **2GB RAM / 128MiB JVM Heap 入门真机（`moto e20` `aruba`、`F-01L`、`Galaxy A10`/`A03s`）**（在 128MiB 设备上自动加 `--no-record-video` 规避 FTL 录屏后处理内存溢出），运行 `LargeHistoryDeviceTest`（300,000 会话目录翻页、冷启动、全文检索、2000 轮时间线滚动帧率、ZIP64 往返备份与崩溃恢复幂等性）；`firebase-history.py` 从唯一 GCS 结果前缀拉取 JUnit XML 与白名单 `NW_SCALE stage=...` 打点，用 `single_stream()` 严禁跨半途重试拼凑日志，且诊断输出仅保留异常类名与源码行号，**零原始 `logcat` 泄露**；
   - **iOS 8GB -> 4GB 三阶渐进降级压测**：按 `Tier 1 (iPhone 16 Pro 8GB / iOS 18.3)` -> `Tier 2 (iPhone SE 3 4GB / iOS 18.4)` -> `Tier 3 (iPhone SE 3 4GB / iOS 26.3)` 串行验证 1,200 轮巨型图文小说会话、50,000 归档会话及两个独立 **300,000 会话**（`baseline` 30 万消息 / `dense` 60 万消息，外加 `ios-studio` 27 万项目绑定）首次启动与杀进程重开性能，由 `downgrade-report` 自动汇出跨机型物理峰值内存（Auto vs Forced Visual Liquid Glass）与检索延迟对比表。

---

## 6. 跨仓核心模块精确文件索引

| 领域分层 | 关键文件相对路径 | 核心导出类型 / 函数 / 职责摘要 |
| :--- | :--- | :--- |
| **客户端脱敏诊断与工单上报** | `android-native/.../data/AppLogStore.kt`<br>`android-native/.../data/ClientDiagnostics.kt`<br>`ios/Nuwa/Services/AppLogStore.swift`<br>`ios/Nuwa/Services/ClientDiagnostics.swift`<br>`harmony/.../native/NativeFeedbackService.ets`<br>`harmony/.../native/NativeFeedbackReport.ets`<br>`chat-demo/src/services/errorLog.ts`<br>`chat-demo/src/app/ErrorBoundary.tsx` | 150 条环形日志持久化、R8 稳定错误分类与白名单键值投影、前置截断凭据正则擦除、非敏感设备环境采集、`POST /api/reports` 提交与 `NW-XXXXXX` 回执展示 |
| **Portal 存储锁、工单池与分发服务端** | `portal/docker-compose.yml`<br>`portal/server/index.ts` & `access.ts` & `http.ts`<br>`portal/server/conditionalObjects.ts` & `privateStorage.ts`<br>`portal/server/storageLocks.ts` & `storageBackend.ts`<br>`portal/server/releaseStorage.ts` & `storage.ts` & `storageSchemas.ts`<br>`portal/server/releases.ts` & `downloads.ts` & `reports.ts` & `media.ts` & `articles.ts` | 回环非特权容器编排、`timingSafeEqual` 口令与 `CI_DEPLOY_TOKEN` 鉴权、MinIO ETag 条件写探针与 60s 分布式租约锁、两阶段安装包发布与预签名下载、10,000 工单池 + 1,000 热索引 + 墓碑前滚对账、12 字节图片双端魔数沙箱 |
| **Portal 前端下载门户与统一管理台** | `portal/src/App.tsx` & `publicData.ts` & `adminApi.ts`<br>`portal/src/components/PublicPortal.tsx`<br>`portal/src/components/AdminPanel.tsx` & `AdminConsole.tsx`<br>`portal/src/components/AdminBuilds.tsx` & `AdminArticles.tsx` & `AdminReportsTab.tsx`<br>`portal/src/components/useAdminActions.ts` & `useReportList.ts` | OS 自动识别下载页、内存态管理会话守卫、500MB XHR 进度上传与 `cleanupPending` 重试、DOMPurify 研究文章发布、`NW-XXXXXX` 直达检索与终端彩色日志分诊台 |
| **Qt 6 / C++20 桌面客户端** | `desktop-qt/CMakeLists.txt` & `src/main.cpp` & `src/Models.h`<br>`desktop-qt/src/AiOrchestrator.h` & `src/AiOrchestrator.cpp`<br>`desktop-qt/src/DatabaseInternal.h` & `src/ChatDatabase.cpp`<br>`desktop-qt/src/KnowledgeDatabase.h` & `src/KnowledgeDatabase.cpp`<br>`desktop-qt/src/History.h` & `src/History.cpp`<br>`desktop-qt/src/MainWindow.h/.cpp` & `src/Dialogs.h/.cpp` & `src/MessageText.h/.cpp` | 多协议异步 `SseStreamSession`、两阶段导演-演员 `ChatTurnController`、`WriteTransaction` 跨库原子事务、`ChatRevision` SHA-256 乐观锁与冲突另存恢复、FTS4 三层迷雾知识引擎、FTS5 UTF-16 十六进制短语加速分页检索、`16 KiB` 有界富文本与分段阅读器 |
| **GitHub Actions 工作流与发布/云测脚本** | `.github/workflows/{android-apk,ios-ipa,harmony-hap,harmony-perf-test,huawei-test-upload,pages,firebase-test-lab}.yml`<br>`.github/scripts/resolve-release-version.mjs` & `ios-release-policy.mjs`<br>`.github/scripts/{sign-android-apk,publish-android-portal,build-harmony-hap,sign-harmony-hap,prepare-ios-project,upload-ios-testflight}.sh`<br>`.github/scripts/{sign-ios-archive,verify-harmony-hap,firebase-history,firebase-regression,firebase-ios-metrics,emulator-regression}.py`<br>`.github/scripts/{distribute-testflight-external,upload-huawei-test-package}.mjs`<br>`scripts/ci/{android-simulator-tests,ios-simulator-tests}.sh` | 十进制 `versionCode` 统一解析、零密钥构建与 `umask 077` 离线签名双向清单校验、Portal / TestFlight / 华为 AGC 邀请测试自动化上传提审、KVM/iOS 干净模拟器崩溃恢复测试、Firebase Test Lab 30 万会话真机矩阵与脱敏指标审计 |

---

## 7. 已发现端到端流程风险与隐患清单（深度走查记录）

> [!CAUTION]
> 以下风险点均由跨模块源码逐行审计定位，包含精确代码坐标与故障放大机理，涉及分布式锁续期瞬断、反向代理路由编码兼容性、桌面端 SQLite 锁超时缺失以及 CI 诊断脚本命名漂移。

### 7.1 客户端诊断与 Portal 服务端风险

1. **【高危 · Portal 分布式锁瞬态网络抖动提前自毁有效租约】`minioGuard` 首次续期失败即清零本地剩余 40s 租约**
   - **精确位置**：`portal/server/storageLocks.ts:127-134`
   - **风险机理**：`minioGuard` 获取 `60,000ms` 租约后每 `20,000ms` 触发一次后台 CAS 续期。在 `setInterval` 内一旦第 20 秒的首次续期因瞬时网络抖动或 503 reject，`.catch(() => { until = 0; })` 会**立即将本地 `until` 置 `0`**（尽管远端锁实际还剩 40 秒有效期且 ETag 仍归属本实例），导致正在执行的 500MB 安装包 `publishRelease` 在下一步 `checkGuards()` 立即抛出 `StorageFailure('unavailable')` 中断上传，同时远端锁对象仍被占用直至原 60 秒自然过期。

2. **【高危 · 标准反向代理 `%2F` 编码斜杠路由 404 阻断】媒体与本地下载单段路由参数内嵌 `%2F`**
   - **精确位置**：`portal/server/media.ts:45, 117`、`portal/server/downloads.ts:116`、`portal/server/storageBackend.ts:390`
   - **风险机理**：配图 URL `/api/media/media%2F<uuid>-<name>` 与本地文件下载 `/api/local-files/releases%2Fandroid%2F...` 将含 `/` 的多级 `objectKey` 经 `encodeURIComponent` 塞入单段 Express `:objectKey` 参数。当部署在默认 `AllowEncodedSlashes Off` 的 Apache 或执行 URI 归一化的 Nginx `proxy_pass http://portal:3100/;` 后方时，网关会直接拒绝 `%2F` 返回 `404` 或将其解码为多段路径 `/api/media/media/<name>` 导致无法匹配 `:objectKey`（生产模式下甚至穿透回退为 SPA `index.html`）。

3. **【高危 · HarmonyOS 直装包后台可发布但前台门户完全不可达】`PublicPortal.tsx` 仅过滤渲染 `android` 构建**
   - **精确位置**：`portal/src/components/AdminBuilds.tsx:164`、`portal/server/releases.ts:97` vs `portal/src/components/PublicPortal.tsx:100-101, 257-276`
   - **风险机理**：管理后台上传选择器与服务端 `POST /api/admin/releases`、`GET /api/releases` 均完整支持上传并发布 500MB `platform === 'harmony'`（`.hap` / `.app`）直装包且产出 `latest.harmony`；但公开下载页 `PublicPortal.tsx` 硬编码仅筛选 `r.platform === 'android'`，鸿蒙卡片仅绑定商店外链 `data.harmony.url`，导致管理员上传至 MinIO 的任何鸿蒙直装包与更新日志对终端用户完全隐身。

4. **【中危 · 工单 1,000 行热索引在删除后缩水失步且屏蔽早期未决工单检索 & iOS `AppLogStore.clear()` 防抖复活竞态】**
   - **Portal 热索引缩水（`portal/server/storage.ts:166-179`、`reports.ts:156-175`）**：当存量工单 `> 1,000` 条（上限 `10,000`）时，管理员删除前 1,000 名内的工单仅执行 `index.filter(item => item.code !== code)` 而未从磁盘回填第 `#1001` 条，连续删除会使可见列表不断缩水；且 `?status=open&q=...` 仅扫描该 1,000 条热索引，早期未关闭工单无法通过状态筛选发现。
   - **iOS 日志清空复活（`ios/Nuwa/Services/AppLogStore.swift:121-124, 221-232`）**：`clear()` 清空内存与 `UserDefaults` 时漏调 `pendingSaveTask?.cancel()`；若在 `record()` 后 `400ms` 防抖睡眠窗口内点击清空日志，后台睡眠结束的旧任务会将清空前的日志快照重新写回 `UserDefaults`。

5. **【中危 · Portal 文章/版本管理边界校验缺口】**
   - **`articles.ts:82, 99, 146, 154`**：`req.body.tags` 为 JSON 数组时未校验元素是否为 `string` 即原样落盘；`coverUrl` 未像商店链接那样经过 `isStoreUrl` 协议校验，允许注入 `javascript:` / `data:` / 内网 `http:` 地址渲染进首页与详情页 `<img>`。
   - **`releases.ts:114, 140-154`**：下架当前最新版（`PATCH { published: false }`）时未同步清除 `isLatest: true`，导致后台列表继续在已下架包上显示 `Latest` 徽章而公开 API 静默回退至其他旧包；`versionCode` 仅检查 `Number.isFinite` 未限制正整数。

### 7.2 Qt 6 / C++20 桌面端风险（`desktop-qt/`）

6. **【高危 · 主线程 `ChatDatabase` 缺失 `busy_timeout` 引发 0ms `SQLITE_BUSY` 保存失败】**
   - **精确位置**：`desktop-qt/src/ChatDatabase.cpp:60-67`（对比 `KnowledgeDatabase.cpp` `5000ms` 与 `History.cpp:40` `100ms`）
   - **风险机理**：主线程 `ChatDatabase::db()` 开启了 `WAL` 模式却**未设置 `PRAGMA busy_timeout`（默认 0ms）**。而 `NuwaMainWindow::refreshSidebar()` 每次刷新 350ms 后均会在后台线程池启动 `updateHistoryIndex()` 对同一个 `nuwa_chat.db` 开启写事务回填 FTS5 词元。只要用户发消息或流结束落盘与后台微秒级索引提交撞锁，主线程 `BEGIN IMMEDIATE` 零等待立即失败并报错「消息未保存 / 回复仅保留在内存」。

7. **【高危 · 跨库附着保存角色调用记录缺失 `OR REPLACE` 导致二次保存必撞主键回滚】**
   - **精确位置**：`desktop-qt/src/KnowledgeDatabase.cpp:820-829`、`desktop-qt/src/ChatDatabase.cpp:424-429`
   - **风险机理**：`Storage::upsertCharacterCallInTx` 在 `attached == true`（即由 `ChatDatabase::saveSession` 附着调用）时省去了 `OR REPLACE`，生成普通 `INSERT INTO studio.message_character_calls`。一旦对已有会话重试保存或再次传入含已落盘 `CharacterInvocationRecord` ID 的列表，立即触发主键 `UNIQUE` 冲突导致整笔聊天保存事务回滚。

8. **【中高危 · FTS4 跨项目 `LIMIT 64` 候选饥饿、安装目录只读崩溃及思考降级/导演早停断层】**
   - **FTS4 跨项目饥饿（`desktop-qt/src/KnowledgeDatabase.cpp:938-953`）**：`queryFtsCandidates` 先全局 `MATCH ? AND d.active = 1 LIMIT 64` 再在 C++ 层过滤 `groupId`/`characterId`（且软删除从不回收 `content=""` 的 `knowledge_fts` 废词元），多项目高频词场景下前 64 槽易被其他项目占满导致当前项目 FTS4 加成彻底失效。
   - **程序目录硬编码写数据（`desktop-qt/src/main.cpp:28`）**：硬编码 `applicationDirPath()/data`，安装至 Windows `C:\Program Files\` 或 macOS 签名 `.app` Bundle 内时因无写权限直接无法建库与保存配置。
   - **冷启动与协议不对称**：`loadChatHistory()`（`MainWindow.cpp:657-672`）预取最新会话入内存并修正 `"streaming" -> "stopped"` 却未赋 `m_activeSessionId` 亦未写回磁盘；`SseStreamSession`（`AiOrchestrator.cpp:405-495, 680`）在开启 `thinkingEnabled` 时仅对 OpenAI 协议做 400/422 无思考降级，Anthropic/Gemini 不支持思考的模型直接报错；且 `shouldCutoverToCharacterExecution()` 已实现但未接入导演 Pass 1 流回调。

### 7.3 GitHub Actions CI/CD 与云测脚本风险（`.github/`）

9. **【高危 · 工作流与诊断脚本 Job 命名漂移导致 `android-diagnostics` 模式 100% 报错失效】**
   - **精确位置**：`.github/workflows/firebase-test-lab.yml:259` vs `.github/scripts/firebase-history.py:236`
   - **风险机理**：`firebase-test-lab.yml` 第 `259` 行将 Android 真机矩阵任务命名为 `'Android / ${{ matrix.name }} / API ${{ matrix.api }} / ${{ matrix.shape }}'`（已去掉 `300k`），但 `firebase-history.py:inspect_previous_job` 第 `236` 行仍硬编码匹配 `f"Android 300k / {d['name']} / API {d['api']} / {d['shape']}"`。导致线上运行 `run_mode: android-diagnostics` 恢复或诊断任何当前分支 Android 真机任务时，`allowed` 恒为空并直接抛出 `ValueError: Unknown Android device job`。

10. **【中危 · `publish-android-portal.sh` 错误处理短路、华为 OBS 提前 4xx 误重试及 `build-xcuitest` 钥匙串覆盖】**
    - **Portal 发布脚本脱敏注解失效（`.github/scripts/publish-android-portal.sh:15, 33-45`）**：在 `set -e` 下执行 `status=$(... | curl --silent --show-error --fail ...)`，当 Portal 返回 4xx/5xx 时 `curl --fail` 直接打印含完整后台 URL 的错误并以退出码 `22` 触发 `set -e` 退出，使第 `45` 行的脱敏 `::error::Portal rejected release upload.` 沦为不可达死代码。
    - **华为 OBS 4xx 断连误判网络超时重传 & 多测试组部分漏绑（`.github/scripts/upload-huawei-test-package.mjs:256, 294-296, 397-405`）**：`Promise.all([receivedStatus, pipeline(...)])` 在服务端提前返回 `403` 并关闭 Socket 时因 `pipeline` 率先抛 `EPIPE`/`ECONNRESET` 被外层归入 `retryable = true`，吞掉真实 HTTP 状态码并白白重传两次大包；同时 `resolveHuaweiTestGroups` 在多组名部分拼写错误时只要匹配到 `>=1` 组便静默放行漏绑。
    - **`build-xcuitest` 钥匙串与参数校验不对称（`.github/workflows/firebase-test-lab.yml:390-416, 582-600`）**：未使用 `umask 077`，且 `security list-keychain -d user -s "$KEYCHAIN_PATH"` 直接覆盖而非前置追加系统钥匙串搜索链；`single-device` 模式下未像 `ios-studio`（第 `590` 行）那样对 `device_model` / `os_version` 执行正则白名单校验即拼入 `--device` 参数串。
    - **`.json5` 使用严格 `JSON.parse` 的脆弱性（`build-harmony-hap.sh:39-40`、`huawei-test-upload.yml:145, 185`）**：直接用 `JSON.parse` 读取 `app.json5` 与 `build-profile.json5`，一旦 DevEco Studio 写入合法 JSON5 注释或尾随逗号即导致构建中断。
