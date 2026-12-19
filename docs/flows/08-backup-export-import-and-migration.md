# 08 — 全量备份 ZIP 导出/流式导入、截断包抢救、DeepSeek 官方一键迁移与分享链接导入全流程说明

本文档详细定义 Nuwa 跨四端（**Android 原生**、**iOS 原生**、**HarmonyOS 原生 ArkTS**、**Web / Capacitor 混合端**）及 **Chrome MV3 迁移助手浏览器扩展（`extension/`）** 的全量数据备份归档协议、恒定内存流式导出与 `>= 1 MiB` 流式事务导入、四规则无损分支合并、缺失中央目录的截断包抢救机制、DeepSeek 官方网页历史一键迁移双通道、分享链接与华为云 OBS 签名包导入，以及旧版 Capacitor WebView 升级原生客户端的无损迁移全链路。

---

## 1. Nuwa v3 归档协议规范与多格式兼容体系

### 1.1 Nuwa v3 聊天归档与创作工坊（Studio）打包规范

Nuwa 全量备份容器双向兼容 DeepSeek 官方网页导出包（`deepseek_data-YYYY-MM-DD.zip`，Format v3），并在不破坏第三方/官方解析器兼容性的前提下，通过 `nuwa_*` 命名空间扩展了完整的剧情压缩记忆、多模态附件元数据、工具引用及创作工坊（角色卡与世界书）打包体系：

```text
deepseek_data-YYYY-MM-DD.zip (Nuwa v3 兼容 ZIP / ZIP64 归档)
├── manifest.json                         # 置首版本声明：{"export_format_version": 3}
├── user.json                             # 可选官方导出用户元数据（导入侧白名单忽略敏感凭证）
├── chat_session_index.json               # 顶层会话摘要与消息计数校验索引数组 [{ id, title, pinned, pinned_at, inserted_at, updated_at, message_count }]
├── chat_sessions/
│   ├── <session_id>.json                 # 单会话完整有向分支消息树（父优先拓扑重编号 1..N）+ nuwa_compactions 扩展记忆
│   └── <session_id>_files/               # 会话级物理隔离附件与媒体原件目录（对应协议逻辑 media/* 媒体仓，严禁跨会话引用）
│       └── <nfc_sanitized_leaf_name>
└── [studio/ 或独立 *.nuwa.json 工坊包]     # 角色创作工坊资产包（nuwa_studio_full_backup_v1 / nuwa_studio_package_v1）
    ├── characters[] & memories[]         # 角色卡（兼容酒馆 V1/V2/V3、PNG ccv3/chara、.charx）与双轨记忆槽
    ├── creationGroups[] & worldbookEntries[] # 创作企划组与三级信息迷雾世界书（兼容 SillyTavern World Info）
    └── avatars[]                         # 角色立绘/头像图像资产（avatar_<id>.png|jpg|webp 或内联 Base64 资产）
```

1. **会话 JSON（`chat_sessions/<id>.json`）核心契约**：
   - **迭代式拓扑重编号**：导出时将本地 UUID 消息树按非递归父优先顺序（确保 `parent_id < id`，规避 18,000+ 深层单链消息递归爆栈）映射为 `1..N` 整数序号，并记录当前选中叶子 `current_message_id`。
   - **多类型 `fragments[]` 无损映射**：完整保留 `REQUEST`（用户提问）、`FILE`（含 `export_path`、`is_image`、`file_size` 及 `nuwa_exclude_from_memory` 免记忆标记）、`THINK`（深度思考与 `elapsed_secs`）、`TOOL_SEARCH` / `TOOL_OPEN` / `TOOL_FIND` / `READ_LINK`（联网搜索、网页阅读及 Anthropic 签名）与 `RESPONSE` / `TEMPLATE_RESPONSE`（拒答 `CONTENT_FILTER` 与错误提示统一固化为不污染后续上下文的模板片段）。
   - **`nuwa_compactions` 剧情记忆锚点**：将压缩跨度的起止消息 UUID 映射为归档内 `1..N` 线序号；导入时基于**迭代式 Euler Tour DFS 先序区间**在 O(1) 内校验起止节点确属同一条祖先-后代路径（剔除越界或跨兄弟分支的畸形跨度，单条损坏跨度仅自身丢弃绝不遮蔽原始对话）。
   - **私密全量备份 vs 公开分享导出隐私边界**：仅本机完整私密备份（`localBackup = true`）打包非图片文档原件、`nuwa_compactions` 与 `nuwa_auto_compact`（跨机导入后强制置位 `autoCompactNeedsConsent = true` / 存入 `archiveAutoCompact`，未经当前设备用户明确授权绝不静默外发对话压缩）；单会话公开分享导出自动剥离全部压缩记忆、免记忆文档、本地沙箱文件名与云端 `serverId`。
2. **媒体路径安全与防 Zip-Slip 铁律**：
   - 所有 ZIP 条目路径强制经 Unicode NFC 归一化（`ArchivePath.kt` / `ArchiveAttachments.swift` / `NativeBackupZip.ets` / `history/paths.ts`），拒绝前导 `/`、Windows 盘符、`..` 段、NUL 字节、混用分隔符及符号链接属性（`0xa000`），并强制校验每个 `export_path` 严格落在当前会话专属前缀 `chat_sessions/<session_id>_files/<leaf>` 下（防止恶意归档跨会话窃取或覆写他人附件）。
3. **创作工坊（Studio）角色与世界书无损导入规划**：
   - 支持全量工坊备份（`nuwa_studio_full_backup_v1`）、单企划项目包（`nuwa_studio_package_v1`）、SillyTavern V1/V2/V3 JSON、PNG 角色卡（O(1) 内存跳过 `IDAT` 扫描 `tEXt`/`zTXt`/`iTXt` 中的 `ccv3`/`chara`，上限 4 MiB）、`.charx`（上限 64 MiB）及纯世界书词条数组。
   - 导入经 `StudioImportPlan`（Android/iOS）与 `NativeStudioProjectImport.mergeStudioProject`（HarmonyOS）计算**纯增量非破坏性合并计划**：内容完全一致的实体幂等去重；ID 冲突但内容不同的实体确定性派生新 ID（`nuwa:<kind>:<n>:<source>` 或 SHA-256 `alternateId`），级联重写企划组 `characterIds` 与世界书 `allowedCharacterIds` 外键，并剥离不可信的外部 `avatarUri` / `sourceSessionId`。

### 1.2 ZIP64 扩展与多格式自动嗅探矩阵

