# 01 — 账号体系与多协议网关路由全流程规范

> **适用范围**：Nuwa 四端客户端（Android Native `android-native/`、iOS Native `ios/`、HarmonyOS Native `harmony/`、Web & Capacitor `chat-demo/`）  
> **核心领域**：多模式身份认证、设备级密钥加密隔离、三协议（OpenAI / Anthropic 三分支 / Gemini）端点归一化、只读 `/models` 连通性探活、切号在途任务世代栅栏取消。

---

## 1. 架构总览与四种认证模式设计边界

Nuwa 客户端在演进过程中同时服务于**零门槛大众用户**、**DeepSeek 开放平台用户**与**多模型极客（BYOK）用户**，在全平台收敛出统一的四类认证与凭证通道模型，并严守**“单账号失效绝不跨渠道盗刷其他已存付费密钥”**的计费安全红线：

| 通道模式标识 | 业务定位与演进语义 | 鉴权凭据形态 | 目标网关与固定/默认模型 | 计费与隔离铁律 |
| :--- | :--- | :--- | :--- | :--- |
| **`rankai-free`（旧版免登录升级态 & 平台赞助压缩专道）** | 1. 旧版免登录免费通道已停用：冷启动识别到无 RankChord 会话的遗留 `rankai-free` 时弹出一次性升级登录引导，**绝不伪造匿名身份**。<br>2. 客户端内置密钥 `RANKAI_API_KEY`（`chd_cm6J...`）**仅限平台承担费用的上下文记忆压缩**使用。 | 内置赞助密钥（仅压缩 Worker 可读，严禁导出至普通聊天、文件上传或设置 UI） | `https://api.rankai.rankchord.com/v1`<br>模型：`deepseek-v4.1-flash`（关闭 `thinking` 与 `search`） | 非 RankAI 模式会话外发至平台赞助压缩前必须通过绑定当前渠道指纹的显式隐私授权（`MemoryAccess` / `compactionConsent`）。 |
| **`rankchord-account`（持久化枚举值 `rankai-free` / `RANKCHORD_ACCOUNT`）** | RankChord 统一通行证登录通道：支持邮箱验证码（OTP）或密码 + TOTP/邮箱 MFA 登录，自动置换设备绑定的个人托管 RankAI API Key，同步钱包赠金与北京时间每日签到。 | 身份层：`rcAccessToken` + 单次轮换 `rcRefreshToken`<br>推理层：个人托管密钥 `chd_managed_...`（字段 `rcRankaiApiKey`） | 身份：`https://account.rankchord.com`<br>推理：`https://api.rankai.rankchord.com/v1`（OpenAI 协议，`deepseek-v4.1-flash`） | `rcDailyQuotaMode` 控制账单展示：`unlimited` 显示免费徽章；`daily_grant` / `daily_random` / `strict_billing` 展示赠金批次、签到与人民币额度。 |
| **`deepseek-account`（DeepSeek 开放平台账号）** | 通过隔离 WebView 或系统浏览器回环执行 OAuth2 + PKCE（S256）网页授权，换取官方平台账号令牌直连 DeepSeek 原生 Anthropic 扩展网关。 | 平台签发的 `dshToken`，通过专用请求头 `x-dsh-auth-token` 注入（绝不混入 `Authorization`） | 授权：`https://platform.deepseek.com`<br>推理：`https://api.deepseek.com/anthropic/v1/messages`（`deepseek-flash`） | WebView 会话与主浏览环境物理隔离；中途关闭窗口自动发 `auth_cancel` 作废 `authorize_id`，退登定向清理平台 Cookie。 |
| **`api-key`（BYOK 自定义多协议网关）** | 用户自备密钥（或局域网免密推理端）接入任意 OpenAI 兼容、Anthropic 官方/兼容代理或 Google Gemini `v1beta` 服务端点。 | 纯可见 ASCII（`0x21..0x7E`）个人 API Key，严格与 `{ protocol, baseUrl }` 同源绑定 | 用户配置的 HTTPS Base URL 与自定义 Model（局域网私网 `http:` 仅限无密钥 OpenAI 协议直连） | 保存前必须通过 `/models` 探活校验；修改目标网关 Origin 时强制清空或隔离旧密钥（`canCarryKeyTo`），防密钥跨站外泄。 |

---

## 2. 端到端状态流转与协议路由图表

### 2.1 四模式冷启动恢复、鉴权切换与三协议网关路由决策树

