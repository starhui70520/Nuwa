# Nuwa 全栈工程文档总索引中心（Engineering Documentation Hub）

欢迎来到 **Nuwa** 跨平台 AI 客户端与生态系统的工程文档中心。本目录保留跨端流程和历史审计资料，同时以 [`code-map/06-current-baseline-2026-12-20.md`](./code-map/06-current-baseline-2026-12-20.md) 作为当前 Git 工作树的代码地图和审计基线。旧文档中的 `997` 文件统计属于历史口径，当前基线为 1,380 个已跟踪文件，其中 1,139 个代码或工程配置文件。

---

## 文档体系全景导览

```mermaid
flowchart LR
    HUB["Nuwa 工程文档中心 (docs/README.md)"]

    subgraph CODEMAP["一、全仓 6 册代码地图 (docs/code-map/00..05)"]
        CM00["00 全仓总览与五端 16 域同构矩阵 (997 文件总表)"]
        CM01["01 Android Native (310 文件)"]
        CM02["02 iOS Native (146 文件)"]
        CM03["03 HarmonyOS NEXT (192 文件)"]
        CM04["04 Web & Capacitor (229 文件)"]
        CM05["05 Portal / Extension / Desktop-Qt / CI (120 文件)"]
    end

    subgraph FLOWS["二、10 大核心功能端到端流程规范 (docs/flows/01..10)"]
        FL_CORE["01..04 基础对话内核 (鉴权路由 / 流式分支树 / 多模态附件 / 上下文压缩与回溯)"]
        FL_STUDIO["05..06 角色与群像创作 (1v1 角色 IM & 识图导卡 / 世界书 FTS 信息迷雾 & 导演双阶段调度)"]
        FL_DATA["07..08 数据持久化与流转 (300k 分页存储 & 全文检索 / v3 ZIP 备份、截断抢救 & 一键迁移)"]
        FL_OPS["09..10 交互体验与交付运维 (多引擎 ASR & TTS 跟手手势 / 脱敏诊断、Portal 工单 & CI/CD 发版)"]
    end

    subgraph QA["三、全链路隐患审计与极限规模压测"]
        AUDIT["flow-audit-report.md (全仓逐行流程检查与隐患审计总表)"]
        SCALE["large-history.md (30 万会话 / 60 万消息多端压测回归规范)"]
    end

    HUB --> CODEMAP
    HUB --> FLOWS
    HUB --> QA
    CM00 -.->|"五端模块一一映射"| FLOWS
    FLOWS -.->|"边界校验与缺陷归因"| AUDIT
    FLOWS -.->|"性能与崩溃恢复门禁"| SCALE
```

---

## 一、全仓 6 册代码地图（`docs/code-map/00..05`）

全仓 `997` 个纳入标准代码地图基线的文件（`310 + 146 + 192 + 229 + 120 = 997`）均已在以下 6 册代码地图中实现 **100% 逐文件职责、不变量与上下游依赖建档**。跨端开发或修复 Bug 前，**请务必先查阅第 `00` 册的五端同构对照矩阵**：

