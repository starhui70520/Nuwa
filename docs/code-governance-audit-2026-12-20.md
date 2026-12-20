# Nuwa 代码治理与功能审计台账

更新时间：2026-12-20

本台账只把有证据的结论标成已确认。没有设备或故障样本支持的项目保持“静态风险”，不会当作已复现缺陷。

## 一、当前工作树修改审阅

| 模块 | 修改 | 结论 | 依据 |
| --- | --- | --- | --- |
| 压缩协议 | `StreamChatParams.samplingTemperature` 只在 OpenAI 兼容请求编码，赞助压缩设为 `0.15` | 可接受 | `AiStreamClient.kt:967-975`，协议隔离测试通过 |
| 压缩守卫 | 规则目标缺少 `### 0. 硬性规则账本` 时拒绝合入 | 可接受 | `CompactionGuard.kt:63-69`，批次会捕获 `IllegalStateException` 并保留原文 |
| 规则目标识别 | 使用用户文本和附件文件名中的规则信号词 | 需关注 | `ContextCompaction.kt:538-547` 与 `CompactionAttachmentPolicy.kt:70`。普通对话提到“规则”也可能进入强制账本路径，可能增加失败率 |
| 提示词与守卫一致性 | 图片或 `excludeFromMemory` 附件不再单独触发规则账本提示 | 已修复 | `CompactionPrompt.kt` 统一调用 `ContextCompaction.requiresRuleLedger`，新增图片和排除附件回归测试 |
| 规则摘要测试 | 缺账本失败，完整账本成功 | 已覆盖 | `CompactionSafetyTest.kt` |
| 非法 `doc_types` | 不再静默丢弃原分类协议 | 已覆盖 | `CompactionSafetyTest.kt`、`CompactionPromptTest.kt` |

本轮还清理了 `LegacyWebViewCodec.kt` 中两个“条件恒真”编译告警。当前 Android benchmark 构建只剩系统窗口颜色 API 和 Java 兼容 API 的弃用提示，未发现新的 Kotlin 逻辑告警。

## 二、已复现并已修复

### 1. Harmony 历史前插导致列表整体重载

旧逻辑以绝对 index 作为行身份，前插历史页后全部旧行 index 变化，触发 `RELOAD`。这会重建可见 Markdown、图片和工具栏子树。

修复位置：

- `harmony/entry/src/main/ets/native/NativeMessageList.ets`
- `harmony/scripts/native-message-list-prepend-test.cjs`

验证结果：前插脚本输出 `ADD(index: 0, count: 1)`，旧消息 ID 保持，旧行只更新当前位置。Harmony 功能、搜索和性能脚本全部通过。

### 2. Android 元数据更新重复重建时间线

标题、目录元数据更新原本会重复执行 `TimelineProjection.build`。现已在 `ChatViewModel.commitSessionUpdate` 的 `metadataOnly` 路径复用当前时间线。相关 JVM 和真机大历史回归通过。

## 三、静态高风险项

### 已修复 Android 会话切换主线程计算

位置：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/viewmodel/ChatViewModel.kt:929`

`selectSession` 对已加载的完整会话原先同步调用 `timelineProjection.build(initialSession)`。该函数会执行可见路径遍历、上下文统计、压缩锚点构建。对于数十万消息或长分支，会造成 UI 入口线程阻塞。

已移入 `Dispatchers.Default`，使用 `loadedTimelineJob` 单飞取消，并以 `activeSessionId` 与 `ChatSession` 对象身份回写校验。新增 `TimelineProjectionTest.backgroundProjectionCannotApplyAfterSessionRevisionChanges`，新 APK 的 148 项真机 instrumentation 全通过。`commitSessionUpdate` 现也在后台构建并保留旧快照，metadataOnly 不触发重建。新 APK 的搜索跳转、时间线分页和角色工坊关键用例 6/6 通过。

### P1 Harmony 可见路径重复建图

位置：`harmony/entry/src/main/ets/native/NativeConversation.ets:276`

每次 `visibleMessages` 都扫描全量消息并新建 ID Map。100,000 条消息连续调用 100 次的脚本基准约 1.45 秒。调用分布在聊天流、压缩、导出和搜索路径。

建议：为不可变会话对象增加 `WeakMap` 路径缓存，消息分支切换和会话替换必须产生新对象。补充分支切换、流式追加、导出并发测试后，再在 Harmony 设备上验证。

### P1 Harmony 导出代际一致性

位置：`harmony/entry/src/main/ets/native/NativeChatBackup.ets:2680-2731`

导出已支持 `checkCurrent`，但单会话导出入口直接序列化传入的内存对象。流式回复尚未完成持久化时，内存正文和持久化目录可能处于不同代际。当前未复现归档损坏，属于事务设计缺口。

建议：导出开始时冻结会话修订号，等待该会话写队列清空，再以同一修订快照导出。若修订变化，立即中止并保留临时文件清理逻辑。

### P2 Android 时间线记忆键过宽

位置：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/screens/ChatScreen.kt:2252`

`staticRows` 的 `remember` 依赖完整 `timeline`。流式元数据或统计变更产生新对象时，行投影缓存可能整体失效。需要帧数据确认真实成本。

### P2 Android 长 Markdown 重复解析

当前长正文超过缓存阈值时不使用解析缓存。连续重组会重复解析同一正文。应在保持内存上限的前提下使用按消息 ID 和内容摘要的有界缓存，并用低端机内存数据验证。

## 四、事务与原子性审计结论

| 事务域 | 当前结论 |
| --- | --- |
| Android 会话写入 | `SessionPersistenceCoordinator` 统一串行化，JVM 故障恢复与压缩批次测试通过，未发现旧快照覆盖新快照的可复现证据 |
| Android 压缩合入 | `CompactionGuard` 校验会话、压缩列表、轮次快照、规则账本和正收益。异常在 `CompactionBatch` 转为失败段并保留原文 |
| Harmony 删除 | 现有删除事务结构完整，未复现重启后幽灵会话 |
| Harmony 导出 | 有临时文件和 `checkCurrent` 保护，但缺少统一内存修订快照，列为 P1 设计风险 |
| Web / Portal | 现有文档描述了单写通道和 CAS。当前本轮没有重新执行浏览器与 Portal 全量测试，不能把旧报告的全绿状态视为本轮验证 |

## 五、回归证据

- Android JVM 单元测试：513 项，0 failures，0 errors
- Android 真机隔离包：300,000 会话、600,000 消息、900,000 索引文档通过，PSS 峰值约 179.8 MiB
- Android 搜索索引并发：40 写入加 120 查询，错误数为 0
- Harmony：功能 19/19、历史搜索 25/25、性能 8/8、前插节点复用回归通过
- `git diff --check`：通过

限制：本轮未取得专门的 Android UI 帧时间采样。当前没有 Harmony 真机或模拟器，iOS 只完成代码级审阅。性能结论不得扩展为所有机型或所有平台。

## 六、发布前门禁

1. 为 Android `staticRows` 记忆键补充真实帧数据，并继续关注 Markdown 长正文重组成本。
2. 为 Harmony `visibleMessages` 缓存补充分支切换和导出并发测试，再做设备验证。
3. 为 Harmony 导出引入同一会话修订快照，补做中断、重启和导出并发故障注入。
4. 对当前未提交修改重新运行 Android JVM 测试、Harmony 脚本和 `git diff --check`。
5. 只有在拿到设备数据后，才把 P1/P2 静态风险改成已修复。