```mermaid
flowchart TD
    Boot["冷启动读取持久化配置与安全凭据库"] --> CheckVault{"安全凭据库是否可读?"}
    CheckVault -->|"锁屏暂不可用 (如 iOS .unavailable / Keystore 瞬态异常)"| KeepMode["保留已存 authMode 与原密文, 禁止误踢回未登录或覆写空值"]
    CheckVault -->|"正常可读"| CheckSavedMode{"authMode 状态判定"}

    CheckSavedMode -->|"显式 signed-out / UNSELECTED"| SingleHeal{"是否从未显式退登且仅存唯一有效凭据?"}
    SingleHeal -->|"是 (旧版无选择器平滑升级)"| AutoRestore["一次性恢复该唯一 authMode"]
    SingleHeal -->|"否 (无凭据或多凭据并存)"| Onboarding["进入 Onboarding 引导页 (禁止自动挑选付费渠道)"]

    CheckSavedMode -->|"rankai-free"| CheckRC{"是否存在有效 RankChord 会话?"}
    CheckRC -->|"无会话且无历史登录记录"| LegacyNotice["弹出一次性旧版免费通道升级登录提示 -> 回退未登录"]
    CheckRC -->|"有会话 (Refresh / Access 有效)"| EnsureManaged["ManagedRankAccess 单飞检查/置换个人托管 Key (chd_managed_...)"]
    EnsureManaged --> SyncRC["前台节流同步: 北京时间自然日签到 + 钱包余额拉取"]
    SyncRC --> RouteOpenAI["OpenAI 兼容路由:POST /v1/chat/completions (Bearer Key)"]

    CheckSavedMode -->|"deepseek-account"| CheckDSH{"dshToken 非空且未退登?"}
    CheckDSH -->|"否"| Deactivate["deactivate -> 回落 signed-out (绝不切换至旁路 API Key)"]
    CheckDSH -->|"是"| RouteDSH["DeepSeek 原生扩展路由:POST https://api.deepseek.com/anthropic/v1/messages (x-dsh-auth-token)"]

    CheckSavedMode -->|"api-key"| CheckBYOK{"密钥与当前 BaseURL+Protocol 绑定匹配且满足 HTTPS/私网免密?"}
    CheckBYOK -->|"失配或已清空"| Deactivate
    CheckBYOK -->|"校验通过"| ProtoSwitch{"apiProtocol 分发"}

    ProtoSwitch -->|"openai"| RouteOpenAI
    ProtoSwitch -->|"gemini"| RouteGemini["Gemini 原生路由:POST /v1beta/models/{model}:streamGenerateContent?alt=sse (x-goog-api-key)"]
    ProtoSwitch -->|"anthropic"| CheckOfficial{"Origin 是否精确为 https://api.anthropic.com(:443)?"}
    CheckOfficial -->|"是 (Anthropic 官方 Claude)"| RouteClaude["官方 Claude 路由:POST https://api.anthropic.com/v1/messages (x-api-key + anthropic-version)"]
    CheckOfficial -->|"否 (DeepSeek 或第三方 Anthropic 代理)"| RouteCompatAnth["兼容 Anthropic 路由:POST {base}/anthropic/v1/messages"]
```

### 2.2 RankChord 托管密钥置换、DeepSeek PKCE 登录与切号取消时序图

```mermaid
sequenceDiagram
    autonumber
    actor User as "用户"
    participant UI as "UI / Settings & Onboarding"
    participant Store as "状态与世代栅栏 (AccountOperations / SettingsStore)"
    participant Vault as "安全凭据仓 (Keystore / Keychain / AssetStore / Storage)"
    participant RC as "RankChord & RankAI 网关"
    participant DSH as "DeepSeek 开放平台 (PKCE)"

    rect rgb(238, 246, 255)
        Note over User,RC: 流程 A：RankChord 通行证登录 -> 换取 chd_managed_... -> 签到与 401 自愈
        User->>UI: 提交邮箱验证码 或 密码 + TOTP/邮箱 MFA
        UI->>Store: 分配登录尝试世代号 (beginRankChordLogin / rcGeneration)
        UI->>RC: POST /api/v1/auth/email/verify (或 /password/login -> /mfa/verify)
        RC-->>UI: 返回 access_token + 单次 refresh_token + user
        UI->>Vault: 原子写入会话与双令牌 (双槽位 / 单键 JSON / commit 校验)
        Store->>Store: 递增会话世代号, 激活 rankai-free 模式
        Store->>RC: 单飞互斥 POST /v1/app/auth/exchange (Bearer access_token + device_id)
        RC-->>Store: 签发设备级 chd_managed_... (rcRankaiApiKey) + app_daily_quota_mode
        Store->>Vault: 校验世代未变后回写托管 Key
        par 前台异步资产同步
            Store->>RC: POST /v1/account/daily-checkin (北京时间每日一次领赠金)
            Store->>RC: GET /v1/account/balance (若托管 Key 返回 401 自动 force 重换一次重试)
        end
    end

    rect rgb(243, 252, 245)
        Note over User,DSH: 流程 B：DeepSeek 隔离 WebView / 本地回环 PKCE (S256) 授权
        User->>UI: 点击登录 DeepSeek 开放平台账号
        UI->>UI: 生成 32B CSPRNG verifier + state, 计算 S256 code_challenge, 选定 127.0.0.1 随机端口
        UI->>DSH: POST /auth-api/v0/dsh/auth_init (maxRedirects=0)
        DSH-->>UI: 返回 authorize_url + authorize_id
        UI->>UI: 强校验 https://platform.deepseek.com/dsh/authorize* 白名单并在隔离会话打开
        User->>DSH: 完成网页登录点击授权
        DSH-->>UI: 302 重定向至 http://127.0.0.1:{port}/oauth/callback?code=...&state=...
        UI->>UI: 拦截回环 URL, 精确比对 state 与无多余凭证片段
        UI->>DSH: POST /auth-api/v0/dsh/auth_exchange (code + code_verifier + device_id)
        DSH-->>UI: 返回 token + user 脱敏标签
        UI->>Vault: 立即加密落盘 (Android Activity 返回前先经 NuwaSecretVault.encrypt 密封)
    end

    rect rgb(255, 244, 242)
        Note over User,Store: 流程 C：切号 / 退登在途任务即时吊销 (cancelProviderWork)
        User->>Store: 切换认证渠道 / 更新 API Key / 点击退出登录
        Store->>Store: 同步推进 providerGeneration / routeEpoch / attachmentBinding
        Store-->>UI: 立即中止在途聊天 SSE 流、附件预上传、自动压缩、语音录音与旧余额回写
        Store->>Vault: 持久化新路由或 signed-out 标记后擦除已退登密钥
    end
```

---

## 3. 四种认证模式的端到端实现细节与凭证隔离边界

### 3.1 四端硬件/系统级凭证隔离存储对比

为防止崩溃半写导致“新网关地址配旧密钥”或“密钥明文泄漏”，四端均针对各自操作系统特性实现了原子提交与故障恢复协议：

