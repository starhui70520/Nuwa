# 大规模历史记录的回归方法

用于核查搜索是否漏项、是否打开正确的消息、进程重启后是否能恢复，以及低内存下的实际等待时间。所有夹具均由项目代码生成。不要把用户备份、登录凭据、抓包或设备原始日志提交到仓库。

## 数据形状与判定

| 名称 | 会话数 | 消息数 | 主要检查 |
| --- | ---: | ---: | --- |
| `pairs` | 300,000 | 600,000 | 每个会话一问一答。正文定位、跨页同时间戳、持久化、密集索引 |
| `archive` | 300,000 | 300,000 | 3,000 个会话各 100 条消息，其余会话只有目录。稀疏正文、目录和长会话打开 |
| `array` | 300,000 | 600,000 | 旧式 JSON 数组、导入校验、二次导入 |
| `rescue` | 300,000 | 600,000 | 中央目录不可用的可恢复归档、完整记录校验、二次导入 |

以上是 Android 夹具。iOS、鸿蒙和 Web 的等价构造及差异见下文。一个会话、一条消息和一轮对话计数不同。索引文档数包括标题。归档大小、内存、会话目录长度都不能直接换算成模型输入 token 数。

- 目录按置顶、时间和 ID 稳定排序。Android 单页最多 256 条。全量目录回归检查正反各 1,172 页、300,000 个唯一 ID、17 个置顶和每条标题。如最后一页只有 224 条，向前翻仍须回到正确位置。
- 常规计时在三个固定位置轮换。额外的分散抽样使用固定种子，分层选取不重复的正文编号，避免一个编号成为另一编号的十进制前缀。稀疏库只选实际有正文的会话。每次检查摘要命中、会话 ID、分支上的回复 ID 和消息内容。
- 高频词只展示前 60 个会话。还要检查一、二、三个汉字的查询，连续改词后只能显示最后一个查询的结果。两类确定无匹配的标点和中英数字相邻查询须正常结束，且对测试夹具的正文回读为零。
- 一轮 UI 回归要打开抽屉、前后翻页、回到最新、查标题和正文、跳到指定回答。三次独立窗口要分别检查，不能只保留最快一次。设备的自动化进程退出、界面断言、计时缺失都需要单独记录。
- 同长度的大正文并发测试在写事务尚未提交时确认读者拿到已提交版本，随后检查 40 读、36 写及零次正文混合。另读回超过 CursorWindow 的 Unicode 正文。
- 导出和恢复分开计时。完整性通过须验证条目、消息数量及父子关系。旧备份重复导入须跳过 300,000 个会话、零修改。遇到损坏索引或 CRC 错误时不可用部分导入冒充完整恢复。

## Android 模拟器

在单独的 PowerShell 会话中，从 `android-native` 目录运行。需要 JDK 21、Android SDK 36、可用的 Gradle 依赖、Python 3.10+ 和 PATH 中的 adb。选择一个独立的、名称以 Nuwa 开头的测试 AVD，先用 `adb devices` 和 `adb -s <serial> emu avd name` 核对设备。以下示例的名称、端口、内存与 CPU 上限应与测试设备对应。

```powershell
$env:NUWA_APPLICATION_ID = 'com.rankchord.nuwa.scalelab'
$env:NUWA_APP_LABEL = 'Nuwa scale test'
$env:NUWA_SCALE_PROFILE = 'true'
$Serial = 'emulator-5554'
$Avd = 'NuwaHistoryLab'
.\gradlew.bat :app:testDebugUnitTest :app:assembleBenchmark :app:assembleBenchmarkAndroidTest
adb -s $Serial install -r -t app/build/outputs/apk/benchmark/app-benchmark.apk
adb -s $Serial install -r -t app/build/outputs/apk/androidTest/benchmark/app-benchmark-androidTest.apk
python scripts/verify-history.py --serial $Serial --avd $Avd --shape pairs --max-ram-mib 2048 --max-cores 2 --seed --result "$env:TEMP/nuwa-pairs-new.json"
python scripts/verify-history.py --serial $Serial --avd $Avd --shape pairs --max-ram-mib 2048 --max-cores 2 --samples 100 --result "$env:TEMP/nuwa-pairs-reopen.json"
```

`--seed` 会重建 **scalelab 隔离包** 的合成聊天和索引数据库。无此参数时重用现有夹具，仍启动新的 instrumentation 进程。切换数据形状时需重新建库或换一台专用设备。结果路径不能已存在。可加 `--scroll` 核验拖动、底部分页和每个窗口内的操作顺序。失败时只把已采集的计数器、失败阶段和异常类型写入同名加 `.failed.json` 的文件。失败样本保留，不计入通过数。隔离包在 [清单](../android-native/app/src/scaleLab/AndroidManifest.xml) 中关闭联网、备份和大堆，测试签名与正式发行分开。不要把该包当成正式安装包。

