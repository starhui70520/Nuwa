# Nuwa 全仓全景架构总览与五端同构对照矩阵（Monorepo Overview & Cross-Platform Parity Matrix）

> 当前统计和审计状态以 [`06-current-baseline-2026-12-20.md`](./06-current-baseline-2026-12-20.md) 为准。本文件保留跨端矩阵与历史架构说明，其中的 `997` 文件数字是 2026-12-19 以前的历史统计，不能替代当前 Git 基线。

- **全仓覆盖规模**：**`997 / 997` 个源码、自动化测试与工程脚本文件（横跨 9 大顶层子系统，100% 纳入代码地图与回归验证基线，2026-12-19 同步更新）**
- **五大客户端目标（5 Client Targets）**：
  1. **Android Native（`android-native/`，`310` 文件）**：Kotlin + Java + Jetpack Compose + OkHttp + 三库独立 SQLite WAL / Contentless FTS4（JVM `77` 套件 `438` 用例全绿）
  2. **iOS Native（`ios/`，`146` 文件）**：Swift 5.9 / SwiftUI + URLSession + 原生 SQLite3 WAL / FTS4 + App Group Share Extension
  3. **HarmonyOS NEXT（`harmony/`，`192` 文件）**：ArkTS / ArkUI + Worker + C++ NAPI（`libnuwa_avif.so` + CMake）+ Sherpa-ONNX 离线英文语音 + Storage v2 分片引擎（`21` 沙箱套件 + CodeLinter 零新增错误）
  4. **Web & Capacitor（`chat-demo/`，`229` 文件）**：React 19 + TypeScript + Rspack + Zustand + IndexedDB + Capacitor Android/iOS 双原生宿主壳（`187` 离线用例 + `tsc` + `oxlint` 全绿）
  5. **Desktop-Qt（`desktop-qt/`，`26` 文件）**：Qt 6 + C++20（`NuwaPC` / `NuwaCore`）+ QNetworkAccessManager + 双 SQLite `DELETE` 原子回滚日志（`ATTACH studio`、FTS4 知识库 + FTS5 十六进制词元历史索引）+ Windows DPAPI `CredentialProtector`
- **外围生态与持续交付基座（4 Supporting Subsystems）**：
  - **Chrome / Edge 历史迁移扩展（`extension/`，`5` 文件，`19` 用例全绿）**、**发布门户与诊断工单中心（`portal/`，`60` 文件，`113` 用例全绿）**、**GitHub Actions 发布与云测流水线（`.github/`，`27` 文件，`67` 用例全绿）**、**跨平台模拟器离线回归驱动（`scripts/`，`2` 文件）**

---

## 1. 全仓全景拓扑图（Monorepo System Topology）

Nuwa 采用**本地优先（Local-First BYOK）、五端原生同构核心协议、编译与签名零信任物理隔离、以及 30 万会话级恒定内存分页检索**的全栈架构。下图展示了五大客户端、Chrome MV3 迁移扩展、Portal + MinIO 分发与诊断中心、上游多协议 AI 服务商以及 GitHub Actions / Firebase Test Lab / 华为 AGC / Apple TestFlight 交付基础设施之间的完整拓扑关系：

```mermaid
flowchart TD
    subgraph CLIENTS["五大客户端目标 (5 Client Targets - 本地优先持久化与同构业务内核)"]
        AND["Android Native (android-native/ : Kotlin & Java / Jetpack Compose / OkHttp / 3x SQLite WAL & FTS4)"]
        IOS["iOS Native (ios/ : Swift & SwiftUI / URLSession / SQLite3 WAL & FTS4 / Share Extension)"]
        HMY["HarmonyOS NEXT (harmony/ : ArkTS & ArkUI / C++ NAPI AVIF / Sherpa-ONNX / Storage v2)"]
        WEB["Web & Capacitor (chat-demo/ : React 18 & TypeScript / Rspack / Zustand / IndexedDB / Capacitor Shell)"]
        DQT["Desktop-Qt (desktop-qt/ : Qt 6 & C++20 / QNetworkAccessManager / Dual SQLite DELETE Rollback FTS4 & FTS5 / DPAPI)"]
    end

    subgraph EXT_SUB["浏览器历史迁移扩展 (Chrome & Edge MV3)"]
        EXT["Chrome MV3 Extension (extension/ : 监听 deepseek_data-*.zip / 192KiB Base64 分片零落盘桥接)"]
    end

    subgraph PROVIDERS["上游 AI 服务商与账号网关 (Upstream AI Providers - 三大流式协议自适应协商)"]
        RANK["RankChord & RankAI Gateway (通行证鉴权 / 额度账单 / 免费赞助上下文压缩 / OpenAI 兼容流)"]
        DS["DeepSeek Official (Web 会话迁移 / 开放平台 PKCE OAuth / Anthropic 兼容 32K & 1M 长上下文)"]
        ANTH["Anthropic Messages API (POST /v1/messages / Extended Thinking / Server Tools)"]
        OAI["OpenAI Compatible API (POST /v1/chat/completions / /v1/files 作用域上传 / Audio ASR & TTS)"]
        GEM["Google Gemini API (POST streamGenerateContent / inlineData 多模态 / thinkingConfig)"]
    end

    subgraph PORTAL_SUB["应用分发、研究专栏与诊断反馈中心 (Release & Feedback Portal)"]
        PORTAL["Portal Express & React SPA (portal/ : 安装包分发 / 商店配置 / 研究文章 / POST /api/reports 脱敏工单)"]
        MINIO["MinIO Object Store (127.0.0.1 私有桶 / If-Match ETag CAS 乐观锁 / 60s 分布式租约锁 / 预签名下载)"]
    end

    subgraph CICD["跨平台构建、300k 云端真机压测与商店分发流水线 (CI/CD & Device Clouds)"]
        GHA["GitHub Actions & Runner Scripts (.github/workflows/ & .github/scripts/ & scripts/ci/ : 零 Secrets 编译与离线签名隔离)"]
        FTL["Firebase Test Lab & Simulators (scalelab 零联网 300k 会话真机矩阵 / iPhone 8GB->4GB 阶梯降级 / KVM & iOS 模拟器)"]
        AGC["Huawei AppGallery Connect & OBS (PS256 JWT / 4GiB 流式上传 .app / 89 天邀请测试提审)"]
        TF["Apple TestFlight & App Store Connect (临时 Keychain 归档验签 / ES256 JWT 自动外发提审)"]
        GHR["GitHub Releases & GitHub Pages (签名 APK & HAP 归档 / chat-demo OIDC 静态站点部署)"]
    end

    EXT -->|"DSAPP_PROBE / 192KiB 分片 postMessage"| WEB
    DS -.->|"导出 deepseek_data-*.zip"| EXT

    AND -->|"SSE 流式对话 / PKCE / WebView 迁移"| DS
    IOS -->|"SSE 流式对话 / PKCE / WKWebView 迁移"| DS
    HMY -->|"SSE 流式对话 / Loopback OAuth / ArkWeb 迁移"| DS
    WEB -->|"SSE 流式对话 / OAuth / Capacitor 迁移"| DS

    AND -->|"通行证 / 免费压缩 / OpenAI & Anthropic & Gemini SSE"| RANK
    IOS -->|"通行证 / 免费压缩 / OpenAI & Anthropic & Gemini SSE"| RANK
    HMY -->|"通行证 / 免费压缩 / OpenAI & Anthropic & Gemini SSE"| RANK
    WEB -->|"通行证 / 免费压缩 / OpenAI & Anthropic & Gemini SSE"| RANK
    DQT -->|"纯 API Key 直连 / OpenAI & Anthropic & Gemini SSE"| OAI

    CLIENTS -->|"Anthropic / OpenAI / Gemini 三协议流式传输与流前自愈降级"| ANTH
    CLIENTS -->|"Chat Completions / Files 上传 / Cloud ASR & TTS"| OAI
    CLIENTS -->|"streamGenerateContent / 多模态内联与思考预算"| GEM

    AND -->|"GET /api/releases 自更新 & POST /api/reports 脱敏工单"| PORTAL
    IOS -->|"POST /api/reports 脱敏诊断工单上报"| PORTAL
    HMY -->|"GET /api/releases 更新探测 & POST /api/reports 脱敏工单"| PORTAL
    WEB -->|"GET /api/releases 更新探测 & POST /api/reports 脱敏工单"| PORTAL
    PORTAL <-->|"ETag CAS 清单 / 256 分桶包锁 / 墓碑对账"| MINIO

    GHA -->|"publish-android-portal.sh 推送签名 APK"| PORTAL
    GHA -->|"firebase-test-lab.yml 驱动 300k 压测与指标采集"| FTL
    GHA -->|"huawei-test-upload.yml 上传签名 .app"| AGC
    GHA -->|"ios-ipa.yml 上传 IPA 与外部测试组提审"| TF
    GHA -->|"挂载签名产物与部署静态 Web"| GHR
```

