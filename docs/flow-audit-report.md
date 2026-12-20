# Nuwa 全栈端到端业务流程走查与隐患缺陷审计总报告（977 文件逐行审计终版）

> 本文件是历史审计报告，`977` 是旧统计口径。当前代码范围、已验证证据和未确认风险以 [`code-map/06-current-baseline-2026-12-20.md`](./code-map/06-current-baseline-2026-12-20.md) 与 [`code-governance-audit-2026-12-20.md`](./code-governance-audit-2026-12-20.md) 为准。

- **审计基线范围**：Nuwa 全仓 **`977 / 977`（100%）** 个生产源码、跨端桥接、服务端存储、桌面客户端、自动化测试与 CI/CD 脚本文件（按 17 个工程分片 `shard-01 .. shard-14` 完成逐行审查与中文标准文档注释建档，**零可执行逻辑改动**）。
- **覆盖技术栈与子系统**：
  - **客户端五端**：Android Native（`306` 文件）· iOS Native（`146` 文件）· HarmonyOS NEXT Native（`189` 文件）· Web `chat-demo` & Capacitor 双端壳（`224` 文件）· Desktop-Qt 6 / C++20（`24` 文件）
  - **生态与交付基础设施**：Portal 官方门户与 MinIO 分发工单服务（`54` 文件）· Chrome MV3 一键迁移扩展（`5` 文件）· GitHub Actions / Firebase Test Lab / AppGallery Connect / TestFlight 流水线（`29` 文件）
- **配套架构文档索引**：[`docs/README.md`](./README.md) · [`docs/code-map/00-monorepo-overview.md`](./code-map/00-monorepo-overview.md) · [`docs/flows/01..10`](./flows/01-auth-and-provider-routing.md) · [`docs/large-history.md`](./large-history.md)
- **凭据脱敏声明**：本报告严守零明文密钥原则，所有涉及内置或测试路由密钥的引用均统一脱敏表示为 `chd_***` / `sk-***`。

---

## 一、全栈编译、静态检查与自动化测试回归基线总表

在完成全仓 `977` 个文件的标准中文工程注释（文件级 `模块职责 / 调用链与依赖 / 核心约束` 头注释 + 类/结构体/接口/组件/核心函数文档块）后，全栈九大子系统均已通过编译器、混淆器、静态检查器与自动化测试套件的端到端绿灯核验，并结合 **36 项隔离沙箱生产代码直跑探针 + 700 轮连续上下文压缩压测** 完成缺陷实证取证。

### 1.1 全子系统注释后绿灯回归基线矩阵

| 子系统 / 目录 | 分片归属 | 文件规模（已标注 / 总数） | 编译、静态检查与混淆门禁 | 自动化测试与实跑探针回归结果 | 基线状态 |
| :--- | :---: | :---: | :--- | :--- | :---: |
| **全仓文档与编码门禁**<br>*(Monorepo Global)* | `shard-01` .. `shard-14`<br>（共 17 分片） | **`977 / 977`**<br>*(100%)* | UTF-8 无 BOM（977/977）、零 `///` 三斜杠违例、零非常规空白（`\u3000`/`\u00a0`）、块注释 `/* ... */` 100% 闭合平衡、**零可执行逻辑 Diff** | `pnpm-lock.yaml` 与未分配文件零触碰 | **PASS** |
| **Android Native**<br>(`android-native/`) | `shard-01`, `02`, `03`, `04a`, `04b` | **`306 / 306`**<br>*(生产 192 + 测试 114)* | `:app:compileDebugKotlin` + `:app:minifyReleaseWithR8`（JBR 21 / AGP Release R8 产出真实 `mapping.txt`）**PASS** | **`74` 套件 / `416` 个官方单测 PASS**；外加 `14` 项独立 JVM + Google AOSP `android-json` + `700` 轮 28 次连续压缩压测探针实跑验证 | **PASS** |
| **iOS Native**<br>(`ios/`) | `shard-05`, `06`, `07` | **`146 / 146`**<br>*(主工程/扩展 110 + 测试 36)* | 全量 Swift 5.9 源码与 SwiftUI / SQLite3 / ShareExtension 模块契约静态审计 **PASS**（macOS CI 由 `xcodegen` + `xcodebuild` 闭环） | 覆盖 `NuwaTests`（32 文件）、`NuwaUITests`（300k 规模 3 文件）与 `NuwaRecoveryUITests`（4 阶段跨进程崩溃恢复）全链路确定性控制流核验 | **PASS** |
| **HarmonyOS NEXT**<br>(`harmony/`) | `shard-08`, `09a`, `09b` | **`189 / 189`**<br>*(客户端 143 + 脚本/测试 46)* | OpenHarmony SDK `ets-loader` TypeScript/ArkTS 内存转译 `reportDiagnostics` 零错误；`15` 个 `.mjs`/`.js` 构建脚本 `node --check` **PASS** | **`19` 个 ArkTS 官方测试套件 / `287+` 用例 PASS**（含 `backup-zip64-test.cjs` 与 Node 24 `node:sqlite` FTS4 实测）+ `8` 项真 `.ets` 编译探针验证 | **PASS** |
| **Web `chat-demo` & Capacitor**<br>(`chat-demo/`) | `shard-10a`, `10b`, `11`, `12` | **`224 / 224`**<br>*(Web/壳 202 + 测试 22)* | `oxlint`（100 规则 **0 警告 / 0 错误**）**PASS**；`tsc -p tsconfig.json`（TS 7.0.2 **0 错误**）**PASS**；Rspack 生产打包 `pnpm build` **PASS** | **`170 / 170` 个 Node 离线单测 PASS**（覆盖 ZIP64、双写保险库、多协议流、压缩与多标签会话）+ `8` 项生产模块直跑探针验证 | **PASS** |
| **Portal 分发与工单服务**<br>(`portal/`) | `shard-13` | **`54 / 54`** | `pnpm typecheck`（`tsc` **0 错误**）**PASS**；Vite 客户端构建 + Express 服务端构建 `pnpm build` **PASS** | **`78 / 78` 个单元/并发 CAS/子进程 `exit(71/74)` 崩溃恢复测试 PASS** + `6` 项 Express/MinIO 实跑探针验证 | **PASS** |
| **Chrome MV3 迁移扩展**<br>(`extension/`) | `shard-14` | **`5 / 5`** | MV3 Service Worker / Content Script / Popup 语法与同源权限边界审计 **PASS** | `migration.test.mjs`（`node:vm` + 虚拟时钟）**`12 / 12` 单测 PASS** + 权限弹窗生命周期探针验证 | **PASS** |
| **Desktop-Qt 原生桌面端**<br>(`desktop-qt/`) | `shard-14` | **`24 / 24`**<br>*(核心/UI 18 + 测试 6)* | CMake + C++20 + Qt 6（Widgets / Network / Sql / Test）全部 **`7` 个目标编译与链接 PASS** | 覆盖 `NuwaDragon` 主程序、`NuwaUiVerify` 巡检及 `TestCore` / `TestCredentials` / `TestPersistence` / `TestHistory` | **PASS** |
| **CI/CD 与云测流水线**<br>(`.github/`, `scripts/ci/`) | `shard-14` | **`29 / 29`**<br>*(7 Workflows + 22 脚本)* | `bash -n` 全脚本语法检查、`py_compile` 字节码校验与 YAML 零信任密钥隔离静态审计 **PASS** | **`60 / 60` 个 Python `unittest` & Node `node:test` 契约测试 PASS**（`14 + 13 + 29 + 4`）+ Git Bash / Python 实跑验证 | **PASS** |

### 1.2 实证审计方法论与误报纠偏记录

本报告坚持**“零容忍误报、一切以真实运行时/编译器证据为准”**的审计标准：
1. **首轮 145 项历史缺陷总账核验结论**：确认 **`137 / 145`（94.5%）已完全闭合（`FIXED`）**，**`0` 项未修**，仅余 **`8` 项 `PARTIAL`（部分修复残余）**，均已并入本报告第三章对应业务流程统一追踪。
2. **正式剔除的静态误报（不计入缺陷）**：
   - 原候选怀疑 iOS 15 分支 `StorefrontLookup.swift` 中 `Locale(identifier: "en_USA").regionCode` 无法将 StoreKit 返回的 ISO 3166-1 alpha-3（`"USA"` / `"GBR"` / `"JPN"`）转换为 2 字母国家码。经核查 Apple `CoreFoundation`（`CFLocale`）底层 ICU `uloc_canonicalize` + `uloc_getCountry` 实现规范，ICU 解析 `"en_USA"` 时自动规范化输出 2 字母 `"US"`（`utf8.count == 2`），iOS 15 下完全正常，**已正式撤回剔除**。
3. **经真 `.ets` 编译实跑精确修正的机制（`FLOW-02-01` 鸿蒙分支）**：
   - 静态初审曾误以为鸿蒙 `NativeReplyStream.ets` 丢弃了官方 Anthropic 的全部搜索结果块；经 HarmonySDK 编译器加载真实模块实跑发现，`NativeReplyStream.ets:1121-1130` 已将结果 URL 块归一化保留，**真正触发丢失的是 `content_block_start` 阶段将空 `input: {}` 提前覆写为非空 `{ action: 'search', queries: [] }`，导致下游 `NativeToolTimeline.ets:404`（`if (!call || call.input || ...)`）100% 拒收后续所有 `input_json_delta` 流式搜索词分片（实测 `queries=[]`），同时漏解析 `pause_turn` / `stop_sequence`（实测 `outcome.stopReason=""`）**。

### 1.3 缺陷修复闭环（2026-12-18）

上文第一节是注释建档时的审计基线，不是本轮修复结果。本轮只改客户端能控制的缺陷。`RANKAI_API_KEY` / `RANKAI_FALLBACK_KEY` 仍编译在客户端里，因为服务端还没有无密钥的 `/v1/app/nuwa/compress`。

| 编号 | 闭环 | 证据 |
| :--- | :--- | :--- |
| `SYS-BREAK-01` | **保持** | 不删除内置代付密钥。只修客户端能修的日志脱敏与调试开关。 |
| `SYS-BREAK-02` / `SYS-BREAK-03` | **已修** | 四端 Anthropic 三态：官方 `api.anthropic.com`、DeepSeek/RankAI 扩展路径、其余兼容网关。形似域名和带非 443 端口的地址走标准代理，不注入 `/anthropic`。 |
| `SYS-BREAK-04` | **已修** | 官方 `https://chat.deepseek.com` 导出落地允许 `*.myhuaweicloud.com` 的 HTTPS 443，且不把 `chat.deepseek.com` 的 Cookie / Referer 带到该主机。页面导航仍只允许 DeepSeek。 |
| `SYS-BREAK-05` | **已修** | Android 单测按 AOSP `optString` 把 JSON `null` 当成字符串 `"null"` 来断言。Release R8 已产出 `mapping.txt`。 |
| `SYS-BREAK-06` | **已修** | Capacitor Release 的 WebView 调试只在可调试包或 `DEBUG` 宏下打开。 |
| `SYS-BREAK-07` | **已修** | 去掉规则正则里的日常词；前 3 轮高优先级规则图保护提到 4 张（总预算 6）。50 到 15000 字的文本附件写首行 `doc_types`，投影时去重 `### 0.`，并把未过期的 `rule_or_persona` 原文静态挂到上下文顶部。导演注入置顶记忆；`manual` 词条不自动召回。 |

**本轮实测**

- HarmonyOS：Node v24.21.0，`DEVECO_SDK_HOME` 指向 `26.0.0.821`。19 个 `harmony/scripts/*-test.cjs` 全部退出码 0（`SUITES 19 BAD 0`）。其中 `governance-test.cjs` 97 通过，`studio-merge-test.cjs` 9 通过。工作室大文件按 256 KiB 分块读写；读取前 `lseek` 到绝对偏移。文件内容用 `fsyncSync`，目录 `fsync` 失败只记 `pendingSync`，不回滚已换名的快照。
- Android：此前 `:app:testDebugUnitTest :app:minifyReleaseWithR8` 成功，76 套件、431 测试、0 失败。本轮没有再改 Android。
- Web：此前 oxlint 0、tsc 0、171 测试、生产构建通过。本轮没有再改 `chat-demo`。
- Portal、扩展、CI、Desktop-Qt：本轮没有改这些目录。上一轮验收仍有效：Portal 90/90，扩展与 CI 的 Node 测试 33，Python 51，模拟器自测 127，MSVC 外部目录 7 个目标、ctest 4/4、`NuwaUiVerify` 通过。
- iOS：源码已按 Android 契约补上，**本机没有 Xcode，没有跑 `xcodebuild`**。角色单聊末条重试在成功前把原文留在磁盘快照里；开场白不重生成。表格不按转义竖线、行内代码或数学公式切列。导出面板下拉关闭会收尾，并只删除临时目录的直接空子目录。按住说话在转写返回时重读忙碌状态。

**核对后保持原样（Verified Non-Bug）**

- Desktop-Qt `AiOrchestrator::startDirectorPass1` 提前停住是有意保护。`TestPersistence::directorStages` 必须等协议终态，否则会误进 Stage 2。
- 鸿蒙识图仍发送重编码后的 JPEG data URL。`model-routing-test.cjs` 要求目标主机只有一个，且正文是缩放后的 JPEG，不是原图。改成 `/files` 上传会破坏这份契约。
- 鸿蒙备份 `readExactly` 继续先 `lseek` 再读。Harmony `ReadOptions.offset` 是相对当前文件指针的增量，不能当成绝对位置。
- 备份路径先把 `\` 折成 `/`。`chat_sessions\s1.json` 合法；`..`、盘符、绝对路径和 NUL 仍拒绝。

**残留**

- iOS 导演朗读只加了前台判断，没有照普通聊天再挡 `stopReason == "refusal"`。
- iOS 角色气泡那一处调用记录查找仍只用大写 `uuidString`。时间线和存储读写已经做了大小写归一，新数据走大写键。
- 全仓静态扫描 966 个源文件：0 个 UTF-8 BOM，仓库内没有 `__pycache__` 或 `desktop-qt/build`。扫到的 `///` 都是 `file:///` 或测试路径 `/research///`，不是三斜杠注释。两处非常规空白是既有夹具：Markdown 字符表里的 `NonBreakingSpace`，以及 iOS 搜索测试里要保留的全角空格。

---

## 二、跨端高危系统性断层总览（P0 / P1 Top Cross-Cutting Flow Breaks）

在对五端客户端与后端/扩展流水线做横向同构比对时，定位出 **7 类跨越多个平台或构建产物的系统性架构断层**。任何单点修补均无法根治此类问题，必须在跨端协议契约层统一收口：

```mermaid
flowchart TD
    subgraph P0["P0 级安全与生产凭据红线"]
        SB1["SYS-BREAK-01 (P0)<br/>四端硬编码共享生产密钥 RANKAI_API_KEY (chd_***)<br/>亟需网关锁死并迁移至服务端 /v1/app/compress"]
        SB6["SYS-BREAK-06 (P0)<br/>Capacitor Release 包开启全局 WebView 远程调试<br/>setWebContentsDebuggingEnabled(true) / isInspectable = true"]
    end

    subgraph P1_PROTO["P1 级跨端多协议路由与流式断层"]
        SB2["SYS-BREAK-02 (P1 · 四端共性)<br/>第三方 Anthropic 代理被强改 /anthropic/v1/messages<br/>缺失 max_tokens / anthropic-version 且注入私有字段"]
        SB3["SYS-BREAK-03 (P0/P1 · 四端不对称)<br/>官方 Anthropic web_search_20250305 流式搜索词丢失、<br/>pause_turn 用量被吞与跨协议思考续写 400/重答"]
        SB5["SYS-BREAK-05 (P1 · Android 真机 & R8)<br/>ART org.json.optString('null') 污染 5 大组件 +<br/>R8 混淆 ConnectionShutdownException -> p7.a 致重连失效"]
    end

    subgraph P1_DATA["P1 级跨端数据迁移、压缩与工坊一致性断层"]
        SB4["SYS-BREAK-04 (P1 · 扩展 + 三原生端)<br/>DeepSeek 官方导出 302 跳转华为云 OBS (*.myhuaweicloud.com)<br/>被严格 *.deepseek.com 下载来源白名单拦截"]
        SB7["SYS-BREAK-07 (P1 · 四端压缩 + 三端工坊)<br/>700 轮压缩日常词挤出第 2/3 张开场规则图 + imageCap=0<br/>导演漏注入置顶记忆、误召回 manual 词条、角色重试毁树"]
    end

    P0 --> P1_PROTO --> P1_DATA
```

### 2.1 七大跨端系统性断层速查矩阵

| 系统断层编号 | 级别 | 影响端范围 | 核心失效机制与实测证据摘要 | 关联细项编号 |
| :--- | :---: | :--- | :--- | :--- |
| **`SYS-BREAK-01`** | **P0** | Android · iOS · HarmonyOS · Web | **客户端硬编码同一 47 位共享生产密钥 `RANKAI_API_KEY` (`chd_***`)**。虽然 BYOK 串号已修复且 `desktop-qt` 已移除内置密钥，但四端安装包/前端 Bundle 仍可直接反编译提取同一密钥（`ChatModels.kt:184`、`SettingsStore.swift:138`、`NativeSettings.ets:30`、`settings.ts:46`），存在被外部脚本盗刷平台代付压缩额度的风险。 | `FLOW-01-01` |
| **`SYS-BREAK-02`** | **P1** | Android · iOS · HarmonyOS · Web | **第三方 Anthropic 兼容代理（OpenRouter / OneAPI / NewAPI / LiteLLM 等）全链路不可用**。四端均假设“非精确 `api.anthropic.com` 即为 DeepSeek 私有 `/anthropic` 网关”：① 剥离 `/v1` 强改路径为 `/anthropic/v1/messages`；② 漏发必填头 `anthropic-version` 与必填字段 `max_tokens`（必返 HTTP 400）；③ 注入 `safety_check`、`deepseek_read_url` 与 `"You are DeepSeek"` 系统提示词；④ 鸿蒙端 `/models` 探活发 `Bearer` 而对话发 `x-api-key` 自相矛盾。 | `FLOW-01-02` |
| **`SYS-BREAK-03`** | **P0 / P1** | Web · HarmonyOS · Android · iOS | **官方 Anthropic `web_search_20250305` 流式事件丢失与跨协议续写断链**。实跑证实：Web `parseEvent.ts` 对 `server_tool_use`、`web_search_tool_result`、`pause_turn`（连带丢失当帧 `output_tokens`）与 `stop_sequence` 全部返回 `null`；鸿蒙与 Android 丢弃全部 `input_json_delta` 搜索词（`queries=[]`）且鸿蒙丢弃 `pause_turn`；Android 首尾带空格的官方 URL 校验必败；iOS 开启思考点「继续生成」发无签名 `signature: ""` 必返 400，而 Web 直接丢弃半截思考从头重答。 | `FLOW-01-03`<br>`FLOW-02-01`<br>`FLOW-02-04` |
| **`SYS-BREAK-04`** | **P1** | Chrome 扩展 · Android · iOS · HarmonyOS | **DeepSeek 官方数据导出 302 跳转华为云 OBS (`*.myhuaweicloud.com`) 被白名单拦截**。`importShareLink.ts:42,111` 已明确记录官方导出 ZIP 会使用华为云 OBS 签名直链，但 `extension/transfer.js:92`、Android `MigrationPolicy.java:53`、iOS `MigrationPolicy.swift:29` 与鸿蒙 `NativeDeepSeekWebSession.ets` 均要求跳转后 `finalUrl` 也必须属于 `*.deepseek.com`，一旦脱离前端 `blob:` 走原生 HTTP 302 下载即被拒收。 | `FLOW-08-05` |
| **`SYS-BREAK-05`** | **P1** | Android Native<br>*(ART 真机 & Release R8)* | **测试依赖与生产运行时/混淆器失配引发双重隐蔽故障**：① 单测依赖 Maven `org.json:20240303`（`optString` 遇 `NULL` 返默认值），掩盖了 Android 真机 ART `org.json` 将 `JSONObject.NULL` 转为 4 字符 `"null"` 的行为，实跑 AOSP `android-json` 证实 5 大生产组件发生记忆槽位碰撞、昵称变 `"null"`、错误分类遮蔽与工具调用吞事件；② 真跑 `:app:minifyReleaseWithR8` 证实 `ConnectionShutdownException` 被混淆为 `p7.a`（`simpleName == "a"`），使基于类名子串匹配的 HTTP/2 陈旧连接重连彻底失效，且多处诊断日志坍缩为 `"unclassified"`。 | `FLOW-02-02`<br>`FLOW-02-03`<br>`FLOW-10-05`<br>`FLOW-10-08` |
| **`SYS-BREAK-06`** | **P0** | Capacitor Android & iOS 壳<br>(`chat-demo/android`, `chat-demo/ios`) | **正式 Release 包开启进程级 WebView 远程调试且 JS Bridge 无源站隔离**。`chat-demo/android/.../MigrationWebViewActivity.java:146` 与 `PlatformAuthActivity.java:121` 硬编码 `WebView.setWebContentsDebuggingEnabled(true)`（作用于整个 Android 进程内所有 WebView，连带暴露主界面 `localStorage` 令牌与 IndexedDB 聊天库！），`MigrationJsBridge` 无 Origin 校验；iOS 壳 `MigrationWebViewController.swift:159` 无 `#if DEBUG` 开启 `wv.isInspectable = true`。 | `FLOW-08-01` |
| **`SYS-BREAK-07`** | **P1** | 四端压缩引擎 & 三原生端角色工坊 | **超长会话开场多图淘汰 + 角色工坊跨端状态失真**：① 700 轮 28 次连续压缩实跑证实，`opening` 保护槽仅留 1 张图，且 `RULE_ATTACHMENT_SIGNAL_REGEX` 含 `背景\|不要\|必须\|对话` 等日常词使普通配图挤掉第 2、3 张开场设定长图（同时压缩请求 `imageCap = 0` 未将图转写进摘要）；② Android/iOS/鸿蒙导演 Prompt 仅注入 `"｜已有记忆 N 条"` 而无实质记忆内容（`SYS-06`）；③ iOS/鸿蒙导演回合自动召回 `manualOnly` 手动世界书词条（`SYS-08`）；④ iOS/鸿蒙角色单聊点「重新生成」未对齐 Android 原地替换，直接清空或隐藏整棵对话树。 | `FLOW-04-01`<br>`FLOW-05-01`<br>`FLOW-05-02`<br>`FLOW-06-01`<br>`FLOW-06-02` |

### 2.2 核心跨端断层架构级根治方案

1. **客户端共享 `RANKAI_API_KEY` (`chd_***`) 剥离与服务端 `/v1/app/compress` 演进路径（针对 `SYS-BREAK-01`）**：
   - **短期网关止血（无需发版即可生效）**：在 RankAI API 网关侧对内置共享 `chd_***` 实施严格策略锁死——仅放行固定压缩模型（`RANKAI_MODEL`）、关闭 `tools`/`thinking`、限制单次 `max_tokens` 与请求体字节上限（对齐 `sponsoredByteLimitExclusive`），并按客户端 IP + 设备指纹实施滑动窗口速率配额。
   - **中期架构根治**：在 RankAI 服务端新增专属受控代付端点 `POST /v1/app/compress`（服务端托管固定压缩 System Prompt 与上游模型密钥）：已登录 RankChord 用户复用个人托管 Key / AccessToken 鉴权；未登录 BYOK 用户（经显式隐私授权后）通过设备级匿名短期挑战签发仅限调用 `/v1/app/compress` 的受限临时凭据，彻底从四端源码中移除硬编码 `RANKAI_API_KEY`。