| 输入容器 / 历史格式 | 嗅探与解析机制 | 四端支持范围与容错边界 |
| :--- | :--- | :--- |
| **标准 v3 ZIP 与 ZIP64 大归档** | 校验 `manifest.json`（`export_format_version == 3`）+ 中央目录与本地头交叉核验 + Slice-by-4 CRC32 | Android（`ArchiveZipWriter`）与 iOS（`ArchiveZipDirectory`）支持完整 64 位偏移/长度与 >65,535 条目 ZIP64；HarmonyOS 与 Web 支持单卷 `< 4 GiB` 下最高 **500,000 条目** Count-only ZIP64（完整覆盖 300k 会话归档）。 |
| **带前导字节的包裹 ZIP (`ZIP_WITH_PREAMBLE`)** | 在文件前 `1 MiB`（Android/iOS）或 `256 KiB`（HarmonyOS）内扫描首个 `PK\x03\x04` 签名并自动计算中央目录相对偏移 `prefix` | 自动剥离网关/自解压包装前缀，仍保持严格中央目录与本地头偏移对齐核验。 |
| **单层 GZIP / `.nuwa` 压缩包** | 识别 `0x1f 0x8b` 魔数，流式解压单层载荷后二次分发至 ZIP 或 JSON 解析器 | Android `HistoryFileReader` / `DeepSeekArchiveCodec` 原生支持，防多层嵌套解压炸弹。 |
| **旧版单 JSON 数组 / 官方 `conversations.json`** | 跳过可选 UTF-8 BOM（`EF BB BF`）识别首非空字符 `[` 或 `{`；兼容 `messages` 数组与 `mapping` 有向无环图（含虚拟空父节点折叠与环检测） | `< 1 MiB` 走内存解析（支持 O(N) 括号平衡抢救截断尾部）；`>= 1 MiB`（Android `HistoryJsonStream`）走两遍流式 `JsonReader` + CRC32 校验恒定内存导入。 |
| **非归档错误载荷精准拦截** | 识别 0 字节空文件、`<!DOCTYPE` / `<html` / `<error`（过期下载落地页）、`Rar!`（RAR）、`37 7A BC AF 27 1C`（7z）及工坊包误投聊天入口 | 拒绝盲目解析，直接向用户展示对应的明确操作指引（如“导出链接已过期返回了网页，请重新导出”或路由至工坊导入）。 |

---

## 2. 流式恒定内存导出、大包流式导入、四规则合并与截断包抢救

### 2.1 流式恒定内存导出与多级完整性发布

为确保在导出 **300,000 会话 + 数 GB 原图附件** 时峰值堆内存始终保持在单会话级别（数十 KB ~ 数 MB），四端均实现了旁路缓冲流式写出与原子发布：

1. **Android（`ArchiveOutput.publish` -> `DeepSeekArchiveCodec.exportSessionsToZipStream` -> `ArchiveZipWriter`）**：
   - `ChatDatabase.exportSessions` 按页惰性拉取会话（融合 `SessionPersistenceCoordinator.peekLatestSession` 未落盘最新快照）。
   - 先写入 `manifest.json`，逐条流式写出 `chat_sessions/<sid>.json` 并立即释放消息树，同时将索引行与待拷附件路径溢写至私有缓存磁盘 `ExportSpool`；随后回放 `ExportSpool` 写出 `chat_session_index.json` 与全部附件（`<= 8 MiB` 预计算 CRC 采用 `STORED` 零重压缩直通，`> 8 MiB` 采用 `DEFLATED`）。
   - `ArchiveZipWriter` 每满 **2,048 个条目 / 256 KiB 路径名 / ~4 GiB 偏移**即将中央目录记录溢写到带 CRC 保护的临时文件，并用 `ArchivePathRuns`（16,384 条一批落盘 + 32 路 `PriorityQueue` 外部归并排序）在 O(1) 内存下确保全局零重复路径；封尾时自动按需升级 ZIP64（`0x0001` Extra + ZIP64 EOCD）。
   - **三重回读核验发布**：写完同目录 `.tmp` 并 `fd.sync()` 后，`ArchiveOutput.verify` 先用 `ZipInputStream` 顺序校验全量条目 CRC 与会话计数、核对整文件 SHA-256、再用 `RandomAccessFile` 核验物理 EOCD/ZIP64 尾标，全部通过才执行 `ATOMIC_MOVE` 替换目标文件（失败零残留且绝不破坏既有备份）。
2. **iOS（`DeepSeekZipExporter.exportSessionsToZipFile` / `writeIcloudSnapshotFile`）**：
   - 将 `manifest.json` 置首，采用非递归父优先拓扑编码每条会话 JSON，利用旁路磁盘流 `ScratchStream` 同步累积 `chat_session_index.json` 与中央目录字节，最后拼合 `ArchiveZipDirectory.footer` 并在同目录下原子 `rename`。
   - **iCloud 自动备份门禁**：后台线程经 `CloudBackupPolicy.container` 解析 Ubiquity 容器，仅在确认本地 SQLite 冷启动无异常、目录完整且非空时才流式原子更新 `UbiquityContainer/Documents/deepseek_data-latest.zip`，严防空库或残损状态覆盖云端好备份。
3. **HarmonyOS（`NativeHistoryExport` -> `NativeBackupOutput.writeBackupOutput`）**：
   - `prepareHistoryExport` 仅冻结有序会话摘要与目录世代校验闭包 `checkCurrent()`；`writeBackupOutput` 同时协调 `.part` 主数据流、`.index` 索引旁路文件与 `.central` 中央目录旁路文件（均经 `256 KiB` 缓冲聚合与 `fsync`）。
   - 序列化超长会话时，`writeBackupJson` 先用随机 UUID 占位符抽离 `> 32K` 字符的长文本字段再按 32K UTF-16 代理对安全边界分块转义写出，避免在 ArkTS 堆内分配双倍巨型 JSON 字符串；`.index` 回读并入 ZIP 时二次比对字节长度与 `NativeBackupChecksum` CRC32，确认 `assertCurrent()` 未取消后原子 `rename`。
4. **Web & Capacitor Android（`exportArchive.ts` -> `zipWriter.ts` / `StreamingZipSession`）**：
   - 浏览器端 `writeArchive` 采用 `STORE` 直通封装，将小 JSON 记录合并进 `256 KiB` `Blob` 分片、大附件 `Blob` 零拷贝直挂，64 分桶防重名并每 `16ms` `yieldToMain()`。
   - Capacitor Android 端走 `exportArchiveToNativeAndroid`，以 `192K` 字符（避让代理对）与 `384 KiB` 二进制块跨桥调用 `exportZipBegin -> OpenEntry -> WriteChunk -> CloseEntry -> Finish`，在原生单线程 `64 KiB` 缓冲中直写磁盘并流式拷入系统 `MediaStore.Downloads`（中途任一原件缺失立即调用 `exportZipAbort` 销毁 `.part`）。

### 2.2 `>= 1 MiB` 流式导入、两阶段暂存与四规则增量合并事务