### 1.1 全栈核心架构支柱与数据边界

1. **纯客户端直连模型网关（Zero-Proxy BYOK Privacy）**：
   - 五端的所有对话提示词、角色设定、世界书条目与多模态附件均**由客户端本地持久化并直接发往用户所选上游模型服务商**（RankAI、DeepSeek、Anthropic、OpenAI 兼容端点或 Google Gemini）。
   - `portal/` 服务端**绝不中转任何大模型对话流量或用户聊天备份**，仅承载公开安装包下载（`/api/releases`）、技术研究专栏（`/api/articles`）与经客户端白名单脱敏后的可选诊断工单（`POST /api/reports`，上限 200 条脱敏环形日志，返回 `NW-XXXXXX` 追踪码）。
2. **三模式同构对话引擎（Ordinary Chat / 1v1 Character IM / Two-Pass Director Studio）**：
   - 原生主力端（Android、iOS、HarmonyOS NEXT）与桌面端（Desktop-Qt）共享统一的三模式会话路由：**普通 AI 助手对话**（含分支消息树、深度思考、联网搜索引用角标）、**1v1 角色沉浸单聊**（双轨槽位记忆提取 + 流式 IM 分气泡节奏投递）与**多角色创作企划群组**（世界书三层 FTS4/IDF 检索 + 角色视角信息迷雾隔离 + 导演 Pass 1 选角调度 → 最多 3 名子角色零主历史隔离演绎 → 导演 Pass 2 融合输出）。
3. **流前零双计费自愈协商（Pre-Billing Protocol & Media Fallback）**：
   - 多协议传输层严格维护 `received == false` 计费安全栅栏：仅在尚未收到首个有效 SSE 业务事件且上游返回明确 HTTP `400 / 413 / 422` 参数或媒体拒收时，按确定性状态机自动执行 `thinking`/`search`/`include_usage` 剥离、32K→1M 通道切换、失效 `file_id` 重传或单张历史坏图坐标跳过；一旦进入流式输出或遇 `429 / 5xx` 网关过载，绝不自动重放请求。
4. **30 万会话级持久化与编译签名物理隔离**：
   - 存储层针对 300,000 会话 / 600,000 消息规模设计分页目录、单会话按需懒加载与无内容倒排索引（Android/iOS SQLite WAL + Contentless FTS4、Desktop-Qt SQLite WAL + FTS5 十六进制词元、HarmonyOS Storage v2 64KB 分片 + 独立索引、Web IndexedDB + 原生 `SessionVault` 崩溃镜像）。
   - CI/CD 流水线将“零 Secrets 编译 + 离线模拟器回归”与“受保护环境离线签名 + 商店/Portal 发布”拆分为独立 Runner Job，测试包通过 `aapt` 强制校验无 `INTERNET` 权限。

---

## 2. 九大顶层目录规模与职责总表（997-File Manifest Breakdown）

下表精确对应全仓 **`997` 个源码、测试与工程脚本/清单文件**（按文件规模降序排列，不含二进制资源、锁文件及纯 CSS 样式表）：