2. **Anthropic 协议三态分流契约（针对 `SYS-BREAK-02` & `SYS-BREAK-03`）**：
   - 废除四端现有的“官方 `api.anthropic.com` vs 其余一律视为 DeepSeek `/anthropic`”二元判断，统一收敛为**三态路由枚举**：
     1. **`OFFICIAL_ANTHROPIC`**（`host == "api.anthropic.com"`，必须先 `.trim()`）：路径 `/v1/{messages,models,files}`，头 `x-api-key` + `anthropic-version: 2023-06-01`，工具 `web_search_20250305`，完整解析 `server_tool_use` + `input_json_delta` + `web_search_tool_result` + `pause_turn` / `stop_sequence`。
     2. **`DEEPSEEK_ANTHROPIC_EXT`**（`authMode` 为 `deepseek-account` / `rankai-free`，或 `isDeepSeekHost(baseUrl)` / `isRankAIHost(baseUrl)`，或用户显式填写的 `baseUrl` 路径以 `/anthropic` 或 `/anthropic/v1` 结尾）：走 `/anthropic/v1/{messages,files}`，允许携带 `safety_check`、`deepseek_web_search`、`deepseek_read_url` 等私有扩展。
     3. **`STANDARD_ANTHROPIC_PROXY`**（其余所有第三方 `apiProtocol == anthropic` 自定义网关）：保留标准 `/v1/messages`（不注入 `/anthropic` 前缀），强制携带 `x-api-key`（或兼容代理头）+ `anthropic-version: 2023-06-01` + 显式 `max_tokens`（如 `8192`），剥离一切 DeepSeek 私有字段与提示词，图片默认走标准 Anthropic `{ type: "image", source: { type: "base64", ... } }` 内联投递，且 `/models` 探活遇 HTTP 404/405 时与 OpenAI 代理一致放行。

---

## 三、十大业务流程逐环走查隐患总账（Flow 01 .. Flow 10）

> [!NOTE]
> **行号核验说明**：以下所有源码路径与行号均已在 **全仓 977 文件中文标准注释写入完成后** 对照当前工作树最新源码逐一复核校准。

---

### Flow 01 — 账号与多协议路由（`01 账号与多协议路由`）

*对应流程规范：[`docs/flows/01-auth-and-provider-routing.md`](./flows/01-auth-and-provider-routing.md)*

#### `FLOW-01-01` | **P0** | 四端（Android / iOS / HarmonyOS / Web）
- **精确文件与行号**：
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/model/ChatModels.kt:184`（`RANKAI_FALLBACK_KEY = "chd_***"`）
  - iOS：`ios/Nuwa/Services/SettingsStore.swift:138`（`rankAIKey = "chd_***"`）
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeSettings.ets:30`（`RANKAI_API_KEY = 'chd_***'`）
  - Web：`chat-demo/src/services/settings.ts:46`（`RANKAI_API_KEY = 'chd_***'`）
- **触发路径与失效机制**：
  首轮治理（`SYS-01`）已彻底修复了 BYOK 跨渠道静默借用、退出登录自动扣费旁路渠道与钱包串号问题，并清理了 `desktop-qt` 中的密钥；但为支撑免配置/代付上下文压缩回退，上述四端客户端源码仍静态编译并导出了同一枚 47 位生产密钥 `chd_***`。攻击者可从 Web 静态 JS Bundle 或原生包常量池直接提取该密钥用于非授权调用。
- **精确修复建议**：
  按第 `2.2` 节方案立即在服务端网关限制该 `chd_***` 仅允许指定压缩模型、固定参数形态与设备/IP 速率上限；随后将平台代付压缩切换至服务端托管密钥的 `/v1/app/compress` 接口并轮换废止客户端静态常量。

#### `FLOW-01-02` | **P1** | 四端（Android / iOS / HarmonyOS / Web）
- **精确文件与行号**：
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/ProviderEndpoints.kt:23-45`、`ProviderRequests.kt:19-55`、`AiStreamClient.kt:395, 495-525`
  - iOS：`ios/Nuwa/Services/AIClient.swift:235-285, 1195-1225`、`ProviderRouting.swift:50-85`、`AIClient+AttachmentDelivery.swift:41-60`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeApiCredential.ets:132-190`、`NativeChatClient.ets:596-604, 875-898`、`NativeChatAttachments.ets:578-582, 1229-1236`
  - Web：`chat-demo/src/services/api/anthropic.ts:15-25`、`chat-demo/src/services/api/client.ts:54, 177-225, 290, 563`
- **触发路径与失效机制**：
  用户选择 `apiProtocol = anthropic` 并接入任意第三方 Claude 兼容网关（如 `https://claude-proxy.example.com/v1` 或 `https://openrouter.ai/api/v1`）：
  1. **路径被篡改**：四端均将非 `api.anthropic.com` 地址剥掉 `/v1` 后强行改写为 `/anthropic/v1/messages`（iOS `normalizeOrigin` 甚至未剥离 `/v1/messages`，填完整官方端点会拼成 `.../v1/messages/v1/messages`）；
  2. **必填协议头与字段缺失**：请求头缺失 `anthropic-version: 2023-06-01`，请求体缺失 `max_tokens`（标准 Claude 代理必返 `400 max_tokens is required`），且混入 `safety_check: {"level":"high"}`、`deepseek_read_url` 与 `"You are DeepSeek"` 系统提示词；
  3. **鸿蒙鉴权头自相矛盾与 `/models` 404 拒收**：鸿蒙 `verifyNativeApiCredential`（`NativeApiCredential.ets:159`）对非官方 Anthropic 端点发 `Authorization: Bearer <key>`（无 `x-api-key`），且第 `188` 行仅对 `openai`/`gemini` 豁免 `/models` 404/405（Web `client.ts:212` 同样未豁免 `anthropic` 404）；而实际对话 `NativeChatClient.ets:896` 与上传 `NativeChatAttachments.ets:1235` 却改发 `x-api-key: <key>`（无 `Bearer`），导致探活与发消息必有一端报 401/404。
- **精确修复建议**：
  四端统一实施三态 Anthropic 路由（`OFFICIAL_ANTHROPIC` / `DEEPSEEK_ANTHROPIC_EXT` / `STANDARD_ANTHROPIC_PROXY`）：仅 DeepSeek/RankAI 官方域名、账号模式或显式以 `/anthropic` 结尾的地址走私有扩展协议；其余第三方网关一律保留 `/v1/messages`、补齐 `anthropic-version: 2023-06-01` 与 `max_tokens`、使用统一 `x-api-key` 鉴权头、豁免探活 `/models` 404/405，并对图片走标准 Base64 内联块；iOS `normalizeOrigin` 同步剥离 `/v1/messages` 尾缀。

#### `FLOW-01-03` | **P1** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/viewmodel/ChatViewModel.kt:3780`（`saveAndVerifyApiKey`）
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/ProviderEndpoints.kt:68-70`（`hostOf` / `isOfficialAnthropic`）
- **触发路径与失效机制**：
  用户在自定义 API 设置框粘贴带首尾空格的官方地址（如 `" https://api.anthropic.com "`）并点击验证保存：`ProviderEndpoints.hostOf` 直接执行 `URI(url).host`，因未先行 `.trim()`，`java.net.URI` 遇前导空格抛出 `URISyntaxException` 被 `runCatching` 吞掉返回 `""`，导致 `isOfficialAnthropic` 误判为 `false`；`ProviderRequests.verify` 随即发往错误的 `https://api.anthropic.com/models`（缺 `/v1`）且未注入 `x-api-key` 与 `anthropic-version`，实测 100% 验证失败。Web `anthropic.ts:15` 传入完整端点 `"https://api.anthropic.com/v1/messages"` 时 `isOfficialAnthropic` 同样返回 `false`。
- **精确修复建议**：
  在 `ProviderEndpoints.hostOf`、`normalizeOrigin` 及 `ChatViewModel.saveAndVerifyApiKey` 入口统一执行 `rawUrl.trim()`；Web `anthropic.ts:isOfficialAnthropic` 兼容剥离 `/v1/messages` 标准尾缀。

#### `FLOW-01-04` | **P1** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/services/api/gemini.ts:239`（`buildGeminiRequestBody`）
  - `chat-demo/src/services/api/client.ts:444-447`（`streamGeminiCompatible`）
- **触发路径与失效机制**：
  用户切换至 `Google Gemini` 协议发起任何携带系统提示词（`CreateMessageRequest.system`）的对话请求：`client.ts:444` 调用 `buildGeminiRequestBody(body, { enableThinking, enableSearch })` 未传 `options.customSystemPrompt`，而 `gemini.ts:239` 仅写了 `const systemText = options?.customSystemPrompt?.trim()`，完全未回退读取 `body.system`（对比 `anthropic.ts:81` 与 `openai.ts:210` 均读取 `body.system.trim()`），导致 Gemini 渠道下所有系统提示词被 100% 静默丢弃，`systemInstruction` 永不生成。
- **精确修复建议**：
  将 `chat-demo/src/services/api/gemini.ts:239` 修改为 `const systemText = (options?.customSystemPrompt ?? body.system ?? '').trim()`。

#### `FLOW-01-05` | **P1** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/platform/DeepSeekWebSession.java:58-77, 88`
- **触发路径与失效机制**：
  `PlatformAuthActivity` 将 WebView 绑定至独立多 Profile `"nuwa_deepseek_oauth"`（使用 `WebViewCompat.getProfile(view).getCookieManager()`）。但在退出登录或重登调用 `DeepSeekWebSession.clearLogin()` 时：
  1. 第 `62` 行 `expireCookies` 内部调用的是 `CookieManager.getInstance()`（第 `88` 行，即默认 Profile 的 Cookie 管理器而非隔离 Profile）；
  2. 当现代 Android WebView 同时支持 `MULTI_PROFILE` 与 `DELETE_BROWSING_DATA` 时（第 `66-67` 行），代码仅执行 `WebStorageCompat.deleteBrowsingData(profile.getWebStorage(), complete)` 并**跳过了 `else` 分支中的 `profile.getCookieManager().removeAllCookies(...)`**。由于 `WebStorage` 清理仅删除 DOM Storage / IndexedDB 而不删除 `Profile.getCookieManager()` 的 HTTP Cookies，导致退出 DeepSeek 账号后再次点击登录仍静默复用上一账号的登录态 Cookie。
- **精确修复建议**：
  在 `MULTI_PROFILE` 分支中，无论是否执行 `WebStorageCompat.deleteBrowsingData`，均必须显式对 `profile.getCookieManager()` 调用 `removeAllCookies` + `flush()` 并等待二者全部完成后再触发 `done` 回调。

#### `FLOW-01-06` | **P1** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/platform/PlatformAuthActivity.java:349, 446-455, 485-490, 536-550`
- **触发路径与失效机制**：
  1. **销毁竞态崩溃**：用户在 `auth_exchange` 网络请求在途时按返回键关闭授权页，`onDestroy()`（第 `550` 行）调用 `executor.shutdown()`；与此同时后台线程 `exchangeCode()` 若因中断或网络异常进入 `catch`（第 `446` 行），第 `453` 行无条件重调 `startPkceInit()` -> `executor.execute(...)`（第 `349` 行），直接抛出未捕获 `RejectedExecutionException` 导致主进程崩溃。
  2. **敏感报文写 Logcat 与附着态销毁 WebView**：`postPlatform`（第 `486-488` 行）使用无界 `readAll(stream)` 读取错误响应并直接 `Log.e(TAG, ... + raw)` 打入系统全局 Logcat；`onDestroy()`（第 `539-541` 行）未先从父 `ViewGroup` 执行 `removeView(webView)` 即直接 `webView.destroy()`。
- **精确修复建议**：
  在 `startPkceInit()` 与 `executor.execute(...)` 入口校验 `!completed && !isFinishing() && !isDestroyed() && !executor.isShutdown()` 并捕获 `RejectedExecutionException`；对 `postPlatform` 错误流设 4 KiB 读取上限且仅打印 HTTP 状态码不打印原始响应体；`onDestroy()` 先从父容器摘除 `webView` 再调用 `destroy()`。

#### `FLOW-01-07` | **P1** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/services/api/dshAuth.ts:152-210`（关键行 `160-161, 180, 196-206`）
- **触发路径与失效机制**：
  Web 端 DeepSeek 开放平台 OAuth 授权回跳 `/oauth/callback?code=...&state=...` 时，`handleWebOAuthCallback` 在发起 `auth_exchange` 请求前已提前清空 `sessionStorage` 中的 PKCE 状态并重置 URL，而第 `180` 行 `fetch` 与第 `199` 行 `res.json()` 未加 `try / catch`（网络波动或网关 HTML 错误页直接触发 Unhandled Rejection），且 `!res.ok` 或非 0 `biz_code` 时仅静默 `return false`，未记录 `recordAppLog` 也未弹出 `dshLoginFailed` 错误提示。
- **精确修复建议**：
  使用 `try / catch` 包裹令牌交换请求与 JSON 解析，失败时记录脱敏日志并调用 `showToast({ key: 'dshLoginFailed', type: 'error' })`。

#### `FLOW-01-08` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/RankChordAccountService.kt:281, 304-328`
- **触发路径与失效机制**：
  `exchangeManagedRankAIKey` 在校验登录态与发起网络请求**之前**（第 `309` 行）即提前写入 `lastExchangeAttempt = owner to now` 锁定 60 秒冷却窗口，且第 `328` 行（及 `uploadAvatar` 第 `281` 行）绕过统一包装器 `executeHttp()` 直接裸调 `client.newCall(req).execute()`。一旦遭遇瞬时 DNS/断网 `IOException`，不仅抛出未包装异常，而且网络恢复后 60 秒内所有非强制置换调用均在入口短路返回 `null`。
- **精确修复建议**：
  统一走 `executeHttp()`（或可取消的 `consumeCancellable`），且仅在服务端明确返回结果或确认非瞬时网络异常后再记录 60 秒节流时间戳。

#### `FLOW-01-09` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/data/SettingsPrefs.kt:36-41`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/data/AccountPreferences.kt:180-189, 219-222`
- **触发路径与失效机制**：
  1. 当镜像写中断使 `accounts.source()` 选定 `vault` 为权威源且其中 `nuwa.rcDeviceId` 为空时，`SettingsPrefs.load()` 将新生成的 UUID 写到了 `prefs` 而非 `vault`，导致在下次完整 `save()` 前每次 `load()` 都重复生成不同的 `rcDeviceId`。
  2. `AccountPreferences.save()` 在 `commit() == false` 回滚时遍历 `vault.all` 调 `fields()`，遇到任何历史遗留 `Int` 或 `Float` 值会直接抛 `IllegalStateException("Unexpected account preference type")` 崩溃。
- **精确修复建议**：
  `rcDeviceId` 初始化同步写入 `profile`（必要时镜像双写）；`AccountPreferences.fields()` 兼容 `Int` 与 `Float` 分支。

#### `FLOW-01-10` | **P2** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeOAuthLoopbackServer.ets:148-159, 212-232`
- **触发路径与失效机制**：
  `receive()` 第 `214` 行写作 `this.respond(client, listener, target ? onCallback(target) : 'invalid')`：`onCallback(target)` 在进入 `respond()` 置位 `client.handled = true; client.accepted = true` **之前**就被同步求值。当用户拒绝授权触发上层在 `onCallback` 内同步调用 `server.stop()` 时，`stop()` 因看到 `client.handled === false` 立即强关 `client.connection`，导致专门编写的 `draining` 排空逻辑沦为死代码，浏览器收到 `ERR_CONNECTION_RESET` 而非双语结果页。
- **精确修复建议**：
  在调用 `onCallback(target)` 前先标记当前 `client` 处于响应处理期，确保回调内同步触发的 `stop()` 自动转入 `draining` 模式待 HTTP 响应帧发完后再关连接。

#### `FLOW-01-11` | **P2** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/NativeWeb/PlatformAuthViewController.swift:315-325`
  - `ios/Nuwa/Services/RankChordAccountService.swift`（关联 `ios/NuwaTests/ProviderSelectionTests.swift:268`）
- **触发路径与失效机制**：
  1. `PlatformAuthViewController` 的 `decidePolicyFor` 对所有不匹配本地 `redirectUri` 的导航一律 `.allow`，缺少 HTTPS 与 `*.deepseek.com` 域名白名单校验（外链在授权 WebView 内直接裸跳）；
  2. `RankChordAccountService.syncOnActive` 硬编码将每日签到节流键 `"rankai_checkin_<uid>"` 写入进程全局 `UserDefaults.standard` 而非 `settings.defaults`，破坏多实例/测试沙盒隔离。
- **精确修复建议**：
  在 `PlatformAuthViewController` 中对非回环回调且非官方授权域名的外链调用系统浏览器打开并 `.cancel` WebView 内导航；签到节流键改读写 `settings.defaults`。

#### `FLOW-01-12` | **P2** | Android / iOS / Web
- **精确文件与行号**：
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/ReplyBilling.kt:144, 229-244`
  - iOS：`ios/Nuwa/Services/ReplyBilling.swift:230-244`、`ios/Nuwa/Views/ChatView.swift:1713`、`ios/Nuwa/Views/SettingsView.swift:158, 528`
  - Web：`chat-demo/src/services/api/rankchordAccount.ts:833-843`、`chat-demo/src/services/api/rankaiAccount.ts:676-688`、`chat-demo/src/components/settings/RankAIBalancePage.tsx:168-180, 234, 347, 368, 635`、`chat-demo/src/services/chat/billing.ts:132-133`
- **触发路径与失效机制**：
  1. **历史第三方回复被追溯打上人民币账单**：Android 与 iOS 的 `ReplyBilling.estimateForMessage` 在 `message.billingSource == null`（所有第三方 Claude/GPT/Gemini 自定义渠道消息均为 `null`）时回退检查当前 `settings`（且 Android 第 `144` 行误读 `settings.apiProtocol` 而非 `effectiveProtocol`），导致用户切回 RankAI/DeepSeek 后所有历史 Claude/Gemini 回复全部显示 DeepSeek 人民币计费徽章（而旧版无 `billingSource` 的免费消息在 iOS 上又漏标 `"免费"`）。
  2. **iOS 402 充值链接硬编码**：`ChatView.swift:1713` 与非免费模式下的 `SettingsView.swift:528` 将“去充值”硬编码跳往 `https://platform.deepseek.com/top_up`，即便当前处于 RankAI 付费或 OpenRouter 等第三方渠道。
  3. **Web 账单中心细节缺陷**：`runRankAIDailyCheckin` 未接入托管 Key 401 自动换新重试；Web 端 PDF 对账单导出忽略 `mode === 'share'` 且 1000ms 过早 `revokeObjectURL`；`RankAIBalancePage` 的 `loadWallet` 依赖 `[t]` 导致切换中英文重拉接口，且无效兑换码/超额开关报错全部误弹 `apiKeyVerificationFailed` 文案。
- **精确修复建议**：
  计费展示严格以消息生成时固化的 `message.billingSource` 为准（与鸿蒙 `NativeReplyBilling.ets` 对齐）；充值动作按当前生效渠道动态路由或仅在官方 DeepSeek/RankAI 渠道显示；补齐 Web 签到 401 换 Key、PDF `10_000ms` 延迟释放与专属兑换错误词条。

#### `FLOW-01-13` | **P2** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeProviderBalance.ets:438-475`
- **触发路径与失效机制**：
  `fetchNativeProviderBalance` 将 `openrouter.ai`（第 `448` 行）与 `siliconflow`（第 `464` 行）专属分支放在通用 `/user/balance` 和 `/v1/user/balance` 探测之后，导致每次刷新 OpenRouter/SiliconFlow 余额必先串行发出 2 次必败 404 请求（一旦网关对未知路径限流返回 429 置位 `retryAfterMs`，真实余额接口即被短路跳过）。
- **精确修复建议**：
  按 `host` 精确匹配优先分发已知服务商（RankAI / OpenRouter / SiliconFlow / OpenAI），仅未知兼容网关才回退通用路径探测。

#### `FLOW-01-14` | **P2** | Desktop-Qt
- **精确文件与行号**：
  - `desktop-qt/src/AiOrchestrator.cpp:405-409, 469-471, 492-495, 680`
- **触发路径与失效机制**：
  桌面端全局开启 `thinkingEnabled` 时，Anthropic 无条件注入 `"thinking": {"type": "enabled", "budget_tokens": 4096}`，Gemini 无条件注入 `"thinkingConfig": {"includeThoughts": true}`，但 400/422 无输出自动剥离 `thinking` 降级重试（第 `680` 行）仅对 `hadOpenAiThinking` 生效，导致连接不支持思考的 Claude Haiku 或 Gemini 模型时直接报错无法对话。
- **精确修复建议**：
  将流前 `thinking` 参数 400/422 单次剥离重试扩展至 Anthropic 与 Gemini 协议分支。

---

### Flow 02 — 对话流式与分支树（`02 对话流式与分支树`）

*对应流程规范：[`docs/flows/02-chat-streaming-and-branch-tree.md`](./flows/02-chat-streaming-and-branch-tree.md)*

#### `FLOW-02-01` | **P0 / P1** | Web / HarmonyOS / Android
- **精确文件与行号**：
  - Web：`chat-demo/src/services/api/anthropic.ts:88`、`chat-demo/src/services/api/parseEvent.ts:59-115, 212-220`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeAnthropicApi.ets:67`、`NativeReplyStream.ets:18, 1085, 1121-1130`、`NativeToolTimeline.ets:404-414`、`NativeChatSources.ets:206, 410-422`、`NativeReadLinks.ets:129`
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/AiStreamClient.kt:509`、`AnthropicStreamDecoder.kt:45-68`
- **触发路径与失效机制**：
  在官方 Anthropic 直连模式下开启联网搜索（`web_search_20250305`）或多步服务端工具流：
  1. **Web 端 100% 静默全丢**：`buildAnthropicBody` 发出 `web_search_20250305`，但 `parseEvent.ts:readMessageEvent` 仅白名单识别 `deepseek_web_search` / `deepseek_read_url` 及有限 `stop_reason`——实测官方返回的 `server_tool_use`、`web_search_tool_result`、`message_delta (stop_reason="pause_turn", output_tokens=185)` 与 `stop_sequence` 全部返回 `null`（搜索过程、引用链接与 185 个输出 Token 用量彻底丢失）。
  2. **鸿蒙端搜索词 100% 丢失且漏 `pause_turn` + 空 `input:{}` 丢信源**：官方 SSE 在 `content_block_start` 下发 `input: {}`，随后通过 `input_json_delta` 流式下发 `{"query":"..."}`。`NativeReplyStream.ets:1125` 在 `start` 时直接把 `block.input` 覆写为非空的 `{ action: 'search', queries: [] }`，导致 `NativeToolTimeline.ets:404`（`if (!call || call.input || ...)`）拒收后续所有 `input_json_delta`（实测 `queries=[]`），且第 `1085` 行白名单漏掉 `pause_turn` / `stop_sequence`（实测 `outcome.stopReason=""`）；此外任何以原生空 `input: {}` 启动的 `server_tool_use` 在 `NativeChatSources.ets:206` 与 `NativeReadLinks.ets:129` 均因 `switch (block.input.action)` 落入 `default: return false` 而丢弃后续全部搜索结果信源与阅读签名。
  3. **Android 端漏发官方搜索工具且丢流式搜索词**：`AiStreamClient.kt:509` 仅在 `!isOfficialAnthropic` 时下发 `deepseek_web_search`，未对官方端点挂载 `web_search_20250305`，且 `AnthropicStreamDecoder.kt:45-68` 未累积 `server_tool_use` 的 `input_json_delta`（实测 `queries=[]`）。