```mermaid
flowchart TD
    In["外部归档源 (本地文件 / 网页迁移包 / 浏览器扩展分片 / 远程 OBS ZIP)"] --> Probe["魔数与格式预检 (probeArchiveFile / probeBackupHeader / checkArchiveFormat)"]
    Probe -->|"缺失 EOCD / 截断流"| Salvage["截断包抢救 (IncompleteHistoryZip.recover / scanLocalDirectoryFallback / 括号平衡 JSON 抢救)"]
    Probe -->|"标准 ZIP / ZIP64 / GZIP / >=1MiB JSON"| Stage["低内存磁盘暂存层"]
    Salvage --> Stage

    subgraph Staging["跨端有界内存暂存机制"]
        Stage --> S_And["Android: 一次性 WITHOUT ROWID SQLite 索引 + ImportImages(.import-uuid) / HistoryJsonStream 双遍 CRC JsonReader"]
        Stage --> S_iOS["iOS: ArchiveImportStaging 顺序 records(CRC32) + SHA-256 去重 images/ (主线程仅持 metadataOnly)"]
        Stage --> S_Hmy["HarmonyOS: 空库超限直走 restoreLargeToEmpty + NativeRestoreJournal 流式直灌; 常规走 mergeLoadFits 预检"]
        Stage --> S_Web["Web: zipReader 256KiB 滑窗 + visitIndex 流式核验 -> IndexedDB sessionsStaging & filesStaging"]
    end

    S_And & S_iOS & S_Hmy & S_Web --> Merge["四规则增量对话树合并 (ArchiveTreeMerge / SessionTreeMerge / mergeChatBackup / planHistoryMerge)"]
    Merge -->|"Rule 1: 路径子集且无冲突"| R1["skip: 幂等跳过 (零修改、零计数虚增)"]
    Merge -->|"Rule 2: 同路径补全缺失资产"| R2["supplement: 无损回填缺失 localFileName 与压缩记忆"]
    Merge -->|"Rule 3: 远端为严格单向超集"| R3["extend: 原地扩展消息树 (保留本地 UUID / serverId / usage / 手改摘要)"]
    Merge -->|"Rule 4: 双向分叉或同路径异附件"| R4["fork: 本地标 N分支· + 确定性派生 ID 新建 D分支· 并存 (防重放增殖)"]
    R1 & R2 & R3 & R4 --> Commit["单事务原子提交 (任一后期记录 CRC / I/O 失败 -> 数据库与新增暂存附件整批回滚)"]
```

- **Android `>= 1 MiB` JSON 与超大规模 ZIP 恒定内存流式事务**：
  1. 不可随机寻址的外部 `content://` 流先经 `IncomingDocuments.accepts`（拦截指向应用自身 UID / `FileProvider` 的混淆代理人攻击）与 `HistoryInputCache.copy`（`<= 8 GiB` 上限，每写入 4 MiB 动态核验保留至少 `128 MiB` 可用磁盘空间）拷入私有导入缓存。
  2. **大型 ZIP（`HistoryFileReader.LargeZipReader`）**：在临时目录建立用完即删的 `WITHOUT ROWID` SQLite 索引表，单遍扫描登记所有条目并将图片按内容哈希暂存进隐藏目录 `ImportImages`（`.import-<uuid>`），交叉核对 `chat_session_index.json` 的会话集合与 `message_count` 后，按 `512` 行键集游标流式解码会话。
  3. **`>= 1 MiB` JSON 大数组（`HistoryJsonStream`）**：Pass 1 使用严格 `ArchiveUtf8Reader`（仅容忍物理 EOF 处未完结的多字节 UTF-8 码点，流中坏字节立即抛错）与 `JsonReader` 在单记录 `maxMemory / 8`、嵌套深度 `<= 64` 预算下清点完整会话数并计算流 CRC32；Pass 2 在数据库写事务内重放并强校验 CRC 一致性（防止导入中途源文件被外部篡改）。
  4. **单事务原子合并（`HistoryImportWriter.write`）**：按 `128 会话 / 1,024 消息 / 512K 字符` 分批送入 `ChatDatabase` 单一事务，通过 `ImportOwnership.reserve` 在主库清理队列预登记同 UUID 孤儿工坊绑定；提交前调用 `ImportImages.publish` 仅提升被实际采纳的附件（同名命中时逐字节核验一致，绝不覆盖既有异内容原件）；若第 N 批任意记录解析/CRC 报错或用户取消，SQLite 全库连同 `CatalogCounts`、`SearchJournal` 与 `ImportImages.rollback()` 新增磁盘文件 **100% 原子回滚**。
- **跨端一致的确定性会话与分叉身份（`ArchiveSessionIdentity`）**：
  对于非标准 UUID 的外部历史 ID，Android 与 iOS 采用比特级完全一致的 **122-bit SHA-256 v4/v5 兼容派生算法**（`ArchiveSessionIdentity.fromExternal` / `DeepSeekZipImporter.archiveSessionID`）生成稳定 UUID；触发 Rule 4 分叉（`N分支·` vs `D分支·`）时，基于无符号字节序消息签名确定性派生分叉 UUID（Web 端则持久化 `archiveForkIds` 列表），确保同一份备份包重复导入任意次均 **100% 幂等跳过，绝不无限裂变出 `D分支·D分支·`**。

### 2.3 `IncompleteHistoryZip` 缺失中央目录截断包扫描恢复机制

用户在弱网或移动端浏览器下载数百 MB 官方导出包时，常因连接提前断开导致 ZIP 尾部中央目录（Central Directory）与 EOCD 丢失，标准 `java.util.zip.ZipFile` 打开直接失败。

1. **Android O(1) 内存流式重建（`IncompleteHistoryZip.recover`）**：
   - 当 `HistoryFileReader` 打开 `ZipFile` 失败时，`IncompleteHistoryZip.recover` 仅分配**一个 `64 KiB` 字节缓冲区**与**一个单条目复用的磁盘 `spill` 临时文件**，通过 `ZipInputStream` 从头顺序扫描 `PK\x03\x04` 本地文件头。
   - 每读取一个条目，先流式刷入 `spill` 文件（受 `AttachmentPolicy.copyBounded` 单条目 `180 MiB` 硬上限保护）：
     - 若该条目完整读至末尾且 `ZipInputStream` 硬件/软件 CRC32 校验通过，立即将其从 `spill` 流式转写进全新的 `ArchiveZipWriter` 修复包；
     - 若在某条目中途遭遇 `EOFException` / 截断：普通 v3 分片条目直接丢弃该半截条目（保留前序全部完整 `chat_sessions/<id>.json` 与已完整落盘的附件，同时标记忽略残缺索引校验）；**唯独针对旧版单文件巨型 `conversations.json`**，保留其已解压出的前缀字节，交由 `DeepSeekArchiveCodec.salvageTruncatedJsonObjectArray` 通过 O(N) 括号深度与字符串转义平衡扫描提取截断点之前所有已完整闭合的会话对象。
2. **iOS 与 HarmonyOS 的截断包安全边界**：
   - **HarmonyOS（`NativeBackupZip.scanLocalDirectoryFallback`）**：严格区分“尾部缺失 EOCD”与“中央目录已存在但校验失败（篡改/损坏）”。仅当确认缺失 EOCD、总条目数 `<= 4,096`（小型传统 ZIP32）且已到达的最后一个本地条目头与载荷完整闭合（`cursor === input.size`）时才启用本地头目录重建；空库 300k 超大直灌（`restoreLargeToEmpty`）强制要求 `reader.complete === true` 完整中央目录以杜绝半截备份冒充全量恢复。
   - **iOS（`DeepSeekZipImporter`）**：对中央目录缺失的小型归档自动回退本地文件头顺序扫描抢救，同时强制校验单条目解压硬上限（`160 / 320 MiB`）与 CRC32。

---

## 3. DeepSeek 官方一键迁移双通道全流程

为解决用户在手机与桌面端导出官方历史步骤繁琐、大文件易中断的问题，Nuwa 提供**原生隔离 WebView 自动辅助导出**与 **Chrome MV3 浏览器扩展直传**两条零中转服务器、纯端侧闭环的一键迁移通道。