| 分册编号与入口 | 覆盖目录与文件规模 | 技术栈基线 | 核心内容与架构看点 |
| :--- | :--- | :--- | :--- |
| **[`06-current-baseline-2026-12-20.md`](./code-map/06-current-baseline-2026-12-20.md)** | 当前 Git 工作树<br>（**1,380** 个已跟踪文件，**1,139** 个代码或工程配置） | Git inventory + Android/Harmony 实测证据 | 当前文件清单、模块边界、已确认修复、静态风险与发布前代码治理门禁。此分册优先于旧版统计。 |
| **[`00-monorepo-overview.md`](./code-map/00-monorepo-overview.md)** | **全仓 9 大顶层目录**<br>（总览 **`997`** 文件） | 五端客户端 + MV3 扩展 + Portal/MinIO + GitHub Actions/FTL/AGC | **全仓全景拓扑图**、**九大顶层目录规模与构建命令总表**、**16 大核心业务域五端（Android ↔ iOS ↔ HarmonyOS ↔ Web ↔ Desktop-Qt）精确文件路径一一对照矩阵**与跨端同步修改高危护栏 |
| **[`01-android-native.md`](./code-map/01-android-native.md)** | `android-native/`<br>（**`310`** 文件：生产 190 + 脚本 2 + 测试 118） | Kotlin, Java, Jetpack Compose, OkHttp, SQLite WAL & Contentless FTS4, AndroidKeyStore | 6 轨 `StateFlow` 零全局重组隔离、三库独立 WAL 与双库日志最终一致、`TurnTransport` 流前零双计费降级状态机、规则文档静态原文锚定、三重隔离式 WebView 与 30 万级 `scalelab` 真机探针架构 |
| **[`02-ios-native.md`](./code-map/02-ios-native.md)** | `ios/`<br>（**`146`** 文件：主应用/扩展 110 + 测试 36） | Swift 5.9, SwiftUI, URLSession, 原生 SQLite3 C API (WAL + FTS4), Vision OCR, Keychain | 四状态源物理拆离、单会话驻留懒加载与 `StreamCheckpoint` 崩溃恢复、App Group `NuwaShareExtension` 低内存流式交接、端侧 Apple Vision 离线图片摘录与 4GB 机型降级预算 |
| **[`03-harmony-native.md`](./code-map/03-harmony-native.md)** | `harmony/`<br>（**`192`** 文件：客户端/CMake 144 + 脚本/测试/压测 48） | HarmonyOS NEXT ArkTS / ArkUI, Worker, C++ NAPI (`libnuwa_avif.so`), Sherpa-ONNX | 122 个 `ets/native/` 领域模块、C++ NAPI AVIF 解码与 Worker 离线英文流式识别、无 DOM 原生 Markdown AST + 离线 ArkWeb 公式/Mermaid 沙箱、零设备 ArkTS 内存编译器 21 套测试运行时 |
| **[`04-web-chat-demo.md`](./code-map/04-web-chat-demo.md)** | `chat-demo/`<br>（**`229`** 文件：Web/Capacitor/入口 201 + 测试 28） | React 19, TypeScript 7, Rspack 2, Zustand, IndexedDB (`idb`), `fflate` ZIP64, Capacitor 8.6 | 兼容旧版 WebView（Chrome 58+）的静态前端基座、原子 `API_PROFILE_KEY` 与 `rcLoginId` 跨标签会话锁、IndexedDB + Android `SessionVault` 双写防崩保险库、64KB 恒定内存流式 ZIP64 编解码、双端 Capacitor 原生宿主桥 |
| **[`05-portal-extension-desktop-ci.md`](./code-map/05-portal-extension-desktop-ci.md)** | `portal/` (`60`) + `extension/` (`5`) + `desktop-qt/` (`26`) + `.github/` (`27`) + `scripts/` (`2`)<br>（合计 **`120`** 文件） | Express + MinIO, Chrome MV3, Qt 6 / C++20, GitHub Actions / Python / Node / Bash | Portal S3 `If-Match` ETag CAS、`withdraw` 清理栅栏与 60s 分布式租约锁；MV3 扩展 192KiB 零落盘分片传输与 DOM 二次确认；Qt 桌面双 SQLite `DELETE` 原子回滚（FTS4+FTS5）+ Windows DPAPI 凭据保护；零信任编译签名隔离流水线 |

---

## 二、10 大核心功能端到端流程说明书（`docs/flows/01..10`）

以下 10 篇规范按业务域纵向穿透多端源码，完整记录每项核心特性的**端到端调用链（`File:Function -> File:Function`）、状态转换、线级协议报文、持久化事务边界及异常降级分支**：

