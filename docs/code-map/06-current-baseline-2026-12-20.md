# Nuwa 当前代码地图与审计基线

更新时间：2026-12-20

本文件以当前 Git 已跟踪基线为准，供代码审计、跨端改动评审和发布前回归使用。未提交的新文件会在下一次纳入 Git 后进入统计。旧版总览中的 `997` 是历史统计口径，不能再作为当前文件范围。

## 1. 统计口径

统计命令只读取 `git ls-files`，不会把 `build`、`dist`、`node_modules`、`.gradle` 和 `.hvigor` 等生成目录计入基线。可用 [`scripts/code-map-inventory.ps1`](../../scripts/code-map-inventory.ps1) 重新生成同口径统计。

| 范围 | 已跟踪文件 | 代码或工程配置 | 其中测试/脚本测试文件 |
| --- | ---: | ---: | ---: |
| 全仓 | 1,380 | 1,139 | 249 |
| Android Native | 376 | 341 | 128 |
| iOS Native | 170 | 153 | 35 |
| HarmonyOS NEXT | 288 | 210 | 25 |
| Web / Capacitor | 362 | 306 | 32 |
| Portal | 98 | 67 | 18 |
| Extension | 7 | 7 | 1 |
| Desktop Qt | 28 | 26 | 6 |
| CI 配置 | 27 | 27 | 2 |
| 根级脚本 | 2 | 2 | 2 |

“代码或工程配置”包含源代码、测试、构建脚本、JSON/YAML/XML 配置和 CI 文件。图片、压缩包、文档及其他二进制资源仍属于已跟踪文件，但不参与代码行级审计统计。

## 2. 顶层模块边界

| 模块 | 主要入口 | 负责内容 | 持久化/网络边界 | 审计重点 |
| --- | --- | --- | --- | --- |
| Android Native | `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/MainActivity.kt`、`ChatViewModel.kt` | Compose UI、会话状态、流式回复、压缩、附件、归档 | SQLite/WAL、OkHttp、RankAI/OpenAI/Anthropic/Gemini 兼容接口 | 主线程投影、流式状态机、压缩原子提交、附件预算 |
| iOS Native | `ios/Nuwa/NuwaApp.swift`、`ios/Nuwa/Services/ChatStore.swift` | SwiftUI 对话、会话存储、迁移、语音与分享扩展 | SQLite3/App Group、URLSession、Keychain | 代码级审阅，需在可用模拟器上补跑 UI 与恢复测试 |
| HarmonyOS NEXT | `harmony/entry/src/main/ets/pages/NativeChat.ets` | ArkUI 聊天页、原生消息列表、搜索、备份、压缩 | Storage v2、Worker/NAPI、HTTP 流 | `visibleMessages` 重建、列表节点复用、导出快照一致性 |
| Web / Capacitor | `chat-demo/src/app/App.tsx`、`chat-demo/src/services/chat/store.ts` | Web 对话、IndexedDB、归档、原生宿主桥 | IndexedDB、Capacitor 原生桥、SSE | 单写通道、跨标签会话锁、流式重试与归档幂等 |
| Portal | `portal/server/index.ts`、`portal/src/main.tsx` | 诊断工单、发布资源、反馈管理 | Express、MinIO/S3、数据库适配层 | 鉴权、ETag/CAS、脱敏和错误响应一致性 |
| Extension | `extension/background.js`、`content.js`、`transfer.js` | DeepSeek 历史迁移桥接 | `postMessage` 分片传输 | 来源校验、分片边界、重放与超时清理 |
| Desktop Qt | `desktop-qt/src/main.cpp`、`NuwaCore` | 桌面对话和知识库原型 | Qt SQLite、QNetworkAccessManager、DPAPI | 事务回滚、资源释放、与移动端协议差异 |
| CI / 脚本 | `.github/workflows/`、`scripts/` | 构建、设备测试、回归驱动 | GitHub Actions、Firebase/AGC 配置 | 失败门禁是否真实阻断、测试报告是否可追溯 |

## 3. Android 关键调用链

```text
MainActivity
  -> ChatScreen
  -> ChatViewModel
     -> ContextRouting / TurnTransport / AiStreamClient
     -> ContextCompaction / CompactionBatch / CompactionGuard
     -> SessionPersistenceCoordinator
        -> ChatDatabase / HistoryStorage / HistoryIndexer / SearchIndexDatabase
     -> TimelineProjection
  -> ChatTimelineRows / LiveReplyRows
```