```mermaid
sequenceDiagram
    autonumber
    actor User as "用户"
    participant Host as "Nuwa 客户端主界面 (四端 Store / ViewModel)"
    participant WV as "通道一: 原生隔离迁移 WebView (chat.deepseek.com)"
    participant Pending as "崩溃安全暂存仓 (.part -> 校验 -> .zip)"
    participant Ext as "通道二: Chrome MV3 扩展 (popup / background / content)"

    alt 通道一：四端原生隔离 WebView 一键迁移
        User->>Host: 点击「DeepSeek 官方历史一键迁移」(可选: 切换账号 / 强制重新导出)
        Host->>WV: 启动硬化 WebView (禁 fileAccess / 锁定 HTTPS *.deepseek.com / 可选清会话)
        loop 每 1.2s ~ 1.5s 登录态探测
            WV->>WV: 检测非登录页存在 textarea 且无 password 框
        end
        WV->>WV: 注入 700ms 状态机脚本 (设置 -> 数据管理 -> 重新导出/导出 -> 确认 -> 下载, 排除「删除」按钮)
        alt 网页触发 blob: 下载
            WV->>Pending: 512 KiB Base64 单飞背压分片拉取 (校验 ((len+2)/3)*4 精确长度 -> 逐块写 .part -> ACK)
        else 网页触发 HTTPS 附件下载
            WV->>Pending: 逐跳校验 *.deepseek.com 白名单 (禁跨域泄 Cookie), 强 ETag If-Range / WKDownload 断点续传写 .part
        end
        Pending->>Pending: 校验磁盘预留预算 + ZIP/ZIP64 EOCD + CRC32 + fsync -> 原子 rename 发布待导入 .zip
        WV-->>Host: 返回主界面触发单飞消费 (PendingMigration)
        Host->>Pending: 流式导入 + 四规则合并落库 -> 确认事务提交后物理删除 .zip (失败则保留供一键重试)
    else 通道二：Chrome MV3 扩展拦截下载或手动分片直传 Web 客户端
        User->>Ext: 官方网页下载完成 deepseek_data*.zip (自动监听) 或在扩展弹窗手动选择本地 ZIP
        Ext->>Ext: 核验同源 https://chat.deepseek.com & approvedAppUrl 接收地址双授权 (上限 512 MiB)
        Ext->>Host: 打开/激活目标 Nuwa 标签页，顶层帧注入 transfer.js + content.js
        Ext->>Host: 轮询最多 20x150ms DSAPP_PROBE <-> dsapp:import-probe 确认页面与 IDB 就绪
        loop 按 192 KiB (CHUNK) 严格递增偏移流式分片
            Ext->>Host: DSAPP_BEGIN -> DSAPP_CHUNK (核对返回 next === offset + len)
        end
        Ext->>Ext: 持久化 transferPhase = "committing" (此后若断连绝不自动重放)
        Ext->>Host: DSAPP_COMMIT -> 同源 postMessage("dsapp:import-zip", File)
        Host-->>Ext: 完成 staging 合并事务，回传 dsapp:import-result (importedCount)
    end
```

### 3.1 通道一：四端原生隔离 WebView 自动导出、白名单策略与后台合并

1. **WebView 权限硬化与账号隔离**：
   - **Android 原生（`MigrationWebViewActivity.java` + `MigrationPageScripts.java`）**：**零 `addJavascriptInterface`**——所有网页交互均由原生侧通过每次导航轮换随机单次命名空间 `window[documentKey]` 主动调用 `evaluateJavascript` 完成，关闭文件/内容访问与多窗口；OAuth 登录使用独立 `nuwa_deepseek_oauth` Profile（`DeepSeekWebSession.java`），迁移页“切换账号”调用 `clearChatCookies` 定向清理聊天域会话。
   - **iOS 原生（`MigrationWebViewController.swift` + `NativeWebSheets.swift`）**：采用 `WeakMigrationScriptMessageHandler` 弱引用桥彻底消除 `WKUserContentController` 循环引用，每条桥消息均经 `MigrationPolicy.permitsBridge` 强制核验 `frameInfo.isMainFrame` 且页面与来源同为 `https://chat.deepseek.com:443`；手势下拉关闭 Sheet 时由 `dismantleUIViewController` 强制执行 `handleExternalDismissIfNeeded()` 释放 WebKit 进程与定时器。
   - **HarmonyOS 原生（`pages/HistoryMigration.ets` + `NativeDeepSeekWebSession.ets`）**：`javaScriptProxy` 绑定严格 JSON 权限表 `MIGRATION_BRIDGE_PERMISSION`（仅向 `https://chat.deepseek.com` 暴露 `HarmonyMigrationBridge`），切换账号时调用 `clearDeepSeekWebSession()` 同时清空持久化与隐私模式 Cookie Jar 及 `WebStorage`。
2. **DOM 自动点击状态机（`MigrationPageScripts.automate` / `buildNativeMigrationExportScript`）**：
   - 检测到已登录对话页后启动 `700ms` 有界定时器（未点出导出上限 30 拍，等待服务端打包上限 260 拍 ≈ 3 分钟）：依次自动定位并点击「左上汉堡菜单 / 左下个人资料栏 -> 系统设置 -> 数据管理 -> （若开启 `forceReExport`）重新导出 -> 确认导出 -> 下载」。
   - **防误删安全锁**：DOM 文本选择器 `findVisibleByText(..., excludeDanger = true)` 显式硬编码排除一切匹配 `/^(删除|Delete)$/i` 的节点，杜绝网页改版误触注销账号或清空云端记录。
3. **下载来源白名单、`blob:` 512 KiB 背压流与华为云 OBS 跳转策略**：
   - **严格同域白名单**：发起页必须精确为 `https://chat.deepseek.com`；下载 URL 必须为同源 `blob:https://chat.deepseek.com/...` 或无内嵌凭据、标准 443 端口的 `https://deepseek.com` / `https://*.deepseek.com`（`MigrationPolicy.java` / `MigrationPolicy.swift` / `NativeDeepSeekWebSession.ets`）。
   - **`blob:` 背压分片与 HTTPS 断点续传**：`blob:` 链接按 **512 KiB** 原始字节分块转 Base64 拉取，原生侧逐块强校验 `encodedLength == ((size + 2) / 3) * 4` 并确认落盘后再拉取下一块（消除百兆 Base64 一次性跨桥 OOM）；HTTPS 下载在 Android `MigrationTransfer` 中禁用自动重定向、手动逐跳（`<= 5` 跳）校验白名单并支持强 `ETag` `If-Range` 断点续传（iOS 基于 `WKDownload` `resumeData` 重试 3 次；HarmonyOS 基于 `WebDownloadItem.serialize()` + 进程级单例 `WebDownloadManager` 续传代理重试 2 次），同时强制扣除 `128 MiB` 系统闪存安全预留区。
   - **华为云 OBS 签名重定向的安全边界与分流策略**：
     - 在**带登录态的迁移 WebView 直连下载**中，由于请求或 WebView 容器持有 `deepseek.com` 敏感会话 Cookie，一旦服务端 `302` 跳出 `*.deepseek.com` 至第三方云存储域名（如华为云 OBS `*.obs.*.myhuaweicloud.com`），Android `MigrationTransfer.receiveHttp` 与 HarmonyOS `nativeMigrationDownloadAllowed(source, original, current)` 会主动阻断跨域重定向以防 Cookie 外泄，并引导用户通过下述零 Cookie 链接导入或手动导入；
     - 在**不携带任何官方会话 Cookie 的「通过链接导入」通道**（`importShareLink.ts:importFromLink` / `NativeShareImport.ets:importNativeLink` / `SharedHistoryReader.kt` / `ShareLinkImporter.swift`）中，客户端放开第三方对象存储域名限制（HarmonyOS `NativeRemoteDownload.ets` 采用每跳独立句柄 `maxRedirects: 0` 最多追踪 6 跳重定向，硬上限 `512 MiB`），原生支持直接粘贴或解析华为云 OBS 预签名导出 ZIP 链接完成流式下载与增量合并。