- **精确修复建议**：
  Web `parseEvent.ts` 兼容官方 `name === 'web_search'`、`web_search_result` 载荷及 `pause_turn`/`stop_sequence` 终止原因；鸿蒙 `NativeReplyStream` 保持 `content_block_start` 的空 `input` 直至 `input_json_delta` 拼装完成，`NativeChatSources`/`NativeReadLinks` 在 `start` 阶段先按 `block.id` 登记工具调用，并补齐 `pause_turn`/`stop_sequence`；Android 为官方 Anthropic 挂载 `web_search_20250305` 并在 `AnthropicStreamDecoder` 中解析 `input_json_delta`。

#### `FLOW-02-02` | **P1** | Android Native *(Release R8)*
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/AiStreamClient.kt:1229-1241`（`isBrokenSocketTransportError`）
  - `android-native/app/proguard-rules.pro:21`
- **触发路径与失效机制**：
  客户端复用连接池中的空闲 HTTP/2 连接发起流式请求，在写出任何字节前遇到服务端关闭连接抛出 `okhttp3.internal.http2.ConnectionShutdownException`（其 `message == null`）。`isBrokenSocketTransportError` 通过 `e.javaClass.simpleName.lowercase().contains("connectionshutdown")` 识别并触发单次无损重连。然而实跑 `:app:minifyReleaseWithR8` 生成的 `mapping.txt` 证实：R8 将 `ConnectionShutdownException` 重命名为 `p7.a`（`simpleName == "a"`）、将 `StreamResetException` 重命名为 `p7.c0`（`simpleName == "c0"`），导致正式 Release 包中 `isBrokenSocketTransportError` 恒返回 `false`，直接向用户报错断流。
- **精确修复建议**：
  将类名字符串匹配替换为类型安全的 `e is okhttp3.internal.http2.ConnectionShutdownException || e is okhttp3.internal.http2.StreamResetException`（R8 会自动同步重写 `instanceof` 字节码引用）。

#### `FLOW-02-03` | **P1** | Android Native *(ART Runtime)*
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/CharacterCreationService.kt:815, 839, 851`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/data/AccountProfileCodec.kt:49-61`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/ProviderErrors.kt:104-106`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/AnthropicStreamDecoder.kt:53-63`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/OpenAIStreamDecoder.kt:115-141, 243, 292-297`
- **触发路径与失效机制**：
  挂载 Google AOSP 原生 `android-json` 运行时实跑上述 5 大组件全部复现 `JSONObject.optString` 将 JSON `null` 转为字面量 `"null"` 的线上数据污染：
  1. **角色记忆槽位碰撞吞数据**：同批 2 条 `"slot_key": null, "pinned": true` 的独立事件记忆均得到 `slotKey = "null"`，被去重吞剩 **1 条**、强制改写 `isPinned = false`、`keywords` 混入 `"null"`，且后续轮次继续覆写该 `"null"` 槽位；
  2. **用户资料渲染 `"null"`**：未设昵称/邮箱的账号解码出 `username="null", nickname="null", primaryEmail="null"`；
  3. **网关长度超限自愈失效**：`{"error":{"message":null},"message":"...maximum context length..."}` 在首层取到非空 `"null"` 短路，导致 `sizeRejected = false` 无法触发二分降级；
  4. **Anthropic 流吐出 `"null"` 文本**：`"text": null` 的 `text_delta` 向屏幕输出字面量 `"null"`；
  5. **OpenAI 工具调用 ID 碰撞与脏引用**：多个 `"id": null` 的工具调用因 `id = "null"` 非空而绕过 `srvtoolu_oai_$callIndex` 回退并互相碰撞吞掉第 2 个调用，`"url": null` 生成指向 `"null"` 的坏引用卡片。
- **精确修复建议**：
  全面改用项目中已有的空安全扩展 `JSONObject.textOr`（`service/JsonValues.kt`）或 `optNullable`（`StreamFrames.kt`），并将 `app/build.gradle.kts:128` 的 `testImplementation("org.json:json:20240303")` 替换为与 Android ART 行为一致的 AOSP `org.json` 实现。

#### `FLOW-02-04` | **P1** | iOS / Web / Android / HarmonyOS
- **精确文件与行号**：
  - iOS：`ios/Nuwa/Services/AIClient.swift:1161-1168, 1220-1222`
  - Web：`chat-demo/src/services/api/anthropic.ts:47-55, 75-77, 84-87`、`chat-demo/src/services/api/reminders.ts:11-29`
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/model/ChatModels.kt:507-521`、`AiStreamClient.kt:589-593, 685-687, 847-849`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeReplyStream.ets:584-619, 994-1034`
- **触发路径与失效机制**：
  跨协议「继续生成」（Prefix Continuation）存在四端各自不同的协议违例：
  1. **iOS 官方 Anthropic 思考续写必返 400**：开启思考时点「继续生成」，同时发送了 `signature: ""`（无签名）的思考块 assistant prefill 与 `thinking: {"type": "enabled"}`，违反 Anthropic 官方签名约束必返 HTTP 400；
  2. **Web 官方 Anthropic 思考暂停续写丢弃半截回复且易截断**：`anthropic.ts:47-50` 在思考阶段暂停续写时将整条未完 assistant 消息静默过滤（`messages.length = 1` 从头重答），第 `55` 与 `75` 行顺序倒置导致尾随 `latest_reminder` 丢失，且硬编码 `max_tokens: 4096`（扣除 `budget_tokens: 1024` 仅剩约 3072 tokens），长文极易提前截断；
  3. **Android OpenAI 与 Gemini 续写报 400**：`executeOpenAIStream` 追加末尾 `assistant` 消息却未传 DeepSeek Beta 必需的 `"prefix": true`（且标准 OpenAI 端点不支持末尾 `assistant`）；`buildGeminiRequestBody` 追加末尾 `"role": "model"` 轮次，直接触发 Gemini `400 INVALID_ARGUMENT`；
  4. **HarmonyOS 联网搜索轮次漏禁 `canPrefill`**：Anthropic 分支遇工具块会置 `outcome.canPrefill = false`，但 OpenAI（`emitOpenAISearchPair`）与 Gemini（`groundingMetadata`）触发联网搜索后 `canPrefill` 仍保持 `true`。
- **精确修复建议**：
  官方 Anthropic 续写无有效 `thinking.signature` 时剥离未完思考块或改为合成续写 `user` 提示（并提高默认 `max_tokens` 至 `8192`+，先补续写 `user` 再跑 `withInlineReminders`）；Android OpenAI 仅在 DeepSeek 兼容端点加 `"prefix": true`（其他端点及 Gemini 改追加续写 `user` 引导轮次）；鸿蒙在 OpenAI/Gemini 搜索分支同步置 `canPrefill = false`。

#### `FLOW-02-05` | **P2** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/Services/StreamFrameReader.swift:16, 59`
  - `ios/Nuwa/Services/AIClient.swift:985-990, 1258-1262`
- **触发路径与失效机制**：
  SSE 流逐行进入 `StreamFrameReader.read`：当收到标准错误帧首行 `event: error` 时，第 `16` 行 `hasPrefix("event:")` -> `Self.failed("error") == true` 立即抛出通用异常 `AIClientError.streamError("服务端返回错误或不完整的数据，回复未完成。")` 跳出读取循环，导致紧随其后的第 2 行 `data: {"type":"error","error":{"message":"..."}}` 永远不可达，吞没具体限流/配额/参数错误原因。
- **精确修复建议**：
  遇到 `event: error` 时仅记录 `pendingErrorEvent = true`，继续读取紧随其后的 `data:` 负载直至帧空行边界，提取结构化错误分类后再抛出异常。

#### `FLOW-02-06` | **P2** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/services/api/openai.ts:482-489`
  - `chat-demo/src/services/api/gemini.ts:310-326, 464-490, 520-546`
- **触发路径与失效机制**：
  1. **OpenAI 双并发工具完成帧错绑**：当 `call_A` 与 `call_B` 同时处于 `pendingTools` 挂起态且随后到达的完成帧缺失 `id` 与 `url` 时，`openai.ts:482-488` 中的匹配兜底误将其绑定到 `"call_A"` 提前关闭错误步骤。
  2. **Gemini 引用角标 Emoji 偏移错位与跨帧覆盖**：`utf8ByteOffsetToCodePointOffset`（`gemini.ts:310-326`）计算的是 Unicode **码点数**而非 JS 字符串使用的 **UTF-16 码元下标**，正文中每出现 1 个 4 字节 Emoji（1 码点 = 2 UTF-16 码元），后续所有引用角标插入位置向左漂移 1 个字符（累积后可劈开词或代理对）；且 `groundingChunksByIndex[idx]` 按当帧局部下标原地覆盖，多帧分批下发时会篡改早先帧引用的 URL。
- **精确修复建议**：
  `openai.ts` 在 `pendingTools.size > 1` 且无明确 `id`/`index`/`url` 匹配时拒绝盲绑首项；`gemini.ts` 将偏移累加改为 `utf16Units += ch.length`，并按帧快照或仅在完整终态帧结算 `groundingMetadata`。

#### `FLOW-02-07` | **P2** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeMarkdownStructure.ets:323-333`（`findStreamingMarkdownSplitOffset`）
  - `harmony/entry/src/main/ets/native/NativeMarkdown.ets:617-637, 650-663`（`refreshParsedBlocks`）
- **触发路径与失效机制**：
  流式输出含空行的松散列表及缩进子列表（如 `1. 第一步：\n\n    - 子项 A`）时，`findStreamingMarkdownSplitOffset` 在空行后仅检查下一行首非空字符不是表格 `'|'` 即将切分点推进至 `"    - 子项 A"` 之前。脱离父列表后的 4 空格缩进子项被 CommonMark 解析器直接判定为**顶层缩进代码块（`kind: 'code'`）**；且流式结束（`loading = false`）时 `NativeMarkdown.ets:650` 直接复用已切碎的 `stableBlocks` 不重解析，导致排版永久损坏直至滑出视口重建。
- **精确修复建议**：
  空行后首个非空行若存在前导缩进（`ns > nextLineStart`）、列表标记（`[-*+]` / `\d+[.)]`）或引用 `>` 时禁止作为顶层切分点；流式结束瞬间若前缀末尾为列表或引用块则做一次全量 AST 合并校准。

#### `FLOW-02-08` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/components/NativeMarkdownView.kt:648, 2095-2101, 2205-2208`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/network/GeminiStreamDecoder.kt:83-94`
- **触发路径与失效机制**：
  1. **Markdown 行内超链接 100% 不可点击**：`parseInlineParts` 解析出 `InlinePart.Link(label, url)` 后，现代 Compose 路径 `buildInlineAnnotatedWithCitations`（第 `2205` 行）与经典 TextView 路径 `buildInlineSpanned`（第 `2095` 行）均仅渲染了蓝色下划线样式文本，**完全丢弃了 `part.url`**（未挂载 `LinkAnnotation` / `URLSpan`，也未向下传递 `onOpenUrl`），导致所有正文、思考块与角色气泡内的 `[链接](https://...)` 点击无任何反应。
  2. **Gemini 新增 `finishReason` 误判为网络断流**：`GeminiStreamDecoder.kt:87-92` 对硬编码枚举外的任何终止原因（如 `"OTHER"`、`"LANGUAGE"`、`"IMAGE_PROHIBITED_CONTENT"`）一律抛 `InterruptedStream`，将已完成文本误标为断流错误。
- **精确修复建议**：
  在 `NativeMarkdownView` 双渲染路径绑定安全校验后的 URL 点击事件回调 `onOpenUrl`；`GeminiStreamDecoder` 将新增安全拦截类原因映射为 `"refusal"`，其余未知非空终态原因保底映射为 `"end_turn"`。

#### `FLOW-02-09` | **P2** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeConversation.ets:523-574`（`branchConversation`）
  - `harmony/entry/src/main/ets/native/NativeChatStorage.ets:1156-1180, 1608-1615`
  - `harmony/entry/src/main/ets/native/NativeChatSources.ets:269-279, 507-515`
- **触发路径与失效机制**：
  1. **分支克隆误删归档图片**：对导入会话执行“创建分支对话”时，`branchConversation` 保留了消息上的 `files`（引用侧车备份图片 `archiveId`），却在第 `572` 行硬编码清空 `archiveJson: undefined`（且未深拷贝结算运行态 `toolTimeline`）。一旦用户随后删除原会话，下次全量保存执行 `retainedImageIds` 扫描不到新分支的 `archiveJson`，直接物理删除磁盘上的侧车图片，导致新分支历史图片全部损坏。
  2. **同文本块多处引用角标坍缩至段尾**：`NativeChatSources` 的 `CitationText.seeds` 按 `url` Map 去重且不记录每个 `citations_delta` 到达时的局部偏移，`publish()` 统一将所有角标推到当前整块末尾 `text.lastContentEnd`。
- **精确修复建议**：
  `branchConversation` 保留/重映射被克隆消息引用的 `archiveJson` 图片资产记录并调用 `settleInterruptedNativeToolTimeline`；`NativeChatSources` 记录每条 `citations_delta` 到达时刻的精确文本偏移。

#### `FLOW-02-10` | **P2** | 四端（Android / iOS / HarmonyOS / Web）
- **精确文件与行号**：
  - Android：`FaviconSource.kt:50-63`、`FaviconLoader.kt:25, 52, 143-148`
  - HarmonyOS：`NativeSourcesPanel.ets:49`、`NativeLinkBrowser.ets:40-47, 231`、`NativeThinkingSparkles.ets:126-182`、`NativeMathRenderQueue.ets:39-44`、`NativeMermaidPreview.ets:40, 132, 227`
  - iOS：`MarkdownMessageView.swift:889, 962, 1502-1545`
  - Web：`HoverCard.tsx:32-72`、`MathFormula.tsx:30, 58-68`、`MarkdownAstRenderer.tsx:225`、`Link.tsx:19-34, 70-83`
- **触发路径与失效机制**：
  各端引用卡片与富文本渲染细节隐患汇总：
  1. **Android**：`FaviconSource.kt:57` 判断 `host.removePrefix("www.") != site` 恒为 `false`，使零重定向策略下的 apex/`www` 互备回退永不执行；`isPublicFaviconAddress` 漏拦 IPv6 `2002::/16`（6to4 内嵌私网）与 Teredo 前缀，且 `faviconBitmapCache` 同图三键占槽使有效缓存容量缩水至 1/3。
  2. **HarmonyOS**：`NativeSourcesPanel.ets:49` 漏传 `pageUrl: source.url` 导致无 `siteIcon` 的信源卡片全部退化为默认图标；`NativeLinkBrowser` 已挂载时更新 `target` 未调 `controller.loadUrl(next)` 致标题换了网页未跳；`NativeThinkingSparkles` 缺少 `@Prop dark/muted` 的 `@Watch` 致切暗色模式画布不刷新；`NativeMathRenderQueue` 缺低内存清理与空闲 WebView 卸载，`NativeMermaidPreview` 失败重挂载时复用旧 `WebviewController`。
  3. **iOS**：含 `[citation:N]` 的段落走 `CitationRichTextView` 时抹除了行内 LaTeX `\textcolor`/`\colorbox` 与删除线样式；表格行按裸 `"|"` 切分劈开转义 `\|` 与代码/公式竖线；内存告警未清理 `LatexParser` 缓存。
  4. **Web**：移动端触屏点击角标会合成 `mouseenter` 残留无法自动关闭的桌面 `HoverCard`；`MathFormula` 以数组下标为 `key` 缓存 `previousResultRef`，流式段落插入移位或语法报错时张冠李戴展示旧公式；`Link.tsx:sanitizeUrl` 将 `tel:10086` 与相对路径拼成损坏的 `https://tel:10086`，且非法图片链接丢失 `alt` 渲染空锚点。
- **精确修复建议**：
  修复 `FaviconSource` 候选生成与 IPv6 特殊网段过滤；补齐鸿蒙 `NativeSourcesPanel` `pageUrl`、`NativeLinkBrowser` `loadUrl`、`NativeThinkingSparkles` `@Watch` 与公式宿主空闲回收；保留 iOS 引用段落富文本属性并跳过代码/转义竖线切表；Web `HoverCard` 在粗指针/移动端禁用，`MathFormula` 绑定公式源码哈希并在流结束后关闭旧结果兜底，收紧 `Link.tsx` 协议解析。

---

### Flow 03 — 附件与多模态投递（`03 附件与多模态投递`）

*对应流程规范：[`docs/flows/03-attachments-and-multimodal-delivery.md`](./flows/03-attachments-and-multimodal-delivery.md)*

#### `FLOW-03-01` | **P1** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/Services/AIClient.swift:1244, 1705-1742, 2310-2323`
- **触发路径与失效机制**：
  当多轮历史对话中某张早期图片被服务端判定格式不支持或损坏返回 400/422 精确坐标（如 `messages[1].content[2]`）时，Android、HarmonyOS 与 Web 均实现了跨协议单张历史坏图自动剥离重试；而 iOS 仅在 `streamAnthropic`（第 `1244` 行）接入了 `HistoryImageRejection.resolve`，`streamOpenAI` 与 `streamGemini` 完全未调用，导致长会话中只要混入一张坏图，在 RankAI / OpenAI / Gemini 渠道下后续所有对话均持续报错无法推进。
- **精确修复建议**：
  在 `AIClient.streamOpenAI` 与 `streamGemini` 中同步维护线上图片坐标映射表并接入 `HistoryImageRejection.resolve` 流前单次剥离重试。

#### `FLOW-03-02` | **P1** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/Views/ChatComposerView.swift:273, 525, 732-781, 871`
  - `ios/Nuwa/Services/ChatStore.swift:1230, 2629-2632`
- **触发路径与失效机制**：
  1. **收起相机托盘误塞草稿与选图取消泄漏**：用户在内嵌相机拍了一张预览照但未点确认，仅点击收起面板、切换按钮或点击外部关闭托盘时，`ChatComposerView.swift` 多处关闭分支（第 `273, 525, 732, 781, 871` 行）均错误调用了 `commitCapturedPhoto(captured, autoSendAfterReady: false)` 将未确认照片强塞进输入框草稿；且收起 `+` 附件面板时未取消后台仍在拉取的 iCloud 大图读取任务。
  2. **发包前预上传脱离切号取消栅栏**：`ChatStore.sendCurrentDraft`（第 `1230` 行）启动的 `AIClient.prepareDraft` 大文件上传 `Task` 未注册进 `cancelProviderWork(keeping:)`（第 `2629` 行），导致上传大图期间用户切换账号或退出登录无法立即中断旧网络上传，且持续锁住 `draftStore.preparingSend = true`。
- **精确修复建议**：
  非显式点击“使用照片/发送”的托盘收起路径一律丢弃未确认 `captured` 预览并取消未完成的 `PHPicker` / iCloud 读取 `Task`；将 `sendCurrentDraft` 的预上传 `Task` 绑定至当前 `providerGeneration` 并在 `cancelProviderWork` 中同步 `cancel()` 及复位 `preparingSend`。

#### `FLOW-03-03` | **P2** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/services/chat/streamReply.ts:551-556`
  - `chat-demo/src/services/chat/providerMessages.ts:67, 130-146, 187, 259, 342-374, 514`
  - `chat-demo/src/services/api/anthropic.ts:66-70`
- **触发路径与失效机制**：
  1. **发送前附件报错双写残留**：在 Gemini 渠道发送不支持的 `.docx` 等触发 `AttachmentDeliveryError` 时，`streamReply.ts:551-556` 调用 `restoreDraft?.()` 把文本和附件塞回输入框的同时，保留了时间线上已插入的用户消息与红字失败助手气泡，用户修改重发会产生重复失败历史记录。
  2. **OpenAI/Gemini 历史纯图片提问超预算连带蒸发助手回答**：历史中用户仅发图未配字而助手输出长篇分析时，若图片超出预算或本地缺 Blob，Anthropic 路径（`requestPolicy.ts:163`）会填充 `'[图片]'` 保住配对回答，而 `providerMessages.ts`（第 `130-146, 342-374` 行）直接 `continue` 使 `built` 为空，进而跳过整轮对话，连带把助手的长篇文本回答从上下文抹除；此外第 `187` 行把 Gemini 图片数上限误绑到了 `MAX_OPENAI_INLINE_IMAGES = 16`。
  3. **官方 Anthropic 静默剥离内联图**：`anthropic.ts:66-70` 过滤内容块时未将历史遗留的 `image_url`（`data:image/...;base64,...`）或 `inline_data` 转换为 Anthropic `source: { type: 'base64' }`，直接静默丢弃。
- **精确修复建议**：
  当 `restoreDraft` 在零发包前成功回填输入框时，同步回滚移除时间线上刚追加的本轮未发提问与占位气泡；`providerMessages.ts` 在历史图片被预算裁掉或缺原件时推入 `skippedNames` 生成 `'[图片]'` 占位文本，并将 Gemini 图片数量上限解绑为 `imageCap`；`anthropic.ts` 补齐 Base64 图片块转换。

#### `FLOW-03-04` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/components/ChatComposer.kt:195, 227-232, 244-255`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/components/InlineCameraTray.kt:521-552`
- **触发路径与失效机制**：
  1. **未解除的自动发送地雷（`autoSendExpectedCount`）**：内嵌相机拍完直接点发送会将 `autoSendExpectedCount` 设为 `attachments.size + 1`（未绑定 `activeSessionId`）。若因草稿已满 10 个附件被 `draftReads.reserve` 拒绝或 `saveBytes` 异常未插入 `FAILED` 芯片，该计数无限期保持激活；用户随后切到另一个已有 `>= expected` 附件的会话或从相册选图时，会未经确认立即触发 `onSend()`！
  2. **提前收起相机泄漏全尺寸原始 JPEG**：`InlineCameraTray` 拍照先写 `cacheDir/inline_camera/raw_<ts>.jpg`，在 `onImageSaved` 中用组件级 `rememberCoroutineScope().launch` 执行压缩与 `finally { tempFile.delete() }`。若在 150~400ms 硬件快门窗口内收起相机托盘，`scope` 已取消，`launch` 代码块被静默丢弃，原始大图永久残留磁盘。
- **精确修复建议**：
  将相机直发意图封装为绑定 `(sessionId, captureToken)` 的一次性票据（参照 iOS `CameraSendIntent`），保存被拒或切换会话立即作废；`InlineCameraTray.onImageSaved` 在 `scope` 已取消时直接在回调内删除 `tempFile`，并在启动清理任务中清扫 `cacheDir/inline_camera`。