事务边界由 `SessionPersistenceCoordinator` 统一串行化。流式回复先更新内存快照，再在检查点提交。压缩摘要必须经过流结束、摘要正文、规则账本、乐观锁和正收益校验后才合入会话。

当前静态高风险点：

1. `ChatScreen.kt` 的 `staticRows` 记忆缓存仍以完整 `timeline` 对象作为键。流式期间时间线对象变更会使行投影重新计算，需用帧数据确认实际影响。
2. `NativeMarkdownView` 对超长正文不走解析缓存，长回复连续重组时可能重复解析。

## 4. Harmony 关键调用链

```text
NativeChat.ets
  -> NativeChatStorage / NativeSidebarHistory
  -> NativeConversation.visibleMessages
  -> NativeMessageList
  -> NativeChatClient / NativeReplyStream
  -> NativeContextCompaction / NativeCompactionRecovery
  -> NativeChatBackup / NativeHistoryExport
```

当前静态高风险点：

1. `NativeConversation.ets:visibleMessages` 每次调用都为全量消息创建 `Map`。100,000 条消息的脚本基准中，100 次调用约 1.45 秒。当前没有 Harmony 真机或模拟器可用，因此尚未改为缓存实现。
2. `NativeChatBackup` 直接读取内存行并为未加载行补读磁盘，导出前没有统一的持久化代际快照。流式更新与导出并发时存在内存状态和目录代际不一致的设计风险，暂未复现数据损坏。
3. `syncMessageList` 依赖会话对象不可变替换。任何原位修改都可能让“同一会话直接返回”的优化跳过 UI 同步，应继续保持 copy-on-write 约束并补充断言测试。

## 5. 已验证的实测基线

- Android JVM：513 项通过，0 failures，0 errors。
- Android 真机隔离包 `com.rankchord.nuwa.scalelab`：300,000 会话、600,000 消息和 900,000 索引文档通过。冷查询 174 ms，稀有搜索 P50 147 ms，热门搜索 P50 172 ms，详情 P95 14 ms，PSS 峰值约 179.8 MiB。
- Android 搜索索引并发测试：40 个写入与 120 个查询同时运行，错误数为 0。
- Harmony 脚本回归：功能 19/19、历史搜索 25/25、性能套件 8/8、前插列表节点复用回归通过。
- Harmony 1000 轮压缩统计 p99 约 1.30 ms，250 路流式输入处理 p99 约 0.28 ms，400 个 Markdown 冷章节 p99 约 0.85 ms。

未完成的实测：本轮未取得专门的 Android UI 帧时间采样，Harmony 无可用设备，iOS 仅完成代码级审阅。这些项目不能标记为性能通过。

详细证据见 [Android 与 Harmony 实测审计](C:\Users\Teni\Documents\Codex\2026-12-16\c-users-teni-documents-codex-2026\outputs\Nuwa-20261220-Android-Harmony-实测审计.md) 和 [压缩质量治理记录](../compression-quality-audit-2026-12-20.md)。

## 6. 代码治理规则

1. 跨端协议字段先在各端数据模型建立同名语义，再在网络编码层映射，禁止在 UI 层拼接协议 JSON。
2. 任何持久化写入必须经过单写入口，先生成不可变快照，再执行存储写入和确认。失败时保留旧快照，不能以部分字段覆盖现有会话。
3. 流式回复、压缩和导入都要有明确的 `pending -> committed` 或 `pending -> rejected` 状态。异常退出、取消和重启恢复必须落到可判定终态。
4. 长列表优化必须以稳定 ID 作为节点身份，绝对 index 只作为当前位置，禁止用 index 作为持久化或 UI key。
5. 任何性能结论都要同时保留设备、数据量、P50/P95/P99、PSS 或堆上限和测试包名。没有实测证据的内容只能标为静态风险。
6. 未提交工作树中的修改必须先跑 `git diff --check`、相关 JVM 测试和平台脚本，再进入发布分支。

## 7. 当前审计结论

当前代码可以继续进行功能回归，但不能把“全仓已审计”和“移动端 UI 性能已验收”作为完成状态。压缩治理改动已通过 JVM 测试，规则账本缺失会被拒绝并保留原文。Android 会话切换与 `commitSessionUpdate` 流式投影均已异步化，下一批治理优先级为 Harmony 可见路径重复构建、导出快照代际一致性和 Android `staticRows` 帧数据。