| 顶层目录 | 文件总数 | 语言与文件构成 | 核心技术栈 | 关键运行 / 配置入口 | 常用构建、校验与测试命令 | 对应代码地图分册 |
| :--- | ---: | :--- | :--- | :--- | :--- | :--- |
| **[`android-native/`](../../android-native)** | **310** | `.kt`: 291<br>`.java`: 17<br>`.py`: 2<br>*（生产 190 + 脚本 2 + 测试 118）* | Kotlin, Java, Jetpack Compose, Material 3, OkHttp 4.12, CameraX, AndroidX WebKit, SQLite WAL & FTS4, AndroidKeyStore AES-GCM | `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/MainActivity.kt`<br>`android-native/app/build.gradle.kts` | `cd android-native`<br>`./gradlew :app:testDebugUnitTest`<br>`./gradlew :app:assembleDebug`<br>`python scripts/verify-history.py --help` | [`01-android-native.md`](./01-android-native.md) |
| **[`chat-demo/`](../../chat-demo)** | **229** | `.ts`: 125, `.tsx`: 58<br>`.mjs`: 24, `.cjs`: 2<br>`.java`: 12, `.swift`: 7, `.html`: 1<br>*（生产/入口 201 + 测试 28）* | React 19, TypeScript 7, Rspack 2, Zustand, IndexedDB (`idb`), `fflate` ZIP64, KaTeX / Mermaid / Prism, Capacitor 8.6 (Android & iOS) | `chat-demo/src/main.tsx`<br>`chat-demo/src/app/App.tsx`<br>`chat-demo/rspack.config.ts`<br>`chat-demo/capacitor.config.ts` | `cd chat-demo && pnpm install`<br>`pnpm dev` / `pnpm build`<br>`pnpm type && pnpm lint && pnpm test`<br>`npx cap sync android` | [`04-web-chat-demo.md`](./04-web-chat-demo.md) |
| **[`harmony/`](../../harmony)** | **192** | `.ets`: 139, `.cjs`: 25<br>`.mjs`: 14, `.ts`: 6<br>`.js`: 5, `.cpp`: 1, `.txt`: 1, `.py`: 1<br>*（客户端/CMake 144 + 脚本/测试/压测 48）* | HarmonyOS NEXT ArkTS / ArkUI, Worker, C++ NAPI (`libnuwa_avif.so`), Sherpa-ONNX 离线英文 ASR, Storage v2 分片持久化, Hvigor | `harmony/entry/src/main/ets/entryability/EntryAbility.ets`<br>`harmony/entry/src/main/ets/pages/NativeChat.ets`<br>`harmony/entry/src/main/cpp/AvifDecoder.cpp` | `node harmony/scripts/stage-*.mjs`<br>`cd harmony && node scripts/prepare-offline-english.mjs`<br>`ohpm install --all`<br>`hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon`<br>`node scripts/perf-stress-test.mjs` | [`03-harmony-native.md`](./03-harmony-native.md) |
| **[`ios/`](../../ios)** | **146** | `.swift`: 146<br>*（主应用/扩展 110 + XCTest/XCUITest 36）* | Swift 5.9, SwiftUI, URLSession AsyncBytes, 原生 SQLite3 C API (WAL + FTS4), Apple Vision OCR, AVFoundation / Speech, Keychain, XcodeGen | `ios/Nuwa/NuwaApp.swift`<br>`ios/NuwaShareExtension/ShareViewController.swift`<br>`ios/project.yml` | `cd ios && xcodegen generate`<br>`bash ../scripts/ci/ios-simulator-tests.sh`<br>`xcodebuild -project Nuwa.xcodeproj -scheme Nuwa -destination 'generic/platform=iOS Simulator' build` | [`02-ios-native.md`](./02-ios-native.md) |
| **[`portal/`](../../portal)** | **60** | `.ts`: 27, `.tsx`: 13<br>`.mjs`: 17, `.json`: 1, `.yml`: 1, `.yaml`: 1<br>*（配置 4 + 后端 17 + 前端 22 + 测试 17）* | Express 4.21, MinIO SDK 8 (ETag CAS & 60s 分布式租约锁), Multer, React 18.3, Vite 6, Tailwind CSS v4, Marked + DOMPurify, Docker Compose | `portal/server/index.ts`<br>`portal/src/main.tsx`<br>`portal/docker-compose.yml`<br>`portal/vite.config.ts` | `cd portal && pnpm install`<br>`pnpm dev` / `pnpm build`<br>`pnpm typecheck`<br>`pnpm test` | [`05-portal-extension-desktop-ci.md`](./05-portal-extension-desktop-ci.md) |
| **[`.github/`](../../.github)** | **27** | `.py`: 9, `.yml`: 7<br>`.sh`: 6, `.mjs`: 5<br>*（工作流 7 + 发布/云测脚本与自测 20）* | GitHub Actions, Python 3, Node.js ESM, Bash, `apksigner` / `hap-sign-tool` / `codesign`, `gcloud` Firebase Test Lab, App Store Connect & Huawei AGC API | `.github/workflows/android-apk.yml`<br>`.github/workflows/ios-ipa.yml`<br>`.github/workflows/harmony-hap.yml`<br>`.github/workflows/firebase-test-lab.yml` | `node --test .github/scripts/release-workflows.test.mjs`<br>`python -m unittest .github/scripts/test_release_workflows.py`<br>`python -m unittest .github/scripts/test_firebase_metrics.py` | [`05-portal-extension-desktop-ci.md`](./05-portal-extension-desktop-ci.md) |
| **[`desktop-qt/`](../../desktop-qt)** | **26** | `.cpp`: 15, `.h`: 11<br>*（核心与 UI 20 + QtTest/巡检 6）* | C++20, CMake 3.21+, Qt 6 (`Core`, `Gui`, `Widgets`, `Network`, `Sql`, `Test`), 双 SQLite `DELETE` 原子回滚 (`ATTACH studio`), Windows DPAPI, FTS4 + FTS5 | `desktop-qt/src/main.cpp`<br>`desktop-qt/src/MainWindow.h`<br>`desktop-qt/CMakeLists.txt` | `cmake -S desktop-qt -B desktop-qt/build`<br>`cmake --build desktop-qt/build`<br>`ctest --test-dir desktop-qt/build --output-on-failure` | [`05-portal-extension-desktop-ci.md`](./05-portal-extension-desktop-ci.md) |
| **[`extension/`](../../extension)** | **5** | `.js`: 4, `.mjs`: 1<br>*（MV3 扩展脚本 4 + VM 沙箱单测 1）* | Chrome / Edge Manifest V3 Service Worker, Isolated Content Script, 192 KiB Base64 流式分片传输, `node:test` + `node:vm` 确定性测试 | `extension/background.js`<br>`extension/content.js`<br>`extension/popup.js`<br>`extension/transfer.js` | `node --test extension/tests/migration.test.mjs`<br>*（浏览器扩展页开启开发者模式加载 `extension/`）* | [`05-portal-extension-desktop-ci.md`](./05-portal-extension-desktop-ci.md) |
| **[`scripts/`](../../scripts)** | **2** | `.sh`: 2<br>*（CI 模拟器回归脚本 2）* | Bash, KVM Android Emulator + `adb`, `xcrun simctl` + `xcodebuild` 离线回归与崩溃恢复驱动 | `scripts/ci/android-simulator-tests.sh`<br>`scripts/ci/ios-simulator-tests.sh` | `bash scripts/ci/android-simulator-tests.sh`<br>`bash scripts/ci/ios-simulator-tests.sh` | [`05-portal-extension-desktop-ci.md`](./05-portal-extension-desktop-ci.md) |
| **全仓总计** | **997** | **9 大子系统 100% 闭环** | **Kotlin / Java / Swift / ArkTS / TypeScript / JavaScript / C++20 / Python / Shell** | — | — | **全 6 册（`00..05`）** |

---

## 3. 跨端同构核心模块四端 + 桌面端一一对照矩阵（Cross-Platform Parity Matrix）