#### `FLOW-03-05` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/DraftAttachmentCheck.kt:42-55`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/AttachmentStore.kt:316-329`
- **触发路径与失效机制**：
  在不支持 `/v1/files` 的纯内联 OpenAI 兼容渠道上，`DraftAttachmentCheck` 将所有非图片文件归入纯文本内联分支：发送 `> 200 KiB` 的 PDF 会误报 `"当前渠道无法完整内联该文档，请拆分后发送"`（即便拆到 `< 200 KiB` 也会立即解码失败）；同时 `AttachmentStore` 已为上下文压缩实现了 `extractDocxPlainText`，却未接入 `readInlineTextFile`，导致 `.docx` 在内联渠道完全不可发。
- **精确修复建议**：
  在 `DraftAttachmentCheck` 中先判定文件格式是否支持纯文本/DOCX 内联提取，对 PDF 等二进制格式明确提示切换支持 Files API 或 Gemini 渠道；在 `readInlineTextFile` 中复用 `extractDocxPlainText`。

#### `FLOW-03-06` | **P2** | iOS Native *(App Group Share Extension)*
- **精确文件与行号**：
  - `ios/Nuwa/Services/ChatStore.swift:3521-3523, 3542-3600`
  - `ios/NuwaShareExtension/ShareViewController.swift:194-201, 354-365, 470-479`
- **触发路径与失效机制**：
  1. **分享导入失败死锁与 1h 后静默物理删除**：`consumeAppGroupShare` 进入导入前无条件执行 `consumedShareTokens.insert(token)`；若 `importFromFileWithOutcome` 因空间不足或并发导入互斥报错，虽保留了 `ShareInbox/<token>` 目录，但从不回滚移除内存中的 `token`，导致进程存活期内切前后台永不重试，1 小时后被 `cleanupStaleInboxEntries` 直接删光。
  2. **扩展进程 4 倍冗余拷贝与溢写重名风险**：`ShareViewController.copyFileAttachment` 对因超过 64 MiB 被拒的大文件未短路跳出 UTI 循环，继续在 `fileURL`、`public.data`、`public.item` 上重复跨进程拷贝 3~4 次；`> 64 KB` 文本溢写为 `shared_text_<sec>.txt` 时未走 `makeUniqueFileName`，若重名会导致整包分享被 `NuwaShareGroup.handoff` 拒绝。
- **精确修复建议**：
  `consumeAppGroupShare` 在 `lastError != nil` 时将 `token` 从 `consumedShareTokens` 移除以支持重试；`ShareViewController` 区分“体积超限确定性拒绝”立即终止 UTI 回退，且溢写文本文件统一经过 `makeUniqueFileName` 并在溢写失败超 2 MiB 时显式报错。

#### `FLOW-03-07` | **P2** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/app/App.tsx:283-310`
  - `chat-demo/src/components/chatInput/DragMask.tsx:40-53, 84-105`
  - `chat-demo/src/components/chatInput/ChatInput.tsx:111-114`
- **触发路径与失效机制**：
  1. `App.tsx` 与 `DragMask.tsx` 的 `onDragEnter` 分别仅在 `isArchiveDrag` 或 `!isArchiveDrag` 时递增 `depth`，但 `onDragLeave` 未做对称过滤即扣减 `depth`，且 `DragMask` 缺少 `window` `blur` / `dragend` / `Escape` 兜底复位——一旦系统拖拽在窗口外取消未补发 `dragleave`，全屏拖拽遮罩将永久卡死挡住整个界面。
  2. `ChatInput` 的最近相册勾选映射 `pickedPhotoMap` 仅存于局部 `useState`，切换会话再切回后草稿图片仍在但抽屉绿色对勾丢失，再次点击会重复添加同一照片。
- **精确修复建议**：
  对称维护拖拽 `depth` 并在 `window` `blur`/`dragend`/`drop`/`keydown(Escape)` 时强制清零收起遮罩；从当前会话 `draft.attachments` 的来源标识派生相册已选状态。

#### `FLOW-03-08` | **P3** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeInlineCamera.ets:447-471`
  - `harmony/entry/src/main/ets/native/NativeDraftStorage.ets:43-61`
- **触发路径与失效机制**：
  `NativeInlineCamera.handleTapToFocus` 硬编码竖屏后摄传感器坐标映射 `x = localY / h, y = 1 - localX / w`，未随平板/折叠屏横屏旋转（`rot === 1 || rot === 3`）及前置镜像变换，导致横屏或前摄点击对焦落入错误象限；`NativeDraftStorage.validAttachment` 漏校验 `excludeFromMemory` 的布尔类型约束。
- **精确修复建议**：
  复用 `NativeCameraCapture` 的旋转角与前摄镜像矩阵变换点击对焦坐标；在 `validAttachment` 中对齐 `NativeChatStorage.ets:269` 校验 `excludeFromMemory` 类型。

---

### Flow 04 — 上下文压缩与记忆回溯（`04 上下文压缩与记忆回溯`）

*对应流程规范：[`docs/flows/04-context-compaction-and-memory-recall.md`](./flows/04-context-compaction-and-memory-recall.md)*

#### `FLOW-04-01` | **P1** | 四端（Android / iOS / HarmonyOS / Web）
- **精确文件与行号**：
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/CompactionAttachmentPolicy.kt:24, 154-162`、`SponsoredSummarizer.kt:47`
  - iOS：`ios/Nuwa/Services/ContextCompaction.swift`、`ios/Nuwa/Services/MemoryRouting.swift:41`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeContextCompaction.ets:603-645, 1707`
  - Web：`chat-demo/src/services/chat/compaction.ts:396-440, 1463`
- **触发路径与失效机制**：
  经 700 轮 / 28 次连续压缩压测（`NuwaCompactionStressProbeTest`）实跑证实：
  1. 用户在第 1 轮开场连发多张规则/设定长图（如 `img_rule_1..3` 共 3 张世界观或排版截图），后续聊天发送 6 张附带 `"这张参考图做背景，色调不要太暗"` 的普通配图；
  2. 因 `RULE_ATTACHMENT_SIGNAL_REGEX` 包含极宽泛的日常高频词（`背景|不要|必须|对话`），后续普通图全部拿到与开场设定图相同的最高 `priority = 3` 并按 `roundIndex` 倒序排在前面；而 `opening` 开场保护槽位（如 `CompactionAttachmentPolicy.kt:158` `minWithOrNull`）**仅保护 1 张图**，导致第 2、3 张开场规则图被永久移出上下文！
  3. 与此同时，四端压缩总结请求入口仍硬编码 `imageCap = 0` / 过滤 `isImage`（除 iOS 开启可选离线 Vision OCR 外，均仅传纯文本文件名占位而不传图片），图片内容也未被转写进文字摘要。
- **精确修复建议**：
  收紧 `RULE_ATTACHMENT_SIGNAL_REGEX` 剔除孤立日常动词/名词（要求组合规则短语如 `规则|设定|人设|世界观|严禁|格式要求|system prompt`），并将首轮（`roundIndex == 0`）显式规则图片的保底配额从 1 张提升至最多 3~4 张（在 6 张总预算内优先保住开场锚点组图）。

#### `FLOW-04-02` | **P1** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/Services/AIClient.swift:1231, 1549, 1724, 2332`
- **触发路径与失效机制**：
  当压缩分块因输入超长（HTTP 413 / 400）触发二分拆分重试时，`StreamParams.compactionLimit`（`CompactionRequestLimit`）负责在发包前强制断言子请求 JSON 字节数严格小于父请求（否则抛 `requestNotSmaller` 熔断）。然而 `AIClient.swift` 仅在 `streamOpenAI`（第 `1724` 行）将 `compactionLimit` 传给了 `attachStreamingJSONBody`；**`streamAnthropic`（第 `1231` 行，且未使用流式临时文件直编入内存 `httpBody`）与 `streamGemini`（第 `2332` 行漏传该参数）完全绕过了 `compactionLimit?.admit(encoded.count)` 守卫**。
- **精确修复建议**：
  将 `streamAnthropic` 统一接入 `attachStreamingJSONBody(..., compactionLimit: params.compactionLimit)`，并在 `streamGemini` 显式透传 `compactionLimit: params.compactionLimit`。

#### `FLOW-04-03` | **P2** | Android / iOS
- **精确文件与行号**：
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/AttachmentStore.kt:633-666`（`extractDocxPlainText`）
  - iOS：`ios/Nuwa/Services/AttachmentStore.swift:466-488`（`readTextForCompaction`）
- **触发路径与失效机制**：
  1. **Android `.docx` 尾部规则无标记静默丢失与半截 UTF-8**：`extractDocxPlainText` 先从 `word/document.xml` 硬截断前 `512 KiB` 原始 XML 字节再调 `String(xmlBytes, UTF_8)` 剥离标签。Word XML 约 90% 为 `<w:pPr>/<w:rPr>` 样式标签，一份 1.5 万字排版文档其 `document.xml` 常超 1 MB：前 512 KiB 剥完标签不足 6,000 字，导致 `DocumentExcerpt.fit(text, 6000)` 认为未超限，**既丢失了文档后半部全部硬性条款，又未附加任何 `...[已截断]` 标记**，且 512 KiB 切点落在中文 3 字节中间时生成 `\uFFFD` 乱码。
  2. **iOS 大文本头尾硬切乱码与 GBK 污染**：`AttachmentStore.swift:483-486` 对 `> byteCap` 的文本文件直接按字节偏移切取 `headData`/`tailData` 并改用永不失败的 `String(decoding:as: UTF8.self)`，不仅大概率劈开首尾中文字符，更会把 GBK 编码的 `.txt`/`.csv` 解码成数千个 `\uFFFD` 替换符拼入压缩 Prompt（而 `<= byteCap` 小文件走 `String(data:encoding: .utf8)` 本可安全返回 `nil`）。
- **精确修复建议**：
  Android 改为通过流式 `ArchiveUtf8Reader` 边解压 `word/document.xml` 边剥离 XML 标签累积纯文本，再交由 `DocumentExcerpt.fit` 做前 70% + 后 30% 双端保留；iOS 对头尾字节切片做 UTF-8 续字节边界对齐（参照鸿蒙/Web）并校验替换符比例或回退 GB18030/UTF-16 解码。

#### `FLOW-04-04` | **P2** | HarmonyOS / iOS
- **精确文件与行号**：
  - HarmonyOS：`harmony/entry/src/main/ets/pages/NativeChat.ets:6829-6860`（`updateActiveCompactionSpan`）
  - iOS：`ios/Nuwa/Services/ContextCompaction.swift:1078-1097`、`ios/Nuwa/Services/ChatStore.swift:3076-3095, 4568-4597`
- **触发路径与失效机制**：
  1. **鸿蒙流式/压缩并发写覆盖**：实跑证实 `NativeChat.updateActiveCompactionSpan` 在当前会话正处于 `streaming === true` 且后台 `activeCompactSessionId` 正在并发压缩同一会话时，未做互斥拦截即直接改写 `this.history` 并触发 `save()`。
  2. **iOS 全局清压缩被在途懒加载复活 & 413 拆分丢场景**：用户在刚点击切换某未加载历史大会话（`loadSession` 已在 `persistenceQueue` 排队）瞬间触发 `clearAllHistoryCompactions`，随后落地的旧 `loadSession` 回调会将未清理的 `compactions` 和 `autoCompact = true` 重新写回内存与 SQLite；此外 `splitCompactionTarget` 折半拆分时未继承父块的 `target.scene`，导致 `.creative` 小说块在过渡章节突变为 `.general` 会议摘要体裁。
- **精确修复建议**：
  鸿蒙在后台压缩运行期间禁用或串行化同会话手动编辑摘要提交；iOS 为 `clearAllHistoryCompactions` 递增会话维护世代号拦截旧 `loadSession` 快照，并在 `splitCompactionTarget` 中显式继承父块 `target.scene`。

#### `FLOW-04-05` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/ContextCompaction.kt:590-603`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/screens/ChatScreen.kt:2343, 2366-2408`、`LiveReplyRows.kt:134-161`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/CompactionBatch.kt:73-84`
- **触发路径与失效机制**：
  1. **投影 `<context_memory>` 缺 XML 转义**：`toCompactionMessagePair` 直接拼接 `"<context_memory title=\"${span.title}\" ...>\n${span.summary.trim()}\n</context_memory>"`，用户手改摘要或导入备份中若含 `"` 或 `</context_memory>` 会破坏上下文 XML 标签边界。
  2. **发送前多批自动压缩进度 UI 冻结**：`ChatTimelinePane` 的 VSync 循环仅由 `viewModel.liveReply` 唤醒（不监听 `_uiState.compactingProgress`），且 `LiveReplyRows` 重建 `headerRow` 漏比对 `compactProgress`（同时漏判 `hasCharCalls` 导致导演 Pass 2 重挂载角色调用列表折叠用户已展开卡片），使内联压缩进度卡在首帧 `1/N` 不跳字。
  3. **`CompactionBatch` 线程封闭脆弱性**：内部共享 `ArrayDeque` 与非 `volatile` 计数器无 `Mutex` 保护，隐式依赖外部绝不从多线程调度器调用。
- **精确修复建议**：
  对 `span.title` 与 `span.summary` 执行 XML 属性与闭合标签转义；在 `compactProgress` 变化时唤醒 `publishPacedFrame()` 并纳入 `LiveReplyRows` 差异判定（连同 `hasCharCalls`）；在 `CompactionBatch` 内部加 `Mutex` 保护队列状态迁移。

#### `FLOW-04-06` | **P3** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/services/chat/compaction.ts:1139`、`compactionCoordinator.ts:163-164`
- **触发路径与失效机制**：
  `resolveActiveCompactions` 允许合法单轮闭区间 `startRoundIndex <= endRoundIndex`，但 `retryCompactionTargets` 写成了 `start >= end`，导致单轮失败记录（`start === end`）被过滤返回空数组（UI 不显示「只重试未完成段」按钮，而失败横幅状态残留）。
- **精确修复建议**：
  统一闭区间边界判定并在目标不足最小压缩轮数时自动清除陈旧 `failures` 记录。

---

### Flow 05 — 角色单聊 IM 与识图导卡（`05 角色单聊 IM 与识图导卡`）

*对应流程规范：[`docs/flows/05-character-im-and-vision-card-import.md`](./flows/05-character-im-and-vision-card-import.md)*

#### `FLOW-05-01` | **P1** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/pages/NativeChat.ets:4345, 5857, 9380-9395`
  - `harmony/entry/src/main/ets/native/NativeConversation.ets:293-305`（`appendBranch`）
- **触发路径与失效机制**：
  实跑 `verify_new_harmony.cjs` 证实：角色单聊首条消息为角色开场白（`greetMsg.parentId === null`）。当用户在角色单聊气泡上对开场白触发「重新生成」时，代码调用 `appendBranch(session, null, [retryPending])` 直接覆写了 `session.rootMessageId`：
  1. 原本挂在旧 `rootMessageId` 下的整棵可见对话历史（如 3 条消息）瞬间从 `visibleMessages` 中消失骤降为 **1 条**（被藏进角色 IM 页根本没有 `< 1/2 >` 切换器的隐藏根分支）；
  2. 紧接着 `prepareRequestMessages` 因找不到前序 `user` 消息直接抛出 **`"会话或账号已切换，请重试"`**，留下孤立报错空会话！
- **精确修复建议**：
  在角色会话（`character_chat`）中禁止对 `parentId === null` 的静态角色卡开场白显示/执行「重新生成」；对普通角色回复的重生成对齐 Android `beginCharacterRetry` / `resolveCharacterRetry` 原地安全替换语义（新回复完整成功前保留原回复快照，失败自动回退）。

#### `FLOW-05-02` | **P1** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/Views/ChatView.swift:983, 1511, 2060-2082`
  - `ios/Nuwa/Services/ChatStore.swift:1376-1424`（`regenerateReply`）
- **触发路径与失效机制**：
  iOS 角色单聊模式（`isCharacterSession == true`）在 UI 层隐藏了所有 `< 1/2 >` `BranchSwitcherView` 分支切换器，但点击历史或末尾角色气泡「重新生成」时：确认弹窗文案仍提示可通过 `< 1/2 >` 切回，且底层 `ChatStore.regenerateReply` 依然调用 `appendBranch` 创建新分支并切换 `selectedChildId`。一旦重试过程中断网报错，或对中段角色回复点了重生成，原本的角色回复及后续全部剧情分支即永久不可达（对开场白点重试则在 `guard targetIdx >= 1` 处静默无响应）。
- **精确修复建议**：
  隐藏开场白气泡上的「重新生成」入口；在 `isCharacterSession` 下对齐 Android `beginCharacterRetry` 原地替换机制（仅在 `done` + `end_turn` + 非空回复完成时替换目标回复，报错/中断无损保留原回复，中段重试明确提示将截断后续回复或开放分支切换器）。

#### `FLOW-05-03` | **P1** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeCharacterVision.ets:108-120`
- **触发路径与失效机制**：
  用户选择无内嵌元数据的普通角色立绘/设定图并确认启用 AI 视觉识图导卡时，`extractNativeVisionCard` 硬编码构造 `{ serverId: '', isImage: true, dataUrl: 'data:image/jpeg;base64,...' }` 直接调用 `client.send`。然而在 Nuwa 主力的 `deepseek-account`、`rankai-free`（DeepSeek 原生通道）及 `api.deepseek.com` 渠道下，图像必须先经 `/files` 接口上传获取 `file_id`（`serverId`）才能被模型识别（对比 Android `CharacterVisionImage.attach` 已专门区分两步 `/files` 上传与三协议 Base64 内联），导致鸿蒙端在上述主力渠道下无法完成 AI 识图导卡。
- **精确修复建议**：
  在 `extractNativeVisionCard` 中复用 `NativeChatAttachments.upload`（针对需要 `file_id` 的 DeepSeek / RankAI 渠道先上传缩放后的 JPEG 获取 `serverId`，识卡结束后清理临时状态），第三方 OpenAI / Anthropic / Gemini 渠道保留内联 DataURL / `inlineData`。

#### `FLOW-05-04` | **P2** | Android / HarmonyOS
- **精确文件与行号**：
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/CharacterCreationService.kt:175-346`（`splitStreamingCharacterBubbles`）、`ui/screens/CharacterMessageRows.kt:300`
  - HarmonyOS：`harmony/entry/src/main/ets/pages/NativeChat.ets:9118-9197`
- **触发路径与失效机制**：
  1. **Android 角色流式列表气泡每行反复 `2 -> 1 -> 2 -> 1` 跳闪与围栏切碎**：实跑 `NuwaNewBugsVerifyTest` 证实，当角色回复输出无空行的紧凑 Markdown 列表（`- 线索一\n- 线索二\n- 线索三`）时，每刚输出 `\n` 的瞬间下一行尚未收到 `- `，分气泡状态机误以为列表已结束立即把前半段定稿拆成 2 个气泡；几毫秒后收到 `- ` 又合并回 1 个气泡，造成界面剧烈跳闪；同时围栏扫描未限定行首，代码块内出现行中 ```` ``` ```` 字符串时会被提前拦腰切碎成两个破损气泡；且长按角色气泡复制（`CharacterMessageRows.kt:300`）直接复制了含 `[citation:1]` 内部标记的 `row.text`。
  2. **HarmonyOS 角色流式漏渲染引用角标且每帧重算 4 次**：`NativeChat.ets:9120-9178` 的流式分支直接切分裸 `liveMsg.content` 而未像完结分支（第 `9196` 行）那样先调 `withCitationMarkers(...)`，导致流式期间联网角标完全不显示、结束瞬间突然跳出；且同一渲染帧内以相同参数重复调用了 4 次 `splitStreamingCharacterBubbles`。
- **精确修复建议**：
  在 `splitStreamingCharacterBubbles` 遇到列表行刚换行时等待下一行首个非空字符到达后再判定是否切分气泡，代码围栏严格匹配行首 `0..3` 空格 + `>=3` 反引号/波浪号；Android 复制角色气泡时剥离 `[citation:N]`；鸿蒙在流式分气泡前统一注入 `withCitationMarkers` 并单次求值复用切分结果。

#### `FLOW-05-05` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/screens/ChatScreen.kt:1552`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/screens/CharacterCreationSheets.kt:2591-2661`（`ActiveRoleCreationComposerBar` 第 `2615` 行 `CHARACTER_CHAT` 分支）
- **触发路径与失效机制**：
  `ActiveRoleCreationComposerBar` 专门为 `SessionRoleMode.CHARACTER_CHAT` 实现了角色记忆条数徽章、一键**「提炼关键记忆」**胶囊按钮与绑定世界书快捷胶囊（第 `2615-2660` 行）；但其唯一挂载点 `ChatScreen.kt:1552` 写成了 `if (activeRoleBinding != null && activeRoleBinding.mode == SessionRoleMode.CREATION_SESSION && ...)`，导致整个 `CHARACTER_CHAT` 快捷栏成为 100% 不可达死代码，用户在 1v1 角色聊天进行中失去了输入框上方的一键提炼记忆入口。
- **精确修复建议**：
  将 `ChatScreen.kt:1552` 的挂载条件放宽为允许 `SessionRoleMode.CREATION_SESSION` 与 `SessionRoleMode.CHARACTER_CHAT` 双模式渲染。

#### `FLOW-05-06` | **P2** | HarmonyOS / iOS / Desktop-Qt
- **精确文件与行号**：
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeCharacterStudio.ets:1264, 1289-1334, 1569-1583`、`NativeChat.ets:4582-4584`
  - iOS：`ios/Nuwa/Services/CharacterStudioStore.swift:684-700`、`ios/Nuwa/Views/CharacterCreationSheets.swift:610-613, 1440-1442`
  - Desktop-Qt：`desktop-qt/src/Dialogs.cpp:525-537, 676-688`
- **触发路径与失效机制**：
  1. **HarmonyOS 超大 `.charx` 头像被二进制硬截断写出坏图**：导入嵌入头像 `> 8 MiB`（`MAX_CHARX_AVATAR_BYTES`）的 `.charx` 角色卡时，`parseCharxBytes` 与 `inflateBounded` 直接截取前 8 MiB 半截压缩/未压缩前缀字节返回并写入 `avatars/avatar_<id>.<ext>`，持久化为无法解码的损坏图片。
  2. **iOS 高清立绘全量位图解码尖峰与失败暂存残留**：`CharacterStudioStore.saveAvatarImageData` 直接调用 `UIImage(data:)` 全分辨率解码 PNG 原图（常见 4000x6000 立绘瞬间占用 ~100MB RGBA 堆内存）而非 `CGImageSourceCreateThumbnailAtIndex` 流式下采样；且编辑弹窗在保存异步落库期间被手势下拉关闭并随后抛错时，`discardUncommittedAvatars()` 未被触发。
  3. **Desktop-Qt 选图即落盘无孤儿回收**：`Dialogs.cpp:pickAvatarFile` 选图当下即复制至 `character_avatars/char_<uuid>.<ext>`，取消编辑、换图或删卡均不回收旧文件。
- **精确修复建议**：
  鸿蒙对超出 `MAX_CHARX_AVATAR_BYTES` 的 `.charx` 头像返回 `undefined` 安全跳过（或放宽至 16 MiB 后经 `ImageSource` 降采样重编码）；iOS `saveAvatarImageData` 改用 `ImageIO` 流式缩略图下采样并在保存 `catch` 兜底清理未提交头像；Desktop-Qt 在保存事务提交时才落盘正式头像并在删卡时联动清理。

---

### Flow 06 — 创作项目工作室、世界书与导演调度（`06 创作项目工作室、世界书与导演调度`）

*对应流程规范：[`docs/flows/06-project-studio-worldbook-and-director.md`](./flows/06-project-studio-worldbook-and-director.md)*

#### `FLOW-06-01` | **P1** | 三端（Android / iOS / HarmonyOS）
- **精确文件与行号**：
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/CharacterCreationService.kt:520`
  - iOS：`ios/Nuwa/Services/CharacterCreationService.swift:475`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeCharacterStudio.ets:957`
- **触发路径与失效机制**：
  在多角色群像创作项目（`CREATION_SESSION`）的导演统筹阶段（Pass 1 & Pass 2），`buildCreationDirectorSystemPrompt` 构建演员阵容名册时仅拼接了统计字面量 `"｜已有记忆 ${c.memories.size} 条"`，**未将任何角色的常驻/置顶核心记忆（`isPinned == true`，如关键剧情伏笔 `"青铜钥匙...7419"` 或最新关键状态槽位）注入导演 System Prompt**（Android 与鸿蒙生产函数直跑均已实证）。结果导演在编排剧情与决定 `<call_character>` 调度指令时对角色已沉淀的长期记忆完全失明，极易写出与角色既有经历冲突的调度铺垫。
- **精确修复建议**：
  三端在 `buildCreationDirectorSystemPrompt` 中为每位在场演员摘录注入高优先级常驻记忆（`isPinned`）与最新活跃可变状态槽位摘要（单角色受控在 ~200~300 字预算内，并严格过滤他人不可见的私密槽位或仅向导演开放）。

#### `FLOW-06-02` | **P1** | iOS / HarmonyOS
- **精确文件与行号**：
  - iOS：`ios/Nuwa/Services/KnowledgeDatabase.swift:898-902`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeCharacterStudio.ets:733-737`