如要检查经过 R8 的应用，保留已建好的 `pairs` 数据，使用外部探针。此阶段不会执行 AndroidJUnitRunner。探针核对前台窗口、搜索结果、实际打开的问答、进程连续性和系统提供的帧统计。可通过 `--first-session 149994` 指定要复验的合成会话编号，随后按降序检查。`step` 标明失败阶段，`emptyDumps` 是未读到界面快照的次数。空快照不能用于验证，脚本不会复用先前的界面。

```powershell
.\gradlew.bat :app:assembleRelease
adb -s $Serial install -r -t app/build/outputs/apk/release/app-release.apk
python scripts/probe-history.py --serial $Serial --avd $Avd --repeats 10 --result "$env:TEMP/nuwa-pairs-r8.json"
```

`benchmark` 是非调试、未混淆的测试变体。`release` 才经过 R8。对比时保持系统版本、AVD、数据、编译状态与宿主负载相同。低内存分档要读取实际 MemTotal、CPU 数、进程堆上限和 `isLowRamDevice`。仅改模拟器配置文件、发出 trim 信号或限制虚拟机堆大小都不足以证明低端真机稳定。

### 角色和项目专项

另用一套全新、没有角色、项目和个人数据的隔离安装。首次构造 `pairs` 时加 `--studio`。该选项只接受 `--seed --shape pairs`。普通分页与回复跳转验证完成后增加 27 万条关联，其中两个项目各含 224,000 和 16,000 条会话，另有 30,000 条角色单聊和 30,000 条普通聊天。全局搜索应能在三类会话中找到页外内容。角色卡直接打开最近的独立单聊。核对真实界面里的项目翻页、返回和选中后的回答。收起项目后再按旧 ID 打开已经移出窗口的章节和角色单聊，检查项目与角色归属。对于已不存在的 ID，确认草稿仍在、会话数量不变且没有启动发送。

普通分页最多 256 条，每个展开项目每页 48 条，同时最多展开四个项目。继续展开时收起最早展开的项目，记录仍保存在本地。一个项目或角色超过 1,024 条关联时，第一次读取会按需建时间索引。将该次耗时与后续翻页分开报告。合成用例只校验分页、身份和内容，不调用模型。

```powershell
python scripts/verify-history.py --serial $Serial --avd $Avd --shape pairs --samples 100 --seed --studio --result "$env:TEMP/nuwa-projects.json"
$Target = 'com.rankchord.nuwa.nativeapp.StudioHistoryScaleTest'
$Runner = 'com.rankchord.nuwa.scalelab.test/androidx.test.runner.AndroidJUnitRunner'
adb -s $Serial shell am instrument -w -r -e class $Target -e studioScale check $Runner
adb -s $Serial shell am instrument -w -r -e class $Target -e studioScale ui $Runner
```

专项结束后可在这套一次性安装上运行 `adb -s $Serial shell am instrument -w -r -e class $Target -e studioScale cleanup -e fixture pairs-300000 $Runner`。**此命令会删除隔离包内合成的 3 万条角色单聊，再清空其余 27 万条聊天。** 重开数据库后核对未丢失的两个项目、零会话、零关联、零索引和空清理队列。此操作不会自动用于其他测试。更换普通、项目或备份场景请使用独立安装。单独运行测试时确认目标方法已执行，不能只看退出码或被跳过的用例。

### 抽屉滚动与帧时间

在已有普通夹具的隔离安装上执行，按实际数据选择 `pairs` 或 `archive`。

```powershell
$ScrollTest = 'com.rankchord.nuwa.nativeapp.LargeHistoryDrawerScrollTest'
$Runner = 'com.rankchord.nuwa.scalelab.test/androidx.test.runner.AndroidJUnitRunner'
adb -s $Serial shell am instrument -w -r -e class $ScrollTest -e phase uiScroll -e sessions 300000 -e shape pairs -e uiRepeats 3 $Runner
```

每个窗口先翻页再回到最新页，向后连续拖动四次，再反向四次并校正顶部。核对首行移出后回到原处、页内 ID 没有变化、未误选会话，随后搜索并打开正确的回答。拖动期间不轮询无障碍树。查看 `uiScroll` 和按帧时间戳分段的 `uiPhase`，两个滚动方向都要有样本。没有采到帧的环节会标为不可用。窗口级指标覆盖搜索、等待、列表和跳转，不代表滚动期间的帧率。手势由测试在前台窗口内分发，未覆盖硬件输入延迟。

加上 `-e uiBottomPage true` 可到达第 256 条，点击末行下方的翻页按钮，比较第二页的全部 ID，再回到最新页核对首条位置。Test Lab 的 `android-scroll` 模式使用非调试构建，执行上述三轮滚动和页底边界回归，分别保留两个方向的帧分布、回调丢失数量和页底操作时长。首行在超时前未出现时，记录 `uiPageUnavailable`，其中 `observedIndex` 为测试能读到的首个合成标题在当前页的下标，-1 表示其他页，-2 表示未读到标题。普通翻页会记录目录状态就绪的 `modelMs` 和界面可见的 `visibleMs`，两者均从点击前开始计时。