| 平台 | 安全存储介质与访问级别 | 原子一致性与防半写/防锁屏误清机制 | 关键代码定位 |
| :--- | :--- | :--- | :--- |
| **Android Native** | `AndroidKeyStore` 256-bit `AES/GCM/NoPadding`（主密钥别名 `nuwa_native_master_aes_v1`），密文格式 `enc:v1:<ivB64>:<ctB64>` 存入 `nuwa_native_secrets_v2`。 | **双 SharedPreferences 代际镜像**：`AccountPreferences.save()` 先将 5 项加密密钥、路由元数据及新 UUID `nuwa.accountCommit` 同步 `commit()` 到 `vault`（失败则原地回滚内存 Map），再镜像非敏感路由字段与同一 `accountCommit` 到 `nuwa_native_settings_v2`。冷启动若两者 `accountCommit` 不一致，以 `vault` 为权威源恢复；Keystore 瞬态解密失败返回 `("" to false)`，绝不覆写原密文。 | `data/AccountPreferences.kt:NuwaSecretVault`, `AccountPreferences.save/load`<br>`data/SettingsPrefs.kt:load/save` |
| **iOS Native** | `Security.framework` 系统钥匙串（Service `com.rankchord.nuwa.credentials`），属性 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`（支持首次解锁后后台保活续流，且禁止随 iCloud Keychain 跨设备同步泄露）。 | **聚合档案 + 错误码二分法**：`CredentialVault` 将渠道配置与 RankChord 双令牌分别聚合为原子 JSON 条目；`KeychainStore.readResult` 与 `ProviderSelection.restore` 严格区分 `errSecItemNotFound`（确无凭据）与 `.unavailable` / 记录损坏（设备锁屏受保护数据暂不可读），后者保持原 `authMode` 不踢回引导页，亦不错误回退复活遗留散键。 | `Services/KeychainStore.swift:readResult/writeChecked`<br>`Services/CredentialVault.swift`<br>`Services/ProviderSelection.swift:restore` |
| **HarmonyOS Native** | `@kit.AssetStoreKit` 系统关键资产库（TEE 硬件保护，`DEVICE_FIRST_UNLOCKED`），单条 `SECRET` 硬上限 `1024` 字节。 | **A/B 双槽位翻转 + 1024B 自适应裁剪**：<br>1. RankChord 会话（`_a` / `_b`）与 BYOK 密钥（主槽 / `_secondary`）均先完整写入非激活备槽，校验登录世代未失效后通过 `Preferences.flush()` 原子翻转激活槽指针，最后擦除旧槽；若 `accessToken` 超 1024B 且持有 `refreshToken` 则安全省略落盘 `accessToken`，DeepSeek 账号 JSON 超 1024B 自动降级仅存裸 `token`。<br>2. 单次 `refreshToken` 已在服务端轮换（`rotated = true`）但本地 AssetStore 偶发写失败时，当前进程内存保留新令牌不登出。 | `native/NativeRankChordSessionStore.ets:publishSession/updateRankChordSession`<br>`native/NativeSettings.ets:NativeSettingsController.save`<br>`native/NativeAccountStore.ets:saveNativeAccount` |
| **Web (`chat-demo`)** | `localStorage` 单键原子会话快照 `chat-demo:rc-account-v1` + 分立渠道键（Capacitor 升级原生时由只读迁移桥接管后封存）。 | **乐观并发快照 + 先清密钥再改地址 + 跨标签监听**：<br>1. `createRankChordStorage` 维护 `observed` 原文快照，任何保存前校验 `isCurrent()` 拦截其他标签页切号后的跨账号拼接；退登遇配额写满仍强制 `removeItem`。<br>2. `saveVerifiedApiKey` 先将 `chat-demo:api-key` 置空 `""`，写完 `apiProtocol`/`apiBaseUrl`/`apiModel` 后再写入新密钥（回滚失败则禁用残缺配置）。<br>3. 监听 `window.storage` 实时同步跨标签退登与切号并递增 `rcGeneration`。 | `services/rankChordSession.ts:createRankChordStorage`<br>`services/settings.ts:saveVerifiedApiKey`, `syncStoredRankChordSession` |

### 3.2 RankChord 通行证、单飞刷新、托管密钥（`chd_managed_...`）与签到余额闭环

1. **多因子认证登录**：
   - **邮箱验证码**：`POST https://account.rankchord.com/api/v1/auth/email/send-code`（60s 发送冷却）-> `POST /api/v1/auth/email/verify`（携带 `client_id: "nuwa-app"`、平台标识与设备名）。
   - **密码与 MFA 二步验证**：`POST /api/v1/auth/password/login`；若返回 `mfa_required: true`，携带 `mfa_token` 支持验证器 TOTP 或触发 `/api/v1/auth/mfa/send-email-code` 后调用 `/api/v1/auth/mfa/verify` 完成会话建立。
2. **单飞 Refresh Token 轮换（防止并发重放吊销整条会话）**：
   - RankChord `refresh_token` 为**一次性消费轮换令牌**。当 `access_token` 剩余有效期 `<= 60s` 或业务请求遭遇 HTTP `401` 时，四端分别通过协程 `refreshMutex`（Android）、Swift `actor RankChordRefreshCoordinator`（iOS）、按世代索引的 `refreshFlights` Map（HarmonyOS）以及 **Web Locks API (`navigator.locks`) + `perSessionFlight`**（Web 跨标签页互斥）合并同一世代的所有并发刷新请求。
   - **容错边界**：刷新前若发现内存中令牌已被兄弟请求轮换更新，直接复用最新令牌；仅在服务端明确返回终端鉴权拒绝（HTTP `401`，iOS 含终端 `400/403` 无效令牌码）时才清除本地登录态，网络超时或 `5xx` 故障一律保留现有凭据供下次重试。