4. **崩溃安全暂存发布与幂等消费**：
   - 下载全程写入不可见的 `.part` 文件；完成后经 `PendingMigrationStore.verifyZip`（Android 双流校验 ZIP/ZIP64 EOCD、偏移、CRC32 与合法历史 JSON 候选）/ `completeNativeMigrationDownload`（HarmonyOS 头尾魔数 + `fsync`）原子移动发布为正式待导入 `.zip`。
   - 主界面恢复后单飞消费合并，**仅在本地数据库事务完整提交并落盘确认后才物理删除待导入 `.zip`**（Capacitor Web 端通过持久化 `receipt` + SHA-256 复检与 `deferred` 暂缓集保证坏包不死循环弹窗、清理失败仅重试清理不重复导入）。

### 3.2 通道二：Chrome MV3 浏览器插件（`extension/`）拦截与分片直传

1. **双入口采集与零 Storage 字节留存（`background.js` + `popup.js` + `transfer.js`）**：
   - **自动拦截入口**：`chrome.downloads.onChanged` 监听 `state.current === 'complete'`，`NuwaTransfer.isOfficialExport` 同时校验文件名匹配 `/^deepseek_data(?:[-_ (].*)?\.zip$/i` 且 `url`、`finalUrl`、`referrer` 均严格归属 `https://chat.deepseek.com`（防止用户在本地 Nuwa 重新导出的同名备份触发死循环回灌），再经 `localFileUrl`（拦截 UNC 网络共享 `//server/...` 与 `..`）安全编码为 `file:///` 读取（上限 `512 MiB`）。
   - **弹窗手动入口**：用户在 `popup.html` 选定本地 ZIP 后，按 `CHUNK = 192 KiB` 切片经 `PUSH_ZIP_BEGIN -> PUSH_ZIP_CHUNK* -> PUSH_ZIP_FINISH`（绑定 `sender.documentId` 防多弹窗串流 + 60s 看门狗）流式送入 Service Worker 组装为内存 `File`，全程绝不将任何 ZIP 字节写入 `chrome.storage.local`。
2. **接收端双重授权与隔离世界分片提交（`background.js` -> `content.js` -> `migrationBridge.ts`）**：
   - 默认仅信任 `http://localhost:8090/`；用户配置自定义 Web 部署地址时，`appAddress` 强制要求非回环地址必须使用 `https:` 且无凭据/查询串/锚点，`changeAddress` 弹出风险确认框并动态申请最小 `chrome.permissions` 主机权限（换地址自动回收旧域权限）。
   - `connect()` 定位或新建精确匹配 `address` 的标签页，向顶层帧（`frameIds: [0]`）注入 `transfer.js` 与 `content.js`，最多轮询 `20 x 150ms` 发送 `DSAPP_PROBE`（内容脚本向同源页面发 `dsapp:import-probe` 确认 React 应用与 IndexedDB 已挂载就绪且非 `busy`）。
   - 握手成功后按 `192 KiB` 顺序推送 `DSAPP_BEGIN -> DSAPP_CHUNK*`，在发出 `DSAPP_COMMIT` 前先将 `transferPhase: 'committing'` 写入 `chrome.storage.local`。内容脚本重组 `File` 后通过 `window.postMessage({ type: 'dsapp:import-zip', requestId, payload: file }, origin)` 投递给 `migrationBridge.ts:receiveZipMessage`（严格核验 `event.source === window && event.origin === location.origin`），完成暂存合并后回传白名单归一化结果。若 `DSAPP_COMMIT` 发出后通道断开或 Worker 被系统回收重启，状态锁定为 `unconfirmed` 提示用户核对，**绝不自动重放提交**。

---

## 4. DeepSeek 分享链接导入与旧版 Capacitor WebView 无损升级迁移

### 4.1 DeepSeek 分享链接提取、多根/断链分支还原与导入当前会话

1. **多形态输入提取与三级分流（`SharedHistoryReader.kt` / `ShareLinkImporter.swift` / `NativeShareImport.ets` / `importShareLink.ts`）**：
   - 支持用户直接粘贴带中文引导语的分享口令、各子域分享链接（`deepseek.com/share/<id>` 或 `deepseek.com/a/chat/s/<id>`）、8~64 位裸 `shareId` 或第三方短链。
   - **三级自动判定**：① 直接命中 `shareId` -> 直连 `GET https://chat.deepseek.com/api/v0/share/content?share_id=<id>`（Android 对 HTTP 429/502/503/504 自动延迟 1.2s 重试一次；Capacitor 原生壳走 `DeepSeekMigration.fetchShareContent` 绕过 WebView CORS）；② 普通 HTTP(S) 链接下载过程中若 `301/302` 重定向目标匹配分享 URL -> 立即中断下载转调分享 JSON 接口；③ 下载落盘后首部 4 字节匹配 `PK\x03\x04` -> 转入完整 ZIP 归档增量导入；若非 ZIP 且体积 `<= 512 KiB` -> 按 UTF-8 扫描 HTML 落地页内嵌分享链接提取 `shareId`。
2. **断链修复、多根分支还原与全新会话入库**：
   - **穿透隐藏节点与断链回连**：官方分享载荷会省略 `SYSTEM` / `TOOL` 节点或部分分享中未选中的早期分支轮次，同时保留下游消息原本的数值 `parent_id`。解析器在 `parent_id` 指向缺失节点时，自动沿序回溯挂载至**最近一条异角色（`user <-> assistant`）前驱节点**，确保对话树不断裂。
   - **多根分支与激活路径串联**：当首轮提问曾被多次编辑重发时，保留多个 `parentId == null` 根节点并沿各层子节点串联 `selectedChildId`；将 `THINK` / `RESPONSE` / `FILE` 片段还原为本地思考步骤与正文（纯附件无文字提问自动生成 `[附件: <文件名>]` 占位说明）；若原分享标题为空或通用词（`"Shared Conversation"` / `"来自分享的对话"`），自动截取首轮提问前 28 字或首附件名作为标题。
   - **每次分配全新随机 UUID 并切为当前会话**：导入的分享会话始终生成全新本地 UUID（绝不因重复导入同一公开链接而覆盖用户此前在该分享基础上继续追问的记录），直接插入会话库顶部并激活打开。

### 4.2 旧版 Capacitor WebView 升级原生客户端无损迁移流程

当老版本基于 Capacitor WebView 的客户端原地覆盖升级至纯原生客户端（Android `android-native` 或 HarmonyOS `harmony`）时，旧数据分散在系统 WebView 的 Chromium LevelDB（IndexedDB + `localStorage`）以及 Android 原生容灾目录 `files/nuwa_vault/sessions/*.json.gz` 中。