- **触发路径与失效机制**：
  世界书词条的 `activationMode` 定义了 `always`（常驻）、`keyword`（关键词触发）与 `manualOnly` / `'manual'`（仅用户手动挂载，禁止自动触发）。Android 已修复该过滤条件；但 iOS 第 `900` 行 `($0.activationMode == .keyword || (forCharacter == nil && $0.activationMode == .manualOnly))` 与鸿蒙第 `735` 行 `(e.activationMode === 'keyword' || (forCharacter === undefined && e.activationMode === 'manual'))` 仍在导演视角（`forCharacter == nil / undefined`）下将 `manual` 词条视同 `keyword` 自动参与匹配召回。实跑鸿蒙 `retrieveLocalKnowledge` 证实，本应严格封存的 `activationMode: 'manual'` 终局剧透设定被自动召回注入 `<worldbook_recalled_context>`。
- **精确修复建议**：
  移除 iOS `KnowledgeDatabase.swift:900` 与鸿蒙 `NativeCharacterStudio.ets:735` 中 `forCharacter == nil / undefined` 对 `manualOnly` / `'manual'` 的自动放行分支，确保手动词条仅在用户显式勾选激活时注入。

#### `FLOW-06-03` | **P1** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/StudioPackageCodec.kt:71, 142, 277-278`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/StudioImportPlan.kt:53-55, 85-90, 108-110`
- **触发路径与失效机制**：
  用户导出全量角色工坊备份或单项目包（`exportAllStudioDataJson` / `exportProjectPackageJson`）并在本机重导入恢复时：
  1. 导出时 `StudioPackageCodec` 写了 `put("persona", c.combinedPersona)` 而**未持久化独立的 `"personality"` 字段**；
  2. 导入解析时 `personality` 被置为空串 `""`，而 `persona` 装入了合并后的 `combinedPersona`；
  3. 进入 `StudioImportPlan.matches(local, incoming)`（第 `108-110` 行）执行字段等价性比对时，任何原本 `local.personality` 非空的角色卡均因 `local.personality != ""` 判定为“同名冲突异构角色”，触发 `nuwa:character:1:<id>` 重分配新 UUID 克隆出一套重复角色卡，并级联改写 `CreationGroup.characterIds`，导致所有项目组也被全套复制一份！
- **精确修复建议**：
  在 `StudioPackageCodec` 导出 JSON 中显式保留 `"personality": c.personality` 与原始 `"persona": c.persona`（读取端兼容旧包回退），并在 `StudioImportPlan.matches` 中同时允许 `combinedPersona` 语义等价去重。

#### `FLOW-06-04` | **P2** | HarmonyOS / Android / iOS
- **精确文件与行号**：
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeCharacterStudio.ets:1152-1165`、`NativeCharacterStudioSheets.ets:567-588, 958-973`
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/MemorySlotPolicy.kt:15-35`、`StudioImportPlan.kt:59-62`、`StudioPackageCodec.kt:254-267`、`CharacterCreationService.kt:712-731`
  - iOS：`ios/Nuwa/Services/CharacterCreationService.swift:854-867, 940-953`
- **触发路径与失效机制**：
  双轨角色记忆提炼与槽位去重在三端存在以下边界失真：
  1. **鸿蒙 JSON 提取遇前导方括号返回 0 条 & 表单隐藏 `slotKey` 污染不可变记忆**：实跑证实 `NativeCharacterStudio.ets:1152` 的 `parseMemoryMutationsJson` 未像 Android `MemoryArrayReader` 那样跳过散文方括号，模型回复前导含 `[近期对话]` 时直接解析失败返回 `0` 条；同时 `NativeCharacterStudioSheets.ets:958-973` 在用户选“状态”填了 `newMemSlotKey` 后切回不可变类目“事件/偏好”并勾选“常驻”时未清空隐藏的 `newMemSlotKey`，提交时隐藏槽位强制将 `isPinned` 改为 `false` 并降级为可被覆盖的可变状态槽！
  2. **Android 译名关系槽坍缩、未归一化槽重导崩溃与后台误调推理模型**：`MemorySlotPolicy.kt:15` 的 `TARGET_REL_SLOT_REGEX` 不允许中文译名间隔号 `·`（`\u00B7`）或 `>8` 字人名，导致 `"对阿尔·泰尔的立场"` 与 `"对伊丽莎白·斯旺的立场"` 双双落入第 `34` 行坍缩为单一全局槽 `"当前阵营立场"` 互相覆盖；`StudioImportPlan.kt:60` 对未先经 `MemorySlotPolicy.forSnapshot` 归一化的旧包重复 `slotKey` 直接抛 `IllegalArgumentException` 中止整包导入；且 `CharacterCreationService.kt:717` 后台提炼记忆使用 `settings.effectiveModel(thinking = false)` 而非 `CharacterTurnPolicy.synthesisModel`，在自定义 `deepseek-reasoner` 渠道下每轮后台静默消耗昂贵推理模型。
  3. **iOS 同前缀人名关系槽互相覆盖**：`CharacterCreationService.swift:940-953` 的 `slotsMatch` 只要目标名长度 `>= 2` 且 `ta.contains(tb) || tb.contains(ta)` 即视为同一槽位，群像剧中 `"林晚"` 与 `"林晚秋"`、`"二皇子"` 与 `"皇子"` 的关系记忆会在 `add` 时被互相覆写抹除。
- **精确修复建议**：
  鸿蒙移植 `MemoryArrayReader` 无歧义顶层对象数组扫描器并在切换记忆类目时清空 `newMemSlotKey`；Android `TARGET_REL_SLOT_REGEX` 纳入 `·/-/_` 并保护 `"对..."` 前缀不坍缩至全局槽、导入前先跑 `MemorySlotPolicy.forSnapshot`、后台提炼改用 `synthesisModel`；iOS `slotsMatch` 改为精确规范化目标名匹配而非子串包含。

#### `FLOW-06-05` | **P2** | 四端（Android / iOS / HarmonyOS / Desktop-Qt）
- **精确文件与行号**：
  - Android：`ChatViewModel.kt:4195-4208, 4941-5000`、`ChatScreen.kt:2233-2235`、`DirectorReply.kt:101, 128`、`WorldbookDraft.kt:45`、`CharacterCreationSheets.kt:252-259, 1965-1972`
  - iOS：`ChatStore.swift:5052-5054, 5236-5238`
  - HarmonyOS：`NativeCharacterStudioStorage.ets:33-63, 232, 338-349`
  - Desktop-Qt：`desktop-qt/src/AiOrchestrator.cpp:318-329, 888-896`、`desktop-qt/src/KnowledgeDatabase.cpp:938-953`
- **触发路径与失效机制**：
  1. **Android 导演回合绕过标准流守卫与世界书空格误拆词**：`executeCreationDirectorTurn` 结束触发自动 TTS 未检查 `stopReason != "refusal"` 与非空文本、第 `4998` 行绕过 `TurnGeneration.publish` 直接写 `_liveReply.value`、流式阶段无 WAL 崩溃恢复 `enqueueCheckpoint`；`DirectorReply` 未在首个 `TextDelta` 闭合思考计时器导致思考秒数计入整段规划生成耗时；`ChatScreen.kt:2233` 用 `invocationsByMessageId.keys.size` 作 `remember` 键漏检等键数更新；`WorldbookDraft.kt:45` 用含 `\s+` 的正则拆分关键词，把英文专名 `"Night City"` 拆成高频词 `"Night"` 和 `"City"` 造成每轮误触发；删除角色后知识沙箱 `sandboxPerspectiveCharId` 未复位。
  2. **iOS 导演后台完成突然外放 TTS**：`executeCreationDirectorTurn` 两处出口触发自动 TTS 均漏掉了普通对话（`ChatStore.swift:2418`）具备的 `UIApplication.shared.applicationState == .active` 前台守卫，用户切后台等待长篇群像合成时会在锁屏/其他应用中突然播报语音。
  3. **HarmonyOS 工坊主线程 64 MiB 同步单次读写阻塞**：`NativeCharacterStudioStorage` 在 UI 主线程单次分配最高 `32/64 MiB` 缓冲并调用未循环的 `fileIo.readSync` / `writeSync` + `fsyncSync`（含外部 SAF/FUSE Picker fd），易导致掉帧或 FUSE 部分写报错 `'Short write'`。
  4. **Desktop-Qt 导演早停函数未接线 & 多项目 FTS4 检索饥饿**：`shouldCutoverToCharacterExecution()` 已编写单测但未在 `startDirectorPass1` 的 `textDelta` 中调用，导演幻觉代答角色台词时无法提前断流止损；`KnowledgeDatabase::queryFtsCandidates` 的 SQL `LIMIT 64` 未在 `WHERE` 层过滤当前 `groupId`/`characterId`，多项目高频词占满前 64 行导致当前项目 FTS 加权饥饿失效。
- **精确修复建议**：
  对齐导演回合与普通流式回合的生成栅栏、WAL 检查点、拒答过滤及 iOS 前台状态 TTS 守卫；Android `WorldbookDraft` 仅按标点/换行切分关键词，`remember` 直接依赖 Map 引用；鸿蒙工坊存储改为 256 KiB 异步分块循环读写；Desktop-Qt 接入 `shouldCutoverToCharacterExecution` 并在 FTS SQL 查询层下推 `owner_id` 过滤条件。

#### `FLOW-06-06` | **P3** | iOS / HarmonyOS
- **精确文件与行号**：
  - iOS：`ios/Nuwa/Views/CharacterCreationSheets.swift:1996`、`ios/Nuwa/Services/SessionDrawerSnapshot.swift:72-84`、`ios/Nuwa/Views/ChatTimeline.swift:591`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeCharacterStudioSheets.ets:86-90, 1252-1268`、`harmony/entry/src/main/ets/pages/NativeChat.ets:4393-4402`
- **触发路径与失效机制**：
  iOS 保存创作项目时用无序 `Array(selectedCharIds)`（源自 `Set<String>`）随机打乱底部角色芯片排列顺序，且 `SessionDrawerSnapshot` 与 `ChatTimeline` 用大写 `uuidString` 查字典在外部导入小写 UUID 时失配；鸿蒙 `NativeCharacterAvatar.monogram()` 用 `slice(0, 1)` 切 Emoji 角色名产生孤立代理项乱码、编辑世界书误将 `createdAt` 覆写为 `now`、点击阵容芯片 `@提及` 直接尾拼字符串而忽略输入框当前光标选区。
- **精确修复建议**：
  iOS 按角色名册顺序稳定过滤保存 `characterIds` 并在绑定字典加载时统一 `.uppercased()`；鸿蒙改用 `Array.from(trimmed)[0]` 取首字、保留已有世界书 `createdAt` 并走 `insertComposerText` 按光标选区插入 `@角色名`。

---

### Flow 07 — 本地存储、懒加载与全文检索（`07 本地存储、懒加载与全文检索`）

*对应流程规范：[`docs/flows/07-storage-sqlite-idb-and-fts-search.md`](./flows/07-storage-sqlite-idb-and-fts-search.md)*

#### `FLOW-07-01` | **P1** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/data/HistorySearch.kt:55-68, 95-103`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/data/HistorySql.kt:33-53`（`readSessionPayload`）
- **触发路径与失效机制**：
  当 `SearchJournal` 存在尚未消费完的后台索引票据，且某条非当前打开的历史长会话 `payload_json > 64 KiB`（`maxChars = 65536`）时：
  1. 在实时未入索引直扫阶段（`HistorySearch.kt:55-68`），`readSessionPayload(id, maxChars = 65536)` 对超 64 KiB 会话返回 `null` 并置 `partial = true`；
  2. 随后在 FTS4 倒排检索阶段（第 `95-103` 行），该会话若已在 FTS 中命中正文，会进入 `if (!hit.matchedTitle && hit.sessionId in queued)` 分支再次调用同一带 64 KiB 上限的 `current(hit.sessionId)` 得到 `null`——代码既未回退读取完整 JSON 做精确校验，也未落入 `else` 分支采纳 FTS 命中，**直接将该长会话的正文命中 100% 静默丢弃**！
- **精确修复建议**：
  在 `HistorySearch.kt:98` 的 `hit.sessionId in queued` 核验分支中，当 `current(hit.sessionId)` 因 `> 64 KiB` 返回 `null` 时，回退调用无 `maxChars` 截断的 `ChatDatabase.readRawSessionJson` + `SearchTokenizer.extractMessageTextFromSessionJson` 完成单消息流式核验。

#### `FLOW-07-02` | **P1** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeChatStorage.ets:412-424, 482-503, 881-890, 963-974`
- **触发路径与失效机制**：
  流式回复中途应用被强杀，磁盘 `session-<uuid>.json` 中助手消息为 `"status": "streaming"`，`index.json` 的 `entry.digest` 也是该 `"streaming"` 文本的 SHA-256。冷重启后 `readIndexedConversation`（第 `881-890` 行）校验原始摘要通过后，调用 `recoverInterruptedConversation(session)` **在内存中就地将状态改为 `"stopped"` 却未重算落盘，还将旧磁盘 `entry.digest` 绑定到 `searchSnapshotDigests`**。当会话总数 `> 512` 条且用户点击切换会话触发纯选择保存 `saveConversations(ctx, state, [])` 时，`captureSelection` 将该会话放入 `selectionChecks`，进而在 `commitHistory`（第 `966` 行）校验 `sessionDigest(JSON.stringify(check.session)) !== check.entry.digest` 时**当场抛出 `Error('Incremental native history omits a changed session')`**，每次切换会话保存均失败直至触发全量写盘。
- **精确修复建议**：
  令 `recoverInterruptedConversation` 返回布尔值指示是否发生了状态收敛；若发生了收敛，不将其关联旧磁盘 `entry.digest`，并在 `captureSelection` 中检测到内存摘要已偏离磁盘摘要时将该会话自动并入 `dirtySessionIds` 增量重写快照。

#### `FLOW-07-03` | **P1** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/services/chat/sessionStore.ts:404, 697, 713, 724-765, 837-856`
- **触发路径与失效机制**：
  1. **取消置顶被在途懒加载静默复活覆写回 IDB**：对尚未驻留 `sessionCache` 的已置顶会话，点击会话触发异步 `ensureSessionLoaded(id)` 期间（或紧邻时刻）执行「取消置顶」：`togglePinSession` / `setSessionsPinned` 执行 `delete next.pinnedAt`，使最新 `summary` **不再拥有自有属性键 `'pinnedAt'`**。随后 `ensureSessionLoaded` 在第 `404` 行执行 `{ ...settled, ...summary }`——由于 `summary` 上无 `pinnedAt` 键，展开语法**不会覆盖 `settled.pinnedAt` 的旧时间戳**，紧接着第 `407` 行触发 `persist(id)` 反手把旧置顶状态重新写回 IndexedDB！
  2. **全库维护竞态与批量置顶事务风暴**：`applySessionMaintenance`（第 `837` 行）全库批量更新期间未递增 `historyEpoch`，在途 `ensureSessionLoaded` 返回后会把旧会话写回覆盖维护结果；`setSessionsPinned` 批量置顶 N 条会话时在 `forEach` 内逐条触发 N 次全列表重排渲染与 N 个独立 IDB `readwrite` 事务。
- **精确修复建议**：
  将 `sessionStore.ts:404` 改为显式 `{ ...settled, ...summary, pinnedAt: summary.pinnedAt }`（对齐 `backup.ts:73`）；`applySessionMaintenance` 同步递增 `historyEpoch` 作废在途旧读；`setSessionsPinned` 改为单次状态合并更新 + 单一 IDB 批量写事务。

#### `FLOW-07-04` | **P1** | Desktop-Qt
- **精确文件与行号**：
  - `desktop-qt/src/ChatDatabase.cpp:60-67, 424-429`
  - `desktop-qt/src/KnowledgeDatabase.cpp:820-829`
  - `desktop-qt/src/main.cpp:28`
  - `desktop-qt/src/MainWindow.cpp:545, 657-672`
- **触发路径与失效机制**：
  1. **SQLite 0ms 写锁竞态报错**：主线程 `ChatDatabase::db()` 开启了 WAL 但**漏设 `PRAGMA busy_timeout`（默认 0ms 零等待）**，而侧边栏刷新 350ms 后启动的后台线程 `updateHistoryIndex` 会对同一个 `nuwa_chat.db` 开启写事务回填 FTS5 词元；用户在后台建索引提交瞬间发消息或保存回复会 0ms 立即撞上 `SQLITE_BUSY` 弹出“消息未保存”。
  2. **跨库附着保存角色调用主键冲突回滚**：`upsertCharacterCallInTx` 在 `attached == true`（由 `ChatDatabase::saveSession` 跨库附着调用）时省略了 `OR REPLACE`，导致对含已有 `CharacterInvocationRecord` 的会话重复保存或重试落盘时必撞 `UNIQUE` 主键冲突回滚整笔事务。
  3. **只读安装目录硬编码与冷启动预取脱节**：`main.cpp:28` 硬编码数据目录为 `applicationDirPath()/data`，安装到 Windows `C:\Program Files` 或 macOS 签名 `.app` 包内时无写权限直接失败；冷启动 `loadChatHistory("")` 预取最新会话入内存却未赋 `m_activeSessionId` 且未将收敛后的 `"stopped"` 状态写回磁盘。
- **精确修复建议**：
  为 `ChatDatabase::db()` 设置 `PRAGMA busy_timeout = 5000`；在 `upsertCharacterCallInTx` 附着模式下使用 `ON CONFLICT(id) DO UPDATE WHERE session_id = excluded.session_id`（兼顾幂等重试与跨会话防碰撞）；数据目录优先使用 `QStandardPaths::AppLocalDataLocation`；冷启动预取同步修正落盘或按需延迟加载。

#### `FLOW-07-05` | **P2** | 四端（Web / HarmonyOS / Android / iOS）
- **精确文件与行号**：
  - Web：`chat-demo/src/components/sider/Sider.tsx:116-119, 396-405`、`chat-demo/src/services/chat/sessionGroups.ts:39`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeSearchText.ets:124-142`
  - Android：`ChatDatabase.kt:524-545`、`SessionDrawer.kt:217, 1527-1545`、`DrawerRows.kt:91-188`、`KnowledgeDatabase.kt:127-146`、`SearchIndexDatabase.kt:160, 234, 295`
  - iOS：`ios/Nuwa/Services/KnowledgeDatabase.swift:188, 329-348, 699, 999`
- **触发路径与失效机制**：
  1. **Web 侧栏全文检索硬截断在 60 条 & 夏令时自然日错组**：`Sider.tsx:116` 调用 `searchSessionIdsByContent` 写死 `limit: 60`（低配 `30`）且未随滚动 `renderLimit` 扩容，命中超 60 条时后续结果永远无法滚出；`sessionGroups.ts:39` 用 `Math.floor((now - startOfDay(updatedAt)) / 86_400_000)`，在夏令时 23h/25h 切换日会把“昨天”归入“今天”或把“今天”提前归入“昨天”。
  2. **HarmonyOS 搜索摘要切片劈开 Emoji 代理对**：`extractSearchSnippet` 按固定 UTF-16 偏移 `[bestPos - 16, bestPos + bestLen + 36)` 截断，边界落在 4 字节 Emoji / 生僻汉字代理对中间时产出孤立代理项 `\uFFFD`。
  3. **Android 遗留 `searchSessionIds` 无事务 500 次自提交与标题搜索丢角色前缀**：`ChatDatabase.searchSessionIds` 循环外无事务执行最多 500 次写盘且损坏行永不标记会饿死回填；`DrawerSessionRow` 在标题搜索高亮分支漏拼 `"${character.name} · "` 前缀（且 `buildDrawerRowsSnapshot` 计算的日期分组头被 `SessionDrawer.kt:217` 全量丢弃造成冗余计算）。
  4. **无内容 FTS4 软删除死词元无限膨胀 & iOS 删卡残留**：Android、iOS 与 Desktop-Qt 的 `content=""` FTS4 表在编辑/删除时仅置 `docs.active = 0`，无阈值重建机制；iOS `deleteCharacter` 未同步清洗世界书 `allowed_character_ids_json`，且 `loadCharacterCalls` 未校验 `sqlite3_step` 退出码是否为 `SQLITE_DONE`。
- **精确修复建议**：
  Web `Sider` 搜索 `limit` 随滚动分页动态递增，`groupSessions` 改用 `Math.round((startOfDay(now) - startOfDay(updatedAt)) / DAY)`；鸿蒙摘要边界对齐 UTF-16 代理对；Android 废弃或事务化 `searchSessionIds` 并保留搜索命中角色前缀；三端在空闲维护期当 `COUNT(active=0) > COUNT(active=1)` 且超阈值时执行一次 FTS 重建，iOS 补齐 `allowedCharacterIds` 级联清理与 `SQLITE_DONE` 校验。

---

### Flow 08 — 备份导入导出与一键迁移（`08 备份导入导出与一键迁移`）

*对应流程规范：[`docs/flows/08-backup-export-import-and-migration.md`](./flows/08-backup-export-import-and-migration.md)*

#### `FLOW-08-01` | **P0** | Capacitor Android & iOS 壳（`chat-demo/android`, `chat-demo/ios`）
- **精确文件与行号**：
  - `chat-demo/android/app/src/main/java/com/rankchord/nuwa/MigrationWebViewActivity.java:146, 158, 743-765`
  - `chat-demo/android/app/src/main/java/com/rankchord/nuwa/PlatformAuthActivity.java:121`
  - `chat-demo/ios/App/App/MigrationWebViewController.swift:149, 159, 577-590`
- **触发路径与失效机制**：
  1. **生产版开启全局 WebView 远程调试暴露全部密钥与聊天库**：虽然 `MainActivity.java:275` 正确按 `FLAG_DEBUGGABLE` 控制调试开关，但 `MigrationWebViewActivity.java:146` 与 `PlatformAuthActivity.java:121` 硬编码调用了 `WebView.setWebContentsDebuggingEnabled(true)`。**在 Android 中该静态开关作用于整个应用进程的所有 WebView**——只要用户在正式 Release 包打开过一次登录或迁移页，主界面 WebView 即被永久开启 USB Chrome DevTools 调试，物理连接即可直接读取 `localStorage` 全部 Token/API Key 与 IndexedDB 聊天记录！同理 iOS 壳 `MigrationWebViewController.swift:159` 无 `#if DEBUG` 保护硬编码 `wv.isInspectable = true`。
  2. **Android `@JavascriptInterface` 无源站限制 & iOS `WKWebView` 强引用永久泄漏**：`MigrationWebViewActivity` 注入 `AndroidMigrationBridge` 但未限制顶层导航域名，也未在 `onBlobDownloaded` 校验当前主帧 Origin 是否为 `https://chat.deepseek.com`；iOS 壳 `userContentController.add(self, name: "iOSMigrationBridge")` 形成 `self -> webView -> userContentController -> self` 强引用环且关闭时未 `removeScriptMessageHandler`，每次打开迁移页永久泄漏整棵 WebKit 视图与 700ms 轮询定时器（注：原生 `android-native` 与 `ios/Nuwa` 已修复上述两项，旧 Capacitor 壳若仍保留构建或发包则必须同步硬化）。