### 额外检查

- 小屏软键盘回归在已建好的普通夹具上给 `LargeHistoryUiTest` 传入 `-e phase ui -e sessions 300000 -e shape archive -e uiRepeats 3 -e imeProbe true`。仅用没有真实账号、初始弹窗和锁屏遮挡的独立测试机。先核对输入法真正可见，再看输入框是否被重复向上推。
- `DatabaseRetentionDeviceTest` 仅给临时数据库写入受损内容。两次打开均须失败且文件字节不变。聊天主库、角色知识库使用应用自己的错误处理器，独立搜索索引可重建。保留文件不保证其内容可修复。
- `HistoryCleanupPagingDeviceTest` 与 `StudioHistoryDeviceTest` 覆盖跨页删除回滚、提交后重启、写队列屏障、导入同 ID 会话、项目遮挡首页和全局关闭压缩。删除最后一位指定角色时保留失效的 ID，用户可在项目设置中重新选择或明确开放全部角色。不会因此自动使用其他角色。

## Firebase Test Lab

从仓库根目录运行。用当前测试分支和有权触发工作流的账号，云端使用已有的测试项目配置。若其他分支尚未合入这些工作流，需要指定含本次更改的 ref。

```powershell
$Branch = git branch --show-current
python .github/scripts/test_firebase_metrics.py
gh workflow run firebase-test-lab.yml --ref $Branch -f run_mode=android-profile -f timeout=45m
```

| 工作流模式 | 核查点 |
| --- | --- |
| `android-scale` | Android 多系统版本、两种数据形状和可见内容 |
| `android-compat` | 较旧 API、低堆设备和平板布局 |
| `android-profile` | 六组非调试真机、分散命中、全目录、三次 UI、帧采样和并发读写，pairs 额外验证 27 万关联 |
| `android-backup` | 三组设备建库、导出、校验、恢复和再次逐条检查 |
| `android-recovery` | 五组设备、旧数组和受损目录恢复、重复导入 |
| `staged-downgrade` | iOS 旗舰机与 SE 3 的分档测试，含 30 万目录、两个数据形状、冷重开、长会话及 UI 性能 |
| `single-device` | 同一组 iOS 用例在指定机型和系统上单独复跑 |
| `android-diagnostics`、`ios-diagnostics`、`ios-recollect` | 凭同分支 job ID 复核工件。诊断成功不代表设备用例通过 |

设备矩阵和校验逻辑见 [Android 收集器](../.github/scripts/firebase-history.py)、[iOS 收集器](../.github/scripts/firebase-ios-metrics.py) 以及 [工作流](../.github/workflows/firebase-test-lab.yml)。保存每次运行的提交、设备、系统、构建类型、数据形状和重试次数。排队超时应检查设备 XML 和阶段计数。没有完整证据时保留未通过状态。

## 鸿蒙、iOS 与 Web

- 鸿蒙按照 [隔离构建及 HDC 操作](../harmony/scripts/scale/README.md) 复测。宿主脚本与模拟器结果分开。分别验证 3,000 个长会话、30 万目录和 30 万实际会话文件，记录首批可点击、全部命中、取消后重搜、提交中断及重开。配置值低于模拟器支持范围时，读取设备实际内存决定样本是否有效。
- iOS 的 [磁盘测试](../ios/NuwaUITests/ScaleHistoryUITests.swift) 校验首次建库和退出重开，分别测量标题、正文和打开的实际会话。`ready_ms` 含测试数据校验，比较目录实现时用 `catalog_read_decode_ms`。另有 [长会话 UI 测试](../ios/NuwaUITests/StressTests.swift)，用 5 万会话、1,200/600 轮双会话执行切换、滚动及内存测量，不能将它的 CPU 和内存值写在 30 万库名下。
- Web 使用 [浏览器离线脚本](../chat-demo/tests/manual/README.md)，记录 IndexedDB 真实落盘和重开。区分首次可操作时间、整库扫描结束时间与无匹配确认时间。V8 堆限制不等同于设备物理内存。

## 指标解释

Android 的 `coldMs` 从创建 ChatViewModel 到首批历史可读，`readyMs` 包括测试窗口可操作前的等待。`spread` 和 `rare` 含输入防抖，`spreadDetail` 和 `detail` 停在状态与时间线准备好时。`uiJump.visibleMs` 等到界面目标实际可见。独立 R8 的 `launchMs` 是 `am start -S -W` 的系统启动统计。各阶段起点不同，不应相加或横向互换。

P95 使用每一轮的原始样本排位。汇总多台设备只列各设备的分布，避免将多个 P95 再平均成所谓全局 P95。`heapHighKiB` 是已采样的 Java 堆高水位，`pssKiB` 是取样时刻的 PSS，帧指标来自应用活动窗口或系统 gfxinfo。没有采到帧不能解释为零卡顿。