```mermaid
flowchart LR
    Boot["原生客户端冷启动检查迁移标志"] --> Probe["探测旧版存储目录 (WebView IndexedDB/LocalStorage + Android nuwa_vault/*.json.gz)"]
    Probe -->|"存在未迁移数据"| Sandbox["挂载零网络隔离隐藏 WebView (blockNetwork=true + 全部外部请求 403 + Nonce CSP)"]
    Sandbox -->|"IDB 不存在时 onupgradeneeded 立即 abort"| Extract["只读提取脚本 (LegacyMigrationDocument / legacy-migration-entry.ts)"]
    Extract -->|"1. 白名单偏好键"| Settings["合并设置与账号 (LegacyWebViewCodec / NativeLegacyPreferences: 绝不覆盖原生已有登录凭据)"]
    Extract -->|"2. 背压分片流 (384KiB/256KiB Base64 + ACK)"| Media["流式落盘附件原件 (128MiB 空间预留 + 魔数嗅探 + fsync + ATOMIC_MOVE)"]
    Extract -->|"3. 会话切片 / 内存归档"| Sessions["转换树与 Anthropic 五类块 (streaming->STOPPED, SessionRetries existingOnly 墓碑防复活已删会话)"]
    Sessions --> Vault["Android 二次扫盘 nuwa_vault/*.json.gz (抢救更新快照或 WebView 崩溃兜底 + backfillMissingAttachments)"]
    Vault --> Done["确认 WebView 通道无报错后同步 commit 迁移完成标志 (源 WebView 存储全程只读保留)"]
```

- **Android 双源只读容灾升级（`LegacyWebViewMigrator.kt` + `LegacyMigrationPage.kt` + `LegacyMigrationChannel.kt` + `LegacyWebViewCodec.kt`）**：
  1. 依次对 `https://localhost` 与 `http://localhost` 两个历史 Origin 启动 `blockNetworkLoads = true`、无 `@JavascriptInterface`、强 Nonce CSP（`default-src 'none'`）的离屏 WebView，仅通过转移的 `WebMessagePort` 建立容量为 1 的背压 `LegacyMigrationChannel`（45s 帧空闲超时，每帧写盘 `fd.sync()` 后才回发 `acknowledge`）。
  2. `LegacyWebViewCodec.mergeLegacySettings` 将毫秒过期时间转为秒、将 6 位行政区划码经 `LocationCatalog` 还原为省市名、拒绝非 HTTPS 或含 `user@` 的畸形网关；当存在多个历史凭据但缺少渠道选择器时安全置为 `AuthMode.UNSELECTED`，绝不擅自激活旁路付费 Key，也绝不覆盖用户在原生端已登录的账号。
  3. 附件按 `384 KiB` Base64 分片落盘为 `legacy_<stem>.<ext>`；超长会话按 `400K` 字符定长分片（上限 `16M` 字符）经 `LegacySessionBuffer` 严密拼接后合入 `ChatDatabase`。`SessionRetries` 通过 `existingOnly` 墓碑确保后续重试仅修复上次失败记录，绝不复活用户升级后已手动删除的对话。
  4. 最后扫描 `files/nuwa_vault/sessions/*.json.gz` 抢救比 IndexedDB 更新的快照（或在系统 WebView LevelDB 损坏/渲染进程崩溃时兜底抢救全部对话文本），并在仅当 WebView 提取通道自身完整成功时才调用 `SettingsPrefs.commitLegacyFlags` 持久化完成标记。
- **HarmonyOS 隐藏沙箱升级（`NativeLegacyWebMigration.ets` + `harmony/scripts/legacy-migration-entry.ts`）**：
  1x1 隐藏 `Web` 组件同时开启 `blockNetwork(true)`、`onLoadIntercept` 与 `onInterceptRequest` 双重白名单（仅放行 `resource://rawfile/web/index.html` 与 Rspack 打包的 `legacy-migration.js`，其余一律返回 `403 Forbidden`）。网页侧只读提取 18 个白名单 `chat-demo:*` 键、置顶时间戳、打包为 v3 `archiveBlob` 的会话+图片及独立 `documentEntries`，由 ArkTS 按 `256 KiB` Base64 严格校长分块拉回临时 ZIP 合并入库，成功后经 `markNativeLegacyWebMigrationDone` 刷盘（`flush()` 失败立即删除内存键保障可重试）。

---

## 5. 全端 + 浏览器插件精确调用链对照表