- **精确修复建议**：
  立即将 Android 两处 `setWebContentsDebuggingEnabled` 改为绑定 `(getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0`，iOS `wv.isInspectable = true` 包裹进 `#if DEBUG ... #endif`；为 Capacitor 壳同步原生端的 `MigrationPolicy` 源站守卫与 `WeakScriptMessageHandler` 弱引用解绑。

#### `FLOW-08-02` | **P1** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeHistoryExport.ets:61`
  - `harmony/entry/src/main/ets/native/NativeChatStorage.ets:1480-1506`
  - `harmony/entry/src/main/ets/native/NativeChatBackup.ets:2587, 2604`
- **触发路径与失效机制**：
  经 HarmonySDK 编译器实跑（`Probe H1`）证实：当历史会话中包含旧版或外部迁移遗留的元数据 `size === 0`（但本地磁盘文件真实存在且非空）的文档附件时，应用冷启动走 `loadConversations(ctx, true)` 仅加载摘要（历史会话处于 `unloaded === true`）。此时用户执行全量备份导出，`NativeHistoryExport.ets:61` 调用 `storage.loadConversation(context, id, true)` **省略了第 4 个参数 `retainImages`（默认为 `false`）**，导致 `NativeChatStorage.ets:1504` 跳过 `restoreLocalDocumentSizes`，随后 `NativeChatBackup.ets:2587` 校验大小时当场抛出 **`Error: 附件原件大小无效。`**，整包全量备份直接崩溃中断！
- **精确修复建议**：
  将 `harmony/entry/src/main/ets/native/NativeHistoryExport.ets:61` 修改为 `session = await storage.loadConversation(context, id, true, true);`，确保导出按需水合时回填本地真实文档字节数。

#### `FLOW-08-03` | **P1** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/IncompleteHistoryZip.kt:32-112`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/HistoryFileReader.kt:130, 172, 215, 231-265`
- **触发路径与失效机制**：
  实跑 `NuwaNewBugsVerifyTest` 证实：当按条目名字典序打包的 v3 备份 ZIP（`chat_session_index.json` 位于 `chat_sessions/s1.json..s3.json` 之前）因下载中断在 `s3.json` 处截断丢失尾部中央目录时，`IncompleteHistoryZip.recover` 成功流式抢救出 `s1, s2` 两个完整会话（`layout.sessions == 2`），但同时也原样保留了登记有 3 个会话 ID 的 `layout.index`。随后 `LargeZipReader.prepare()`（`HistoryFileReader.kt:215`）即使在 `recovering == true` 抢救模式下仍无条件调用 `verifyIndex(it)`，因索引条数 `3 != 2` 直接抛异常取消导入，导致本已抢救成功的会话最终恢复数为 **0**。
- **精确修复建议**：
  在 `LargeZipReader.prepare()` 中当 `recovering == true` 时跳过严格全量 `verifyIndex` 条数相等断言（仅以实际完整落盘的 `chat_sessions/*.json` 为准，或用索引补齐存活会话标题）。

#### `FLOW-08-04` | **P1** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/HistoryJsonStream.kt:63`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/HistoryFileReader.kt:286-295`
- **触发路径与失效机制**：
  实跑 `NuwaNewBugsVerifyTest` 证实：同一份含 1 条正常会话 + 1 条历史脏会话（如早期导出含重复消息 ID）的备份数据，文件 `< 1 MiB` 时走内存路径会 `try/catch` 安全跳过脏会话并成功导入正常会话；一旦备份文件 `>= 1 MiB` 或会话数 `> 256` 切入流式 `HistoryJsonStream` 或 `LargeZipReader.read`，第 `63` 行与第 `290` 行直接裸调 `ArchiveSessionReader.read(...)` 无单条容错捕获，单条脏数据抛出 `IllegalArgumentException("对话含重复消息标识")` 直接触发 `HistoryImportWriter` 全库事务回滚，整包数十万会话全部导入失败。
- **精确修复建议**：
  在 `HistoryJsonStream` 与 `LargeZipReader.read` 的单会话解码循环内与小文件导入保持一致：对单条会话结构性业务异常（如重复消息 ID / 空损坏节点，排除底层 ZIP CRC/IO 截断异常）捕获并累加 `skippedSessions`，不回滚其余合法会话。

#### `FLOW-08-05` | **P1** | 四端（Chrome 扩展 / Android / iOS / HarmonyOS）
- **精确文件与行号**：
  - Chrome 扩展：`extension/transfer.js:74-96`（`isOfficialExport`）
  - Android：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/platform/MigrationPolicy.java:36-56`（`permitsDownload`）及 `MigrationTransfer.java` 重定向校验
  - iOS：`ios/Nuwa/Services/MigrationPolicy.swift:29-46`、`ios/Nuwa/NativeWeb/MigrationWebViewController.swift:664-685`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeDeepSeekWebSession.ets:35-55`（`nativeMigrationDownloadAllowed`）
- **触发路径与失效机制**：
  Nuwa 代码库自身的 `chat-demo/src/services/chat/history/importShareLink.ts:42, 111` 明确记录了 *“DeepSeek 官方数据导出 ZIP 下载链接（如华为云 OBS 签名链接 `*.myhuaweicloud.com`）”*。然而四端一键迁移新增的下载来源守卫要求初始 `url` 与 302 跳转后的最终存储桶 `finalUrl` 均必须严格匹配 `*.deepseek.com`：实跑传入 `url = "https://chat.deepseek.com/api/v0/users/export_data"` -> `finalUrl = "https://deepseek-user-export.obs.cn-north-4.myhuaweicloud.com/deepseek_data-....zip?AccessKeyId=..."` 时，`NuwaTransfer.isOfficialExport` 与 `MigrationPolicy.permitsDownload` 全部返回 **`false`**（仅网页端走前端 JS `fetch` 转同源 `blob:https://chat.deepseek.com/...` 时可绕过，一旦服务端下发原生浏览器 302 签名直链下载即被彻底阻断）。
- **精确修复建议**：
  在保持发起页 `page / referrer` 与初始请求 `url` 严格限定为 `https://chat.deepseek.com`（HTTPS 443）的前提下，允许最终重定向落点 `finalUrl` 命中受信任的官方对象存储签名域名白名单（如 `*.obs.*.myhuaweicloud.com` / `*.myhuaweicloud.com` 的 HTTPS 443 带签名 `.zip` 下载响应，禁止携带 DeepSeek Cookie 跨站转发）。

#### `FLOW-08-06` | **P1** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/pages/HistoryMigration.ets:149-165, 370-385`
- **触发路径与失效机制**：
  当上一次迁移因大包非空库合并超限（`NATIVE_BACKUP_MERGE_TOO_LARGE`）或中断而在沙箱保留了待处理迁移包 `nuwa-native-migration.zip` 时，用户在设置弹窗明确选择**「切换其他账号」**（`clearSession: true`）或**「重新导出并更新」**（`forceReExport: true`）进入 `HistoryMigration` 页面：页面生命周期 `onPageShow()`（第 `158` 行）未检查 `!this.migrationClearSession && !this.migrationForceReExport`，进页瞬间立即抢跑消费旧残留包并停掉网页登录轮询，导致用户根本无法切换新账号或触发重新导出。
- **精确修复建议**：
  在 `HistoryMigration.onPageShow()` 触发残留包恢复前增加守卫：若 `this.migrationClearSession || this.migrationForceReExport` 为真，先调用 `discardPendingNativeMigration`（或跳过自动恢复待新导出覆盖）并正常执行清 Cookie 换号或重新导出流程。

#### `FLOW-08-07` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/SharedHistoryReader.kt:30, 50-65, 88-115, 144-149`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/MainActivity.kt:235-250, 313-327`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/DeepSeekArchiveCodec.kt:483`、`AttachmentStore.kt:152, 188`、`LegacyWebViewCodec.kt:344, 483`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/platform/MigrationTransfer.java:55-64`
- **触发路径与失效机制**：
  1. **`SharedHistoryReader` 302 跳转 `127.0.0.1` SSRF、不可取消阻塞下载与非 ZIP 备份直链拒收**：实跑双 `ServerSocket` 探针证实，`SharedHistoryReader.httpClient` 开启了 `.followRedirects(true)` 且未接入 `FaviconSource.isPublicFaviconAddress` 公网 IP 校验，外部短链 302 跳转可命中本机 `127.0.0.1` 或局域网端口；同时使用同步 `.execute()` + `Thread.sleep(1200L)` 而非 `consumeCancellable` + `delay`，协程取消仍阻塞挂起线程直至服务端断连；且下载落盘后第 `98` 行硬编码仅放行 `PK` 头，直接拒绝 `.json` / `.nuwa` / `.gz` 备份链接。
  2. **导出明文归档残留、只读目录解压失败与迁移取消竞态**：`MainActivity.createDocLauncher` 仅在 `privateBackup == true` 时删除 `cacheDir/exports` 源文件，普通导出的聊天 ZIP、工坊 JSON、Markdown 与主线程同步写入的 PDF 对账单在 SAF 保存或取消后永久残留 `cacheDir/exports`；`DeepSeekArchiveCodec.kt:483` 在输入文件父目录 `file.parentFile` 创建 GZIP 解压临时文件（只读目录必抛 `IOException`）；无扩展名非图附件（如 `Dockerfile`）恢复时默认回退 `image/jpeg` 被存为 `<sha>.jpg`；`LegacyWebViewCodec` 迁移漏拷 `excludeFromMemory` 与 `"rankai-billed"`；`MigrationTransfer.cancel()` 在 `executor.shutdown()` 后被跨线程调用未捕获 `RejectedExecutionException`。
- **精确修复建议**：
  为 `SharedHistoryReader` 关闭自动跨网段重定向并逐跳校验公网 DNS IP、换用 `consumeCancellable` + `delay(1200L)` 并委托 `ArchiveFormat.probeArchiveFile` 识别全格式备份；`MainActivity` 在 SAF 回调 `finally` 中统一清理 `cacheDir/exports` 临时文件并将 PDF 写盘移入 `Dispatchers.IO`；GZIP 解压临时文件改放应用 `cacheDir`；`MigrationTransfer.cancel()` 捕获 `RejectedExecutionException` 回退同步 `discard()`。

#### `FLOW-08-08` | **P2** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/native/NativeBackupZip.ets:445`
  - `harmony/entry/src/main/ets/native/NativeBackupFiles.ets:24, 60-83, 109-121`
  - `harmony/entry/src/main/ets/native/NativeChatBackup.ets:2663-2680`
  - `harmony/entry/src/main/ets/native/NativeContinuity.ets:146-199, 255-259`
  - `harmony/scripts/legacy-migration-entry.ts:170-189, 261, 286-295`
- **触发路径与失效机制**：
  1. **Windows 反斜杠 ZIP 被误报“压缩包损坏”**：实跑 `Probe H5` 证实，Windows 资源管理器重打包的合法备份 ZIP（路径含 `chat_sessions\s1.json`）在 `NativeBackupZip.ets:445` 因 `trimmed.includes('\\')` 被直接判死刑并弹出误导性提示 `"该导出压缩包不完整或已损坏…"`（Android 与 iOS 均已支持反斜杠归一化）。
  2. **16 MiB 磁盘安全预留空间在缓存未命中时失效**：`ensureBackupSpace` 命中 8 秒缓存时检查 `cachedFreeBytes - requiredBytes >= 16 MiB`，但缓存未命中首次调 `statfs.getFreeSize`（第 `73` 行）仅判断 `requiredBytes > available`，允许把磁盘写到 `0` 字节耗尽后续元数据原子落盘空间；且 `withBackupInput` 共享单 `fd` 执行非原子 `lseek + await read`。
  3. **系统分享剥离文档原件 & 跨端接续丢压缩记忆 & 旧版迁移锁死重试**：`exportSessionToPath`/`exportSessionsToPath` 漏传 `includeDocuments = true` 致系统分享丢失 PDF/Office 原件；`NativeContinuity` 跨端流转漏拷 `compactions` 记忆、未做完整存储级字段校验，且 `>55 KiB` 升级 `DistributedDataObject` 时未读标准 `ohos.aafwk.param.remoteNetworkId`；`legacy-migration-entry.ts` 在 IndexedDB 瞬时报错时将已同步读出的 `localStorage` `settings` 覆写为空 `{}` 并锁死 `prepareStarted = true`。
- **精确修复建议**：
  在 `NativeBackupZip` 路径校验前先将 `\` 归一化为 `/`（仍严格拦截 `..` 与盘符）；`ensureBackupSpace` 在 `statfs` 分支同步加上 `FREE_SPACE_RESERVE_BYTES` 并向 `fileIo.read` 显式传 `{ offset }`；跨端接续补齐 `compactions`、`REMOTE_NETWORK_ID` 与完整字段校验；旧版迁移在 IDB 失败时保留 `settings` 并复位 `prepareStarted`。

#### `FLOW-08-09` | **P2** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/NativeWeb/MigrationWebViewController.swift:29, 815-844, 986, 991-1003`
  - `ios/Nuwa/Services/MigrationPolicy.swift:25, 117`、`MigrationBlobStreamWriter.swift:125`
  - `ios/Nuwa/Views/ExportActionSheetView.swift:220-242`、`RankAIBalanceService.swift:636`
  - `ios/Nuwa/Services/ChatStore.swift:3759-3766`、`ios/Nuwa/Views/SettingsView.swift:2156-2160`
- **触发路径与失效机制**：
  1. **迁移页双重 `dismiss` 竞态吞结果与重试孤儿文件**：`MigrationWebViewController.finish` 未像 `PlatformAuthViewController` 那样交由宿主 SwiftUI 绑定关窗，而是自调 `dismiss(animated: true) { callback?(...) }`——当存在未决 UIKit 动画导致 `dismiss` 回调被跳过、最终由 `dismantleUIViewController` 兜底时，因 `didReportResult` 已置 `true`，真实导出的 `(filePath, fileName)` 回调被彻底吞没；且 `WKDownload` 失败续传重试时覆盖 `downloadDestination` 泄漏旧临时文件。
  2. **8 MiB Base64 整除截断拒收合法包**：`8,388,608 % 3 == 2` 带 `=` 填充编码后为 `11,184,812` 字节，但 `reserveSingle` 与 `writeSingleBase64` 用整数向下整除 `(singleMessageBytes / 3) * 4 = 11,184,808`，误杀合法满额包。
  3. **手势下拉关闭 `UIDocumentPicker` 泄漏临时文件、外部 JSON 备份漏识与提前置位迁移标记**：`ExportPresenter` 未设置 `presentationController?.delegate`，用户手势下拉关闭系统文件保存器时代理与临时归档（及 PDF 的空 UUID 父目录）不清理；AirDrop/微信传入 `conversations.json` 数组、BOM JSON、工坊包或酒馆角色卡 JSON 在 `handleIncomingFileURL` 中被误判为普通聊天文档；`SettingsView.launchMigration` 在点开弹窗前即永久写入 `hasUsedOneClickMigration = true`。
- **精确修复建议**：
  `MigrationWebViewController.finish` 改为同步触发 `onResult` 由 SwiftUI 统一关窗并在重试前清理旧临时路径；Base64 上限改用 `((singleMessageBytes + 2) / 3) * 4`；`ExportPresenter` 绑定 `UIAdaptivePresentationControllerDelegate` 并连同临时 UUID 子目录一并删除；`handleIncomingFileURL` 复用 `DeepSeekZipImporter.probeArchiveData`；仅在迁移真正导入成功后才写入 `hasUsedOneClickMigration`。

#### `FLOW-08-10` | **P2** | Chrome 扩展 / Web (`chat-demo`) / Capacitor 壳
- **精确文件与行号**：
  - Chrome 扩展：`extension/popup.js:45-58`、`extension/background.js:70, 101, 217-223`、`extension/content.js:97`
  - Web：`chat-demo/src/services/chat/history/importShareLink.ts:38-39, 155-175`、`shareSession.ts:96`、`migrationBridge.ts:178-185, 298-301`、`SettingsDialog.tsx:1844-1848`
  - Capacitor：`chat-demo/ios/App/App/DeepSeekMigrationPlugin.swift:183-192, 576-589, 638-657`、`chat-demo/ios/App/App/MigrationWebViewController.swift:321, 494-504, 537-552`、`chat-demo/android/.../DeepSeekMigrationPlugin.java:811-857, 1697-1710`
- **触发路径与失效机制**：
  1. **Chrome MV3 扩展 3 处传输阻碍**：① 实跑 `Probe E1` 证实 `popup.js` 先调 `window.confirm` 再调 `chrome.permissions.request`，Chrome 弹出原生权限框瞬间自动销毁 action popup，用户点允许后后续 `storage.local.set` 永不执行，首次保存自定义地址必丢；② `openApp`/`checkTarget` 要求 `tab.url === address` 精确全等，只要已打开的 Nuwa 页面带前端路由（如 `/#/chat`）就无法复用且冷启动路由重定向即报 `'Receiver changed'`；③ `item.fileSize === -1`（分块流未知大小）绕过前置 `> 512 MiB` 拦截直接将超大本地文件读入 Worker 内存。
  2. **Web 分享与桥接边界**：原生端远程链接下载 `res.filePath` 从未清理永久残留；`SHARE_URL_PATTERN` 缺主机名左边界把 `my-deepseek.com` 误判为官方分享 ID；`shareSession.ts:96` 断链分享回退串联同角色父子节点，导致导出备份后二次导入在 `toLocal.ts:289` 报 `backupInvalidBranches` 整包失败；`__NUWA_IMPORT_BASE64__` 非 `async` 函数致 `atob` 同步抛错脱离 Promise；鸿蒙桥漏调 `markOneClickMigrationUsed()`；分享单会话成功 Toast 误把消息条数传给 `count`。
  3. **Capacitor 旧壳缺口**：iOS 壳 `saveFileToDocuments` / `icloudBackupNow` 未清洗文件名中的 `/` 与 `../`（标题含 `/` 写盘必败且可越界写沙盒），迁移下载无 ZIP 魔数校验、不支持换号/重新导出且缺少流式 ZIP 导出；Android 壳自更新 `downloadAndInstallApk` 未校验 `downloaded == totalBytes` 流截断，且双端 `downloadRemoteFile` 并发共用固定文件名 `link_import_latest.zip`。
- **精确修复建议**：
  扩展 `popup.js` 在请求权限前记录 `pendingAppUrl` 由 `background.js` 监听 `chrome.permissions.onAdded` 落盘，`checkTarget` 按规范化 Origin + 路径前缀比对，并对 `fileSize <= 0` 执行流式有界读取；Web 分享导入在 `finally` 删除原生临时下载文件、给分享正则加左边界、断链同角色节点间补虚拟占位或挂根分支，并将 `__NUWA_IMPORT_BASE64__` 声明为 `async`；Capacitor 壳补齐文件名清洗、ZIP 魔数校验与 `Content-Length` 完整性核对。

---

### Flow 09 — 语音 ASR/TTS 与移动端手势体验（`09 语音 ASR/TTS 与移动端手势体验`）

*对应流程规范：[`docs/flows/09-speech-asr-tts-and-gesture-ux.md`](./flows/09-speech-asr-tts-and-gesture-ux.md)*

#### `FLOW-09-01` | **P1** | iOS Native
- **精确文件与行号**：
  - `ios/Nuwa/Services/SpeechService.swift:37, 247-258, 606-609`
- **触发路径与失效机制**：
  1. **累计录音满 120 秒后语音输入永久瘫痪（1 秒即断）**：`SpeechMeterStore` 声明了 `@Published var recordingSeconds: Int = 0`（第 `37` 行），录音期间每秒定时器执行 `self.meter.recordingSeconds += 1; if self.meter.recordingSeconds >= 120 { self.finishRecording() }`（第 `606-609` 行），但**全文件没有任何地方在开始或结束录音时将 `meter.recordingSeconds` 重置为 `0`**！只要用户在单次启动生命周期内分多次按住说话累计满 120 秒，此后每一次按住说话都会在第 1 秒首个 Timer Tick 立即触发 `>= 120` 自动截断结束，直至杀进程重启。
  2. **云端朗读早退卡死播放图标**：`speakCloud`（第 `250-251` 行）同步置 `isSpeaking = true` 后启动异步 `Task`，若第 `257` 行 `guard !Task.isCancelled, settings.speechRoute == route else { return }` 早退，未将 `isSpeaking` 复位为 `false`，导致消息工具栏朗读按钮永久卡在“停止朗读”状态。
- **精确修复建议**：
  在 `startRecording` 与 `cleanupAudioEngine` 中显式执行 `meter.recordingSeconds = 0`；在 `speakCloud` 的 `Task` 内使用 `defer` 或早退清理块确保当前任务退出时复位 `isSpeaking = false` 与 `speakingMessageId = nil`。

#### `FLOW-09-02` | **P1** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/app/theme.ts:21-26, 103`（对比 `chat-demo/src/app/viewport.ts:17-24` 与 `chat-demo/rspack.config.ts:17`）
- **触发路径与失效机制**：
  `rspack.config.ts:17` 明确配置构建兼容目标为 `chrome >= 58`（覆盖 Android 7/8 旧系统 WebView），且 `viewport.ts:18-23` 专门编写了 `addEventListener` 回退 `addListener` 兼容分支。但 `main.tsx:21` 在挂载 React `<ErrorBoundary>` **之前**同步执行的 `setupTheme()`（`theme.ts:103` 及 `useTheme` 第 `24` 行）直接无保护调用 `query.addEventListener('change', syncTheme)`。在 Chrome 58~69 WebView（及 iOS < 14 WebKit）中 `MediaQueryList.prototype.addEventListener` 为 `undefined`，冷启动当场抛出未捕获 `TypeError` 直接白屏死机，连 `ErrorBoundary` 崩溃自愈页都无法挂载。