> [!IMPORTANT]
> **五端同步改动铁律**：Nuwa 的核心业务协议（多协议请求映射、流前降级、上下文压缩、回溯、角色工坊、世界书信息迷雾、导演双阶段编排、v3 备份树合并、脱敏诊断）在多端采用**严格同构的数据契约与状态机**。后续任何需求迭代或 Bug 修复，请务必先在本矩阵定位 **Android ↔ iOS ↔ HarmonyOS ↔ Web ↔ Desktop-Qt** 的对应源码文件，逐端核对边界条件后再提交，彻底杜绝单端漏改或跨端协议漂移！

- **路径前缀约定**（表中所列路径均为相对仓库根目录的精确路径，为提升宽表可读性，Android 单元格内简写包根 `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/` 为 `$AND/`）：
  - `$AND/` = `android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/`
  - iOS 路径均以 `ios/` 开头；HarmonyOS 路径均以 `harmony/` 开头；Web 路径均以 `chat-demo/`（及联动 `extension/`）开头；桌面端路径均以 `desktop-qt/` 开头。

### 3.1 十六大核心业务域五端精确源码对照总表

| # | 核心业务域 | Android (`Kotlin / Java`)<br>`$AND/...` | iOS (`Swift`)<br>`ios/...` | HarmonyOS NEXT (`ArkTS / C++`)<br>`harmony/...` | Web / Capacitor (`TypeScript`)<br>`chat-demo/...` | Desktop-Qt (`C++20`)<br>`desktop-qt/...` |
| :---: | :--- | :--- | :--- | :--- | :--- | :--- |
| **01** | **入口与导航**<br>*(进程宿主、首屏引导、抽屉侧栏与设置导航)* | `$AND/MainActivity.kt`<br>`$AND/ui/screens/ChatScreen.kt`<br>`$AND/ui/screens/OnboardingScreen.kt`<br>`$AND/ui/components/SessionDrawer.kt`<br>`$AND/ui/screens/SettingsSheet.kt` | `ios/Nuwa/NuwaApp.swift`<br>`ios/Nuwa/Views/ChatView.swift`<br>`ios/Nuwa/Views/OnboardingView.swift`<br>`ios/Nuwa/Views/SessionDrawerView.swift`<br>`ios/Nuwa/Views/SettingsView.swift`<br>`ios/NuwaShareExtension/ShareViewController.swift` | `harmony/entry/src/main/ets/entryability/EntryAbility.ets`<br>`harmony/entry/src/main/ets/pages/NativeChat.ets`<br>`harmony/entry/src/main/ets/native/NativeOnboarding.ets`<br>`harmony/entry/src/main/ets/native/NativeSidebarDirectory.ets`<br>`harmony/entry/src/main/ets/native/NativeSettings.ets` | `chat-demo/src/main.tsx`<br>`chat-demo/src/app/App.tsx`<br>`chat-demo/src/components/onboarding/OnboardingScreen.tsx`<br>`chat-demo/src/components/sider/Sider.tsx`<br>`chat-demo/src/components/session/SessionView.tsx`<br>`chat-demo/src/components/settings/SettingsDialog.tsx`<br>`chat-demo/android/app/src/main/java/com/rankchord/nuwa/MainActivity.java`<br>`chat-demo/ios/App/App/AppDelegate.swift` | `desktop-qt/src/main.cpp`<br>`desktop-qt/src/MainWindow.h`<br>`desktop-qt/src/MainWindow.cpp`<br>`desktop-qt/src/Dialogs.h`<br>`desktop-qt/src/Dialogs.cpp`<br>`desktop-qt/src/Theme.h`<br>`desktop-qt/src/Theme.cpp` |
| **02** | **会话状态库**<br>*(分支消息树、流式节流投递、草稿与代次互斥锁)* | `$AND/viewmodel/ChatViewModel.kt`<br>`$AND/viewmodel/TurnGeneration.kt`<br>`$AND/viewmodel/TimelineProjection.kt`<br>`$AND/viewmodel/ProjectHistoryController.kt`<br>`$AND/model/ChatModels.kt`<br>`$AND/service/LiveReply.kt`<br>`$AND/service/LiveReplyDelivery.kt` | `ios/Nuwa/Services/ChatStore.swift`<br>`ios/Nuwa/Services/DraftStore.swift`<br>`ios/Nuwa/Services/ReplyStreamState.swift`<br>`ios/Nuwa/Services/TurnContext.swift`<br>`ios/Nuwa/Models/ChatModels.swift` | `harmony/entry/src/main/ets/pages/NativeChat.ets`<br>`harmony/entry/src/main/ets/native/NativeConversation.ets`<br>`harmony/entry/src/main/ets/native/NativeConversationCache.ets`<br>`harmony/entry/src/main/ets/native/NativeStreamLifecycle.ets`<br>`harmony/entry/src/main/ets/native/NativeDraftStorage.ets` | `chat-demo/src/services/chat/store.ts`<br>`chat-demo/src/services/chat/sessionStore.ts`<br>`chat-demo/src/services/chat/streamReply.ts`<br>`chat-demo/src/services/chat/branches.ts`<br>`chat-demo/src/services/chat/reply.ts`<br>`chat-demo/src/services/chat/drafts.ts`<br>`chat-demo/src/services/chat/types.ts` | `desktop-qt/src/MainWindow.h`<br>`desktop-qt/src/MainWindow.cpp`<br>`desktop-qt/src/Models.h`<br>`desktop-qt/src/AiOrchestrator.h`<br>`desktop-qt/src/AiOrchestrator.cpp` (`ChatTurnController`) |
| **03** | **三协议流式客户端**<br>*(Anthropic / OpenAI / Gemini 端点路由、鉴权头与报文装配)* | `$AND/network/AiStreamClient.kt`<br>`$AND/network/ProviderEndpoints.kt`<br>`$AND/network/ProviderRequests.kt`<br>`$AND/network/ProviderErrors.kt`<br>`$AND/network/TurnTransport.kt`<br>`$AND/network/StreamChatParams.kt`<br>`$AND/network/StreamContract.kt` | `ios/Nuwa/Services/AIClient.swift`<br>`ios/Nuwa/Services/ProviderRouting.swift`<br>`ios/Nuwa/Services/ProviderSelection.swift`<br>`ios/Nuwa/Services/StreamRequestScope.swift` | `harmony/entry/src/main/ets/native/NativeChatClient.ets`<br>`harmony/entry/src/main/ets/native/NativeAnthropicApi.ets`<br>`harmony/entry/src/main/ets/native/NativeModelRoute.ets`<br>`harmony/entry/src/main/ets/native/NativeChannelAccess.ets` | `chat-demo/src/services/api/client.ts`<br>`chat-demo/src/services/api/anthropic.ts`<br>`chat-demo/src/services/api/openai.ts`<br>`chat-demo/src/services/api/gemini.ts`<br>`chat-demo/src/services/api/errors.ts`<br>`chat-demo/src/services/chat/providerMessages.ts` | `desktop-qt/src/AiOrchestrator.h`<br>`desktop-qt/src/AiOrchestrator.cpp` (`SseRequestSpec`, `SseStreamSession::start`)<br>`desktop-qt/src/Models.h` (`AppSettings::effectiveProtocol`) |
| **04** | **SSE 帧解析**<br>*(有界字节行缓冲、跨块 UTF-8 解码与统一流事件归约)* | `$AND/network/StreamFrames.kt`<br>`$AND/network/ResponseEventStream.kt`<br>`$AND/network/AnthropicStreamDecoder.kt`<br>`$AND/network/OpenAIStreamDecoder.kt`<br>`$AND/network/GeminiStreamDecoder.kt`<br>`$AND/network/StreamContentBlock.kt` | `ios/Nuwa/Services/StreamFrameReader.swift`<br>`ios/Nuwa/Services/AIClient.swift`<br>`ios/Nuwa/Services/ReplyStreamState.swift` | `harmony/entry/src/main/ets/native/NativeReplyStream.ets`<br>`harmony/entry/src/main/ets/native/NativeChatClient.ets` | `chat-demo/src/services/api/sse.ts`<br>`chat-demo/src/services/api/parseEvent.ts`<br>`chat-demo/src/services/api/openai.ts`<br>`chat-demo/src/services/api/gemini.ts` | `desktop-qt/src/AiOrchestrator.h`<br>`desktop-qt/src/AiOrchestrator.cpp` (`SseStreamSession::onReadyRead`, `processSseEvent`) |
| **05** | **附件存储与上传**<br>*(4096px 图像归一化、AVIF/DOCX 提取、渠道作用域 `file_id` 上传与内联回退)* | `$AND/service/AttachmentStore.kt`<br>`$AND/service/AttachmentPolicy.kt`<br>`$AND/service/ImageOrientation.kt`<br>`$AND/service/ThumbnailSampling.kt`<br>`$AND/network/FileReferenceScope.kt`<br>`$AND/network/RequestAttachments.kt`<br>`$AND/viewmodel/DraftUploads.kt`<br>`$AND/viewmodel/MediaCleanupQueue.kt` | `ios/Nuwa/Services/AttachmentStore.swift`<br>`ios/Nuwa/Services/AttachmentPolicy.swift`<br>`ios/Nuwa/Services/AIClient+AttachmentDelivery.swift`<br>`ios/Nuwa/Services/ThumbnailBatch.swift` | `harmony/entry/src/main/ets/native/NativeChatAttachments.ets`<br>`harmony/entry/src/main/ets/native/NativeFileSystem.ets`<br>`harmony/entry/src/main/ets/native/NativeAttachmentDrop.ets`<br>`harmony/entry/src/main/ets/native/NativeAttachmentClipboard.ets`<br>`harmony/entry/src/main/ets/native/NativeAvifImage.ets`<br>`harmony/entry/src/main/cpp/AvifDecoder.cpp` | `chat-demo/src/services/attachments.ts`<br>`chat-demo/src/services/uploadExts.ts`<br>`chat-demo/src/services/api/openaiFiles.ts`<br>`chat-demo/src/services/chat/attachmentDelivery.ts`<br>`chat-demo/src/services/chat/requestFiles.ts`<br>`chat-demo/src/services/chat/fileDrop.ts` | *聊天消息暂不支持附件上传*<br>*(仅角色头像本地落盘：`desktop-qt/src/Dialogs.cpp` `pickAvatarFile`)* |
| **06** | **历史坏图自愈**<br>*(流前 HTTP 400/422 图像坐标逆向定位、扣除 `latest_reminder` 偏移、单张历史坏图剥离重试)* | `$AND/network/RequestFallbacks.kt`<br>`$AND/network/RequestAttachments.kt`<br>`$AND/network/InputRejections.kt`<br>`$AND/network/ProviderErrors.kt`<br>`$AND/network/TurnTransport.kt` | `ios/Nuwa/Services/HistoryImageRejection.swift`<br>`ios/Nuwa/Services/AIClient+AttachmentDelivery.swift`<br>`ios/Nuwa/Services/AIClient.swift`<br>`ios/Nuwa/Services/DirectorTurn.swift` | `harmony/entry/src/main/ets/native/NativeWireImages.ets`<br>`harmony/entry/src/main/ets/native/NativeRequestCompatibility.ets`<br>`harmony/entry/src/main/ets/pages/NativeChat.ets` | `chat-demo/src/services/chat/requestPolicy.ts`<br>`chat-demo/src/services/chat/requestFiles.ts`<br>`chat-demo/src/services/chat/streamReply.ts`<br>`chat-demo/src/services/chat/store.ts` | *无多模态图像传输*<br>*(仅实现 OpenAI `thinking` 400/422 零输出流前剥离重试：`desktop-qt/src/AiOrchestrator.cpp`)* |
| **07** | **上下文压缩与守卫**<br>*(分块自动/手动摘要、收益与完整终止验收守卫、规则附件随附、赞助压缩与 32K/1M 迟滞路由)* | `$AND/service/ContextCompaction.kt`<br>`$AND/service/CompactionBatch.kt`<br>`$AND/service/CompactionGuard.kt`<br>`$AND/service/CompactionPrompt.kt`<br>`$AND/service/CompactionScenes.kt`<br>`$AND/service/CompactionAttachmentPolicy.kt`<br>`$AND/service/CompactionModels.kt`<br>`$AND/service/ContextRouting.kt`<br>`$AND/service/SponsoredSummarizer.kt`<br>`$AND/viewmodel/AutomaticSummaryGate.kt`<br>`$AND/ui/screens/ContextMemorySheet.kt` | `ios/Nuwa/Services/ContextCompaction.swift`<br>`ios/Nuwa/Services/CompactionValidation.swift`<br>`ios/Nuwa/Services/CompactionRules.swift`<br>`ios/Nuwa/Services/MemoryRouting.swift`<br>`ios/Nuwa/Services/SponsoredCompactionWorker.swift`<br>`ios/Nuwa/Views/ContextStatusView.swift`<br>`ios/Nuwa/Views/CompactionCardView.swift` | `harmony/entry/src/main/ets/native/NativeContextCompaction.ets`<br>`harmony/entry/src/main/ets/native/NativeCompactionRecovery.ets`<br>`harmony/entry/src/main/ets/native/NativeDocumentExcerpt.ets`<br>`harmony/entry/src/main/ets/native/NativeContextMemorySheet.ets` | `chat-demo/src/services/chat/compaction.ts`<br>`chat-demo/src/services/chat/compactionCoordinator.ts`<br>`chat-demo/src/services/chat/compactionAttachments.ts`<br>`chat-demo/src/services/chat/compactionConsent.ts`<br>`chat-demo/src/services/chat/requestPolicy.ts`<br>`chat-demo/src/components/session/ContextStatus.tsx`<br>`chat-demo/src/components/messages/CompactionCard.tsx` | *暂未接入会话分块摘要压缩*<br>*(由 `desktop-qt/src/AiOrchestrator.cpp` `replayableHistory` 过滤有效问答对，并由 `desktop-qt/src/KnowledgeDatabase.cpp` `estimateTextTokens` 控制知识库 2,800 Token 预算)* |
| **08** | **关键词回溯**<br>*(0ms 纯本地 IDF + 专名边界检索，从已压缩覆盖轮次唤醒 Top-2 `<recalled_memory>` 原文切片)* | `$AND/service/ContextCompaction.kt` (`recallRelevantHistory`)<br>`$AND/service/CompactionModels.kt` (`RecallResult`) | `ios/Nuwa/Services/ContextCompaction.swift` (`recallRelevantHistory`)<br>`ios/Nuwa/Services/CompactionRules.swift` (`RecallIndex`) | `harmony/entry/src/main/ets/native/NativeContextRecall.ets`<br>`harmony/entry/src/main/ets/native/NativeContextMemorySheet.ets` | `chat-demo/src/services/chat/compaction.ts` (`recallRelevantHistory`)<br>`chat-demo/src/services/chat/memoryIndex.ts` | *无会话压缩轮次回溯*<br>*(角色记忆与世界书本地三层关键词 + FTS4/IDF 召回见 `desktop-qt/src/KnowledgeDatabase.cpp`)* |
| **09** | **角色单聊 IM 与流式分气泡**<br>*(1v1 角色提示词、双轨槽位记忆自演化、SillyTavern/CHARX/AI 识图导卡与流式多气泡投递)* | `$AND/service/CharacterCreationService.kt`<br>`$AND/service/MemorySlotPolicy.kt`<br>`$AND/service/MemoryArrayReader.kt`<br>`$AND/service/CharacterCardImageCodec.kt`<br>`$AND/service/CharacterImportTask.kt`<br>`$AND/network/CharacterVisionImage.kt`<br>`$AND/ui/screens/CharacterMessageRows.kt`<br>`$AND/ui/screens/CharacterCreationSheets.kt`<br>`$AND/model/CharacterCreationModels.kt` | `ios/Nuwa/Services/CharacterCreationService.swift`<br>`ios/Nuwa/Services/CharacterStudioStore.swift`<br>`ios/Nuwa/Services/CharacterCardImageCodec.swift`<br>`ios/Nuwa/Services/CharacterCardImporter.swift`<br>`ios/Nuwa/Views/ChatTimeline.swift`<br>`ios/Nuwa/Views/CharacterCreationSheets.swift`<br>`ios/Nuwa/Models/CharacterCreationModels.swift` | `harmony/entry/src/main/ets/native/NativeCharacterStudio.ets`<br>`harmony/entry/src/main/ets/native/NativeCharacterStudioSheets.ets`<br>`harmony/entry/src/main/ets/native/NativeCharacterVision.ets`<br>`harmony/entry/src/main/ets/pages/NativeChat.ets` | *无*<br>*(Classic Web 端仅含通用 AI 对话，未集成角色工坊与 IM 分气泡模式)* | `desktop-qt/src/AiOrchestrator.h`<br>`desktop-qt/src/AiOrchestrator.cpp` (`CharacterCreationService`, `MemoryExtractController`)<br>`desktop-qt/src/Dialogs.cpp` (`CharacterStudioDialog`)<br>`desktop-qt/src/MainWindow.cpp` *(单复合气泡渲染，无多气泡拆分)* |
| **10** | **世界书 FTS 与信息迷雾**<br>*(Tier1 常驻 + Tier2 关键词 1-hop + Tier3 FTS4/IDF 检索，`DIRECTOR_ONLY` 与角色私有视角隔离)* | `$AND/data/KnowledgeDatabase.kt`<br>`$AND/service/KnowledgeRetrieval.kt`<br>`$AND/service/WorldbookDraft.kt`<br>`$AND/service/StudioPackageCodec.kt`<br>`$AND/service/StudioImportPlan.kt`<br>`$AND/ui/screens/WorldbookEditor.kt` | `ios/Nuwa/Services/KnowledgeDatabase.swift`<br>`ios/Nuwa/Services/KnowledgeWriteTransaction.swift`<br>`ios/Nuwa/Services/StudioPackageCodec.swift`<br>`ios/Nuwa/Services/StudioImportPlan.swift`<br>`ios/Nuwa/Views/CharacterCreationSheets.swift` | `harmony/entry/src/main/ets/native/NativeCharacterStudio.ets` (`retrieveLocalKnowledge`)<br>`harmony/entry/src/main/ets/native/NativeCharacterStudioStorage.ets`<br>`harmony/entry/src/main/ets/native/NativeStudioProjectImport.ets`<br>`harmony/entry/src/main/ets/native/NativeCharacterStudioSheets.ets` | *无*<br>*(Classic Web 端未集成世界书与 `KnowledgeDatabase`)* | `desktop-qt/src/KnowledgeDatabase.h`<br>`desktop-qt/src/KnowledgeDatabase.cpp` (`retrieveKnowledge`, `scoreDocumentsByIdf`)<br>`desktop-qt/src/Dialogs.cpp` (`CreationGroupWorldbookDialog` 含实时视角检索沙箱) |
| **11** | **导演多角色调度**<br>*(Pass 1 导演 `<call_character>` 规划与标签流式遮罩 → 最多 3 角色零主历史隔离演绎 → Pass 2 融合输出)* | `$AND/service/DirectorReply.kt`<br>`$AND/service/CastTurnRunner.kt`<br>`$AND/service/CharacterTurnPolicy.kt`<br>`$AND/service/GeneratedTurnGuard.kt`<br>`$AND/viewmodel/ChatViewModel.kt` | `ios/Nuwa/Services/DirectorTurn.swift`<br>`ios/Nuwa/Services/CharacterCreationService.swift`<br>`ios/Nuwa/Services/ChatStore.swift` | `harmony/entry/src/main/ets/native/NativeDirectorTurn.ets`<br>`harmony/entry/src/main/ets/native/NativeCharacterStudio.ets`<br>`harmony/entry/src/main/ets/pages/NativeChat.ets` | *无*<br>*(Classic Web 端未集成创作群组与导演多角色调度)* | `desktop-qt/src/AiOrchestrator.h`<br>`desktop-qt/src/AiOrchestrator.cpp` (`startDirectorPass1`, `runNextCharacterCall`, `startDirectorPass2`)<br>`desktop-qt/src/MainWindow.h` (`CharacterInvocationCardWidget`) |
| **12** | **SQLite/IDB 存储与全文检索**<br>*(崩溃安全事务、30 万会话游标分页、按需懒加载与 FTS4/FTS5 全局正文检索)* | `$AND/data/ChatDatabase.kt`<br>`$AND/data/HistoryStorage.kt`<br>`$AND/data/HistoryCatalog.kt`<br>`$AND/data/HistorySearch.kt`<br>`$AND/data/HistoryIndexer.kt`<br>`$AND/data/SessionPersistenceCoordinator.kt`<br>`$AND/data/SearchIndexDatabase.kt`<br>`$AND/data/SearchTokenizer.kt`<br>`$AND/data/PreserveDatabase.kt` | `ios/Nuwa/Services/ChatHistoryPersistence.swift`<br>`ios/Nuwa/Services/SessionCatalogDecoder.swift`<br>`ios/Nuwa/Services/SessionSearchSnapshot.swift`<br>`ios/Nuwa/Services/StreamCheckpoint.swift`<br>`ios/Nuwa/Services/StreamRecovery.swift` | `harmony/entry/src/main/ets/native/NativeChatStorage.ets`<br>`harmony/entry/src/main/ets/native/NativeSearchIndex.ets`<br>`harmony/entry/src/main/ets/native/NativeHistorySearch.ets`<br>`harmony/entry/src/main/ets/native/NativeSearchText.ets`<br>`harmony/entry/src/main/ets/native/NativeSidebarHistory.ets` | `chat-demo/src/services/chat/db.ts`<br>`chat-demo/src/services/chat/sessionWrites.ts`<br>`chat-demo/src/services/chat/messageDocument.ts`<br>`chat-demo/android/app/src/main/java/com/rankchord/nuwa/SessionVault.java` | `desktop-qt/src/ChatDatabase.cpp` (SHA-256 `ChatRevision` 乐观锁 & `ChangedSuffix`)<br>`desktop-qt/src/DatabaseInternal.h` (`ATTACH studio` 原子事务)<br>`desktop-qt/src/History.h`<br>`desktop-qt/src/History.cpp` (FTS5 十六进制词元全文检索) |
| **13** | **v3 备份 ZIP 导出/流式导入/截断恢复**<br>*(恒定内存流式 ZIP/ZIP64 编解码、四规则消息树无损合并、中央目录残损抢救与分享链接导入)* | `$AND/service/DeepSeekArchiveCodec.kt`<br>`$AND/service/ArchiveFormat.kt`<br>`$AND/service/ArchiveZipWriter.kt`<br>`$AND/service/ArchiveOutput.kt`<br>`$AND/service/ArchiveSessionReader.kt`<br>`$AND/service/ArchiveTreeMerge.kt`<br>`$AND/service/IncompleteHistoryZip.kt`<br>`$AND/service/SharedHistoryReader.kt`<br>`$AND/data/HistoryImportWriter.kt` | `ios/Nuwa/Services/DeepSeekZipExporter.swift`<br>`ios/Nuwa/Services/DeepSeekZipImporter.swift`<br>`ios/Nuwa/Services/ArchiveZipDirectory.swift`<br>`ios/Nuwa/Services/ArchiveImportStaging.swift`<br>`ios/Nuwa/Services/SessionTreeMerge.swift`<br>`ios/Nuwa/Services/ShareLinkImporter.swift`<br>`ios/Nuwa/Services/SessionTransferService.swift` | `harmony/entry/src/main/ets/native/NativeChatBackup.ets`<br>`harmony/entry/src/main/ets/native/NativeBackupZip.ets`<br>`harmony/entry/src/main/ets/native/NativeBackupOutput.ets`<br>`harmony/entry/src/main/ets/native/NativeBackupIndex.ets`<br>`harmony/entry/src/main/ets/native/NativeRestoreCatalog.ets`<br>`harmony/entry/src/main/ets/native/NativeRestoreJournal.ets`<br>`harmony/entry/src/main/ets/native/NativeShareImport.ets` | `chat-demo/src/services/chat/backup.ts`<br>`chat-demo/src/services/chat/history/exportArchive.ts`<br>`chat-demo/src/services/chat/history/importArchive.ts`<br>`chat-demo/src/services/chat/history/zipWriter.ts`<br>`chat-demo/src/services/chat/history/zipReader.ts`<br>`chat-demo/src/services/chat/history/merge.ts`<br>`chat-demo/src/services/chat/history/importShareLink.ts` | *无*<br>*(桌面原型直接读写本地 `nuwa_chat.db` / `nuwa_knowledge.db`，暂未实现 ZIP 归档导入导出)* |
| **14** | **DeepSeek 官方一键迁移**<br>*(同源隔离 WebView / MV3 扩展导出拦截、流式暂存队列与旧版 Capacitor WebView 升级迁移)* | `$AND/platform/MigrationWebViewActivity.java`<br>`$AND/platform/MigrationPageScripts.java`<br>`$AND/platform/MigrationTransfer.java`<br>`$AND/platform/MigrationPolicy.java`<br>`$AND/platform/PendingMigrationStore.java`<br>`$AND/service/LegacyWebViewMigrator.kt`<br>`$AND/service/LegacyWebViewCodec.kt` | `ios/Nuwa/NativeWeb/MigrationWebViewController.swift`<br>`ios/Nuwa/Services/MigrationBlobStreamWriter.swift`<br>`ios/Nuwa/Services/MigrationPolicy.swift`<br>`ios/Nuwa/Services/DeepSeekBrowserSession.swift` | `harmony/entry/src/main/ets/pages/HistoryMigration.ets`<br>`harmony/entry/src/main/ets/native/NativeMigrationHistory.ets`<br>`harmony/entry/src/main/ets/native/NativePendingMigration.ets`<br>`harmony/entry/src/main/ets/native/NativeDeepSeekWebSession.ets`<br>`harmony/entry/src/main/ets/native/NativeLegacyWebMigration.ets` | `chat-demo/src/services/chat/migrationBridge.ts`<br>`chat-demo/src/services/chat/pendingMigration.ts`<br>`chat-demo/android/app/src/main/java/com/rankchord/nuwa/MigrationWebViewActivity.java`<br>`chat-demo/ios/App/App/MigrationWebViewController.swift`<br>`extension/background.js`<br>`extension/content.js`<br>`extension/transfer.js`<br>`extension/popup.js` | *无*<br>*(桌面原型禁用内嵌 WebView 会话，不支持网页一键迁移)* |
| **15** | **离线/云端语音 ASR/TTS**<br>*(按住说话极光浮层、16kHz PCM/WAV 采集、OEM/系统/Sherpa-ONNX 离线识别与云端/本地分句流式朗读)* | `$AND/service/SpeechService.kt`<br>`$AND/service/SpeechPlayback.kt`<br>`$AND/service/SpeechSessions.kt`<br>`$AND/platform/OemSpeechHelper.java`<br>`$AND/ui/components/HoldToTalkAuroraOverlay.kt` | `ios/Nuwa/Services/SpeechService.swift`<br>`ios/Nuwa/Services/SpeechCapture.swift`<br>`ios/Nuwa/Views/HoldToTalkAuroraView.swift` | `harmony/entry/src/main/ets/speech/HarmonySpeechRecognition.ets`<br>`harmony/entry/src/main/ets/speech/HarmonyCloudSpeech.ets`<br>`harmony/entry/src/main/ets/speech/HarmonyOfflineEnglish.ets`<br>`harmony/entry/src/main/ets/workers/HarmonyOfflineEnglishWorker.ets`<br>`harmony/entry/src/main/ets/speech/HarmonyTextToSpeech.ets`<br>`harmony/entry/src/main/ets/native/NativeHoldVoiceOverlay.ets` | `chat-demo/src/services/api/speech.ts`<br>`chat-demo/src/services/speech/recorder.ts`<br>`chat-demo/src/services/speech/resample.ts`<br>`chat-demo/src/services/speech/readAloud.ts`<br>`chat-demo/src/services/speech/utterance.ts`<br>`chat-demo/src/components/chatInput/useVoiceInput.ts`<br>`chat-demo/android/app/src/main/java/com/rankchord/nuwa/OemSpeechHelper.java` | *无*<br>*(桌面原型仅支持文本输入与阅读，未集成音频采集或 TTS 引擎)* |
| **16** | **脱敏诊断与工单上报**<br>*(环形有界日志、凭据与用户正文白名单剥离、提交 `POST /api/reports` 获取 `NW-XXXXXX` 追踪码)* | `$AND/data/ClientDiagnostics.kt`<br>`$AND/data/AppLogStore.kt`<br>`$AND/data/ClientLogEntry.kt`<br>`$AND/service/ContextDiagnostics.kt`<br>`$AND/ui/screens/SettingsSheet.kt` | `ios/Nuwa/Services/ClientDiagnostics.swift`<br>`ios/Nuwa/Services/AppLogStore.swift`<br>`ios/Nuwa/Views/FeedbackReportView.swift` | `harmony/entry/src/main/ets/native/NativeFeedbackService.ets`<br>`harmony/entry/src/main/ets/native/NativeFeedbackReport.ets` | `chat-demo/src/services/errorLog.ts`<br>`chat-demo/src/app/ErrorBoundary.tsx`<br>`chat-demo/src/components/settings/FeedbackReportPage.tsx` | *无远程工单上报*<br>*(仅本地状态栏错误横幅与 `closeEvent` 未落盘关闭拦截：`desktop-qt/src/MainWindow.cpp`；服务端接收端位于 `portal/server/reports.ts`)* |