| 业务能力链路 | Android 原生 (`android-native/.../nativeapp/`) | iOS 原生 (`ios/Nuwa/`) | HarmonyOS 原生 (`harmony/entry/src/main/ets/`) | Web / Capacitor & MV3 插件 (`chat-demo/` & `extension/`) |
| :--- | :--- | :--- | :--- | :--- |
| **Nuwa v3 恒定内存流式导出** | `service/ArchiveOutput.kt:publish`、`verify` -> `service/DeepSeekArchiveCodec.kt:exportSessionsToZipStream` -> `service/ArchiveZipWriter.kt:writeTo` + `ArchivePathRuns.kt` | `Services/DeepSeekZipExporter.swift:exportSessionsToZipFile`、`writeIcloudSnapshotFile` + `Services/ArchiveZipDirectory.swift:footer` + `CloudBackupPolicy.swift` | `native/NativeHistoryExport.ets:prepareHistoryExport` -> `native/NativeChatBackup.ets` -> `native/NativeBackupOutput.ets:writeBackupOutput` + `NativeBackupZip.ets:writeBackupJson` | Web: `chat/backup.ts:exportHistory` -> `history/exportArchive.ts:exportArchive` -> `history/zipWriter.ts:writeArchive`<br>Android 壳: `exportArchiveToNativeAndroid` -> `DeepSeekMigrationPlugin.java:StreamingZipSession` |
| **多格式探测与大包流式导入** | `service/HistoryInputCache.kt:copy` -> `service/HistoryFileReader.kt:withFile` (`LargeZipReader`) / `HistoryJsonStream.kt:prepare` -> `data/HistoryImportWriter.kt:write` + `ImportImages.kt` | `Services/DeepSeekZipImporter.swift:probeArchiveData`、`prepareArchive` -> `Services/ArchiveImportStaging.swift:withJournaledFiles` -> `Services/ChatStore.swift:commitImportedSessions` | `native/NativeBackupZip.ets:probeBackupHeader`、`openBackupZip` -> `native/NativeBackupIndex.ets:readBackupIndex` -> `native/NativeChatBackup.ets:restoreLargeToEmpty` / `importFromUri` | `chat/backup.ts:importHistory` -> `history/importArchive.ts:checkArchiveFormat`、`importArchive` -> `history/zipReader.ts:readArchive` + `history/sessionIndex.ts:visitIndex` |
| **截断包与残损 JSON 抢救** | `service/IncompleteHistoryZip.kt:recover` + `service/DeepSeekArchiveCodec.kt:salvageTruncatedZip`、`salvageTruncatedJsonObjectArray` + `ArchiveUtf8Reader.kt` | `Services/DeepSeekZipImporter.swift` (小归档本地头回退扫描抢救) + `Services/ChatHistoryPersistence.swift:salvageLegacySessionsArray` | `native/NativeBackupZip.ets:scanLocalDirectoryFallback` (`<= 4,096` 条目缺失 EOCD 本地头重建) | *(Web `zipReader.ts` 强制完整中央目录校验，残损包提示重新下载)* |
| **四规则增量对话树合并** | `service/ArchiveTreeMerge.kt:mergeSessionBatch` + `service/ArchiveSupplement.kt:restore` + `service/ArchiveSessionIdentity.kt:fromExternal`/`branch` + `ArchiveMemoryMetadata.kt` | `Services/SessionTreeMerge.swift:merge` + `Services/ChatStore.swift:mergeSessions` + `Services/DeepSeekZipImporter.swift:archiveSessionID` + `ArchiveMemory.swift` | `native/NativeChatBackup.ets:mergeChatBackup`、`commitChatBackup`、`carryOverLocalMetadata` + `native/NativeArchiveMemory.ets:remapArchiveMemory` | `chat/db.ts:mergeStaging` -> `history/merge.ts:planHistoryMerge`、`sameFileContents` + `history/memory.ts:restoreMemory` |
| **工坊角色卡与世界书打包导入** | `service/StudioPackageCodec.kt:exportAllStudioDataJson`、`importProjectOrWorldbookJson` -> `service/StudioImportPlan.kt:build` -> `data/KnowledgeDatabase.kt:importStudioPackage` | `Services/StudioPackageCodec.swift` -> `Services/StudioImportPlan.swift` -> `Services/KnowledgeDatabase.swift:importStudioPackage` | `native/NativeCharacterStudioStorage.ets:collectAvatars`、`restoreAvatars`、`exportJsonToPicker` -> `native/NativeStudioProjectImport.ets:mergeStudioProject` | *(无本地工坊包)* |
| **官方一键迁移（原生隔离 WebView）** | `platform/MigrationWebViewActivity.java` + `MigrationPageScripts.java` + `MigrationPolicy.java` + `MigrationTransfer.java` + `PendingMigrationStore.java` | `NativeWeb/MigrationWebViewController.swift` + `NativeWeb/NativeWebSheets.swift` + `Services/MigrationPolicy.swift` + `MigrationBlobStreamWriter.swift` | `pages/HistoryMigration.ets` + `native/NativeMigrationStrategy.ets` + `native/NativeDeepSeekWebSession.ets` + `native/NativePendingMigration.ets` + `NativeMigrationHistory.ets` | `chat/migrationBridge.ts:triggerOneClickMigration` + `chat/pendingMigration.ts:PendingMigration` -> `chat-demo/android/.../MigrationWebViewActivity.java` & `chat-demo/ios/.../MigrationWebViewController.swift` |
| **官方一键迁移（Chrome MV3 插件）** | *(不适用)* | *(不适用)* | *(不适用)* | `extension/transfer.js` + `popup.js` + `background.js` (`deliver`) -> `content.js` (`replyToPage`) -> `chat-demo/src/services/chat/migrationBridge.ts:receiveZipMessage` |
| **分享链接与 OBS 导出直链导入** | `service/SharedHistoryReader.kt:withShareInput`、`fetchShareSession` -> `service/ArchiveSessionReader.kt:read` | `Services/ShareLinkImporter.swift:importFromLink`、`fetchSharedSession` | `native/NativeShareImport.ets:importNativeLink`、`importNativeShareLink` + `native/NativeRemoteDownload.ets:downloadNativeResponse` | `chat/history/importShareLink.ts:importFromLink`、`importFromShareLink` -> `history/shareSession.ts:buildSessionFromShare` + `DeepSeekMigration.fetchShareContent` / `downloadRemoteFile` |
| **旧版 WebView 升级原生无损迁移** | `service/LegacyWebViewMigrator.kt:migrateIfNeeded` + `LegacyMigrationPage.kt` + `LegacyMigrationDocument.kt` + `LegacyMigrationChannel.kt` + `LegacyWebViewCodec.kt` | `Services/ChatHistoryPersistence.swift:load` (`user_version 0->1`) + `Services/LegacyConversation.swift` | `native/NativeLegacyWebMigration.ets:NativeLegacyWebMigration` + `harmony/scripts/legacy-migration-entry.ts` + `native/NativeLegacyPreferences.ets` | *(Web/Capacitor 自身即源端，内建 `SessionVault.java` 双写供原生升级消费)* |

---

## 6. 已知边界风险与代码走查隐患清单

在逐行审计全端备份、导出、流式导入与迁移源码的过程中，定位到以下 **10 项具有明确代码机理与行号的边界风险**，供后续迭代治理与跨端测试重点核查：

