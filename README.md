# Nuwa

**Nuwa : Remake DeepSeek APP** — 本地优先（Local-First BYOK）的跨平台原生 AI 对话、角色工坊与多智能体群像创作客户端，配套官方历史记录无损迁移扩展与应用分发/脱敏诊断门户。

---

## 目录结构

- [`android-native/`](./android-native)：**Nuwa Android 原生客户端**（Kotlin + Java + Jetpack Compose + OkHttp + 三库独立 SQLite WAL / Contentless FTS4 + AndroidKeyStore 硬件加密），支持多协议流式对话、长上下文压缩与回溯、角色单聊 IM、世界书信息迷雾与导演双阶段编排。
- [`ios/`](./ios)：**Nuwa iOS / iPadOS 原生客户端**（Swift + SwiftUI + URLSession + 原生 SQLite3 WAL / FTS4 + App Group `NuwaShareExtension`），支持端侧 Vision 离线 OCR 压缩摘要、低内存机型自适应预算与 30 万会话级懒加载检索。
- [`harmony/`](./harmony)：**Nuwa HarmonyOS NEXT 鸿蒙原生客户端**（ArkUI + ArkTS + Worker + C++ NAPI `libnuwa_avif.so` + Sherpa-ONNX 离线英文语音识别 + Storage v2 分片存储）。
- [`chat-demo/`](./chat-demo)：**Nuwa Web 与 Capacitor 客户端**（React + Rspack + TypeScript + Zustand + IndexedDB + Capacitor Android/iOS），支持多服务商 API、引导配置、语音输入与朗读、原生端登录与历史会话导入导出。
- [`desktop-qt/`](./desktop-qt)：**Nuwa 桌面原生客户端**（Qt 6 + C++20 + CMake `NuwaPC`），纯 API Key 本地直连，内置双 SQLite WAL（FTS4 知识库 + FTS5 十六进制词元全文检索）、乐观并发保护与两阶段多角色导演编排。
- [`extension/`](./extension)：**Nuwa 历史记录迁移助手**（Chrome / Edge Manifest V3 扩展），自动监听导出的 `deepseek_data-*.zip` 并以 192 KiB 分片零落盘流式导入本地 Nuwa 客户端。
- [`portal/`](./portal)：**Nuwa 应用分发与诊断中心**（React + Vite + Express + MinIO ETag CAS / 分布式租约锁），用于发布 Android / HarmonyOS 安装包、配置 iOS / 鸿蒙商店跳转、托管研究专栏与接收客户端脱敏诊断工单。
- [`scripts/`](./scripts) 与 [`.github/`](./.github)：**跨平台 CI/CD 与 300k 云测基础设施**，涵盖编译与签名零信任隔离发布工作流、KVM Android / iOS 模拟器离线回归脚本（[`scripts/ci/`](./scripts/ci)）、Firebase Test Lab 30 万会话真机压测采集以及华为 AGC / Apple TestFlight 自动提审脚本。
- [`docs/`](./docs)：**Nuwa 全栈工程文档中心**，包含全仓 6 册代码地图（`977` 文件全覆盖与五端 16 域同构对照矩阵）、10 大核心功能端到端流程规范、全链路流程隐患审计报告与 30 万级大规模历史记录压测回归规范。

---

## 全栈工程文档导航

完整的架构拓扑、五端源码一一对照表、端到端协议状态机与压测回归手册请查阅 **[`docs/README.md`](./docs/README.md)**：

| 文档专题 | 入口链接 | 核心内容概览 |
| :--- | :--- | :--- |
| **工程文档总索引中心** | [`docs/README.md`](./docs/README.md) | 全仓 6 册代码地图、10 大核心业务流程规范、隐患审计报告与压测手册统一导航 |
| **全仓总览与五端同构矩阵** | [`docs/code-map/00-monorepo-overview.md`](./docs/code-map/00-monorepo-overview.md) | 全栈系统拓扑图、九大顶层目录 `977` 文件规模总表、16 大核心业务域五端源码精确对照表 |
| **分端全量代码地图（`01..05`）** | [`docs/code-map/`](./docs/code-map) | Android (`306`)、iOS (`146`)、HarmonyOS (`189`)、Web/Capacitor (`224`) 及 Portal/Extension/Desktop-Qt/CI (`112`) 逐文件索引 |
| **端到端核心流程规范（`01..10`）** | [`docs/flows/`](./docs/flows) | 鉴权路由、流式分支树、多模态附件、上下文压缩回溯、角色 IM、世界书与导演调度、300k 存储检索、v3 备份迁移、ASR/TTS 手势、诊断与发版 |
| **全链路流程检查与隐患审计** | [`docs/flow-audit-report.md`](./docs/flow-audit-report.md) | 全仓逐行代码走查发现的跨端竞态、边界截断、安全防护与协议一致性审计总表 |
| **30 万级历史记录压测回归规范** | [`docs/large-history.md`](./docs/large-history.md) | Android `scalelab`、Firebase Test Lab、iOS 阶梯降级、鸿蒙与 Web 300,000 会话基准验证方法 |