3. **个人托管 RankAI 密钥置换（`chd_managed_...`）与配额模式**：
   - 登录完成、前台恢复（`ForegroundSync` / `syncRankChordOnActive`）或发送聊天前缺少个人托管 Key 时，单飞调用 `POST https://api.rankai.rankchord.com/v1/app/auth/exchange`（Header `Authorization: Bearer <rcAccessToken>`，Body 携带持久化 `device_id`、`device_model`、`client_id: "nuwa-app"`）。
   - 服务端返回设备绑定的个人托管 API Key（形如 `chd_managed_...` / `rk-...`，存入 `rcRankaiApiKey`）及 `app_daily_quota_mode`：
     - `unlimited`：限时免费期，隐藏顶部/侧栏数字余额，消息账单展示 `免费 / Free` 徽章；
     - `daily_grant` / `daily_random` / `strict_billing`：展示钱包实时人民币/额度余额、最快到期赠金批次提示（北京时间当日到期显示 `今日 24:00`）及 5-Tab 账单中心（总览/订阅兑换/流水/调用明细/东八区 PDF 用量对账单）。
   - **托管 Key 401 自动换新**：钱包查询与聊天鉴权若收到托管 Key 的 HTTP `401`，自动以 `force = true` 重新调用一次 `exchange` 置换新托管 Key 并透明重放查询。
4. **北京时间自然日签到与回复后三段式余额补刷**：
   - 在 `daily_grant` / `daily_random` 模式下，客户端按北京时间（`UTC+8`）自然日 `YYYY-MM-DD` 节流调用 `POST https://api.rankai.rankchord.com/v1/account/daily-checkin`（`{ "channel": "app" }`）自动领取当日赠金。
   - 每轮流式回复正常结束或中途停止后，若当前渠道未切换，依次在 **`0s`（立即）、`2.5s`、`12s`** 触发最多三次后台余额补刷（`refreshBalanceAfterReply` / `queueBalanceRefresh`），解决上游网关异步结算延迟导致的“下次打开 App 余额突降”体验问题。

### 3.3 DeepSeek 开放平台 PKCE OAuth 与 WebView 会话隔离

1. **PKCE (RFC 7636) 初始化与源站白名单**：
   - 客户端在本地用 CSPRNG 生成 32 字节（256-bit）随机 `verifier` 与 `state`，计算 `code_challenge = BASE64URL(SHA256(verifier))`，构造随机高端口回环地址 `http://127.0.0.1:<30000..54999>/oauth/callback`（Web 纯浏览器模式使用同源 `/oauth/callback` 并将 `{ verifier, state, redirectUri }` 存入当前标签页 `sessionStorage`）。
   - 调用 `POST https://platform.deepseek.com/auth-api/v0/dsh/auth_init`（禁用重定向），对返回的 `authorize_url` 执行严格解析校验：协议必须为 `https:`、主机名精确等于 `platform.deepseek.com`、端口为空或 `443`、无 `username/password`、路径精确匹配 `/dsh/authorize` 或 `/dsh/authorize/*`。
2. **四端授权容器隔离与回环拦截差异**：
   - **Android (`PlatformAuthActivity.java` + `DeepSeekWebSession.java`)**：使用 AndroidX WebKit `ProfileStore` 挂载独立 `nuwa_deepseek_oauth` WebView Profile（绝不污染 `MigrationWebViewActivity` 使用的 `chat.deepseek.com` 迁移会话或默认 Profile），清洗 User-Agent 中的 `; wv`，在 `shouldOverrideUrlLoading` 中**纯内存拦截** `127.0.0.1` 回调（无需真正在本机打开监听 Socket），换取 `token` 后**在 Activity 内部立即调用 `NuwaSecretVault.encrypt(token)`**，仅通过 `ActivityResult` 传递密文（`MainActivity.kt` 拒收任何非 `enc:v1:` 明文）。
   - **iOS (`PlatformAuthViewController.swift` + `DeepSeekBrowserSession.swift`)**：使用 `WKWebsiteDataStore.nonPersistent()` 一次性内存态 WebView，经 `AuthPresentation` 双门控（视图已挂载且异步 UA 清洗完成）后加载授权页，在 `decidePolicyFor navigationAction` 拦截回环回调。
   - **HarmonyOS (`NativeDeepSeekAccount.ets` + `NativeOAuthLoopbackServer.ets`)**：同时支持内嵌隔离 WebView 拦截与**切换外部系统浏览器授权**；外部浏览器模式下启动 `NativeOAuthLoopbackServer` 绑定 `127.0.0.1` 动态空闲端口（限制最多 4 并发连接、5s 单连接超时、180s 总超时、8 KiB 纯可打印 ASCII 请求头、强校验 `Host` 头并禁 `Transfer-Encoding`/非零 `Content-Length` 防请求走私，响应头附 `CSP: default-src 'none'`）。
3. **取消清理与远端登出**：
   - 若用户在完成换取 Token 前关闭授权页，`onDestroy` / `handleExternalDismissIfNeeded` / `cancel()` 立即推进本地世代号销毁在途请求，并异步发送 `POST /auth-api/v0/dsh/auth_cancel`（`{ authorize_id, code_verifier }`）。
   - 退出登录时先清除本地凭据并推进渠道绑定世代，再最佳努力调用 `POST /auth-api/v0/users/logout`（Header `x-dsh-auth-token`）及定向清理 `deepseek.com` 登录域 Cookie。

### 3.4 BYOK 自定义 API 配置、同源携钥门禁与局域网免密白名单

