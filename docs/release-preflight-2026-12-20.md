# Nuwa 发版前检查报告

检查日期为 2026-12-20。检查针对当前工作树完成，未提交、未回退既有改动。

## 门禁结论

| 范围 | 结果 | 证据 |
| --- | --- | --- |
| Web chat-demo | 通过 | `pnpm type`、`pnpm lint`、`pnpm test`、`pnpm build` 全部通过。测试 209 项，构建产物生成成功。 |
| Release Portal | 通过 | `pnpm typecheck`、`pnpm test`、`pnpm build` 全部通过。测试 119 项。 |
| Android JVM | 通过 | `:app:testDebugUnitTest` 通过，JUnit XML 汇总 511 项，失败 0，错误 0。Gradle 报告 BUILD SUCCESSFUL。 |
| Android Release | 通过构建 | 使用 `NUWA_APPLICATION_ID=com.rankchord.nuwa` 执行 `:app:assembleRelease`，生成 `app-release-unsigned.apk`。包名为 `com.rankchord.nuwa`，版本为 `0.4.2`，versionCode 为 `40002`，minSdk 为 26，targetSdk 为 36。SHA-256 为 `2886DBBFEA1812BDA1CBF75F428B28D700818A2C03FF2CD5C7A9DB6DF47D14D6`。 |
| HarmonyOS 逻辑与性能脚本 | 通过 | review 8 项、history search 25 项、functional logic 19 项、prepend 回归、governance 97 项、remediation 6 项、compaction recovery 16 项，以及性能套件 8/8 通过。 |
| HarmonyOS HAP | 阻塞 | hvigor 已启动，CMake FetchContent 阶段因 Windows 260 字符路径限制导致 libavif 失败。未发现 ArkTS 测试回归失败。 |
| iOS | 环境阻塞 | `scripts/ci/ios-simulator-tests.sh` 已通过 `bash -n`。当前环境没有 macOS 与 Xcode，无法启动模拟器和编译。 |
| Desktop Qt | 环境阻塞 | 现有 `NuwaPCTests.exe` 启动时返回 `0xC0000135`，属于运行时 DLL 缺失。CTest 配置显示 0 个注册测试。 |
| 设备安装与真机验收 | 数据套件通过 | 已连接 `192.168.3.3:39965`。调试签名的 `com.rankchord.nuwa` `0.4.2` 已安装并启动，真实设备直接运行 14 组数据恢复、导入导出、附件保留、搜索日志和旧版迁移套件，共 97/97 通过。当前仍是清空数据后的登录页，没有长会话可用于滚动帧率采样，也没有同签名生产 APK 覆盖升级证据。 |
| 差异卫生 | 通过 | `git diff --check` 通过。 |

## 0.4.0 数据保留审计

**结论：同包、同签名覆盖升级没有发现会删除现有会话正文、工坊数据或附件的路径。当前本地 Release 产物仍未签名，因此同签名 `install -r` 还必须在 CI 完成。**

- 主库、工坊库、附件目录和设置文件名在 `v0.4.0` 与当前版本之间保持不变。
- Android 主 SQLite schema 仍为 v3，升级只执行建表、补列和索引操作。搜索库属于可重建的派生数据，升级时可能重建其索引表，但不会清空会话正文或附件。
- 搜索库升级到 v4 后异步回填，期间只影响搜索覆盖率，不影响正文存储。
- 旧版 WebView 迁移现在采用严格解码。可重试的坏消息或坏归档进入重试集合，重复 ID 等永久冲突保留源并跳过，源文件始终保持原样。
- Android 备份策略已恢复为备份用户数据并排除 `nuwa_native_secrets_v2.xml`。此前 `allowBackup=false` 和全域排除规则会导致换机恢复丢失历史，已在当前工作树修复。

## 已确认的构建链问题

Windows 下 pnpm junction 依赖布局会让 Rspack 2.0.2 无法解析 `react` 和 `react/jsx-runtime`。重新执行同一锁文件的依赖安装并使用 hoisted node linker 后，Web 类型检查、Lint、209 项测试和生产构建全部通过。该现象更像本机构建链兼容性问题，Linux CI 应继续使用标准 pnpm 安装并单独保留一次构建验证。

## Android 构建警告

生产包和 JVM 测试均通过。编译仅剩 Android Java API 弃用提示，位置在 `NuwaPullDownSheetDialog.kt` 的系统栏颜色设置，以及 `InAppBrowserHelper.java` 的 Java API 提示。它们没有阻断当前构建，建议在下一个维护周期迁移到 WindowInsets 和新版 API。

## 本轮 Android 发版阻断修复

- 自更新下载前增加未知来源安装能力检查。没有系统授权时立即失败，不消耗下载流量，并返回引导系统设置的错误信息。
- 移除 `android:largeHeap="true"`。缩略图缓存和解码并发按 `ActivityManager` 的低内存标记与 `memoryClass` 分级，低内存设备预算为 4 MiB 和 2 路解码，内存压力回调会进一步收缩到四分之一或清空。
- 生命周期刷盘增加 `waitOnCaller`。主线程生命周期只启动后台检查点，非 UI 调用才按原有超时等待，避免退后台和销毁页面时阻塞渲染线程。
- 新增 `AndroidResourcePolicyTest` 三项回归测试，验证低内存预算、分级预算和未知来源权限判定。

## 发版阻断项

1. Android 产物当前为未签名 APK，需要使用正式签名配置生成可分发包，并用同一签名执行一次 `adb install -r` 覆盖升级校验。
2. HarmonyOS HAP 需要在较短 checkout 路径、启用 Windows 长路径，或使用 Linux 构建机重跑。
3. Desktop Qt 需要补齐运行时 DLL 环境后再执行测试程序，并将测试注册到 CTest。
4. iOS 需要 macOS/Xcode CI 完成一次真实编译与模拟器回归。
5. 当前工作树仍有用户和审计产生的未提交改动，发布前必须完成审阅、提交和 tag 校验。
6. 设备级数据套件已在恢复 Flyme 安装白名单后通过。Gradle 自动安装仍可能被系统白名单拦截，复测时可使用同一设备白名单或直接执行已安装测试包的 `am instrument`。

## 仍需关注的静态风险

- Android `ChatViewModel.selectSession` 在调用线程同步创建长会话 `TimelineProjection`，主线程触发时可能造成列表滚动掉帧。
- Android `ChatScreen` 的 `staticRows` 记忆键包含完整 timeline，流式回复期间可能重复生成行投影。
- Android Manifest 已移除 `file://` 导入入口，仅保留 Storage Access Framework 的 `content://`。这是安全收紧，不会删除已有数据，但使用旧文件管理器直接发送 `file://` 的导入流程需要在发布冒烟中确认并给出改用系统文件选择器的提示。
- HarmonyOS `NativeConversation.ets` 的 `visibleMessages` 每次读取都会重建完整 ID 映射，十万级消息下仍有优化空间。
- HarmonyOS 导出路径需要在一个冻结修订快照内完成目录、正文和附件读取，当前代码审计仍建议补一条并发修改故障注入测试。

## 建议的放行顺序

先在 CI 或短路径工作区完成 HarmonyOS HAP、iOS 和 Desktop Qt 三个平台门禁。随后生成 Android 签名包，安装到目标设备完成冒烟和长会话操作，最后整理当前工作树并运行版本脚本、tag 校验和全量门禁。