---

### 3.2 跨端同步修改高危护栏与验证清单（Cross-Platform Sync Checklist）

在根据上表跨端同步修改任一业务域时，必须核对以下 **6 条跨端同构不变量**：

1. **流前降级与零重放计费边界（域 03 / 04 / 06 / 11）**：
   - 任何自动重试（剥离 `thinking`/`search`/`include_usage`、32K 切 1M、重传失效 `file_id`、跳过单张历史坏图）**仅允许在 `received == false`（尚未收到首个 SSE 事件）且状态码属于明确输入参数/体积拒收（400/413/422）时触发**；一旦已产生流式增量或收到 `429 / 502 / 503 / 504`，五端必须立即停止或保留半截已生成内容，严禁自动重发导致双倍扣费。
2. **历史坏图坐标映射偏移扣除（域 05 / 06）**：
   - Anthropic 兼容请求会在消息数组中注入 `role: "latest_reminder"`，OpenAI / Gemini 请求会受单请求图片预算上限（常规 16 张、iOS 低内存机型 12 张）及合并相邻同角色块影响。定位上游报错中的 `messages[mi].content[bi]` 时，必须通过发包时登记的真实线级坐标表（`RequestAttachments` / `HistoryImageRejection` / `NativeWireImages` / `requestFiles.ts`）精确反查，**绝不拉黑当前轮用户刚上传的图片**。