- **预设联动与自定义保留（`ProviderDraft`）**：用户在表单中切换 `OpenAI` / `Anthropic` / `Gemini` 协议时，若当前地址为空或属于已知官方预设端点（`api.deepseek.com`、`api.openai.com`、`api.anthropic.com`、`generativelanguage.googleapis.com`），自动联动填充对应协议的官方 Base URL 与推荐模型；若用户已输入第三方中转站地址，则保留其自定义 URL 不覆盖。
- **跨源携钥防泄漏守卫（`ProviderDraft.canCarryKeyTo` / `sameNativeEndpoint`）**：当用户编辑已有 BYOK 配置时，仅当新旧地址规范化后满足**相同协议、均为 HTTPS、主机名与端口完全一致且无 `@` userinfo** 时才允许保留原已存密钥（例如同网关仅改模型名）；一旦域名、协议或端口发生变更，立即清空表单密钥并要求重新输入与校验。
- **局域网私网免密白名单（`allowsKeylessNativeApi`）**：凡携带非空 `apiKey` 的远程请求强制要求 `https://`；唯一允许明文 `http://` 且免填 API Key 的例外是：`protocol === 'openai'` 且主机属于本机回环（`localhost`、`127.0.0.0/8`、`::1`）或私网地址（RFC1918 `10/8`、`172.16/12`、`192.168/16`、IPv6 ULA `fc00::/7` 及 `::ffff:` 映射私网地址），且 HarmonyOS 强制 `usingProxy: false` 绕过系统代理直连本地 Ollama / LM Studio / vLLM。

---

## 4. 三大协议端点归一化、请求头注入与 `/models` 连通性校验

### 4.1 协议端点归一化与请求头矩阵

所有主机身份判定（如区分官方 `api.anthropic.com`、`api.deepseek.com`、`api.rankai.rankchord.com`）均基于标准 URI 解析器的 `scheme + host + port` 精确匹配，**严禁对路径或查询串做子串匹配**（防止 `https://evil.example/api.anthropic.com` 欺骗注入官方鉴权头）：

| 协议与分支 | Base URL 归一化至对话流端点 | `/files` 文件上传端点 | `/models` Key 校验端点 | 鉴权与协议专用请求头 |
| :--- | :--- | :--- | :--- | :--- |
| **OpenAI 兼容**<br>（含 `rankai-free` 托管） | 剥离尾斜杠；若未以 `/chat/completions` 结尾：路径为空补 `/v1/chat/completions`，已含版本路径（如 `/v1`、`/api/v3`）补 `/chat/completions`。 | 剥离 `/chat/completions` 后补 `/files`（空路径补 `/v1/files`）。 | 剥离 `/chat/completions` 后补 `/models`（空路径补 `/v1/models`）。 | `Authorization: Bearer <apiKey>`（局域网免密模式省略） |
| **Anthropic 分支 1：官方直连**<br>（`https://api.anthropic.com`） | 固定重写路径为 `https://api.anthropic.com/v1/messages`。 | `https://api.anthropic.com/v1/files` | `https://api.anthropic.com/v1/models` | `x-api-key: <apiKey>`<br>`anthropic-version: 2023-06-01`<br>携带文件时加 `anthropic-beta: files-api-2025-04-14`<br>Web 端额外加 `anthropic-dangerous-direct-browser-access: true` |
| **Anthropic 分支 2：DeepSeek 账号**<br>（`deepseek-account`） | 固定 `https://api.deepseek.com/anthropic/v1/messages`。 | `https://api.deepseek.com/anthropic/v1/files` | *（OAuth 换票已验活，无需 `/models`）* | `x-dsh-auth-token: <dshToken>`（**绝不发 `Authorization` 或 `x-api-key`**）<br>携带文件时加 `anthropic-beta: files-api-2025-04-14` |
| **Anthropic 分支 3：DeepSeek Key / 第三方代理** | 剥离末尾 `/v1`、`/anthropic`、`/anthropic/v1` 后统一补齐 `/anthropic/v1/messages`。 | 剥离上述尾缀后补齐 `/anthropic/v1/files`。 | 剥离上述尾缀后请求 `{root}/models`（兼容 DeepSeek 与 OneAPI/NewAPI 根模型列表）。 | 原生端（Android/iOS/HarmonyOS）发 `x-api-key: <apiKey>`（部分兼容 `Authorization: Bearer`）；Web 端非官方 Anthropic 发 `Authorization: Bearer <apiKey>`；携带文件加 `anthropic-beta: files-api-2025-04-14` |
| **Google Gemini 原生** | 剥离末尾 `/models/...`；若路径未以 `/v1`、`/v1beta`、`/v1alpha` 结尾则默认补 `/v1beta`，拼接 `/models/{cleanModel}:streamGenerateContent?alt=sse`（剥离模型名前缀 `models/`）。 | *（无同构 `/files` 引用，走 `<=18 MiB` `inlineData` 直传）* | `{geminiBase}/models?pageSize=1` | `x-goog-api-key: <apiKey>`（密钥通过 Header 传递，禁止拼入 URL Query 防日志泄漏） |

### 4.2 `/models` 只读探活校验规则与重定向安全

在设置页或引导页点击“保存并验证”时，客户端在不消耗推理 Token 的前提下发起 `GET .../models` 探活请求：
1. **零重定向防凭据剥离**：四端校验与对话请求统一强制禁止自动重定向（Web `redirect: 'error'`、HarmonyOS `maxRedirects: 0`、Android OkHttp 不跨协议跳转、iOS 重定向剥离敏感头），防止恶意或配置错误的 HTTP 301/302 将 `Authorization` / `x-api-key` 转发至第三方明文端点。
2. **状态码判定与中转网关豁免**：
   - `200..299`：校验通过，原子持久化配置并激活 `api-key` 模式；
   - `401` / `403`（以及 Gemini 特有的 HTTP `400` 且响应体匹配 `API_KEY_INVALID` / `API key not valid`）：明确判定为**密钥无效或无权限**，阻断保存并在表单内联报错；
   - **OpenAI / Gemini `404` 或 `405` 豁免**：许多推理专用反向代理仅暴露了 `/chat/completions` 或 `:streamGenerateContent` 而未实现 `/models` 列表接口；在 OpenAI 与 Gemini 协议下收到 `404` / `405`（意味着网关已放行鉴权中间件并到达路由层）视为校验通过；而官方 Anthropic `/v1/models` 要求严格 `2xx`。
