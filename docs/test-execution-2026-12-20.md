# Android / HarmonyOS 全量回归记录（2026-12-20）

## 已完成

### Android JVM

- 工具链：JDK 21.0.13，Gradle `:app:testDebugUnitTest`
- 结果：513 项测试，0 失败，0 错误
- 最终复核再次执行通过，`BUILD SUCCESSFUL in 25s`
- 首轮暴露的性能失败在 `BugfixStressPerfTest.stress_archiveMagicProbeAndTruncatedZipSalvage_throughput`
  - 5,000 次真实文件探测约 3,069 ms，功能结果正确
  - 根因是同一批文件被反复打开，低端设备上会放大 IO 和掉帧
  - `ArchiveFormat` 已加入 32 项有界缓存，键包含绝对路径、长度和修改时间，空文件不缓存
  - 修复后同一基准为 458.61 ms，截断 ZIP 抢救仍为 290/300，P50 23.21 ms，P99 52.13 ms

### Android 真机（Meizu 21 Note，Android 16，`192.168.3.3:38953`）

- 使用同一源码的 `com.rankchord.nuwa.scalelab` 变体，避免系统拒绝默认 `nativedebug` 包安装
- 一次未清理历史状态的 149 项 instrumentation 暴露了 5 项表面失败
  - `CharacterStudioStressEmulatorTest` 的 310 条不可变记忆计数为 368
  - 两项 `SearchJumpUiEmulatorTest` 找不到侧边栏按钮
  - 两项 `TimelinePagingDeviceTest` 未得到 Compose 时间线首帧
- 已确认并修复第一项真实逻辑缺陷
  - `KnowledgeDatabase.upsertMemoryInTx` 用原始槽名比较已规范化槽名
  - `伪装身份`、`阵营立场` 等别名每次更新都会把旧状态降级为普通记忆，造成 58 条泄漏行
  - 现在统一比较 canonical `cleanSlot`
  - 真机重跑 `CharacterStudioStressEmulatorTest`，2/2 通过
- `CharacterStudioStressEmulatorTest` 的断言同步改为通过 `MemorySlotPolicy.matches` 校验别名，符合生产存储的规范化契约
- 两项搜索 UI 失败的截图显示设备当时停在魅族锁屏/AOD，解锁后 `SearchJumpUiEmulatorTest` 通过 2/2
- 两项时间线失败发生在相同锁屏状态下，保持屏幕唤醒后 `TimelinePagingDeviceTest` 通过 2/2
- 清空专用 `scalelab` 应用数据并保持屏幕常亮后，完整 instrumentation 最终通过 148/148，0 失败，0 ignored
- 设备最终回归日志：`%TEMP%\\nuwa-instrument-clean.log`，Instrumentation runner 报告 `148 tests, 0 failed, 0 ignored`
- 回归过程中保留了一个真实修复：`KnowledgeDatabase.upsertMemoryInTx` 统一比较规范化槽名，避免角色记忆槽别名更新产生泄漏行
- `CharacterStudioStressEmulatorTest` 的断言同步改为通过 `MemorySlotPolicy.matches` 校验别名，符合生产存储的规范化契约
- 148 项中包含若干需要显式规模实验参数的用例，它们按测试设计以 assumption skip 结束，不计入失败
- 已将已加载会话切换时的 TimelineProjection.build 从调用线程移到 Dispatchers.Default，并以会话 ID 与对象身份校验结果世代；新增回归测试覆盖同 ID 新 revision 不得覆盖当前会话
- 第一版异步时间线 APK 的完整 instrumentation 为 148/148，0 失败，0 ignored
- 进一步将 commitSessionUpdate 的非 metadata 时间线构建移到后台，保留旧快照并加入同一世代校验；第二版 APK 的关键真机用例 6/6 通过（搜索跳转、时间线分页、角色工坊）
- 第二阶段 Release 构建、lintDebug 和 R8 均通过

### HarmonyOS 离线回归

- 24 个 `harmony/scripts/*-test.cjs` 全部退出码 0
- `perf-stress-test.mjs` 通过 8/8 基准
  - 1,000 轮上下文统计 P50 1.16 ms，P99 2.15 ms
  - ToolTimeline SSE P99 0.55 ms
  - 10,000 次归档探测 14.05 ms
  - 压缩附件投影 P99 0.513 ms
  - 角色工坊检索 P99 0.951 ms

## 构建环境备注

- 鸿蒙 HAP 的 CMake 原生阶段在原始深路径下触发 Windows 260 字符限制
- 使用短路径副本后原生 CMake 阶段通过，资源编译阶段被 SDK 的 `libimage_transcoder_shared.dll` 依赖加载错误 126 阻断
- 该阻断来自本机 Harmony SDK 运行时依赖，未修改项目源码规避

### Android 真机 300,000 会话规模验证

- 设备：Meizu 21 Note，Android 16，8 核，RAM 15,233 MiB，应用最大堆 256 MiB
- 测试：`LargeHistoryDeviceTest`，`sessions=300000`，`shape=pairs`，`phase=all`，关闭 UI 依赖，启用原子读写与近似命中校验
- 结果：1/1 通过，0 失败，0 ignored
- 造数：300,000 会话、600,000 消息、900,000 索引文档，数据库约 430 MiB；写入耗时 106.3 s
- 冷加载：可见 256 条，初始化 41 ms，冷查询 174 ms
- 检索：稀有词 P50 147 ms、P95 169 ms；热门词 P50 172 ms、P95 179 ms；详情读取 P95 14 ms
- 分页：双向 18–27 ms；标题与正文近似未命中均为 0 次行读取；索引覆盖完整且无 backlog
- 原子性：36 次写入、40 次读取、15 路并发，`mixed=0`，WAL 快照通过；Unicode payload 校验通过
- 内存：堆峰值 11,525 KiB，进程 PSS 峰值 179,791 KiB，未发生 OOM、ANR 或进程重启

### Android 发版构建与静态检查

- `:app:assembleDebug`：通过
- `:app:assembleRelease`：通过，产物为 `app-release-unsigned.apk`
- 异步时间线改动后的 Release 增量构建再次通过，R8 与资源压缩完成
- `:app:lintDebug`：通过。使用正确转义的本机 `local.properties` 临时验证，源码检查剩余 81 条 warning、2 条 hint，无 error
- 异步时间线改动后的增量 :app:lintDebug 再次通过，未新增 error
- 主要 warning 属于依赖版本建议、旧 Compose Modifier 参数顺序、系统 Exif API 兼容性提示和同步迁移刷盘策略，未作为本次回归阻断项
- 离线脚本复跑：24/24 PASS，逐个脚本 90 秒超时保护下均正常退出；未发现脚本阻塞或假通过。
- 性能基准复跑：8/8 PASS。最新结果为 32K 长会话统计 P99 2.15 ms、ToolTimeline SSE P99 0.55 ms、归档探测 10,000 次 14.05 ms、压缩规则保留 P99 0.546 ms、角色工坊检索 P99 0.972 ms。