3. **上下文压缩验收门禁与规则附件保活（域 07 / 08）**：
   - 压缩摘要提交前必须通过 `CompactionGuard` / `CompactionValidation` / `NativeCompactionCommitGuard` / `compaction.ts` 三重校验：流正常结束（`end_turn` / `stop`）、非空且不含未替换模板占位符、且包装 `<context_memory>` 后的 Token 数严格小于原轮次（正收益准入）；同时保留规则级附件上限（最多 4 份文档 + 6 张图片）与会话 `compactionVersion` 乐观并发校验。
4. **世界书信息迷雾与导演子角色上下文隔离（域 09 / 10 / 11）**：
   - 创作项目回合中，导演 Pass 1 以全局视角（`forCharacter = null`，可见 `DIRECTOR_ONLY` 大纲底牌）检索世界书；子角色演绎阶段必须切换为该角色专属视角（物理屏蔽 `DIRECTOR_ONLY` 与其他角色私有条目/关系记忆），且**不得将主会话完整其他角色台词历史直接灌入子角色上下文**，防止角色串词与剧透破雾。
5. **v3 归档四规则消息树合并与重复导入幂等（域 12 / 13 / 14）**：
   - 导入官方 `deepseek_data-*.zip` 或 Nuwa v3 备份包时，四端（Android / iOS / HarmonyOS / Web）必须对同 ID 会话执行确定性消息树合并（保留本地置顶、分叉追加异构子节点、按修订与完整度择优覆盖同节点），保证 300,000 会话二次重复导入零破坏、零幽灵分叉。
6. **五端提交前最小回归矩阵**：
   - **Android**：`cd android-native && ./gradlew :app:testDebugUnitTest`
   - **iOS**：`bash scripts/ci/ios-simulator-tests.sh`
   - **HarmonyOS NEXT**：`node harmony/scripts/perf-stress-test.mjs` 及对应 `node harmony/scripts/*-test.cjs`
   - **Web & Extension & Portal**：`cd chat-demo && pnpm type && pnpm lint && pnpm test`；`node --test extension/tests/migration.test.mjs`；`cd portal && pnpm typecheck && pnpm test`
   - **Desktop-Qt**：`ctest --test-dir desktop-qt/build --output-on-failure`