3. **表单并发单飞防篡改**：异步 `/models` 请求在途期间若用户修改了输入框、重置表单或切换了账号，`ApiVerification`（Android）、`ProviderKeyDraft.providerGeneration`（iOS）、`settingsVerifying` + 世代校验（HarmonyOS/Web）自动丢弃迟到的旧校验结果，绝不篡改新表单。

---

## 5. 切号在途任务取消（`providerGeneration` / `cancelProviderWork`）

当用户执行**切换 `AuthMode`、保存新 API Key、退出登录、或被动收到 Refresh Token `401` 失效**时，客户端必须在同一同步临界区内切断所有绑定在旧凭据上的异步副作用，防止跨账号数据污染、旧流回写新状态或后台继续扣费：

| 维度 | Android Native | iOS Native | HarmonyOS Native | Web (`chat-demo`) |
| :--- | :--- | :--- | :--- | :--- |
| **核心世代栅栏令牌** | `AccountOperations` `@Synchronized` 4-epoch 监视器：`session`、`route`、`apiVerification`、`balanceRequest` | `SettingsStore.providerGeneration` & `SettingsStore.rankChordGeneration` + `StreamRequestScope` | `NativeSettings.attachmentBinding`（UUID 每次切号轮换）+ `NativeRankChordSessionStore.sessionGeneration` & `loginAttempt` | `useSettings.rcGeneration` + `watchActiveProvider(AbortController)` + `getActiveFileProviderScope()` |
| **在途聊天 SSE 流** | `RouteRequest` 绑定的协程 `Job` 立即 `cancel(CancellationException("账号已切换"))` | `cancelProviderWork` 取消活跃 `streamTasks`，已输出半截文本按 `stopped` 安全收敛落盘 | `stopChannelRequests()` 遍历活跃 `replies` 调用 `cancelReply()` -> `NativeChatClient.cancel()` | `watchActiveProvider` 触发 `controller.abort()`，`streamReply` `catch` 结算为 `stopped` |
| **附件预上传与 `serverId` 回写** | `DraftUploads` 立即 `onRevoked` 取消上传 `Job`，丢弃一切迟到的 `serverId` | `DraftStore` 取消所有在途上传任务并将待发项重置为待重试，`AttachmentUploadKey` 拒收旧代回写 | `cancelReplyUploads` 调用 `attachments.cancelUpload(id)` 销毁 `HttpRequest`，校验 `serverBinding === attachmentBinding` | `watchActiveProvider` 中止上传 `AbortController`，`assertFileScope(scope)` 拦截跨作用域发包 |
| **自动记忆压缩与角色记忆提炼** | 取消在途 `CompactionBatch`，`MemoryAccess` 按新渠道 `v1_<sha256>` 重新校验授权 | 取消 `SponsoredCompactionWorker`，`CharacterCardImporter` 识图确认框自动失效关闭 | `compactionRunners` 校验 `permitted()`（`attachmentBinding` 变化即中止当前批次） | `watchCompactionConsent` 实时检测 `compactionScope` 失配并立即 `abort()` 压缩流 |
| **语音录音/TTS 与余额查询** | 停止云端 TTS/ASR，`BalanceTurn` 世代失配丢弃旧余额结果并重置 15s 节流器 | `SpeechCaptureSession` 对比 `providerGeneration` 丢弃跨渠道录音转写；`AvatarImageLoader.evictAll` 递增 `revision` | 停止朗读/录音，清空 `balance` 并作废在途 `balanceRequest`，`queueBalanceRefresh` 核验 `attachmentBinding` | `releaseProvider()` 返回 `false` 跳过 `refreshBalanceAfterReply`，余额 Store 按 `shortHash` 分桶隔离 |

---

## 6. 四端核心实现 `文件:函数` 精确对照总表

