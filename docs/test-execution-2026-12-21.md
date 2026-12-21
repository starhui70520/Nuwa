# 0.5.1 测试执行记录

执行日期为 2026-12-21。版本标签为 `v0.5.1`，提交为 `c08ddf2`。本记录只登记已经执行并有证据的项目，未执行项目标记为环境阻断或待执行。

## Web 与压缩链路

| 项目 | 命令或入口 | 结果 | 证据 |
| --- | --- | --- | --- |
| Web 单元与集成测试 | `cd chat-demo && npm test` | 212/212 通过 | 终端输出，包含格式指纹拒绝、附件 Token 预算、自动标题、Markdown 导出、归档和事务用例 |
| TypeScript | `npm run type` | 通过 | `tsc -p tsconfig.json` |
| Lint | `npm run lint` | 0 warning，0 error | oxlint，183 个源文件 |
| 压缩长链路 | 1000 轮，100 个 10 轮批次 | 1000/1000 轮通过 | `C:/Users/Teni/AppData/Local/Temp/nuwa-compaction-stress-native-v2/report.json` |

### 压缩长链路指标

- 模型：`gpt-6.1-terra`
- 最少单轮字符：12,154
- 总输入字符：12,166,566
- 成功批次：100
- 失败批次：0
- 格式失败：0
- 长期记忆锚点失败：0
- API 错误：0
- 平均批次延迟：56,880.4 ms
- 最大批次延迟：119,760 ms

`gpt-6-luna` 的前置尝试因接口 `429 model_cooldown` 停止，不能计入本次通过数量。

## Android

| 项目 | 命令或入口 | 结果 | 证据 |
| --- | --- | --- | --- |
| Android JVM 全量 | `./gradlew :app:testDebugUnitTest --no-daemon` | 515/515 通过 | `app/build/test-results/testDebugUnitTest/` |
| HarmonyOS 宿主脚本 | `node --test scripts/*-test.cjs` | 333/333 通过 | `harmony/scripts/` |
| HarmonyOS 性能基准 | `node scripts/perf-stress-test.mjs` | 8/8 通过 | 32K 统计 P99 1.24 ms，归档探测 8.28 ms，规则保留 P99 2.374 ms |
| 持久化专项重跑 | `--tests '*SessionPersistenceCoordinatorTest*' --rerun-tasks` | 16/16 通过 | `app/build/test-results/testDebugUnitTest/` |
| 0.5.1 构建 | `NUWA_VERSION_NAME=0.5.1 NUWA_VERSION_CODE=50001 :app:assembleDebug` | 通过 | APK manifest 为 `0.5.1 (50001)` |
| USB 真机安装 | `TYH212U / Android 11` | 成功 | 包 `com.rankchord.nuwa.nativedebug` 已安装并启动 |
| 启动后内存 | `dumpsys meminfo` | PSS 约 108 MB | 进程无新增 `data_app_crash` 记录 |

## 已知阻断

### 低端 Android 真机重测

0.5.1 的低端机测试包尚未完成 instrumentation 安装和全量执行。设备曾处于锁屏状态并触发 `INSTALL_FAILED_USER_RESTRICTED`，随后主应用安装成功，但测试 APK 仍需要设备解锁后再安装。必须重新执行以下项目：

- 10 万和 30 万会话导入
- 冷启动和详情加载
- 中文、英文和符号搜索
- 高速连续滚动和返回恢复
- 后台刷盘、锁屏和强杀恢复
- PSS、Java heap、Native heap、帧耗时、掉帧、ANR 和 SearchJournal backlog

### Android AVD

`NuwaStress_T3_Extreme` 1.5 GB AVD 启动时 Emulator 进程退出，错误码 `-1073741515`。本机 Qt 搜索路径已补齐，仍未获得可用 emulator serial。该项属于测试环境阻断，不能写成应用测试通过。

## 执行后续

1. 设备解锁并保持屏幕常亮后安装 `app-debug-androidTest.apk`。
2. 运行 `connectedDebugAndroidTest` 中的 `LargeHistory*Test`、`Search*Test`、`HistoryLifecycleScaleTest`、`ProcessRecoveryDeviceTest` 和 `DurabilityEmulatorTest`。
3. 保存 instrumentation XML、logcat、`dumpsys meminfo`、帧采样和数据库一致性报告。
4. 用本手册第 24 节的用例编号回填结果，不使用历史报告替代本次结果。