| 流程编号与入口 | 业务专题名称 | 覆盖端范围 | 关联同构矩阵域 | 核心链路与状态机要点 |
| :--- | :--- | :--- | :--- | :--- |
| **[`01-auth-and-provider-routing.md`](./flows/01-auth-and-provider-routing.md)** | **账号体系与多协议网关路由** | Android / iOS / HarmonyOS / Web（及 Desktop-Qt 纯 Key 边界） | 域 `01`、`03` | 四类认证通道（RankChord 通行证、DeepSeek OAuth PKCE、RankAI Key、自定义 BYOK）、硬件保险库加密、OpenAI / Anthropic 三分支 / Gemini 端点归一化、切号世代栅栏与零跨渠道盗刷铁律 |
| **[`02-chat-streaming-and-branch-tree.md`](./flows/02-chat-streaming-and-branch-tree.md)** | **核心对话流式生成、深度思考、联网搜索与消息分支树** | Android / iOS / HarmonyOS / Web / Desktop-Qt | 域 `02`、`03`、`04` | 草稿提交、32K↔1M 迟滞路由、三协议 SSE 有界帧解码、思考耗时与服务端工具引用角标 `[citation:N]`、VSync 步进节流与流式落盘检查点、`continueReply` 前缀续写、有向消息分支树切换与分叉 |
| **[`03-attachments-and-multimodal-delivery.md`](./flows/03-attachments-and-multimodal-delivery.md)** | **多模态图片与文档附件全生命周期** | Android / iOS / HarmonyOS / Web | 域 `05`、`06` | 多源摄入与魔数嗅探、EXIF 旋转修正与 `<= 4096px` 归一化、AVIF NAPI 解码與 `.docx` 安全提取、`serverIdScope` 跨账号隔离上传、内联回退预算裁剪、流前 `messages[mi].content[bi]` 历史坏图自愈重试 |
| **[`04-context-compaction-and-memory-recall.md`](./flows/04-context-compaction-and-memory-recall.md)** | **长上下文自动/手动压缩、Token 双口径统计与关键词回溯** | Android / iOS / HarmonyOS / Web | 域 `07`、`08` | 非破坏性分支感知 `CompactionSpan` 叠加、文学/通用双场景分类、正收益与正常终止验收门禁、规则附件保活（4 文档 + 6 图片）、RankAI 免费赞助压缩同意门禁、0ms 本地 IDF `<recalled_memory>` 原文回溯 |
| **[`05-character-im-and-vision-card-import.md`](./flows/05-character-im-and-vision-card-import.md)** | **角色单聊 IM 系统、双轨记忆自演化与 AI 识图导卡** | Android / iOS / HarmonyOS（及 Desktop-Qt 1v1 角色与记忆） | 域 `09` | `CHARACTER_CHAT` 会话隔离与常开压缩、流式多气泡节奏拆分投递、Pinned 核心设定与 `slotKey` 关系槽位双轨防磨损记忆提取、PNG V1/V2/V3/CHARX 角色卡解码与多模态 AI 识图导卡 |
| **[`06-project-studio-worldbook-and-director.md`](./flows/06-project-studio-worldbook-and-director.md)** | **创作项目工作室、世界书 FTS 检索、信息迷雾与导演多角色调度** | Android / iOS / HarmonyOS / Desktop-Qt | 域 `10`、`11` | `CreationGroup` 演员与世界书拓扑、`< 2ms` 三层知识检索（常驻 + 关键词 1-hop + FTS4/IDF）、`DIRECTOR_ONLY` 与角色专属信息迷雾隔离、导演 Pass 1 `<call_character>` 遮罩 → 最多 3 角色隔离演绎 → Pass 2 融合 |
| **[`07-storage-sqlite-idb-and-fts-search.md`](./flows/07-storage-sqlite-idb-and-fts-search.md)** | **本地持久化存储、30 万会话分页懒加载与全文检索** | Android / iOS / HarmonyOS / Web / Desktop-Qt | 域 `12` | 热目录与冷正文物理隔离、单会话驻留与内存告警泄洪、SQLite WAL / Storage v2 / IndexedDB 单写通道与乐观并发 `revision`、Contentless FTS4 / FTS5 十六进制词元双轨分词与页外搜索精确跳转 |
| **[`08-backup-export-import-and-migration.md`](./flows/08-backup-export-import-and-migration.md)** | **全量备份 ZIP 导出/流式导入、截断包抢救、DeepSeek 一键迁移与分享导入** | Android / iOS / HarmonyOS / Web + Chrome MV3 Extension | 域 `13`、`14` | 兼容官方 `deepseek_data-*.zip` 的 Nuwa v3 / ZIP64 流式归档、中央目录缺失/截断 ZIP 抢救、四规则消息树幂等合并、同源隔离 WebView 与 MV3 扩展 192KiB 分片一键迁移、旧版 Capacitor WebView 无损升级 |
| **[`09-speech-asr-tts-and-gesture-ux.md`](./flows/09-speech-asr-tts-and-gesture-ux.md)** | **多引擎语音识别（ASR）、语音朗读（TTS）与移动端跟手手势交互** | Android / iOS / HarmonyOS / Web | 域 `15` | 云端语音 BYOK 凭据准入边界、系统原生 / OEM Binder / Sherpa-ONNX 离线流式 / 云端 16kHz WAV 识别路由、系统分句播控与云端 24kHz PCM 预取流式 TTS、极光按住说话浮层与 120Hz 跟手抽屉/下拉面板手势物理 |
| **[`10-diagnostics-portal-and-cicd-release.md`](./flows/10-diagnostics-portal-and-cicd-release.md)** | **客户端脱敏诊断上报、Portal 分发与工单系统、桌面端及全栈 CI/CD 发版** | 全五端客户端 + Portal + GitHub Actions / FTL / AGC / TestFlight | 域 `16` 及全栈基础设施 | 客户端环形日志白名单脱敏与 `NW-XXXXXX` 工单闭环、Portal MinIO ETag CAS / 分布式租约锁与两阶段发版/墓碑自愈、Desktop-Qt 双库架构、编译与签名零信任隔离发版及 300k 云端真机阶梯压测流水线 |

---

## 三、全链路隐患审计与 30 万级规模压测规范

### 发版测试手册

[0.6.1 发布前回归](./test-execution-0.6.1.md) 汇总三端测试结果，列出横竖屏切换、键盘避让和选词菜单的检查范围。

[会话固定记忆](./test-fixed-memory.md) 涵盖图文规则提炼、消息和摘要长按、三端备份恢复，以及 3,000 轮历史的实测与评分方法。