| 功能环节 | Android Native (`com.rankchord.nuwa.nativeapp.*`) | iOS Native (`ios/Nuwa/*`) | HarmonyOS Native (`harmony/entry/src/main/ets/*`) | Web (`chat-demo/src/*`) |
| :--- | :--- | :--- | :--- | :--- |
| **凭据加密与原子持久化** | `data/AccountPreferences.kt:NuwaSecretVault.encrypt`, `AccountPreferences.save`<br>`data/SettingsPrefs.kt:load`, `save` | `Services/KeychainStore.swift:readResult`, `writeChecked`<br>`Services/CredentialVault.swift` | `native/NativeSettings.ets:NativeSettingsController.save`<br>`native/NativeRankChordSessionStore.ets:publishSession`<br>`native/NativeAccountStore.ets:saveNativeAccount` | `services/rankChordSession.ts:createRankChordStorage`<br>`services/settings.ts:saveVerifiedApiKey`, `setRankChordAuth` |
| **冷启动渠道恢复与防误退登** | `data/AccountPreferences.kt:source`<br>`viewmodel/ChatViewModel.kt` (init hydration) | `Services/ProviderSelection.swift:ProviderSelection.restore`<br>`Services/SettingsStore.swift:init` | `native/NativeChannelAccess.ets:restoreNativeChannelAccess`<br>`pages/NativeChat.ets:restoreChannelAccess` | `services/settings.ts:initialAuthMode`, `deactivate` |
| **RankChord 登录 / 单飞刷新 / 换托管 Key** | `network/RankChordAccountService.kt:verifyEmailCode`, `passwordLogin`, `verifyMfa`, `refreshToken`, `exchangeManagedRankAIKey`<br>`viewmodel/ManagedRankAccess.kt:ensurePersonalApiKey` | `Services/RankChordAccountService.swift:verifyEmailOtp`, `loginWithPassword`, `withValidAccessToken`, `exchangeManagedRankAIKey`<br>`Services/RankChordRefreshCoordinator.swift` | `native/NativeRankChordAccount.ets:NativeRankChordController.verifyEmailOtp`, `loginPassword`, `refreshSession`, `exchangeManagedRankAIKey` | `services/api/rankchordAccount.ts:verifyRankChordEmailOtp`, `loginRankChordPassword`, `refreshRankChordSession`, `exchangeRankAIManagedKey`<br>`services/api/rankaiAccount.ts:ensurePersonalRankAIKey` |
| **每日签到与钱包/账单查询** | `network/RankChordAccountService.kt:performDailyCheckin`<br>`network/RankAIBalanceService.kt:fetchWallet`, `downloadUsageStatementPdf`<br>`network/AiStreamClient.kt:fetchBalance` | `Services/RankChordAccountService.swift:runDailyCheckin`<br>`Services/RankAIBalanceService.swift`<br>`Services/AIClient.swift:fetchBalance` | `native/NativeRankChordAccount.ets:runDailyCheckin`<br>`native/NativeRankAIBalance.ets`<br>`native/NativeProviderBalance.ets` | `services/api/rankchordAccount.ts:runRankAIDailyCheckin`, `syncRankChordOnActive`<br>`services/api/rankaiAccount.ts:fetchRankAIWallet`<br>`services/api/balance.ts:refreshBalanceAfterReply` |
| **DeepSeek PKCE 授权与隔离会话** | `platform/PlatformAuthActivity.java:startPkceInit`, `exchangeCode`<br>`platform/DeepSeekWebSession.java:attach`, `clearLogin`<br>`MainActivity.kt:deepSeekAuthLauncher` | `NativeWeb/PlatformAuthViewController.swift:startPkceInit`, `exchange`<br>`Services/DeepSeekBrowserSession.swift:AuthPresentation` | `native/NativeDeepSeekAccount.ets:NativeDeepSeekAccountController.startLogin`, `handleRedirect`<br>`native/NativeOAuthLoopbackServer.ets:start`<br>`native/NativeDeepSeekWebSession.ets` | `services/api/dshAuth.ts:startDeepSeekAccountLogin`, `handleWebOAuthCallback`, `logoutDeepSeekAccount` |
| **三协议端点归一化与请求头装配** | `network/ProviderEndpoints.kt:resolveAnthropicEndpoint`, `resolveOpenAIEndpoint`, `resolveGeminiStreamUrl`<br>`network/ProviderRequests.kt:verify`, `anthropic`, `fileRequest` | `Services/ProviderRouting.swift:ProviderRouting.endpoint`, `isOfficialDeepSeekBaseURL`<br>`Services/AIClient.swift:streamChat` | `native/NativeModelRoute.ets:activeNativeModelRoute`<br>`native/NativeAnthropicApi.ets:officialAnthropicEndpoint`<br>`native/NativeChatClient.ets:resolveChatEndpoint`, `resolveAnthropicEndpoint`, `resolveGeminiStreamEndpoint` | `services/api/client.ts:request`, `streamMessage`<br>`services/api/anthropic.ts:isOfficialAnthropic`, `officialAnthropicHeaders`<br>`services/api/openai.ts:resolveOpenAIEndpoint`<br>`services/api/gemini.ts:resolveGeminiStreamUrl` |
| **`/models` 连通性校验** | `network/AiStreamClient.kt:verifyApiKey`<br>`model/ProviderDraft.kt:canCarryKeyTo`<br>`ui/components/ApiVerification.kt` | `Services/AIClient.swift` (`verifyApiKey`)<br>`Services/ProviderRouting.swift:ProviderKeyDraft` | `native/NativeApiCredential.ets:verifyNativeApiCredential`, `allowsKeylessNativeApi`<br>`pages/NativeChat.ets:verifySettingsKey`, `connectKey` | `services/api/client.ts:verifyApiKey`<br>`services/settings.ts:saveVerifiedApiKey` |
| **切号在途任务取消栅栏** | `viewmodel/AccountOperations.kt:beginRouteRequest`<br>`viewmodel/DraftUploads.kt` | `Services/SettingsStore.swift` (`providerGeneration` / `cancelProviderWork`)<br>`Services/StreamRequestScope.swift` | `native/NativeRankChordSessionStore.ets:clearNativeRankChordSession`<br>`pages/NativeChat.ets:stopChannelRequests` | `services/api/providerSession.ts:watchActiveProvider`, `sameActiveProvider`<br>`services/api/client.ts:requireActiveSecret` |

---

## 7. 异常降级分支与已发现流程风险清单

在跨四端全链路代码审计中，除上述标准防呆与恢复分支外，已定位到以下真实边界隐患与跨端行为差异（均附精确源码定位与触发机制）：

