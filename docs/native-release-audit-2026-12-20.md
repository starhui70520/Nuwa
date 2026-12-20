# iOS 与 Android 发版审查

本报告针对当前工作树的原生客户端，目标是确认能否进入正式发版流程。代码审查和可运行的本机构建已经完成，iOS 真机与模拟器部分仍需 macOS CI 完成。

## Android

### 已验证

- `testDebugUnitTest` 通过 511 项，失败 0，错误 0，包含权限能力、低内存资源预算、非阻塞后台刷盘和严格旧版迁移回归测试。
- `assembleRelease` 通过，R8、资源压缩和 Release Manifest 处理均完成。
- APK 元数据为 `com.rankchord.nuwa`、`0.4.2`、versionCode `40002`、minSdk 26、targetSdk 36。
- 关键压缩、协议隔离、恢复和历史搜索单元测试保持通过。
- 已移除 `android:largeHeap="true"`，缩略图缓存和并发解码改为按内存等级动态预算，低内存设备最低为 4 MiB 与 2 路解码。
- 自更新仍保留 `REQUEST_INSTALL_PACKAGES`，但 `AppUpdateService` 在下载前检查 `canRequestPackageInstalls()`，未授权时不发起网络下载并返回明确的系统设置提示。
- Activity `onPause`、`onStop` 与 ViewModel `onCleared` 的生命周期刷盘在主线程只提交后台检查点，不再通过 `runBlocking` 等待 SQLite 或 fsync；非 UI 调用仍保留阻塞等待语义。
- 已连接目标设备 `192.168.3.3:39965`（Meizu 21 Note）。按用户确认卸载旧签名包后，当前源码的调试签名 `com.rankchord.nuwa` 已成功安装，版本 `0.4.2`、versionCode `40002`。
- 已完成启动、退后台、强制停止后重启冒烟，没有发现 `FATAL EXCEPTION`、`OutOfMemoryError` 或 `SQLiteException`。启动页显示登录入口，清空数据后没有可用聊天列表，因此本轮帧率数据不代表长会话滚动场景。
- 启动后进程 PSS 约 184 MiB，包含 Android 图形缓冲区和初始登录页资源。该数值不能替代低端机长会话压力测试。
- 设备安装白名单恢复后，直接在 `192.168.3.3:39965` 上运行 14 组数据恢复、导入导出、附件保留、搜索日志和旧版迁移套件，共 **97/97 通过**。其中 `LegacySessionRecoveryTest` **6/6 通过**，覆盖坏 GZIP、损坏消息、重复 ID、删除冲突和取消恢复。

### 0.4.0 数据兼容性审计

**结论：在正式包名不变、使用同签名覆盖安装的前提下，当前没有发现会删除 0.4.0 会话正文、工坊数据或附件的升级路径。换机恢复风险也已修复，剩余发布门禁是签名包和同签名 `install -r` 实测。**

- `v0.4.0` 与当前版本沿用同一正式包名、`nuwa_native_preview.db`、`nuwa_knowledge.db`、`nuwa_attachments` 目录和账号偏好文件。两个主库仍为 schema version 3，升级逻辑只建表、补列和补索引，没有删除正文表或附件目录。
- `ChatDatabase`、`KnowledgeDatabase`、`SessionPersistenceCoordinator` 和旧版迁移器均保持事务、原子发布、重试和源文件保留语义。未发现同包名覆盖安装导致现有会话正文被清空的路径。
- 搜索索引从 v1 升到 v4，会在升级后异步回填。正文不丢，回填完成前搜索结果可能暂时不完整。
- 修复了旧 WebView 迁移的隐性截断风险。可重试的坏消息、坏块或坏归档会延期重试，重复 ID 等永久冲突会保留源并计入跳过结果，不会把源文件误标记为已完成迁移。
- 恢复了 Android 云备份与设备迁移。普通数据库、文件和设置可随系统恢复，`nuwa_native_secrets_v2.xml` 继续排除，密钥不会进入备份。
- 正式包必须注入 `NUWA_APPLICATION_ID=com.rankchord.nuwa`。未注入时默认产物是 `com.rankchord.nuwa.nativedebug`，无法覆盖正式安装。

### 发版前需要确认

1. 正式构建依赖 CI 离线签名脚本。本地 Release 产物是未签名 APK，不能直接分发。当前已生成正式包名的未签名校验产物，SHA-256 为 `2886DBBFEA1812BDA1CBF75F428B28D700818A2C03FF2CD5C7A9DB6DF47D14D6`。
2. `REQUEST_INSTALL_PACKAGES` 仍属于商店政策敏感权限。它只服务于当前的 APK 自更新链，发布到不同渠道前应按渠道政策决定是否保留该入口。
3. 内存预算与生命周期刷盘已完成代码级止血，仍应在低端机上保留真实 PSS、OOM、后台回收和 30/60Hz 帧率数据作为放行条件。
4. 前台数据同步服务依赖 Android 12+ 的 `dataSync` 类型和后台启动限制。现有代码有失败熔断，但需要在 Android 14、15、16 设备上验证从锁屏、通知和系统回收后恢复流式请求。

## iOS

### 已完成的代码级检查

- `ios/project.yml` 的主应用、分享扩展、单元测试和恢复 UI 测试目标完整。
- 主应用部署目标为 iOS 15，主应用与分享扩展使用同一 App Group。
- 隐私权限描述包含麦克风、语音识别、相册和相机。
- `ChatStore` 的历史加载和导出使用持久化队列或 `Task.detached`，长会话加载没有发现必须在主线程同步读取正文的路径。
- iCloud 云备份默认未启用，只有获得容器授权并配置 `NUWA_ICLOUD_CONTAINER_IDENTIFIER` 后才应打开。当前配置与 `ios/CloudBackup.md` 的策略一致。
- iOS 脚本语法检查通过，项目中没有发现 `try!`。

### 发版前必须在 macOS CI 完成

1. 使用 XcodeGen 生成工程后执行 `NuwaTests`，确认 XCTest 实际执行数量大于 0。
2. 执行 `NuwaRecoveryTests/PublicationRelaunchUITests` 的四个中断点恢复场景。
3. 编译 Generic iOS Simulator Release，随后编译未签名 iPhoneOS Release IPA。
4. 使用正式签名配置验证 App Group、分享扩展和 iCloud 配置是否与实际授权一致。
5. 在 iOS 15、最新 iOS 模拟器和至少一台真实设备上验证文件导入、分享扩展、相机、语音、长会话搜索和压缩恢复。

### 发现的配置注意项

- `ios/project.yml` 的本地默认 `CURRENT_PROJECT_VERSION` 是 `1`。CI 会用 Actions run number 覆盖它，正式归档必须走 CI 或显式传入唯一 build number。
- `prepare-ios-project.sh` 在 `xcode-27` runner 上固定使用 `/Applications/Xcode_27.2.app`。Runner 镜像变化时应先验证该路径，避免工程生成成功后在编译阶段失败。

## 放行建议

Android 可以进入正式签名构建阶段。已完成同包名静态兼容审计、本机 JVM 回归、真实设备数据恢复套件和 Release 构建。设备套件最初因 Flyme 安装白名单阻止安装，恢复白名单后已通过 97 项测试。仍未完成同签名生产 APK 的 `install -r` 覆盖升级验证。iOS 需要先完成 macOS CI 的真实 XCTest、恢复测试和未签名 IPA 构建。两个平台都应在正式 tag 前保留当前工作树的全量测试结果，并重新确认没有未提交的业务代码改动。