[编辑模型回复与选择搜索来源](./test-reply-search.md) 包含三端用法、自定义搜索 API 示例、备份边界和回归步骤。

[全功能测试手册](./test-manual-2026-12-20.md) 的第 25 节列出 0.6.0 三端验收步骤。设备、测试结果、修复记录和仍需补验的项目见 [0.6.0 验收记录](./test-execution-0.6.0.md)。

| 文档入口 | 定位与适用对象 | 核心内容与使用时机 |
| :--- | :--- | :--- |
| **[`flow-audit-report.md`](./flow-audit-report.md)** | **全链路流程检查与隐患审计总表**<br>*（架构师 / 各端负责人 / 安全与质量评审）* | 汇总全仓 `977` 文件逐行注释与端到端流程走查中定位的真实工程隐患（按严重度分级，精确到 `file:line`、触发机制与跨端影响面），涵盖并发锁与状态竞态、边界截断、WebView/代理安全边界、资源泄漏及跨端行为不对称清单，作为后续迭代修复与回归用例补充的权威 Backlog。 |
| **[`code-governance-audit-2026-12-20.md`](./code-governance-audit-2026-12-20.md)** | **当前代码治理与功能审计台账** | 区分已复现修复、静态风险和未完成设备验证，记录 Android/Harmony 事务边界、性能热点、压缩守卫和发布前门禁。 |
| **[`large-history.md`](./large-history.md)** | **30 万级大规模历史记录压测回归规范**<br>*（存储/检索/UI 性能优化与发版门禁验收）* | 定义 `pairs`（30 万会话 / 60 万消息）、`archive`、`array`、`rescue` 四种标准合成数据形状及 27 万角色/项目关联专项；详述 Android `com.rankchord.nuwa.scalelab` 隔离包与 R8 外部探针、Firebase Test Lab 真机矩阵、iOS 8GB→4GB 阶梯降级（含 [`ios/NuwaUITests/ScaleHistoryUITests.swift`](../ios/NuwaUITests/ScaleHistoryUITests.swift)）、鸿蒙 HDC 规模验证（见 [`harmony/scripts/scale/README.md`](../harmony/scripts/scale/README.md)）及 Web 离线压测（见 [`chat-demo/tests/manual/README.md`](../chat-demo/tests/manual/README.md)）的执行命令与 P95 指标判据。 |

---

## 四、按研发场景快速查阅指南（Quick Lookup by Engineering Task）

1. **跨端新增功能或修复协议/状态机 Bug**：
   - 第一步：打开 [`code-map/00-monorepo-overview.md`](./code-map/00-monorepo-overview.md) 第 3 节 **16 大核心业务域五端对照矩阵**，锁定 Android、iOS、HarmonyOS、Web、Desktop-Qt 五端全部对应文件。
   - 第二步：阅读对应业务域的 `flows/01..10` 流程规范，确认线级字段、事务顺序与计费安全不变量。
   - 第三步：对照 [`flow-audit-report.md`](./flow-audit-report.md) 检查相关模块是否已有已知竞态或边界注意事项，修改完成后按第 `00` 册末尾的**五端最小回归矩阵**跑通测试。
2. **新成员熟悉某一特定客户端代码库**：
   - Android → [`code-map/01-android-native.md`](./code-map/01-android-native.md)
   - iOS → [`code-map/02-ios-native.md`](./code-map/02-ios-native.md)
   - HarmonyOS NEXT → [`code-map/03-harmony-native.md`](./code-map/03-harmony-native.md)
   - Web / Capacitor → [`code-map/04-web-chat-demo.md`](./code-map/04-web-chat-demo.md)
   - Portal / Chrome 扩展 / Desktop-Qt / CI-CD → [`code-map/05-portal-extension-desktop-ci.md`](./code-map/05-portal-extension-desktop-ci.md)
3. **涉及 SQLite / IndexedDB / Storage v2、侧边栏抽屉分页、全局搜索或 ZIP 备份导入导出的改动**：
   - 必读 [`flows/07-storage-sqlite-idb-and-fts-search.md`](./flows/07-storage-sqlite-idb-and-fts-search.md)、[`flows/08-backup-export-import-and-migration.md`](./flows/08-backup-export-import-and-migration.md) 与 [`large-history.md`](./large-history.md)，确保 300,000 会话规模下冷启动耗时、内存高水位与二次导入幂等性零退化。
4. **涉及线上版本发布、商店提审或排查用户 `NW-XXXXXX` 诊断工单**：
   - 必读 [`flows/10-diagnostics-portal-and-cicd-release.md`](./flows/10-diagnostics-portal-and-cicd-release.md) 与 [`code-map/05-portal-extension-desktop-ci.md`](./code-map/05-portal-extension-desktop-ci.md)。