---

## 快速开始

### Android 原生开发与构建（`android-native`）

环境要求：JDK 17+（推荐 JDK 21）与 Android SDK 36。

```bash
cd android-native
./gradlew :app:testDebugUnitTest
./gradlew :app:assembleDebug
```

> 30 万级历史记录隔离压测（`com.rankchord.nuwa.scalelab`）详见 [`docs/large-history.md`](./docs/large-history.md)。

### iOS 原生开发与测试（`ios`）

环境要求：macOS、Xcode 16+ 与 `xcodegen`。

```bash
cd ios
xcodegen generate
open Nuwa.xcodeproj
```

命令行无签名模拟器编译与离线回归测试：

```bash
bash scripts/ci/ios-simulator-tests.sh
```

### HarmonyOS 原生构建

安装带原生工具链的 HarmonyOS CLI 26.0.0.821、Java 17、Node.js 22.12 或更新版本、`curl` 和 `tar`。初始化 HarmonyOS SDK 环境后运行以下命令。鸿蒙主界面使用原生 ArkUI，构建借助 `chat-demo` 的依赖生成 Mermaid、KaTeX、Prism 和 Markdown 渲染资源。英文听写模型和原生库在构建前按固定版本下载并校验，运行时可离线识别。

```bash
cd chat-demo
pnpm install --frozen-lockfile
node ../harmony/scripts/stage-mermaid.mjs
node ../harmony/scripts/stage-katex.mjs
node ../harmony/scripts/stage-prism.mjs
node ../harmony/scripts/stage-markdown.mjs
cd ../harmony
node scripts/prepare-offline-english.mjs
ohpm install --all
hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon
```

### Web 开发与构建

环境要求：Node.js 22.12+ 与 `pnpm`。

```bash
cd chat-demo
pnpm install
pnpm dev
```

构建静态产物与运行类型/单测校验：

```bash
cd chat-demo
pnpm type
pnpm lint
pnpm test
pnpm build
```

### Android 构建（Capacitor）

```bash
cd chat-demo
pnpm build
npx cap sync android
npx cap open android
```

### Desktop-Qt 桌面端构建与测试（`desktop-qt`）

环境要求：CMake 3.21+、支持 C++20 的编译器（MSVC / Clang / MinGW / GCC）与 Qt 6（`Core`、`Gui`、`Widgets`、`Network`、`Sql`、`Test`）。

```bash
cmake -S desktop-qt -B desktop-qt/build
cmake --build desktop-qt/build
ctest --test-dir desktop-qt/build --output-on-failure
```

### 浏览器迁移扩展

1. 打开 Chrome / Edge 扩展管理页面（`chrome://extensions` 或 `edge://extensions`），开启**开发者模式**。
2. 点击**加载已解压的扩展程序**，选择仓库下的 `extension` 目录。
3. 运行离线沙箱测试：`node --test extension/tests/migration.test.mjs`。

### Portal 应用分发与诊断服务（`portal`）

环境要求：Node.js 22.12+、`pnpm`（生产对象存储可选配 MinIO / Docker Compose，开发态支持本地原子文件存储驱动）。

```bash
cd portal
pnpm install
pnpm typecheck
pnpm test
pnpm dev
```

---

## 致谢与许可

- 仓库根目录遵循 [LICENSE](./LICENSE)（Apache-2.0）。
- `chat-demo/` 基于 [deepseek-ai/chat-demo](https://github.com/deepseek-ai/chat-demo)（MIT License，见 [`chat-demo/LICENSE`](./chat-demo/LICENSE)）改造开发。