| 风险等级 | 平台与精确位置 | 触发条件与底层机制 | 实际影响与收敛建议 |
| :---: | :--- | :--- | :--- |
| **High** | **Android**<br>`platform/DeepSeekWebSession.java:58-77, 88` | `PlatformAuthActivity` 挂载在独立 Profile `nuwa_deepseek_oauth` 上，但 `clearLogin()` 在现代 WebView 同时支持 `MULTI_PROFILE` 与 `DELETE_BROWSING_DATA` 时：一是 `expireCookies` 误调了默认 Profile 的 `CookieManager.getInstance()`；二是进入 `WebStorageCompat.deleteBrowsingData(profile.getWebStorage())` 分支后跳过了 `else` 分支的 `profile.getCookieManager().removeAllCookies()`（`deleteBrowsingData` 仅清 DOM Storage 不清 HTTP Cookie）。 | 用户退出 DeepSeek 账号后再次点击 OAuth 登录时，现代 Android WebView 会残留上一账号的登录 Cookie 自动静默复用旧号，无法干净切换新账号。应显式对 `profile.getCookieManager()` 执行 `removeAllCookies`。 |
| **High** | **Android**<br>`platform/PlatformAuthActivity.java:446-455, 536-550` | 用户在 `auth_exchange` 网络请求飞行途中按返回键销毁授权页，`onDestroy()`（L550）调用 `executor.shutdown()`；与此同时后台线程 `exchangeCode()` 若因断连进入 `catch (Exception e)`（L446），未检查 `isFinishing() \|\| isDestroyed() \|\| executor.isShutdown()` 便直接调用 `startPkceInit() -> executor.execute(...)`。 | 在已关闭的线程池上提交新任务会在工作线程直接抛出未捕获的 `RejectedExecutionException` 导致进程崩溃。需在 `catch` 与 `startPkceInit` 入口补齐生命周期与线程池存活守卫。 |
| **High** | **Web**<br>`services/api/dshAuth.ts:152-210` | Web 模式 `handleWebOAuthCallback` 在发起 `auth_exchange` 前（L160-161）已提前清空 `sessionStorage` 中的 PKCE 状态并重置地址栏；但 L180 `fetch` 与 L199 `res.json()` 未加 `try / catch`，且 `!res.ok` 或 `biz_code !== 0` 时仅静默 `return false`，未调用 `showToast({ key: 'dshLoginFailed' })`。 | OAuth 回跳遇到瞬时网络抖动、代理 502 或业务报错时产生未捕获 Promise Rejection 或跳回首页无任何错误提示，且用户刷新页面也无法重试。 |
| **Medium** | **Android**<br>`network/RankChordAccountService.kt:281, 304-328` | `exchangeManagedRankAIKey` 在发起 HTTP 请求前（L309）提前盖戳更新了 60 秒节流时间戳 `lastExchangeAttempt`，且内部直接调用裸 `client.newCall(req).execute()` 而非统一包装异常的 `executeHttp(req)`。 | 弱网或飞行模式刚恢复瞬间若首次换 Key 抛未包装 `IOException`，随后 60 秒内所有非强制（`force = false`）换 Key 请求均被冷却器短路返回 `null`，导致已登录用户短时无法获取托管 Key。应在请求成功或明确非瞬态响应后再记冷却或失败时复位时间戳。 |
| **Medium** | **Android**<br>`data/SettingsPrefs.kt:36-41`<br>`data/AccountPreferences.kt:180-189, 219-222` | 1. 当崩溃恢复使 `accounts.source()` 指向 `vault` 且其中 `nuwa.rcDeviceId` 为空时，`SettingsPrefs.load()` 将新生成的 UUID 写往了 `prefs` 而非 `vault`，导致下次 `save()` 前每次 `load()` 均重复生成不同 `rcDeviceId`。<br>2. `AccountPreferences.save()` 失败回滚时 `fields()` 遇到历史遗留 `Int`/`Float` 类型键会抛 `IllegalStateException`。 | 恢复窗口期内设备 ID 漂移可能触发多余的托管 Key 置换；`fields()` 应兼容 `Int`/`Float` 回写。 |
| **Medium** | **Web**<br>`services/api/rankchordAccount.ts:833-843` | `rankaiAccount.ts` 所有钱包接口在收到 HTTP `401` 时均自动调用 `ensurePersonalRankAIKey(true)` 换新托管 Key 重试；唯独 `runRankAIDailyCheckin` 直接裸调 `rcRawRequest`，遇到 `401` 直接 `return null` 放弃签到。 | 长期未打开应用导致本地缓存托管 Key 过期时，回到前台自动签到会静默失败，直至用户手动点进钱包页触发换 Key。 |
| **Medium** | **iOS**<br>`NativeWeb/PlatformAuthViewController.swift:315-325` | 授权 WebView 的 `decidePolicyFor navigationAction` 除拦截 `127.0.0.1` 回环回调外，对其他所有 URL 一律放行 `.allow`，缺少类似 `MigrationPolicy.permitsNavigation` 的 HTTPS 与 `*.deepseek.com` 域名白名单约束。 | 若授权页内存在外部链接跳转，可能在内嵌授权 WebView 内直接加载非预期第三方或非 HTTPS 页面。 |
| **Medium** | **iOS**<br>`Views/ChatView.swift:1713`<br>`Views/SettingsView.swift:528` | 聊天流报错含 `"402"` / `"余额不足"` 时的快捷“去充值”按钮以及非 `rankai-free` 自定义渠道的设置余额行，硬编码打开 `https://platform.deepseek.com/top_up`。 | 当用户使用 RankAI 计费模式或 OpenRouter/SiliconFlow 等第三方自定义渠道欠费时，点击充值会误跳至 DeepSeek 开放平台。应按当前激活渠道 Origin 路由至 RankAI 账单页或隐藏非官方直充链接。 |
| **Medium** | **Web vs HarmonyOS**<br>`chat-demo/src/services/api/anthropic.ts:84-87` vs `harmony/.../NativeAnthropicApi.ets:63` | 官方 `api.anthropic.com` 直连时，HarmonyOS 默认 `max_tokens: 8192`，而 Web 端硬编码 `max_tokens: 4096`（含 `thinking.budget_tokens: 1024`），且 Web `buildAnthropicBody` 过滤掉了历史中由 OpenAI/Gemini 留下的内联 `image_url`/`inline_data` 图片块未转 Base64 `image` 块。 | Web 端官方 Claude 开启思考后正文输出上限仅约 3,072 tokens（约 1,800 汉字），长文写作易提前 `max_tokens` 截断；跨协议切换会话时历史内联图片在 Web 官方 Claude 下被静默省略。 |