- **精确修复建议**：
  在 `theme.ts` 中对 `matchMedia` 增加 `typeof window !== 'undefined'` 守卫，并封装 `typeof query.addEventListener === 'function' ? query.addEventListener('change', fn) : query.addListener?.(fn)` 兼容辅助函数。

#### `FLOW-09-03` | **P1** | Capacitor iOS 壳（`chat-demo/ios`）
- **精确文件与行号**：
  - `chat-demo/ios/App/App/DeepSeekMigrationPlugin.swift:315-328, 389-391, 539-561, 785-809`
- **触发路径与失效机制**：
  1. **录音一次后全局 TTS 永久静音**：`startSpeechRecognition` 将全局共享 `AVAudioSession.sharedInstance()` 设为纯输入类别 `.record`（切断一切扬声器播放输出），录音结束及 `speakText` 朗读前从未切回 `.playback` / `.playAndRecord` 或 `setActive(false)`，导致用过一次语音输入后原生与 WebAudio 朗读全部无声。
  2. **连续点朗读分块计数串扰**：`speakText` 未先调用 `synthesizer.stopSpeaking(at: .immediate)` 清空旧队列即直接覆盖 `activeUtteranceId` 与 `pendingChunkCount`，旧队列残留分块播完或取消时扣减新任务的 `pendingChunkCount`，使新朗读半途提前触发 `done` 且新旧语音串音。
- **精确修复建议**：
  录音结束时停用 `.record` 会话，并在 `speakText` 启动前先调用 `synthesizer.stopSpeaking(at: .immediate)`、切换 `AVAudioSession` 至 `.playback`（`.duckOthers`）并按唯一 `utteranceId` 隔离委托回调计数。

#### `FLOW-09-04` | **P2** | Android Native
- **精确文件与行号**：
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/SpeechService.kt:229-242, 474-481, 548-612`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/SpeechPlayback.kt:26-36`
  - `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/platform/OemSpeechHelper.java:207-250`
- **触发路径与失效机制**：
  1. **云端 TTS 吞尾音（超短回复全静音）**：`playPcm24k` 使用 `AudioTrack.MODE_STREAM` 环形缓冲（约 170~340ms），`track.write()` 将最后一块 PCM 拷入共享内存即返回（此时硬件尚未播完缓冲），紧接着 `finally` 立即同步执行 `track.stop()` + `track.release()` 直接销毁底层音轨，切掉每条朗读最后 170~340ms 尾字（`<= 8 KB` 的短回复如“好的”几乎完全无声）。
  2. **OEM 原生 ASR 黑名单降级链断链**：`OemSpeechHelper.getRankedAsrCandidates` 专门设计了接收 `blacklistedKeys` 的多候选 + 默认引擎兜底列表，但 `SpeechService.startNativeRecognizer`（第 `548` 行）每次硬编码传 `emptySet()` 且永远只取 `candidates.first()`，在精简了内置语音助手的国产 ROM 上首次失败（且 `ERROR_CLIENT` 被第 `603` 行静默吞错）后永不回退系统默认识别器。
  3. **云端 ASR `< 50ms` 轻点静默无反馈**：采集 PCM `< 1600` 字节时 `text == null`，直接重置 UI 而未像原生分支那样提示 `"未检测到清晰语音"`。
- **精确修复建议**：
  `playPcm24k` 正常自然播完（`owner.isActive`）时先调 `track.stop()` 并按 `(totalFrames - playbackHeadPosition)` 可取消 `delay` 等待硬件排空尾帧后再 `release()`；`SpeechService` 维护会话期失败 `ComponentName` 黑名单集合传入 `getRankedAsrCandidates` 自动降级重试；云端短按补齐轻提示。

#### `FLOW-09-05` | **P2** | HarmonyOS NEXT
- **精确文件与行号**：
  - `harmony/entry/src/main/ets/speech/HarmonyTextToSpeech.ets:96-105, 303-307`
  - `harmony/entry/src/main/ets/speech/HarmonySpeechRecognition.ets:173-202`
  - `harmony/entry/src/main/ets/pages/NativeChat.ets:7509`
- **触发路径与失效机制**：
  用户在语音设置中显式将引擎从“自动”切换为**仅云端模式（`engine === 'cloud'`）**，但当前登录的是 DeepSeek 账号、RankAI 免费额度或第三方 Claude/Gemini 渠道（`cloudRoute === undefined`）时：`HarmonyTextToSpeech.speak` 第 `101` 行写成 `if (mode === 'cloud' && cloudRoute)`，不成立时直接落入 `startSystem(playback)` 静默用端侧系统机械音朗读（ASR 同理落入端侧/离线引擎），导致 `startCloud` 内专门编写的 `'key-required'` 错误码及 `NativeChat.ets:7509` 的双语提示文案沦为 100% 不可达死代码。
- **精确修复建议**：
  当用户显式指定 `mode === 'cloud'` 且 `!cloudRoute` 时直接进入 `startCloud` 返回 `'key-required'` 明确提示需配置官方 API Key，仅在 `mode === 'auto'` 时自动无感回退端侧引擎。

#### `FLOW-09-06` | **P2** | Web (`chat-demo`)
- **精确文件与行号**：
  - `chat-demo/src/services/api/speech.ts:23, 82, 98`
  - `chat-demo/src/components/settings/SettingsDialog.tsx:1590`
  - `chat-demo/src/services/speech/readAloud.ts:64-73, 356-420, 427, 434, 461`
  - `chat-demo/src/components/chatInput/useVoiceInput.ts:207-220`
- **触发路径与失效机制**：
  1. **`/anthropic` 路径剥离遗漏与录音容器名错配**：实跑 `verify_new_web.mjs` 证实 `speech.ts:23` 正则 `/\/(v1|anthropic\/v1)$/i` 漏掉无 `/v1` 尾缀的 `/anthropic`（对比 `client.ts:175` 为 `/\/(v1|anthropic(?:\/v1)?)$/i`），拼出 `/anthropic/v1/tools/asr` 404；且第 `82, 98` 行将浏览器录出的 `audio/ogg` 或 `audio/webm` 硬编码命名为 `recording.wav`，回退标准 Whisper `/v1/audio/transcriptions` 时按扩展名解复用会报 400 格式错误。
  2. **云端语音设置开关判定失准**：实跑证实 `deepseek-account` 模式下若残留旧 `state.apiKey`，`SettingsDialog.tsx:1590` 用 `Boolean(state.apiKey) === true` 错误渲染出实际不可用（`canUseCloudAsr() === false`）的云端 ASR 开关；反之 `readAloud.ts:64` 的 `canUseCloudTts` 未检查当前 `authMode` 直接读残留第三方 `state.apiBaseUrl` 误判云端 TTS 不可用。
  3. **云端 TTS 逐字朗读代码块且歌词失步 & 原生 TTS 无超时**：`readAloud.ts:434` 用 `stripMarkdownForTts(text)` 算通知栏歌词进度，第 `461` 行却把**未剥离 Markdown 的裸原文 `text`** 传给 `synthesize(...)` 逐字朗读代码围栏与 URL；Android/iOS 原生 TTS 分支缺超时兜底且 WebAudio 未调 `context.resume()`；快速双击语音按钮在 React 重渲染前存在重入窗口。
- **精确修复建议**：
  统一 `speech.ts` BaseURL 剥离正则并按 `audio.type` 匹配 `.ogg`/`.webm`/`.wav` 后缀；`SettingsDialog` 改用 `canUseCloudAsr()` 控制云端开关；`readAloud.ts` 向 `synthesize` 传入 `stripMarkdownForTts(text)`、修正 `canUseCloudTts` 渠道判定并补齐 `context.resume()` 与原生启动超时；`useVoiceInput.toggle` 改读同步 `statusRef`。

#### `FLOW-09-07` | **P2** | 四端（Android / iOS / Web / Desktop-Qt）
- **精确文件与行号**：
  - Android：`ChatScreen.kt:488-578, 726-769, 3559-3588`、`ChatComposer.kt:386-435, 527, 798-812`、`SettingsSheet.kt:399-404, 469-479, 1226-1328, 2095, 2304`、`NuwaTheme.kt:521-545`、`RankChordAuthSheets.kt:263, 594`
  - iOS：`ios/Nuwa/Views/ChatView.swift:2856-2870`
  - Web：`Menu.tsx:55`、`SettingsDialog.tsx:162-165, 327`、`SearchPanel.tsx:180, 204`、`anchored.ts:78-80, 164-175`、`UserMessage.tsx:111`、`Sider.tsx:466-499`、`icons.tsx:344`、`CitationLink.tsx:39-49`、`SessionItem.tsx:155` 及 `ImagePreviewModal` / `MessageList` / `ReplyBillingModal` / `ContextStatus` / `FeedbackReportPage`
  - Desktop-Qt：`desktop-qt/src/Dialogs.cpp:47, 109-136`、`Theme.cpp:226, 245`、`MainWindow.cpp:2314`
- **触发路径与失效机制**：
  跨端手势冲突、弹窗无障碍与国际化交互缺陷汇总：
  1. **Android 手势与动画竞态**：① 侧边栏边缘右滑（`1.15x touchSlop` 锁定）与底部按住说话（需 `2.0x touchSlop` 才取消）未互斥，从左下角按住右滑会同时拉开侧边栏并后台启动麦克风录音；② `SettingsScreenDialog` 保留了 `NuwaPullDownSheetDialog` 已修复的旧版手势副本，在 `1f -> 0f` 入场弹簧动画超过 `16%` 期间轻点屏幕任一处会在抬手时误判 `shouldSheetDismiss == true` 当场关闭设置页；③ `nuwaTactilePress` 按下期间按钮变为 `enabled = false` 会取消手势协程将 `visualPressed = true`（`scale = 0.91f`）永久锁死；④ 多处 `AlertDialog` 子窗口漏包 `NuwaProvideFontScale` 导致应用内字号缩放失效，6 处 `catch (e: Exception)` 误吞协程 `CancellationException`。
  2. **iOS 录音闭包陈旧状态捕获**：`ChatComposerContainer` 按住说话回调捕获了手指按下时刻的值类型属性 `isGenerating / isImporting`，未在云端转写返回时读取实时 `chatStore` 状态。
  3. **Web 交互、无障碍与英文模式混排**：① `Modal` 内嵌 `Menu` 未开启 `captureEscape: true` 导致按 `Escape` 同时关闭菜单与父弹窗；② `SettingsDialog` 与 `SearchPanel` 将系统来电/横幅触发的 `touchcancel` 当作 `touchend` 提交导致误关面板，且 `SettingsDialog` 已打开时忽略外部 `openSettings(section)` 跳转；③ `anchored.ts` 右对齐与 `maxHeight` 分支缺双向视口夹紧；④ iPad/Android 平板横屏（宽于 `isMobile`）编辑历史提问按软键盘回车误提交分叉；⑤ `Sider` 在 `<button>` 内非法嵌套 `<span role="button">`，`IconWarningOutline16` 重复静态 SVG `<clipPath id>`，`SessionItem` / `CitationLink` / `ReplyArea` 缺键盘 `Enter/Space` 支持，且 `ReplyBillingModal`、`FeedbackReportPage`、`MessageList` 分页按钮等多处在 `en-US` 下硬编码中文（另有多份 `.module.css.d.ts` 声明滞后于新增类名）。
  4. **Desktop-Qt 布局边界**：`NewInCreationGroupDialog` 限高 `640px` 却未加 `QScrollArea`（超 8 名角色时按钮被截断），`markdownToHtml` 围栏正则不兼容 `\r\n` CRLF。
- **精确修复建议**：
  Android 录音激活期锁止抽屉侧滑、将 `SettingsSheet` 迁移复用 `NuwaPullDownSheetDialog` 手势内核、为 `nuwaTactilePress` 补 `try / finally { visualPressed = false }`、封装统一带字号注入的 `NuwaAlertDialog` 并重抛 `CancellationException`；iOS 回调改读 `chatStore` 实时状态；Web `Menu` 开启 `captureEscape: true`、`touchcancel` 统一回弹复位、触屏设备结合 `pointer: coarse` 判断软键盘回车、补齐键盘无障碍与 `en.ts` 词条；Desktop-Qt 为角色选择列表加 `QScrollArea` 并兼容 `\r?\n`。

---

### Flow 10 — 脱敏诊断、Portal 分发工单与 CI/CD 流水线（`10 脱敏诊断、Portal 分发工单与 CI/CD 流水线`）

*对应流程规范：[`docs/flows/10-diagnostics-portal-and-cicd-release.md`](./flows/10-diagnostics-portal-and-cicd-release.md)*

#### `FLOW-10-01` | **P1** | Portal & CI/CD
- **精确文件与行号**：
  - `portal/docker-compose.yml:35-52`、`portal/.env.example`（对比 `portal/server/access.ts:134`）
  - `.github/scripts/publish-android-portal.sh:15, 33-45`
- **触发路径与失效机制**：
  1. **CI 自动发版 100% 返回 HTTP 401**：`portal/server/access.ts:134` 通过 `process.env.CI_DEPLOY_TOKEN` 校验 GitHub Actions 自动发版请求（`POST /api/admin/releases`），但生产容器编排文件 `portal/docker-compose.yml` 的 `environment` 段完全漏传了 `CI_DEPLOY_TOKEN`！实跑按 Compose 同款环境变量启动真实 `createPortalApp` 并发起 CI 发包探针（`Probe P4`），实测返回 **`HTTP 401`**。
  2. **发版脚本自定义脱敏报错成死代码且向日志暴露后台 URL**：`publish-android-portal.sh` 同时开启了 `set -euo pipefail` 与 `curl --show-error --fail`，遇到上述 401（或任何 4xx/5xx）时 `curl` 直接向 CI stderr 打印含完整管理后台地址的报错并以退出码 `22` 终止脚本，使第 `45` 行的脱敏注解 `::error::Portal rejected release upload.` 永不执行。
- **精确修复建议**：
  在 `portal/docker-compose.yml` 的 `portal.environment` 中添加 `CI_DEPLOY_TOKEN: ${CI_DEPLOY_TOKEN:-}` 并在 `portal/.env.example` 补充说明；移除 `publish-android-portal.sh` 中的 `--fail --show-error`，统一由 HTTP 状态码捕获变量走脱敏 `::error::` 分支。

#### `FLOW-10-02` | **P1** | Portal（`portal/server/`）
- **精确文件与行号**：
  - `portal/server/storage.ts:52-72, 166-182`
  - `portal/src/components/AdminReportsTab.tsx:27, 126-131`
- **触发路径与失效机制**：
  实跑故障注入探针（`verify_new_portal_ext_ci.mjs`）证实：管理员在后台删除问题反馈单 `DELETE /api/admin/reports/NW-TOMB01` 时，`deleteReportDetail` 先将详情覆写为两键墓碑 `{ _deleted: true, code }` 并从索引移除，随后调用物理删除 `removeObject`；若此时遭遇一次瞬时 MinIO 网络超时，`finally` 中的 `checkpointReports()` 会将 `metadata/reports-state.json` 写为 **`{ dirty: false, removing: ["NW-TOMB01"] }`**！
  - 由于后续 `refreshReportState` / `withReportsLock` 仅在 `dirty !== false` 时才触发 `reconcileLocked()`，一旦 `dirty` 被置为 `false`，即使 MinIO 1 秒后恢复正常，系统也**永远不再自动重试物理删除该墓碑对象**；
  - 墓碑永久侵占 `storedReportCount`（消耗 `REPORT_CAPACITY` 配额），且管理员刷新后台页面后前端内存态 `pendingCleanup` 清空，连手动重试入口也一并消失，形成永久墓碑死锁。
- **精确修复建议**：
  在 `StorageService.checkpointReports()` 或 `refreshReportState()` 中规定：只要 `removing.length > 0`（存在尚未物理清除的墓碑），仍将其视为待对账清理状态（或在后台定时/下次 `withReportsLock` 时自动重试 `removing` 队列直至清空），并在管理端接口返回待清理墓碑列表供前端持久渲染重试按钮（遇 `404` 已清理时视为幂等成功刷新状态）。

#### `FLOW-10-03` | **P1** | CI/CD（Firebase Test Lab）
- **精确文件与行号**：
  - `.github/workflows/firebase-test-lab.yml:259`
  - `.github/scripts/firebase-history.py:233-239`（`inspect_previous_job`）
- **触发路径与失效机制**：
  `firebase-test-lab.yml:259` 将 Android 真机压测矩阵 Job 名称重命名为了 `'Android / ${{ matrix.name }} / API ${{ matrix.api }} / ${{ matrix.shape }}'`（去掉了 `300k`），但负责历史任务重验与失败诊断的 `.github/scripts/firebase-history.py:236` 仍硬编码精确匹配 `f"Android 300k / {d['name']} / API {d['api']} / {d['shape']}"`（单测 `test_firebase_metrics.py:362` 亦沿用旧 Mock 名）。Python 直调 `inspect_previous_job` 实测 100% 抛出 **`ValueError: Unknown Android device job`**，导致 `android-diagnostics` 模式彻底瘫痪。
- **精确修复建议**：
  同步更新 `firebase-history.py:236`（兼容新名称 `'Android / ...'` 与历史归档旧名称 `'Android 300k / ...'`）并在 `test_firebase_metrics.py` 中直接解析 `firebase-test-lab.yml` 的真实 `jobs.android-scale.name` 模板做一致性契约断言，彻底杜绝命名漂移。

#### `FLOW-10-04` | **P1** | Portal（锁续期 / 反代路由 / 鸿蒙分发页）
- **精确文件与行号**：
  - `portal/server/storageLocks.ts:127-134`（`minioGuard`）
  - `portal/server/media.ts:45, 117`、`portal/server/downloads.ts:116`、`portal/server/storageBackend.ts:390`
  - `portal/src/components/PublicPortal.tsx:100-101, 257-276`（对比 `AdminBuilds.tsx:164`、`releases.ts:97`）
- **触发路径与失效机制**：
  1. **`minioGuard` 首次续期微抖动提前作废仍有效 40s 的租约**：分布式锁租约 `LEASE_MS = 60_000` 每 20 秒续期一次；第 `133` 行 `.catch(() => { until = 0; })` 在 `t = 20s` 遇到任何单次瞬态网络抖动时立即将本地 `until` 清零（尽管远端租约还有 40 秒有效期且 ETag 仍归属本实例），导致在途 500 MB 安装包上传在下次 `checkGuards()` 时无谓自杀失败。
  2. **单段路由 `%2F` 编码斜杠在标准 Nginx/Apache 反代下 404 断链**：配图 `/api/media/media%2F<file>` 与本地下载 `/api/local-files/releases%2F...` 将含 `/` 的多段 `objectKey` 编码进单段 `:objectKey`。部署在默认 `AllowEncodedSlashes Off` 的 Apache 或执行 URI 归一化的 Nginx `proxy_pass http://portal:3100/;` 后，`%2F` 被拒或解码为多段路径失配路由（生产模式下直接穿透回退为 SPA `index.html`）。
  3. **后台上传的鸿蒙直装包在公开下载门户 100% 不可见**：管理台 `AdminBuilds.tsx` 与后端 `POST /api/admin/releases` 完整支持上传 500 MB `harmony`（`.hap`/`.app`）安装包并计算 `latest.harmony`，但前端 `PublicPortal.tsx:100` 硬编码仅过滤 `r.platform === 'android'`，鸿蒙卡片仅读取商店外链 `data.harmony.url`，导致管理员上传的所有鸿蒙直装包与更新日志在官网门户无任何下载入口。
- **精确修复建议**：
  `minioGuard` 续期失败时保留原 `until` 自然有效截止时间并在下一心跳（如 5s 快速重试）继续凭当前 `version` ETag 续期，仅当 `Date.now() >= until - safetyMargin` 或收到 `412 PreconditionFailed`（锁已被他人接管）时才置 `until = 0`；将媒体与本地文件路由升级为兼容解码斜杠的多段通配路由（保留原 `%2F` 兼容）；在 `PublicPortal.tsx` 为 `data.latest.harmony` 渲染直装包下载/扫码与版本日志回退入口。