| 风险等级 | 模块与精确位置 | 隐患机理与触发路径 | 修复与演进建议 |
| :--- | :--- | :--- | :--- |
| **High (安全/内存)** | **Capacitor 混合旧壳**<br>`chat-demo/android/.../MigrationWebViewActivity.java:146`<br>`PlatformAuthActivity.java:121`<br>`chat-demo/ios/.../MigrationWebViewController.swift:149, 159` | **生产包开启全局 WebView 调试 & iOS 旧壳 WKWebView 泄漏**：① Android 两个辅助 Activity 硬编码调用了进程级静态方法 `WebView.setWebContentsDebuggingEnabled(true)`，一旦在 Release 包打开过迁移或登录页，主 Capacitor WebView 的 `localStorage` 密钥与 IDB 即暴露给 USB DevTools；② iOS 旧壳无 `#if DEBUG` 设置 `isInspectable = true`，且 `userContentController.add(self)` 未配弱引用代理也未在 `finish` 移除 handler，每次打开迁移页永久泄漏整棵 `WKWebView`（注：纯原生新客户端 `android-native` 与 `ios/Nuwa` 已修复这两项问题）。 | 在 Capacitor 旧壳中按 `FLAG_DEBUGGABLE` / `#if DEBUG` 门控调试开关，并在 `chat-demo/ios` 迁移控制器关闭时调用 `removeScriptMessageHandler` + 清理网页 `setInterval`。 |
| **High (去重失效)** | **Android 原生工坊备份**<br>`StudioPackageCodec.kt:71, 142, 261, 277-278`<br>`StudioImportPlan.kt:59-62, 85-90, 108-110` | **工坊自备份重导克隆重复角色与项目 / 旧重复 `slotKey` 中止导入**：① `StudioPackageCodec` 导出时写入 `put("persona", c.combinedPersona)` 并省略了 `personality`，重导时 `personality` 读为空串，导致原 `personality` 非空的角色卡在 `StudioImportPlan.matches()` 判定不等，克隆出 `nuwa:character:1:<id>` 并级联克隆企划组；② 导入未对 `slotKey` 调 `MemorySlotPolicy.forSnapshot` 归一化，遇含重复原始 `slotKey` 的旧快照直接触发 `require(slots.add(slot))` 抛 `IllegalArgumentException` 中止整包导入。 | 导出时独立持久化 `"personality"` 字段并在 `matches()` 兼容 `combinedPersona` 等价性；导入解析期统一执行 `MemorySlotPolicy.forSnapshot` 归一化去重。 |
| **Medium-High** | **iOS 原生迁移与分享**<br>`ios/Nuwa/NativeWeb/MigrationWebViewController.swift:991-1003`<br>`ChatStore.swift:3543-3591`<br>`MigrationPolicy.swift:117` | **Sheet 双重 Dismiss 回调竞争、分享失败进程内死锁与 8 MiB Base64 边界整除误差**：① `MigrationWebViewController.finish` 直接调 UIKit `dismiss(animated: true)` 在完成闭包内触发 `callback`，与 SwiftUI `.sheet` 状态绑定竞争（若转场被吞则 `didReportResult = true` 还会屏蔽兜底回调，应与 `PlatformAuthViewController` 对齐直接同步调 `callback`）；② `consumeAppGroupShare` 导入前插入 `consumedShareTokens`，失败保留磁盘目录却不移出内存集合，进程存活期无法重试且 1 小时后被过期清扫删除；③ `reserveSingle` 用 `(singleMessageBytes / 3) * 4` 整除少算 padding，误拒 `8,388,607~8,388,608` 字节合法包。 | 迁移控制器移除自发 `dismiss` 改由宿主 Sheet 关闭；分享导入失败时从 `consumedShareTokens` 移除 `token`；单包 Base64 上限统一为 `((size + 2) / 3) * 4`。 |
| **Medium** | **Web & Capacitor 链接导入**<br>`chat-demo/.../importShareLink.ts:38-39, 155-175`<br>`shareSession.ts:96` -> `toLocal.ts:289`<br>`DeepSeekMigrationPlugin.java:1697` / `.swift:183` | **临时文件泄漏与并发覆写、域名正则缺左边界、断链同角色回退致再导入失败**：① 原生端 `downloadRemoteFile` 落盘到固定路径 `link_import_latest.zip` 无并发锁且导入后从未删除，每次链接导入百兆包永久残留一份副本；② `SHARE_URL_PATTERN`（含 Android `SharedHistoryReader.kt:122`、iOS `ShareLinkImporter.swift:53`）缺少主机名左锚点，会将 `https://my-deepseek.com/share/xxxx` 误判为官方 `shareId`（HarmonyOS `NativeShareImport.ets:19` 已加左边界）；③ `buildSessionFromShare` 断链回退 `messages.at(-1)?.id` 可能产生同角色父子边，导出进全量 ZIP 后再次导入时在 `toLocal.ts:289` 触发 `backupInvalidBranches` 整包报错。 | `downloadRemoteFile` 改用每次独立 UUID 临时文件名并暴露清理接口在 `finally` 删除；四端统一左边界正则；`shareSession.ts` 无异角色前驱时将 `user` 设为新根节点而非挂载到同角色节点下。 |
| **Medium** | **HarmonyOS 分享与旧版迁移**<br>`NativeShareImport.ets:400-423`<br>`harmony/scripts/legacy-migration-entry.ts:171, 188, 261, 287-294`<br>`harmony/scripts/native-test-zlib.cjs:51` | **多根分享误选最早废弃分支、旧版迁移吞设置与测试适配器漏引符号**：① `NativeShareImport.ets:400` 在非根层均选最新子节点，唯独根节点硬编码 `const root = roots[0]` 选中最早废弃的首轮提问而非 `roots[roots.length - 1]`；② `legacy-migration-entry.ts` 在 IDB 读取异常时把已读出的 `localStorage` `settings` 覆写为空 `{}` 且锁死 `prepareStarted = true`，并一次性在 WebView 堆中物化全部会话、图片与整包 ZIP；③ 宿主机测试桩 `native-test-zlib.cjs:51` 解压 `>= 64 KiB` 条目时调用未导入的 `finished(stream)` 抛 `ReferenceError`。 | 多根分享取 `roots[roots.length - 1]`；旧版迁移将 `settings` 独立返回并允许失败重试；在 `native-test-zlib.cjs` 补齐 `const { finished } = require('node:stream/promises')`。 |
| **Medium** | **Capacitor iOS 文件导出与校验**<br>`chat-demo/ios/.../DeepSeekMigrationPlugin.swift:578, 639`<br>`chat-demo/ios/.../MigrationWebViewController.swift:501, 537` | **导出标题含 `/` 写盘失败/路径穿越 & iOS 旧壳迁移缺 ZIP 校验**：① `saveFileToDocuments` 与 `icloudBackupNow` 未清洗文件名中的 `/` 或 `..`（对比 Android 已清洗非法字符），导出标题如 `"AI/ML 笔记.md"` 因父目录不存在直接报 `WRITE_FAILED`；② iOS 旧壳下载完成未校验 `PK\x03\x04` 与 EOCD 即入队，且 `exportZip*` 流式导出接口缺失导致大库导出走全量 Base64 易触发 WKWebView Jetsam。 | 清洗导出文件名为安全单叶文件名；补齐入队前 ZIP 头尾魔数校验。 |
| **Low-Medium** | **Web 迁移桥接契约**<br>`chat-demo/src/services/chat/migrationBridge.ts:178-185, 298-301` | **`__NUWA_IMPORT_BASE64__` 同步抛错脱离 Promise & 鸿蒙漏记标记**：`window.__NUWA_IMPORT_BASE64__` 声明返回 `Promise<number>` 却非 `async` 函数，顶层 `atob(base64Data)` 遇非法字符会同步抛异常并绕过 `runZipImport` 日志与 Toast；`triggerOneClickMigration` 的 HarmonyOS 分支漏调 `markOneClickMigrationUsed()`。 | 将 `__NUWA_IMPORT_BASE64__` 改为 `async` 并在 `try/catch` 内执行 `atob`；HarmonyOS 分支补调 `markOneClickMigrationUsed()`。 |
| **Low-Medium** | **Android 链接导入与导出缓存**<br>`SharedHistoryReader.kt:98, 147`<br>`MainActivity.kt:235-250`<br>`AttachmentStore.kt:152, 188` | **直链非 ZIP 备份被拒、协程线程阻塞与 `cacheDir/exports` 明文残留**：① `SharedHistoryReader` 仅校验 `PK` 魔数，拒绝直链下载的 `.json`/`.nuwa`/`.gz` 备份，且重试使用阻塞式 `Thread.sleep(1200L)`；② `MainActivity.createDocLauncher` 仅在 `privateBackup == true` 时删除 `cacheDir/exports` 源临时文件，常规导出的聊天 ZIP / Markdown / 工坊 JSON 长期残留在缓存目录；③ 无扩展名非图片文档在私密备份暂存时默认回退 `"image/jpeg"` 被赋予 `.jpg` 后缀。 | `SharedHistoryReader` 委托 `ArchiveFormat.probeArchiveFile` 并改用 `delay(1200L)`；SAF 保存回调 `finally` 统一清理 `cacheDir/exports` 临时源文件。 |
| **Architectural Note** | **一键迁移 WebView vs 华为云 OBS 跨域跳转**<br>`MigrationTransfer.java:158`<br>`NativeDeepSeekWebSession.ets:40`<br>`extension/transfer.js:94` | **防 Cookie 泄露白名单与第三方云存储重定向的权衡**：迁移 WebView 与浏览器插件为防止 `deepseek.com` 登录态 Cookie 被跨站重定向窃取，均强制要求最终下载 URL 仍属 `*.deepseek.com`（或同源 `blob:`）。若官方导出接口改为直接 `302` 跳转至 `*.myhuaweicloud.com` 等外部 OBS 域名，直连下载器会按安全策略拦截。 | 若需在迁移 WebView 内兼容外部 OBS 签名直链，应在检测到跨域 `302` 指向已签名对象存储 URL 时，切换至**完全剥离 `Cookie` / `Authorization` 请求头的纯净无状态下载客户端**（复用链接导入通道的零凭据下载器）。 |