#### `FLOW-10-05` | **P1** | 四端（Android / Web / iOS / HarmonyOS）
- **精确文件与行号**：
  - Android：`HistoryStorage.kt:58`、`LegacyWebViewMigrator.kt:339, 499`、`ChatViewModel.kt:4189`、`ClientDiagnostics.kt`
  - Web：`chat-demo/src/services/errorLog.ts:67-74, 259-298`
  - iOS：`ios/Nuwa/Services/AppLogStore.swift:121-124, 221-232`、`ios/Nuwa/Views/SettingsView.swift:2241-2273`
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeUpdates.ets:128-149, 290-333`
- **触发路径与失效机制**：
  1. **Web 诊断日志未脱敏 Gemini Key 与 RankChord 双令牌**：`errorLog.ts` 全局拦截 `window.error`/`console.error` 并在反馈时上传至 `dl.rankchord.com/api/reports`，但其 `sanitizeText` 仅擦除了 `sk-*`、`chd_*`、`Bearer *` 与 `apiKey|dshToken`，**遗漏了 Google Gemini API Key（`AIzaSy[A-Za-z0-9_-]{33}` 及 URL `?key=` / `x-goog-api-key`）以及 RankChord OAuth 载荷中的 `access_token`、`refresh_token`、`rcAccessToken`、`rcRefreshToken`**，异常打印时存在明文持久化进 `localStorage` 并随诊断单外发的隐私风险！
  2. **Android 6 处核心存储/迁移故障日志被清洗器误剥离（`AND-12`）**：实跑 `ClientDiagnostics.project()` 证实，`chatDb.save` 的 `attempt=1 error=<obfuscated>` 被剥离得只剩 `"attempt=1"`；`LegacyWebViewMigrator` 4 处日志即使在未混淆 Debug 下传入标准 `IOException`/`SQLiteFullException`/`ZipException` 也因前缀不在白名单 100% 坍缩为 `"unclassified"`；`studio.load` 在 R8 下同样坍缩为 `"unclassified"`。
  3. **iOS 清空日志 400ms 后死灰复燃 & 更新日志页吞 HTTP 错误**：`AppLogStore.clear()` 未调用 `pendingSaveTask?.cancel()`，刚写入日志 400ms 内点清空会被后台防抖任务把旧快照重新写回 `UserDefaults`；`SettingsView.loadChangelog` 忽略 `HTTPURLResponse.statusCode`，服务端 500/502 时渲染空白页无重试按钮；鸿蒙 `NativeUpdates` 的 `finally { request.destroy(); }` 未加 `try/catch` 可能遮蔽真实网络异常。
- **精确修复建议**：
  Web `errorLog.ts` 立即补齐 `AIza[0-9A-Za-z_-]{35}`、`([?&]key=)[^&\s]+` 及 `access_token|refresh_token|rcAccessToken|rcRefreshToken` 正则脱敏；Android 改为传入 `ClientDiagnostics.failure(err)` 类型安全映射标签而非 `err.javaClass.simpleName`；iOS `AppLogStore.clear()` 同步取消 `pendingSaveTask`，`loadChangelog` 校验 `200..299` 状态码。

#### `FLOW-10-06` | **P2** | Portal（`portal/`）
- **精确文件与行号**：
  - `portal/server/index.ts:58-63`（`/api/health`）
  - `portal/server/downloads.ts:116-142`（`/api/local-files/:objectKey`）
  - `portal/server/reports.ts:156-175`、`portal/server/storage.ts:166-179`
  - `portal/server/releases.ts:94, 114, 133-161, 204, 230`
  - `portal/server/articles.ts:82-87, 99, 146-168`、`portal/server/storageLocks.ts:44-51, 88`
  - `portal/src/components/useAdminActions.ts:32-38, 60-65`、`AdminReportsTab.tsx:80-85, 290`
- **触发路径与失效机制**：
  1. **匿名 `/api/health` 每次触发 2 次 MinIO 分布式写锁 CAS `PUT`（`REG-01`）**：实跑 `Probe P1` 证实，单次无鉴权 `GET /api/health` 调了 `withReportsLock`，对 `metadata/locks/reports.json` 执行了获取+释放共 2 次 S3 条件写，高频存活探针或外部刷接口可造成分布式写锁争用风暴。
  2. **`local` 模式下 `/api/local-files` 绕过魔数校验并反射 `filename`（`REG-02`）**：实跑 `Probe P2` 证实，伪造 HTML 字节的 `media/legacy.bin` 在 `/api/media` 被拦截返 `415`，但请求 `/api/local-files/media%2Flegacy.bin?filename=UrgentPatch.exe`（若被清单引用或未限定前缀）未做字节魔数校验且直接反射 `Content-Disposition: attachment; filename="UrgentPatch.exe"`。
  3. **超 1,000 条工单后旧单搜索恒为 0 条且删除不回填**：`reports-index.json` 仅投影最新 1,000 条，`GET /api/admin/reports?q=NW-OLD001` 仅搜索引不回退直查 `reports/NW-OLD001.json`（实跑直查详情返 200 而列表搜索返 0 条），且删除前 1,000 条内工单时索引直接缩水至 999 条不回填第 1,001 条。
  4. **后台元数据校验与表单状态缺口**：版本 `PATCH` 允许未发布草稿保持 `isLatest: true`、接受非正整数 `versionCode`、且 iOS/鸿蒙商店 `note` 传空串 `""` 因 `note || manifest.ios.note` 无法清空旧说明；文章数组 `tags` 未校验元素为字符串、`coverUrl` 未限制 `http(s)`/相对媒体路径；`localGuard` 遇容器低 PID 复用可能假活死锁；前端 `useAdminActions` 令牌原地刷新时卡死 `busy` 集合，且 `AdminReportsTab` 点“标记已修复”会用旧响应覆盖管理员输入框内未保存的备注文字。
- **精确修复建议**：
  `/api/health` 改为无锁只读探针；`/api/local-files` 严格限制 `key.startsWith('releases/')` 并忽略外部 `req.query.filename` 改取清单固化安全文件名；`GET /api/admin/reports` 在 `q` 匹配 `^NW-[A-Z0-9]{6}$` 且索引未命中时回退单键直查 `readReportDetail`；收紧 `releases.ts`/`articles.ts` 字段校验（`note !== undefined ? note : old`、下架自动清除 `isLatest`）；`AdminReportsTab` 切换状态时不覆盖已脏改的 `adminNote` 草稿。

#### `FLOW-10-07` | **P2** | CI/CD（`.github/workflows/`, `.github/scripts/`）
- **精确文件与行号**：
  - `.github/workflows/huawei-test-upload.yml:142-170, 313-325`
  - `.github/scripts/upload-huawei-test-package.mjs:249-256, 287-293, 397-405`
  - `.github/workflows/firebase-test-lab.yml:377-416, 582-600`
  - `.github/scripts/build-harmony-hap.sh:39-40`、`.github/scripts/emulator-regression.py:43-45`、`firebase-regression.py:33-35`
- **触发路径与失效机制**：
  1. **鸿蒙测试流在新 Tag 上丢弃计算的 `versionCode` 且强制覆盖 `submit_invite_test=false`**：实跑 `verify_new_portal_ext_ci.mjs` 与 Git Bash 探针证实，`huawei-test-upload.yml:163-167` 在 `refs/tags/v0.4.3` 上更新了 `versionName = "0.4.3"` 并调了 `parseVersion(...)`，却**丢弃了其返回的 `.code`**，仍输出旧 `repositoryVersionCode`（导致 AGC 因 `versionCode` 未递增拒收）；且第 `319-322` 行先判断 `if [[ "${GITHUB_REF}" == refs/tags/v* ]]; then SUBMIT_INVITE="true"`，导致在 Tag 上手动 `workflow_dispatch` 并显式勾选 `submit_invite_test=false` 时仍被强行覆盖为 `true` 提审！
  2. **OBS 提前 403 断连误重传大包 & 多测试组允许部分静默漏绑**：`upload-huawei-test-package.mjs` 的 `Promise.all` 在 OBS 提前返回 403 并断连时因写流 `EPIPE` 先 reject 而吞掉 403 状态码，误判为网络超时白白重传两次 `.app` 大包；指定多个测试组时仅检查 `matched.length === 0`，拼错其中一个组名会静默漏绑提审。
  3. **FTL `build-xcuitest` 钥匙串覆盖与脚本解析脆弱性**：`firebase-test-lab.yml:416` 用 `security list-keychain -d user -s` 直接覆盖而非前置追加系统钥匙串且缺 `umask 077`，`single-device` 模式漏做机型参数白名单正则校验；鸿蒙脚本用严格 `JSON.parse` 读 `.json5` 文件（一旦 DevEco 写入合法注释即崩），Android 回归脚本用 `source.count("@Test")` 校验测试发现（KDoc 注释中一旦出现字面量 `@Test` 即抛 `ValueError`）。
- **精确修复建议**：
  在 `huawei-test-upload.yml` Tag 分支取 `Math.max(repositoryVersionCode, parseVersion(...).code)`，并让 `workflow_dispatch` 的 `INPUT_SUBMIT_INVITE_TEST` 优先级高于 Tag 默认值；`transferStorageFile` 在写流报错时优先等待/检查响应头状态码，`resolveHuaweiTestGroups` 强制 `matched.length === wanted.size`；`build-xcuitest` 复用加固后的 `sign-ios-archive.py` 钥匙串隔离模式；`.json5` 解析前剥离注释/尾逗号，`expected_tests` 扫描前先剥离块注释与行注释。

#### `FLOW-10-08` | **P2** | 四端测试基础设施（Android / HarmonyOS / iOS / Web）
- **精确文件与行号**：
  - Android：`DurabilityEmulatorTest.kt:61-86, 316`、`app/build.gradle.kts:128`、`CharacterStudioStressEmulatorTest.kt:138-141`、`SearchJumpUiEmulatorTest.kt:346-432`、`LargeHistoryDeviceTest.kt:484-510`
  - HarmonyOS：`harmony/scripts/native-test-zlib.cjs:51`（关联 `backup-zip64-test.cjs:16`）、`stage-katex.mjs:28-33`、`stage-mermaid.mjs:78-80`、`scale/verify-archive.py:50-53`
  - iOS：`HistoryGovernanceTests.swift:609-612`、`StressTests.swift:59-98, 216-283, 334-340, 488-543, 693-703`、`ScaleHistoryUITests.swift:131`、`StudioScaleUITests.swift:48`、`AccountIntegrityTests.swift:173-189`
  - Web & Capacitor：`chat-demo/android/app/src/androidTest/java/com/getcapacitor/myapp/ExampleInstrumentedTest.java:29`、`chat-demo/tests/manual/archive-browser.cjs:34, 396-408`、`search-browser.cjs:21, 310-324`
- **触发路径与失效机制**：
  1. **【高危防误伤】Android `DurabilityEmulatorTest` 无包名守卫直接清空真机默认生产库**：其余真机压测均强制 `assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")`，唯独 `DurabilityEmulatorTest` 无任何包名检查即打开默认 `ChatDatabase(context)`、`AttachmentStore(context)` 与 `SettingsPrefs(context)` 并在 `@Before/@After` 无条件执行 `clearAll()`、`deleteRecursively("nuwa_vault")` 并覆写 API Key——一旦在装有日常调试包的手机上跑全量 `connectedDebugAndroidTest` 会瞬间清空全部本地数据！此外 `CharacterStudioStressEmulatorTest` 用 `contains("版本v17")` 前缀误匹配第 17 轮与第 170~174 轮假阳性，`SearchJumpUiEmulatorTest` 在 `>= 680dp` 宽屏平板上因无汉堡按钮必败。
  2. **HarmonyOS Zlib 测试桩漏导入 `finished` & 资源暂存缺建目录**：`native-test-zlib.cjs:51` 在解压 `>= 64 KiB` 多块流结尾调用 `await finished(stream)`，但 `finished` 未在该文件导入（遗留在 `backup-zip64-test.cjs:16` 未被使用），一旦触发大块压缩流即抛 `ReferenceError: finished is not defined`；`stage-katex.mjs` 与 `stage-mermaid.mjs` 写文件前漏调 `mkdir(..., { recursive: true })`，干净目录首次构建会报 `ENOENT`。
  3. **iOS 压测静默跳过断言 & 300k 冷重开缺进程退出栅栏**：`HistoryGovernanceTests.swift:609` 异步调 `indexSessionTitleOnlyAsync` 后未等待队列排空即同步断言；`StressTests.swift` 多处用 `guard row.waitForExistence(...) else { return }` 且流等待超时未断言 `XCTAssertFalse(stopBtn.exists)`，控件丢失或无限卡流仍会假绿通过；`ScaleHistoryUITests` 与 `StudioScaleUITests` 在 `app.terminate()` 后漏调 `app.wait(for: .notRunning)` 即立即重开同一 300k SQLite WAL 库。
  4. **Web Capacitor 仪器测试必败 & 300k 浏览器压测泄漏数 GB 临时目录**：`ExampleInstrumentedTest.java:29` 仍断言脚手架默认包名 `"com.getcapacitor.app"`（实际为 `"com.rankchord.nuwa"`）；`archive-browser.cjs` 与 `search-browser.cjs` 退出时未执行 `fs.rmSync(root, { recursive: true, force: true })`。
- **精确修复建议**：
  立即为 `DurabilityEmulatorTest` 加上 `scalelab` 包名守卫或改传随机沙盒库名；修正 `native-test-zlib.cjs` 导入 `const { finished } = require('node:stream/promises')` 并为 `stage-katex/mermaid.mjs` 补 `mkdir`；收紧 iOS `StressTests` 显式断言与 `.notRunning` 等待栅栏；修正 Capacitor 测试包名并在 `finally` 清理浏览器压测临时目录。

#### `FLOW-10-09` | **P3** | Portal / Web / HarmonyOS
- **精确文件与行号**：
  - Portal：`portal/server/media.ts:26`（`imageType`）
  - Web：`chat-demo/src/services/chat/db.ts:82-90`（`hasExistingLoginInLocalStorage`）
  - HarmonyOS：`harmony/entry/src/main/ets/native/NativeFeedbackReport.ets:87, 102`、`harmony/entry/src/main/ets/native/prism/PrismNative.js:44-50`
- **触发路径与失效机制**：
  1. **Portal 拒收合法 `mif1` 头部 AVIF 图片（`REG-08`）**：实跑 `Probe P3` 证实，相机与现代编码器产出的合法 ISOBMFF AVIF 常以 `major_brand = mif1`（`compatible_brands` 含 `avif`）封装，被 `media.ts:26` 的 `/^ftyp(avi[fs])$/` 误拒返回 `HTTP 415`。
  2. **Web 免费通道用户遭遇 IDB 异常重建时漏记告警**：`hasExistingLoginInLocalStorage` 仅检查旧版 `dsh-token` 和 `api-key`，漏检 RankChord 通行证会话键。
  3. **HarmonyOS 诊断预览条数与上传条数不一致**：反馈页点“预览附带信息”仅截取末尾 8 条 `this.logs.slice(-8)` 但未提示为节选，实际提交上传最近 150 条；`PrismNative.js` 嵌套 Token 透明度相乘后未做 `Math.min(1, Math.max(0, ...))` 钳制。
- **精确修复建议**：
  `portal/server/media.ts` 读取前 32 字节校验 `ftyp` Box 大小与 `compatible_brands` 中的 `avif`/`avis`；`db.ts` 纳入 `SESSION_KEY` 检查；鸿蒙反馈预览展示完整待上传载荷（或明确标注“预览最近 8/N 条”），`PrismNative.js` 钳制 `opacity` 至 `[0, 1]`。

---

## 四、分阶段治理与修复路线图（Release Blocker -> Data/Flow Integrity -> UX/Parity Polish）

### 4.1 十大业务流程隐患级别分布总表

| 流程域编号与名称 | `P0`（安全/阻断红线） | `P1`（核心功能/数据完整性） | `P2`（边界自愈/跨端对等） | `P3`（体验/规范打磨） | 合计条目 |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **`Flow 01` 账号与多协议路由** | **1** (`01-01`) | **6** (`01-02..07`) | **7** (`01-08..14`) | 0 | **14** |
| **`Flow 02` 对话流式与分支树** | **1** (`02-01`) | **3** (`02-02..04`) | **6** (`02-05..10`) | 0 | **10** |
| **`Flow 03` 附件与多模态投递** | 0 | **2** (`03-01..02`) | **5** (`03-03..07`) | **1** (`03-08`) | **8** |
| **`Flow 04` 上下文压缩与记忆回溯** | 0 | **2** (`04-01..02`) | **3** (`04-03..05`) | **1** (`04-06`) | **6** |
| **`Flow 05` 角色单聊 IM 与识图导卡** | 0 | **3** (`05-01..03`) | **3** (`05-04..06`) | 0 | **6** |
| **`Flow 06` 创作项目工作室、世界书与导演调度** | 0 | **3** (`06-01..03`) | **2** (`06-04..05`) | **1** (`06-06`) | **6** |
| **`Flow 07` 本地存储、懒加载与全文检索** | 0 | **4** (`07-01..04`) | **1** (`07-05`) | 0 | **5** |
| **`Flow 08` 备份导入导出与一键迁移** | **1** (`08-01`) | **5** (`08-02..06`) | **4** (`08-07..10`) | 0 | **10** |
| **`Flow 09` 语音 ASR/TTS 与移动端手势体验** | 0 | **3** (`09-01..03`) | **4** (`09-04..07`) | 0 | **7** |
| **`Flow 10` 脱敏诊断、Portal 分发工单与 CI/CD** | 0 | **5** (`10-01..05`) | **3** (`10-06..08`) | **1** (`10-09`) | **9** |
| **全仓总计** | **`3`** | **`36`** | **`38`** | **`4`** | **`81`** |

---

### 4.2 三阶段推进路线图与验收门禁

```mermaid
flowchart LR
    P0["Phase 0 · 发版红线与部署阻断清零<br/>(24~48h 必修 · 15 项 P0/关键 P1)<br/>• 锁死 Capacitor Release 远程调试<br/>• 四端 Anthropic 三态路由 + 官方搜索/续写<br/>• Web Gemini system 提示词 + Chrome 58 白屏<br/>• Android R8 断连类型判别 + AOSP optNullable<br/>• Portal CI_DEPLOY_TOKEN + 墓碑自愈 + CI 命名<br/>• RANKAI_API_KEY 网关限流锁死"]
    P1["Phase 1 · 数据完整性与核心状态机加固<br/>(Sprint 1 · 24 项核心数据/工坊 P1)<br/>• 华为云 OBS 导出跳转放行 + 鸿蒙未加载导出<br/>• Android 截断 ZIP 恢复 + 流式跳脏行 + >64K 搜索<br/>• 鸿蒙/iOS 角色原地重生成 + 鸿蒙识图 /files<br/>• 三端导演置顶记忆注入 + manual 词条隔离<br/>• 开场多张规则图保活 + iOS 120s 累计录音清零<br/>• 诊断日志 Gemini/RankChord 令牌脱敏"]
    P2["Phase 2 · 跨端对等体验与长周期技术债治理<br/>(Sprint 2 · 42 项 P2/P3 打磨)<br/>• Android 行内链接点击 + 角色列表流式防跳闪<br/>• 鸿蒙松散列表流式切分 + 信源 Favicon 回退<br/>• Android/iOS 云端 TTS 排空尾音与音频路由恢复<br/>• Web 国际化全补齐 + 键盘无障碍 + Sider 搜索分页<br/>• Portal 反代多段路由 + 鸿蒙直装包门户展示<br/>• 无内容 FTS4 墓碑周期重建 + 服务端 /compress 切换"]

    P0 --> P1 --> P2
```

#### 第一阶段（Phase 0）：发版红线与核心部署阻断清零（Release Blockers — 发版前必修）
1. **生产安全与隐私止血**：
   - 关闭 Capacitor Android/iOS Release 包的全局 WebView 调试开关并加固 JS Bridge 源站校验（`FLOW-08-01`）；
   - 在 RankAI 网关侧立即对共享 `chd_***` 施加仅限压缩模型、禁工具/思考与设备速率限流策略（`FLOW-01-01`）；
   - 为 Web `errorLog.ts` 补齐 Gemini `AIzaSy*` 与 RankChord OAuth 双令牌正则擦除，并为 Android `DurabilityEmulatorTest` 加上 `scalelab` 包名防清库守卫（`FLOW-10-05`, `FLOW-10-08`）。
2. **多协议核心对话与兼容基线打通**：
   - 四端同步落地 **Anthropic 三态路由分流**（修复全部第三方 Claude 代理）、官方 `web_search_20250305` `input_json_delta` / `pause_turn` 解析、URL `.trim()` 及思考续写协议修复（`FLOW-01-02`, `FLOW-01-03`, `FLOW-02-01`, `FLOW-02-04`）；
   - 恢复 Web Gemini `systemInstruction` 注入（`FLOW-01-04`）并补齐 `theme.ts` 旧版 WebView `addListener` 兼容防启动白屏（`FLOW-09-02`）；
   - 修复 Android Release R8 `is ConnectionShutdownException` 类型判别（`FLOW-02-02`）与全部 5 处 AOSP `org.json` `textOr` / `optNullable` 替换（`FLOW-02-03`）。
3. **Portal 分发与 CI 发版流水线闭环**：
   - `portal/docker-compose.yml` 透传 `CI_DEPLOY_TOKEN`（`FLOW-10-01`），修复工单删除墓碑 `removing.length > 0` 自动重试清理（`FLOW-10-02`）、`minioGuard` 续期瞬态容错（`FLOW-10-04`）与 `/api/health` 去写锁（`FLOW-10-06`）；
   - 修复 `firebase-history.py` Job 名匹配（`FLOW-10-03`）与 `huawei-test-upload.yml` Tag `versionCode` 赋值及 `submit_invite_test` 优先级（`FLOW-10-07`）。
- **Phase 0 验收门禁**：36 项隔离实跑探针 100% 转绿 + `:app:minifyReleaseWithR8` 字节码校验通过 + Portal Docker Compose 携带 `CI_DEPLOY_TOKEN` 实测 `POST /api/admin/releases` 返回 `201`。

#### 第二阶段（Phase 1）：数据完整性、归档迁移与角色工坊状态机加固（Data & Flow Integrity）
1. **归档备份、一键迁移与本地持久化零损闭环**：
   - 核实并放行 `chat.deepseek.com` 发起的华为云 OBS 官方导出签名下载（`FLOW-08-05`）；
   - 修复鸿蒙冷启动未加载会话 `size === 0` 文档全量导出崩溃（`FLOW-08-02`）、迁移页 `onPageShow` 抢跑旧包（`FLOW-08-06`）、崩溃恢复内存摘要失步（`FLOW-07-02`）及分支克隆 `archiveJson` 误删归档图片（`FLOW-02-09`）；
   - 修复 Android 截断 v3 ZIP 索引校验失败（`FLOW-08-03`）、`>= 1 MiB` 流式单条脏会话整包回滚（`FLOW-08-04`）、`> 64 KiB` 长会话全文检索漏命中（`FLOW-07-01`）及 OAuth 多 Profile Cookie 清理与 `PlatformAuthActivity` 销毁竞态（`FLOW-01-05`, `FLOW-01-06`）；
   - 修复 Web 未缓存会话取消置顶被懒加载复活（`FLOW-07-03`）、OAuth 回调吞错（`FLOW-01-07`）以及 Desktop-Qt `ChatDatabase` `busy_timeout` 与跨库角色调用保存冲突（`FLOW-07-04`）。
2. **角色工坊、多模态投递与长上下文保真**：
   - 鸿蒙与 iOS 角色单聊「重新生成」全面对齐 Android `beginCharacterRetry` 原地安全替换（`FLOW-05-01`, `FLOW-05-02`），鸿蒙 AI 识图导卡补齐 `/files` 上传（`FLOW-05-03`）；
   - 三端导演提示词注入角色常驻记忆摘要（`FLOW-06-01`），iOS/鸿蒙屏蔽导演回合自动召回 `manualOnly` 词条（`FLOW-06-02`），Android 工坊导出保留 `personality` 根治自备份重导克隆（`FLOW-06-03`）；
   - 四端收紧规则附件触发词并扩大首轮开场规则组图保底槽位（`FLOW-04-01`），iOS 补齐 `compactionLimit.admit`（`FLOW-04-02`）、三协议 `HistoryImageRejection`（`FLOW-03-01`）、输入框相机/选图取消隔离（`FLOW-03-02`）及 `recordingSeconds = 0` 重置（`FLOW-09-01`），Capacitor iOS 修复 `AVAudioSession` 录音后静音（`FLOW-09-03`）。
- **Phase 1 验收门禁**：700 轮多开场规则图连续压缩压测保留率 100% + 五端归档互操作（含截断 ZIP、脏单条会话、未加载旧文档）双向往返测试 100% 通过。

#### 第三阶段（Phase 2）：跨端体验一致性、无障碍国际化与长周期架构演进（UX, Parity & Scale Polish）
1. **流式富文本、音频尾帧与手势细节统一**：
   - 修复 Android Markdown 行内超链接点击（`FLOW-02-08`）、角色流式列表气泡跳闪（`FLOW-05-04`）、1v1 角色快捷栏挂载（`FLOW-05-05`）、云端 TTS `AudioTrack` 尾音排空与 OEM ASR 黑名单回退（`FLOW-09-04`）、侧滑抽屉与按住说话互斥及设置弹窗入场防误关（`FLOW-09-07`）；
   - 修复鸿蒙流式松散列表误切分（`FLOW-02-07`）、`NativeSourcesPanel` Favicon `pageUrl` 透传（`FLOW-02-10`）、显式云端语音 `'key-required'` 提示（`FLOW-09-05`）与 Windows 反斜杠 ZIP 归一化（`FLOW-08-08`）；
   - 修复 Web 云端 TTS Markdown 剥离与 `/anthropic` ASR 路径（`FLOW-09-06`）、`Sider` 正文检索滚动无限分页与夏令时分组（`FLOW-07-05`）、拖拽遮罩失焦复位（`FLOW-03-07`）、键盘无障碍及 `en-US` 硬编码中文词条清零（`FLOW-09-07`）。
2. **基础设施演进**：
   - 完成服务端 `POST /v1/app/compress` 上线并从四端客户端彻底移除静态 `RANKAI_API_KEY`（闭合 `SYS-BREAK-01`）；
   - Portal 升级反代友好的多段媒体/下载路由、在 `PublicPortal` 开放鸿蒙直装包下载展示并支持 `mif1` AVIF（`FLOW-10-04`, `FLOW-10-09`）；
   - 为 Android、iOS、Desktop-Qt 的无内容 FTS4 索引表增加空闲期高墓碑比自动重建压缩机制（`FLOW-07-05`）。
