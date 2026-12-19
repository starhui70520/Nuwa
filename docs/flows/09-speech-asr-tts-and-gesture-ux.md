# 09 — 多引擎语音识别（ASR）、语音朗读（TTS）与移动端跟手手势交互全流程规范

> **适用范围**：Nuwa 四端客户端（Android Native `android-native/`、iOS Native `ios/`、HarmonyOS Native `harmony/`、Web & Capacitor `chat-demo/`）  
> **核心领域**：三路由自适应语音识别（系统原生 / 端侧 Sherpa-ONNX 离线流式 / 云端 16kHz PCM-WAV 双端点回退）、双路由语音朗读（系统 TTS 分块播控队列 / 云端 24kHz 裸 PCM 流式播放与 Markdown 剥离）、移动端 120Hz 跟手手势物理与多层级防误触体系。

---

## 1. 架构总览与跨端语音路由安全边界

Nuwa 的语音与触控子系统围绕三条核心工程约束构建：

1. **凭据零越权与云端语音准入铁律**：云端语音（`/v1/tools/asr`、`/v1/audio/transcriptions`、`/v1/tools/tts`）**仅在用户当前显式激活 `api-key`（BYOK）模式、非 Gemini 协议、非官方 Anthropic Claude 直连且密钥非空**时允许调用。当用户处于 `rankai-free`（RankChord 通行证）或 `deepseek-account`（开放平台 OAuth）模式时，即便本地曾保存过第三方自定义 API Key，语音模块也**严禁静默借用非激活凭据**，强制走端侧系统原生或离线识别/朗读引擎。
2. **高频计量与主列表渲染物理隔离**：录音期间 15–25Hz 的实时 RMS/dB 音量波形、1Hz 秒表计时，以及侧边栏/底部弹窗 120Hz 的跟手拖拽偏移，必须收敛在独立叶子状态源（iOS `SpeechMeterStore`、Android `SpeechUiState` + `HoldToTalkAuroraOverlay`、HarmonyOS `NativeHoldVoiceOverlay`、Web `Spectrum` 直接操作 DOM `style.transform`）或直接驱动 GPU 图层变换（`graphicsLayer` / `Transaction(animation: nil)`），保证万级消息时间线在语音交互与手势拖拽期间**零整树重组/重绘**。
3. **硬件独占互斥与世代栅栏（Generation Fencing）**：开启任何录音会话前必须同步停止在途 TTS 朗读并等待上一任麦克风句柄完全 `stop + release`；每次录音或朗读分配单调递增世代号（`speechGeneration` / `recordingGeneration` / `operationRef` / `SpeechCaptureSession`），一旦中途发生切号、切协议、切会话或手势取消，迟到的网络响应与音频硬件回调全部按世代失配丢弃。

| 能力维度 | Android Native (`android-native/`) | iOS Native (`ios/`) | HarmonyOS Native (`harmony/`) | Web & Capacitor (`chat-demo/`) |
| :--- | :--- | :--- | :--- | :--- |
| **路由 ①：系统原生 ASR** | `OemSpeechHelper` 多厂商评分优选 `SpeechRecognizer` + 2400ms 静音宽限 + 按住说话断句自动续听 + 2.2s 收尾看门狗 | `AVAudioEngine` + `SFSpeechRecognizer`（`zh-CN`/`en-US`）实时流式缓冲识别 + 0.65s 尾词冲刷 | `@kit.CoreSpeechKit` 三态渐进降级：外置 `AudioCapturer` 长语音 -> 内置麦克风长语音 -> 60s 分段自动续接短语音 | Capacitor 壳桥接 Android `OemSpeechHelper`（遇权限码自动拉黑热切引擎）与 iOS `SFSpeechRecognizer`；纯浏览器禁用非确定性 `SpeechRecognition`，统一走 WebAudio 16kHz WAV 云端转写 |
| **路由 ②：端侧离线 ASR** | 复用 `OemSpeechHelper` 优选的厂商系统离线语音包 | `SFSpeechRecognizer` 系统端侧模型自动托管 | **内置 `sherpa_onnx` v2.0.2 NAPI C++ + Zipformer-20M 离线英语模型**（独立 `ThreadWorker` 流式推理 + 0.5s 尾静音前瞻冲刷） | HarmonyOS 宿主通过 `HarmonySpeechBridge` 透明共享端侧 Sherpa-ONNX 离线能力 |
| **路由 ③：云端 ASR** | `PcmRecording` 16kHz S16LE 非阻塞采集（7.8MB 上限）封装 WAV -> `/v1/tools/asr`（404/405 回退 `/v1/audio/transcriptions` `whisper-1`） | `AVAudioEngine` Bus 0 抽取降采样 16-bit WAV -> `/v1/tools/asr`（404/405 回退 Whisper） | `AudioCapturer` 16kHz S16LE（3.84MB / 120s）封装 44B RIFF WAV -> RCP `autoRedirect: false` 上传（第三方网关允许 Whisper 回退） | `AudioContext` + `ScriptProcessorNode` + `createResampler` 无漂移积分重采样 16kHz WAV -> `fetch` (`redirect: 'error'`) 双端点回退 |
| **系统原生 TTS 路由** | `NativeSpeechSession` 1800 字 UUID 分块队列（首块 `QUEUE_FLUSH`）+ `OemSpeechHelper.selectBestVoice` 离线低延迟选音 | `AVSpeechSynthesizer` 1800 字标点回溯分块 + `\p{Han}` 语种识别 + 男女音色匹配 | `@kit.CoreSpeechKit`（56 字播控短句 / 1800 字分块）+ `AVSession` 锁屏实时字幕 + 多级音色回退至离线普通话 `person: 0` | `createUtteranceGate` 16 槽乱序事件门控 + Android `FlymeLyricsMediaHelper` 锁屏卡片与魅族状态栏 Ticker 歌词 |
| **云端流式 TTS 路由** | `/v1/tools/tts` 24kHz S16LE PCM -> `AudioTrack` (`MODE_STREAM`) + `SpeechPlayback` 同步锁，失败无感降级系统 TTS | `/v1/tools/tts` 24kHz PCM -> `AVAudioEngine` + `AVAudioPlayerNode`，失败无感降级系统 TTS | RCP 流式接收（48MiB 上限，API 20+ 边收边播）-> `HarmonySpeechPcm` 奇偶字节对齐 + `AudioRenderer` 硬件帧校准字幕 + `drain()` | `ReadableStream` 奇偶字节保留拼接 -> `AudioContext(24000)` 100ms 首帧缓冲与多 `BufferSource` 零间隙时间轴排程 |

---

## 2. 语音输入（ASR）三路由端到端流程详解

### 2.1 ASR 三路由统一决策与状态流转图

```mermaid
flowchart TD
    Trigger["用户触发语音输入 (按住说话长条 / 空输入框长按 / 语音按钮)"] --> AuthCheck{"已配置有效会话凭据且未在生成回复?"}
    AuthCheck -->|"否"| PromptAuth["拦截启动并引导配置凭据"]
    AuthCheck -->|"是"| StopTts["同步调用 stopSpeaking / stopReadAloud 释放音频输出并递增录音世代号"]

    StopTts --> PermCheck{"检查麦克风与语音识别权限"}
    PermCheck -->|"拒绝"| EmitDenied["提示开启系统麦克风/语音权限并复位 idle"]
    PermCheck -->|"首次弹窗打断了长按触摸序列 (iOS / HarmonyOS)"| AskRehold["终止本次录制, Toast 提示: 权限已开启, 请重新按住说话"]
    PermCheck -->|"已静默授权"| RouteSelect{"判定 ASR 引擎路由 (speechEngine + authMode + locale)"}

    RouteSelect -->|"HarmonyOS & locale=en* & 无可用云端路由"| RouteOffline["路由 ② 端侧离线识别: 启动 HarmonyOfflineEnglishWorker 加载 Zipformer-20M"]
    RouteSelect -->|"authMode=api-key & (speechEngine=cloud 或官方 DeepSeek auto 或纯 Web)"| RouteCloud["路由 ③ 云端识别: 16kHz 单声道 PCM 采集 + 实时 RMS 电平输出"]
    RouteSelect -->|"speechEngine=native 或账号登录态 或无云端 Key"| RouteNative["路由 ① 系统原生识别: Android OEM 排序 / iOS SFSpeech / Harmony CoreSpeechKit"]

    RouteOffline --> CaptureLoop["录制态 (最长 120s 倒计时 + 实时波形驱动 + -62dp 上滑取消监听)"]
    RouteCloud --> CaptureLoop
    RouteNative --> CaptureLoop

    CaptureLoop -->|"手指上滑 dy < -62 且松手 / 切号 / 切后台中断"| CancelFlow["cancelRecording: 丢弃缓冲, 终止 Worker/引擎/网络请求, 零文本写入"]
    CaptureLoop -->|"正常松手 / 点击完成 / 满 120s 自动截断"| SettleSwitch{"按当前活跃路由执行收尾转写 (transcribing)"}

    SettleSwitch -->|"路由 ① 系统原生"| NativeFinalize["停止监听, 等待尾词冲刷 (Android 2.2s / iOS 0.65s / Harmony 5s 看门狗)"]
    SettleSwitch -->|"路由 ② 离线 Sherpa-ONNX"| OfflineFinalize["偶字节对齐尾帧 + 注入 0.5s 静音冲刷前瞻窗口 -> 读取解码文本并销毁 Worker"]
    SettleSwitch -->|"路由 ③ 云端 WAV"| CloudUpload["封装 44B RIFF WAVE (16kHz 16-bit Mono) -> POST /v1/tools/asr"]

    CloudUpload -->|"HTTP 200"| ParseJson["解析 JSON text 字段并校验录音世代与草稿会话票据未变"]
    CloudUpload -->|"HTTP 404 / 405 (兼容中转网关)"| WhisperFallback["校验渠道未漂移 -> 回退 POST /v1/audio/transcriptions (model=whisper-1)"]
    WhisperFallback -->|"HTTP 200"| ParseJson
    WhisperFallback -->|"401 / 402 / 429 / 5xx"| ReportErr["映射脱敏分类错误 Toast 并记录诊断日志"]

    NativeFinalize --> DeliverText["回填输入框光标处或触发按住说话上屏, 恢复 idle"]
    OfflineFinalize --> DeliverText
    ParseJson --> DeliverText
```

### 2.2 路由 ①：系统原生语音识别与多厂商容灾降级

#### （1）Android `OemSpeechHelper` 多厂商候选评分、静音宽限与热切降级
国产定制 Android ROM 普遍移除了 GMS 语音组件，且不同厂商内置 `RecognitionService` 存在私有权限拦截与短静音断句差异。`OemSpeechHelper.java`（在 `android-native/.../platform/OemSpeechHelper.java` 与 `chat-demo/android/.../OemSpeechHelper.java` 双端对齐）实现了无异常反射探测与评分排序：

- **品牌与系统识别（`detectBrand` / `getOsLabel`）**：结合 `Build.MANUFACTURER`、`Build.BRAND`、`Build.DISPLAY` 及反射读取 `android.os.SystemProperties`（`ro.mi.os.version.name` 识别小米 HyperOS、`ro.flyme.published` / `ro.meizu.product.model` 识别魅族 Flyme），将设备归类为 `XIAOMI`、`OPPO`（含一加/真我）、`VIVO`（含 iQOO）、`HONOR_HUAWEI`、`MEIZU`、`SAMSUNG`、`OTHER`。
- **候选服务打分公式（`getRankedAsrCandidates`）**：枚举 `PackageManager.queryIntentServices(RecognitionService.SERVICE_INTERFACE)` 中所有 `enabled` 服务，跳过会话黑名单 `blacklistedKeys`，按以下权重降序排列并在末尾追加系统默认引擎哨兵 `null`：
  - **本机同品牌原生引擎**（如小米机型的 `com.xiaomi.*`/`com.miui.*` 小爱引擎、OPPO 的 `com.heytap.*`/`com.coloros.*`/`com.oplus.*` 小布引擎、vivo 的 `com.vivo.*`/`com.bbk.*` 蓝心/Jovi 引擎、荣耀华为智慧语音、魅族 Aicy、三星语音）：基础分 **`1000`**；
  - **国内主流第三方中文引擎**：科大讯飞（`com.iflytek.*`）**`750`** 分，百度语音（`com.baidu.*`）**`650`** 分；
  - **Google 语音服务**（`com.google.android.tts` / `googlequicksearchbox`）：英文偏好或国际版 `OTHER` 机型 **`850 ~ 950`** 分，中文国产机型降权至 **`500`** 分；
  - **系统签名加成**：具备 `ApplicationInfo.FLAG_SYSTEM` 标志的服务额外 **`+80`** 分（最高 `1080` 分）。
- **国产 ROM 防断句调优与长按续听**：
  - `buildRecognizerIntent` 针对小米、OPPO、vivo、魅族将 `EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS` 放宽至 **`2400ms`**（其余品牌 `2200ms`），`POSSIBLY_COMPLETE` 设为 `1800ms`，避免用户思考停顿时被过早截断。
  - 在 `SpeechService.kt` 按住说话（`holdToTalk = true`）期间，若用户手指仍未松开（`holdFingerDown == true`）而底层引擎提前回调 `onResults` 或触发 `ERROR_NO_MATCH` / `ERROR_SPEECH_TIMEOUT`，服务会将当段文本累加至 `accumulatedHoldText` 并立即无缝重启监听，直至用户松手或触达 120s 上限。
  - 松手调用 `stopListening()` 后，`SpeechSessions.kt:RecognitionSession.waitForResults` 启动 **`2,200ms`** 挂起看门狗——应对部分定制 ROM 在 `stopListening()` 后既不回调 `onResults` 也不回调 `onError` 的死锁缺陷，超时即以 `accumulatedHoldText + latestPartialText` 兜底上屏。
  - 在 Capacitor 宿主 `DeepSeekMigrationPlugin.java` 中，若首选组件返回厂商私有权限拒绝（`ERROR_INSUFFICIENT_PERMISSIONS` / `ERROR_CLIENT` / 错误码 `11`），插件立即将该 `ComponentName` 加入会话黑名单并热切换至列表下一个候选组件重试。

#### （2）iOS `SFSpeechRecognizer` 硬件总线防护与高频渲染隔离
- **0Hz 总线防崩溃守卫（`SpeechService.swift:524-533`）**：在电话挂断瞬间、Siri 唤醒或蓝牙耳机路由切换窗口，`audioEngine.inputNode.outputFormat(forBus: 0)` 可能短暂返回 `sampleRate == 0` 或 `channelCount == 0`。直接调用 `installTap` 会触发 Swift `do-catch` 无法捕获的 Objective-C `NSException` 闪退，因此代码前置强制校验 `sampleRate > 0 && channelCount > 0`。
- **首次授权防粘滞（`SpeechService.swift:449-504`）**：若按下时 `SFSpeechRecognizer` 或麦克风尚未授权，系统模态权限框会吞掉手指抬起的 `touchesEnded` 事件。`SpeechService` 记录 `neededPermissionPrompt = true`，在用户点击允许后**绝不自动进入录音态**，而是立即复位 `isHoldToTalk = false` 并提示「语音权限已开启，请重新按住说话」。
- **15Hz 计量状态隔离**：`SpeechService` 将高频变化的 `audioLevel`（阈值 `>= 0.02` 才发布）与 `recordingSeconds` 剥离到独立 `@MainActor final class SpeechMeterStore`，仅由全屏极光浮层 `HoldToTalkAuroraView` 观察，避免聊天主界面在录音期间每秒重算数十次布局。

#### （3）HarmonyOS `CoreSpeechKit` 四级无感自愈降级链
`HarmonySpeechRecognition.ets` 在中文或自动模式下构建了严密的四级降级状态机（仅在尚未产出有效识别文本 `!session.started` 且非权限拒绝时触发 `fallbackOrFail`）：
1. **第一级（外置采集长语音 `deviceLong=true, deviceExternal=true`）**：启动 16kHz S16LE `AudioCapturer`（音源 `SOURCE_TYPE_VOICE_RECOGNITION`），既以 `40ms` 间隔计算 RMS 分贝驱动极光声波，又按 `640` 字节定长帧调用 `engine.writeAudio(id, frame)` 喂入 `speechRecognizer`（设 `7,000ms` 启动宽限看门狗）；
2. **第二级（内置采集长语音 `deviceLong=true, deviceExternal=false`）**：若外置推流不被当前固件支持，释放 `AudioCapturer`，改用 `recognitionMode: 0` 由系统引擎直采麦克风；
3. **第三级（分段自动续接短语音 `deviceLong=false`）**：若设备不支持长语音模式，降级为 `recognizerMode: 'short'`（单段 `60,000ms`、`vadEnd: 2000ms`），每段 `onComplete` 时自动拼接 `devicePartial` 并在 `120ms` 后启动下一段 `sessionId-<seq>` 直至用户结束；
4. **第四级（云端 WAV 转写兜底）**：若端侧 `CoreSpeechKit` 均不可用且当前存在合法 `session.route`，自动切入 `openCloudRecorder` 录制 WAV 上传云端转写。

---

### 2.3 路由 ②：HarmonyOS 端侧 Sherpa-ONNX NAPI C++ 离线流式识别全链路

由于 HarmonyOS 原生 `CoreSpeechKit` 在部分机型或离线环境下仅覆盖中文普通话，Nuwa 为英文语种（`locale` 为 `en*` 且无云端路由时）构建了从**可复现供应链编译校验**到**后台 Worker 零拷贝流式推理**的完整端侧离线识别引擎：

```mermaid
sequenceDiagram
    autonumber
    participant Build as "构建期: prepare-offline-english.mjs"
    participant Rec as "主线程: HarmonySpeechRecognition"
    participant Ctrl as "主线程: HarmonyOfflineEnglish"
    participant Worker as "后台线程: HarmonyOfflineEnglishWorker"
    participant Napi as "NAPI C++: libsherpa_onnx.so + Zipformer"

    rect rgb(242, 247, 255)
        Note over Build,Napi: 阶段 A：供应链强校验、N-API 补丁、HAR Gzip 归一化与 Stripped ELF 审计
        Build->>Build: curl --proto =https 下载锁定 Commit 的 sherpa-onnx v2.0.2、node-addon-api、OHOS 预编译库与 4 个 Zipformer-20M 文件
        Build->>Build: 逐文件严格核验字节长度与 SHA-256 摘要, 校验 C-API 头文件与源码逐字节一致
        Build->>Build: patchAddon 修补 napi-inl.h 中 napi_get_arraybuffer_info 空长度指针缺陷, 锁定 INSTALL_RPATH 为 $ORIGIN
        Build->>Build: ohpm + hvigorw assembleHar -> normalizeHar 重封装为 Level-0 Gzip 兼容 OHPM 流式解压器
        Build->>Build: verifyBridge 解析 64-bit ELF PT_LOAD/PT_DYNAMIC, 校验 arm64(183)/x86_64(62)、$ORIGIN RPATH 与 DT_NEEDED
        Build-->>Napi: 原子重命名发布 vendor/sherpa_onnx-2.0.2.har 与 rawfile/en-model/*
    end

    rect rgb(244, 252, 246)
        Note over Rec,Napi: 阶段 B：运行期 SendableContext 模型加载、0.5s 帧零拷贝转移与前瞻静音冲刷
        Rec->>Ctrl: open(UIAbilityContext) [启动 20s 模型初始化超时看门狗]
        Ctrl->>Worker: new ThreadWorker + postMessageWithSharedSendable({ type: 'open', context })
        Worker->>Napi: 还原 resourceManager, 加载 rawfile/en-model/{encoder.int8, decoder, joiner, tokens} (numThreads=2)
        Napi-->>Worker: 创建 OnlineRecognizer 与 OnlineStream
        Worker-->>Ctrl: postMessage({ type: 'opened' }) -> 清除启动定时器, 进入 ready
        Rec->>Rec: 启动 16kHz S16LE AudioCapturer
        loop 音频实时采集回调 (最长 120s / 3,840,000 字节)
            Rec->>Rec: 40ms 节流计算 RMS 更新 UI 声波电平
            Rec->>Ctrl: write(ArrayBuffer) -> 安全拷贝防底层复用, 攒满 16,000B (0.5s) 帧
            Ctrl->>Worker: postMessage({ type: 'audio', pcm }, [pcm]) [Transferable 零拷贝移交所有权]
            Worker->>Napi: Int16 / 32768 转 Float32Array -> acceptWaveform -> 循环 isReady/decode
        end
        Rec->>Ctrl: 用户松手 finish() [启动 30s 结果超时看门狗]
        Ctrl->>Worker: 向下偶字节对齐截断残余半采样并 Transfer 尾帧 -> postMessage({ type: 'finish' })
        Worker->>Napi: 注入 0.5s (8,000 采样点) 全零静音帧冲刷 Zipformer 前瞻窗口 -> inputFinished() -> getResult()
        Worker-->>Ctrl: postMessage({ type: 'result', text }) 并释放 stream / recognizer
        Ctrl->>Ctrl: terminate() 立即销毁 Worker 线程并回传转写文本
    end
```

- **N-API 与 ELF 二进制安全不变量（`harmony/scripts/prepare-offline-english.mjs`）**：
  - 上游 `node-addon-api` 的 `ArrayBuffer::New` / `Data` 在调用 `napi_get_arraybuffer_info(_env, _value, &data, nullptr)` 时向 HarmonyOS ArkCompiler N-API 传入了 `nullptr` 长度输出指针，`patchAddon()` 精确打入局部 `size_t byte_length` 补丁防止原生层空指针崩溃；
  - `verifyBridge()` 不依赖易被 `strip` 剥离的 Section Header，直接解析 64 位 ELF Program Header 中的 `PT_LOAD` 与 `PT_DYNAMIC`，确认 `DT_RPATH`/`DT_RUNPATH` 仅含 `$ORIGIN` 或 `${ORIGIN}`（阻断宿主构建机绝对路径污染）且 `DT_NEEDED` 完整包含 `libonnxruntime.so` 与 `libsherpa-onnx-c-api.so`。
- **模型规格与句尾防吞词设计（`HarmonyOfflineEnglishWorker.ets`）**：采用量化后的 Streaming Zipformer Transducer（`encoder-epoch-99-avg-1.int8.onnx` 42.8 MB + `decoder` 2.1 MB + `joiner` 1.0 MB + `tokens.txt` 5 KB，双线程推理）。由于流式 Transducer 编码器依赖右上下文前瞻窗口，`finish()` 时显式追加 `new Float32Array(8000)`（0.5 秒静音）再调用 `inputFinished()`，确保松手前最后一个英文单词被完整解码。

---

### 2.4 路由 ③：云端 16kHz PCM/WAV 采集重采样与 Whisper 双端点回退

1. **跨端统一采样与有界内存配额**：
   - **Android (`SpeechSessions.kt:PcmRecording`)**：在 `microphone: Mutex` 保护下创建 16,000 Hz 单声道 `ENCODING_PCM_16BIT` `AudioRecord`，采用 `READ_NON_BLOCKING` + 15ms 协程挂起轮询（确保协程取消即时响应），硬上限 **`7,800,000` 字节**（约 243s 绝对内存上界，外层计时器在 `120s` 自动触发 `finishRecording`）。
   - **iOS (`SpeechService.swift` + `CloudAudioCaptureState`)**：从硬件原生采样率（通常 48kHz 或 44.1kHz）按整数步长抽取（`>=44.1k` 步长 3 -> `16kHz`/`14.7kHz`，`>=32k` 步长 2 -> `16kHz`）转为 `Int16` 样本，在锁保护下写入缓冲并封装标准 RIFF WAV。
   - **HarmonyOS (`HarmonySpeechWav.ets`)**：固定 `16,000 Hz * 2B * 120s = 3,840,000` 字节 `Uint8Array`，`encodeHarmonySpeechWav` 自动执行 `samples.length - samples.length % 2` 偶对齐并写入 44 字节小端 `RIFF/WAVE/fmt /data` 头部。
   - **Web (`chat-demo/src/services/speech/recorder.ts` + `resample.ts`)**：不依赖浏览器格式碎片化的 `MediaRecorder`（不同内核产出 WebM/Ogg/MP4 容器），而是通过 `AudioContext` + `ScriptProcessorNode(4096, 1, 1)` 获取原始浮点波形，经 `createResampler(context.sampleRate, 16000)` 保留跨块积分余数（`filled` / `sum`）线性重采样为无累计时长漂移的 16kHz `Int16Array`，录制结束拼接 44 字节 WAV 头生成 `Blob('audio/wav')`（上限 `120s`，超时或初始化异常均在 `finally` 中幂等关闭全部 `MediaStreamTrack` 与 `AudioContext`）。
2. **双端点自适应回退协议**：
   - 首选向当前归一化 Origin 发送 `POST {origin}/v1/tools/asr`（`Authorization: Bearer <apiKey>`，禁用 HTTP 重定向防止密钥跨域泄露，`multipart/form-data` 字段 `file`）；
   - 当连接第三方 OpenAI 兼容网关返回 **`HTTP 404`** 或 **`HTTP 405`** 时（HarmonyOS 额外校验 `route.allowWhisperFallback === true`，Web 端二次校验 `speechRequest(apiKey).origin === origin` 确认中途未切号），自动附带 `model="whisper-1"` 回退请求标准 OpenAI Whisper 接口 `POST {origin}/v1/audio/transcriptions`，提取响应 JSON 的 `text` 字段。

---

## 3. 语音朗读（TTS）双路由与流式 PCM 播放管线

### 3.1 TTS 双路由切换、Markdown 剥离与流式音频排程图

```mermaid
flowchart LR
    Click["点击消息朗读 / 回复完成自动朗读"] --> ToggleCheck{"当前 messageId 是否正在朗读?"}
    ToggleCheck -->|"是"| StopAll["stopSpeaking / stopReadAloud: 递增世代号, 销毁播放器/流/锁屏卡片 -> idle"]
    ToggleCheck -->|"否"| PreStop["先停止旧消息朗读, 清洗 Markdown 语法 (stripMarkdownForTts)"]

    PreStop --> EmptyCheck{"清洗后纯文本是否为空?"}
    EmptyCheck -->|"为空"| BailOut["忽略或报错返回 idle"]
    EmptyCheck -->|"非空"| RouteJudge{"云端 TTS 路由是否可用且优先?"}

    RouteJudge -->|"是 (API Key + 官方 DeepSeek 端点)"| CloudReq["POST /v1/tools/tts (voice_id: stella/tide, format: pcm, filter_markdown: true)"]
    CloudReq -->|"200 裸 24kHz S16LE PCM 流"| PcmPlay["流式/分块硬件回放: Android AudioTrack / iOS AVAudioPlayerNode / Harmony AudioRenderer / Web AudioContext"]
    CloudReq -->|"网络异常 / 非 2xx (Android/iOS/Harmony auto)"| FallbackNative["主线程校验世代未变 -> 无感自动降级至系统原生 TTS"]

    RouteJudge -->|"否 (原生优先 / 账号模式 / 第三方网关)"| FallbackNative
    FallbackNative --> ChunkSplit["长文本安全分块: 常规 1800 字 (避开代理对/优先句末标点) 或 播控歌词 52~56 字短句"]
    ChunkSplit --> SysSpeak["系统引擎顺序播报 + 锁屏媒体中心联动 (Android MediaSession & Flyme 歌词 / Harmony AVSession)"]
    PcmPlay --> MediaSync["按字符发音权重 (汉字 1.0 / ASCII 0.45 / 标点 0.35~0.4) 450ms 推进云端 PCM 实时字幕"]
```

### 3.2 朗读前 Markdown 语法剥离与自然停顿分句规则

四端在进入系统原生 TTS（以及计算云端朗读锁屏实时字幕权重）前，均执行统一的正则清洗管道（`SpeechService.kt:stripMarkdownForTts`、`SpeechService.swift:stripMarkdownForTts`、`HarmonySpeechOptions.ets:stripHarmonySpeechMarkdown`、`readAloud.ts:stripMarkdownForTts`）：
1. **整块剔除围栏代码块**：将 ```` ```[\s\S]*?``` ````（及 `~~~...~~~`）替换为空格，避免机械逐字拼读几百行程序源码；
2. **剔除角标与提取链接可读文本**：移除 `[citation:\d+]` 内联搜索引用徽章；将图片 `![alt](url)` 与超链接 `[label](url)` 替换为纯标签文本 `$1`，彻底剥离冗长 URL；
3. **剥离排版控制符**：解包行内代码 `` `code` `` -> `code`，移除行首 ATX 标题 `#`、引用 `>`、无序/有序列表前缀 `- / * / + / 1.` 及强调符 `*_~`，最后将连续空白折叠为单个空格。

在分句与媒体播控联动层（`HarmonySpeechLines.ets`、`readAloud.ts`、`DeepSeekMigrationPlugin.java`）：
- **双粒度分块**：无锁屏字幕场景按 **`1,800` UTF-16 码元**切分（检查切分点 `0xD800..0xDBFF` 高代理项回退 1 位防截断 Emoji，iOS 优先在窗口后 3/4 句末标点断句）；开启系统媒体中心（HarmonyOS `AVSession` / Android `MediaStyle` + 魅族 Flyme 状态栏歌词 `FLAG_ALWAYS_SHOW_TICKER | FLAG_ONLY_UPDATE_TICKER`）时，按句号/问号/叹号/换行强断句、超 `52` 字按满 `16` 字的逗号/顿号断子句、相邻 `<8` 字短句合并（总长 `<=56` 字），实现逐句精准推进锁屏与状态栏实时字幕。

### 3.3 云端 24kHz 裸 PCM 流式播放与奇偶字节边界治理

服务端 `/v1/tools/tts` 返回无容器头的 **24,000 Hz、单声道、16-bit 小端有符号裸 PCM** 字节流（`48,000 bytes/s`）。由于 HTTP Chunked 传输任意切分字节边界，四端针对各自音频栈实现了专门的对齐与并发守卫：

- **Web (`readAloud.ts`)**：维护跨块残余缓冲 `rest = new Uint8Array(0)`，每次 `reader.read()` 拼接 `rest + value` 后仅转换偶数字节 `samples = toFloat32(bytes)`，将落单的 1 字节存入 `rest` 留待下一帧；通过 `nextTime = Math.max(nextTime, context.currentTime + (scheduled ? 0 : 0.1))` 预留 `100ms` 首帧抗抖动缓冲并在 WebAudio 硬件时钟轴上零间隙排程 `AudioBufferSourceNode`；通过 `streamEnded && pending === 0` 引用计数闭环，确保无论网络 EOF 先于还是晚于最后一帧播放完、`abort()` 发生在建流前还是排程中，`AudioContext.close()` 均精确执行一次。
- **HarmonyOS (`HarmonyCloudSpeech.ets` + `HarmonySpeechPcm.ets`)**：API 20+ 利用 `rcp.TracingConfiguration` 在首包数据到达前即时校验 `2xx` 与 `audio/*` / `application/octet-stream` 响应头实现真边下边播（上限 `48 MiB` 熔断）；`HarmonySpeechPcm` 用 `trailing` 暂存跨包奇数字节，基于 `await renderer.write(buffer)` 硬件背压循环推流，在 API 19+ 读取 `renderer.getAudioTimestampInfoSync().framePos` 并自动补偿蓝牙/扬声器切换引起的帧计数归零回退（`devicePositionOffset`），流结束后调用 `await renderer.drain()` 阻塞等待硬件环形缓冲区完整播完。
- **Android (`SpeechService.kt` + `SpeechPlayback.kt`)**：`SpeechPlayback` 以 `@Synchronized` 锁定 `start(owner, track)` 与 UI 线程 `stop()` 的交接窗口——在调用 `track.play()` 前二次核验 `owner.ensureActive()`，保证并发点击停止绝不会启动孤儿音轨，且阻塞式 `write()` 与 `track.release()` 严格归属单写协程；云端任何网络或状态码失败均在 `catch` 中切回主线程无缝调用 `speakNative`。
- **iOS (`SpeechService.swift`)**：配置 `.playback` + `.spokenAudio` + `.duckOthers` 音频会话，将 `Data` 拷入 `AVAudioPCMBuffer(pcmFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1)` 挂载至 `AVAudioPlayerNode.scheduleBuffer`，播放完成或停止时通过 `deactivateAudioSessionIfIdle()` 通知后台音乐应用恢复原音量（`.notifyOthersOnDeactivation`）。

---

## 4. 移动端高频跟手手势与多层级防误触体系

### 4.1 侧边栏抽屉边缘拖拽、视差阻尼与速度惯性投射（Fling）

四端紧凑屏（手机竖屏）侧边栏均实现了全屏跟手右滑呼出、左滑收起、代码块横向滚动避让及基于真实离手速度的惯性吸附：

| 物理维度 | Android Native (`ChatScreen.kt` + `NuwaTheme.kt`) | iOS Native (`ChatView.swift:ChatDrawerLayout`) | HarmonyOS Native (`NativeChat.ets`) | Web Mobile (`App.tsx` + `mobileSiderState.ts`) |
| :--- | :--- | :--- | :--- | :--- |
| **抽屉宽度与温启动策略** | `min(82% 屏宽, 310dp)`；首屏加载 260ms 后常驻温挂载（关闭态 `alpha=0f` + `clearAndSetSemantics` 屏蔽无障碍穿透），消除首帧冷挂载掉帧 | `min(82% 屏宽, 310pt + 安全区)`；打开或拖拽瞬间挂载，关闭动画结束后延迟 **420ms** 无动画静默卸载释放内存 | `min(82% 屏宽, 310vp)`；随 `drawerOpen` 与 `drawerDrag` 驱动视差位移 | `min(82% 屏宽, 310px)`；`dragProgress` 归一化驱动 CSS 位移与遮罩透明度 |
| **手势捕获与横向滚动避让** | **双通道切换**：锁定前走 `PointerEventPass.Main`（子级 `LazyColumn` 纵向滚动与代码/表格横向滚动优先消费，且避开右侧 `36dp` 系统预测性返回热区）；满足阈值（关闭态 `1.15*slop` 且 `|dx| > 1.55*|dy|`；打开态 `0.85*slop` 且 `|dx| > 1.15*|dy|`）后切 `PointerEventPass.Initial` 独占消费 | iOS 18+ `ChatDrawerPan` / iOS 15–17 `LegacyDrawerPanHostProbeView` 挂载于根宿主视图：在 `shouldReceive` 中跳过 `UIControl`、聚焦 `UITextView` 及一切 `contentSize.width > bounds.width` 的横向 `UIScrollView`；满足 `|dx| > 1.25*|dy|` 进入 `.began` 瞬间主动重置并行纵向 `UIScrollView` 手势 | 根容器水平 `PanGesture({ distance: 12 })`，前置校验 `canPanDrawer()`（无弹窗/编辑/预览）且 `|offsetX| > 1.25*|offsetY|`，子组件横向滚动列表优先接管 | `touchstart` 遇到 `[role="dialog"]` 或 `isHorizontallyScrollable(target)`（向上冒泡检测 `overflow-x: auto/scroll` 且 `scrollWidth > clientWidth + 4`）直接放弃追踪；`touchmove` 需 `>=12px` 且 `|dx| > 1.25*|dy|` |
| **离手惯性投射与吸附阈值** | `NuwaGesturePhysics.shouldDrawerSettleOpen`：右拂 **`vx > 240 dp/s`**（位移 `>10dp`）即开；左拂 **`vx < -200 dp/s`**（位移 `<-8dp`）即关；慢拖采用非对称阈值（从关到开需 **`>28%`**，从开到关仅需拉动 **`22%`** 即 `<0.78`） | 基于 `predicted = current + (vx * 0.2) / width` 投射：关闭态 **`current > 0.28 \|\| (current > 0.14 && predicted > 0.45)`** 展开；打开态 **`current < 0.72 \|\| (current < 0.86 && predicted < 0.55)`** 收起；以指速无缝注入临界阻尼弹簧（`stiffness: 340, damping: 37`） | 用按下纳秒时间戳算全行程速度 `v`：关闭态 **`progress > 0.28 \|\| v > 0.4`** 展开；打开态 **`progress >= 0.72 && v >= -0.4`** 保持打开，否则由 `nativeDrawerSpringCurve()` 回弹 | 计算 `velocity = deltaPx / elapsedMs`：打开态 **`progress < 0.72 \|\| v < -0.4`** 关闭；关闭态 **`progress > 0.28 \|\| v > 0.4`** 打开 |
| **性能分档降级（Smooth vs Visual）** | `VISUAL` 档带视差、主卡缩放圆角与阴影；`SMOOTH` 档（低内存/旧机）固定 `scale=1f, clip=false, shadowElevation=0f` 跳过离屏光栅化 | `.visual` 档主画布 `1 - 0.055*p` 缩放 + `28*p` 连续圆角 + 24pt 视差阴影；`.smooth` 档零缩放零圆角零阴影 + 16pt 轻量视差 | 低配机型（`NativeDevicePerf`）关闭重度模糊材质改用不透明纯色表面 | `body[data-perf-tier="low"]` 关闭高斯模糊与复杂阴影过渡 |

### 4.2 底部下拉弹窗 `NuwaPullDownSheetDialog` 滚动联动与入场防误触状态机

在 Android 端承载设置、角色工坊、世界书与上下文记忆面板的 `NuwaPullDownSheetDialog.kt` 中，针对移动端半屏弹窗最常见的三大顽疾（**随动坐标系抖动**、**长列表上滑回顶惯性误关**、**入场动画未完点击误关**）设计了三层物理防护：

```mermaid
stateDiagram-v2
    [*] --> AnimatingIn: "挂载弹窗 (sheetDismissProgress 从 1.0 弹簧动画至 0.0, stiffness=460)"
    AnimatingIn --> OpenIdle: "弹簧收敛至 0.0"
    AnimatingIn --> DraggingSheet: "仅当手指真实下拉突破 Header/Body 阈值时才取消入场动画接管 (绝不在轻点 Down 时捕获进度!)"

    OpenIdle --> HeaderReady: "PointerEventPass.Initial 命中顶部抓手/标题栏 (startedInHeader = true)"
    OpenIdle --> BodyTracking: "手指落在可滚动正文区 (记录 scrollAtDownPx, 重置 innerConsumedPx = 0)"

    HeaderReady --> DraggingSheet: "dy > 0.65 * touchSlop 且 |dy| > 1.15 * |dx| (无视正文滚动位置直接 1:1 跟手)"

    BodyTracking --> DetentLatched: "列表内部发生滚动 |consumed.y| 累计 >= 16dp (innerScrolledThisGesture = true)"
    DetentLatched --> OpenIdle: "手指滑回列表顶部顶点: nuwaSheetTopDetent 吞掉全部剩余越界位移与向上 Fling 惯性, 稳稳刹停不关窗"
    BodyTracking --> DraggingSheet: "scrollAtDownPx <= 16dp 且未触发内部滚动闩锁 且当前在顶 (<=2px) 且 dy > 0.8 * slop & |dy| > 1.3 * |dx|"

    DraggingSheet --> BodyHandback: "非标题栏起手且向上回推至 rawProgress <= 0 (归还 0.0 并释放拖拽锁供列表继续上滑)"
    BodyHandback --> BodyTracking

    DraggingSheet --> AnimatingOut: "松手裁决 shouldSheetDismiss == true (vy >= -320dp/s 且 [vy > 260dp/s 或 progress > 0.16])"
    DraggingSheet --> SnapBack: "松手裁决 shouldSheetDismiss == false (主动上拂 vy < -320dp/s 或慢拖 <= 16%)"
    SnapBack --> OpenIdle: "携带离手速度 vNorm 弹簧回弹至 0.0"
    AnimatingOut --> [*]: "弹簧滑出至 1.0 后回调 onDismiss()"
```

1. **静止屏幕坐标系采样（Stationary Screen-Space Sampling）**：手势监听 `Box` 严格置于执行 `graphicsLayer { translationY = fullHeightPx * progress }` 的卡片外层，使 `ch.position.y` 与 120Hz `VelocityTracker` 始终参考物理屏幕绝对坐标，彻底消除了在随动子视图内测量导致的帧间正负反馈震荡。
2. **二段式吸顶阻尼闩锁（`nuwaSheetTopDetent`，`NuwaTheme.kt:716-760`）**：当用户在长列表中从下方快速向上划动浏览时，单次手势内只要子列表消费了 `>= 16.dp` 滚动量，闩锁立即置位 `innerScrolledThisGesture = true`，在触达顶部 `scroll == 0` 瞬间由 `NestedScrollConnection.onPostScroll` 与 `onPostFling` 100% 吸收剩余向下 `available.y` 位移与速度；只有当列表已在顶部停稳、用户发起新一次下拉手势时才放行给父级 Sheet 关闭。
3. **入场与回弹途中轻点防误触（`NuwaPullDownSheetDialog.kt:228-230`）**：入场动画与回弹动画复用同一个 `sheetDismissProgress` 偏移量。`NuwaPullDownSheetDialog` 严禁在 `awaitFirstDown` 阶段仅凭 `progress > 0.01f` 抢占 `dragCaptured`，确保用户在弹窗刚滑入一半（例如 `progress = 0.25 > 0.16`）时急切点击表单控件不会被误判为“拖拽 25% 后松手”而立刻关窗。

### 4.3 按住说话（Hold-to-Talk）上滑取消与抽屉手势互斥

三端原生客户端均提供对齐微信手感的三种按住说话入口与极光反馈蒙层：
- **三入口触发**：① 轻点麦克风图标收起软键盘，输入栏变形为 `48dp/pt/vp` 高的专属「按住说话」触控条（按下 `0ms` 即录，带中等强度触觉反馈）；② 未聚焦且草稿为空时直接长按文本输入区（约 `210ms` 触发，移动超 `16vp` 自动取消定时器防滚动误触）；③ 直接长按右侧麦克风按钮（约 `185ms` 触发）。
- **上滑取消与零拦截极光层**：录制期间实时计算手指垂直位移 `dy = currentY - downY`，一旦 **`dy < -62`（`-62dp` / `-62pt` / `-62vp`）** 即切换至 `isHoldCanceling = true`，触发轻触觉刻度反馈，底部全宽极光蒙层（Android `HoldToTalkAuroraOverlay`、iOS `HoldToTalkAuroraView`、HarmonyOS `NativeHoldVoiceOverlay`）由深海蓝声波平滑渐变为珊瑚红警示态（「松开手指，取消发送」）；极光层统一设置 **`HitTestMode.None` / `allowsHitTesting(false)`**，绝不截断底部输入栏正在追踪的手指移动与抬起事件。
- **与侧边栏抽屉的手势互斥**：
  - **Android**：`ChatComposer` 在按住说话循环内对每一帧移动调用 `ch.consume()`，外层 `ChatScreen` 抽屉在未锁定前监听 `PointerEventPass.Main` 并检查 `if (change.isConsumed) break`，实现天然互斥；
  - **iOS**：`LegacyDrawerPanHostProbeView` 在 `shouldReceive` 中拒绝 `UIControl` 子树并在 `shouldRecognizeSimultaneouslyWith` 中排除其他 `UIPanGestureRecognizer` / `UILongPressGestureRecognizer`，防止按住说话期间误拉出侧边栏。

### 4.4 角色卡片与历史会话长按上下文菜单

| 平台 | 触发机制与防误触阈值 | 承载菜单项与无障碍/焦点协同 | 代码定位 |
| :--- | :--- | :--- | :--- |
| **Android Native** | `Modifier.combinedClickable(onClick = ..., onLongClick = onOpenMenu)`，配合 `NuwaProvideFontScale` 修正独立 `PopupLayout` 字体缩放 | 会话行（置顶/取消置顶、重命名、创建分支、导出、批量多选、删除）；角色卡与企划行（开启直聊/导演会话、编辑设定、世界书、删除）；1v1 角色气泡长按弹出复制/朗读/账单/重新生成操作条 | `ui/components/SessionDrawer.kt:1242, 1344, 1461`<br>`ui/screens/CharacterMessageRows.kt` |
| **iOS Native** | SwiftUI 原生 `.contextMenu`（系统级长按触感缩放预览与模糊背景） | 会话行、角色名册项与创作项目行上下文菜单；支持进入批量勾选模式（批量置顶/导出/删除） | `Views/ChatView.swift:1506, 1927`<br>`Views/SessionDrawerView.swift` |
| **HarmonyOS Native** | ArkUI `.bindContextMenu(builder, ResponseType.LongPress)` 与顶栏会话标题长按菜单 | 会话操作菜单、角色/项目快捷管理、内联重命名（收起侧栏或打开抽屉时自动结算未提交重命名并清理焦点） | `pages/NativeChat.ets:7911, 8028` |
| **Web & Capacitor** | 桌面端鼠标右键 `onContextMenu` + 三点按钮；移动端 `touchstart` 启动 **`450ms`** 长按定时器（手指移动 `>10px` 自动取消防列表滚动误触，触发瞬间调用 `navigator.vibrate(12)` 震动并以 `longPressTriggeredRef` 屏蔽松手误点击） | 通过 `Menu.tsx` 在 `document.body` Portal 渲染 `role="menu"`，由 `useAnchoredPosition` 同步测量视口翻转防溢出，支持置顶、原地重命名、派生分支副本（`branchSession`）、导出与删除 | `components/sider/SessionItem.tsx:69-195`<br>`components/base/Menu.tsx` |

---

## 5. 四端核心模块与精确调用链对照表

| 子系统模块 | Android Native | iOS Native | HarmonyOS Native | Web & Capacitor (`chat-demo`) |
| :--- | :--- | :--- | :--- | :--- |
| **ASR 调度与录音状态机** | `service/SpeechService.kt` (`startRecording`, `finishRecording`, `releaseHoldRecording`)<br>`service/SpeechSessions.kt` (`RecognitionSession`, `PcmRecording`) | `Services/SpeechService.swift` (`startHoldRecording`, `startRecording`, `finishRecording`)<br>`Services/SpeechCapture.swift` (`SpeechCaptureSession`) | `speech/HarmonySpeechRecognition.ets` (`start`, `finish`, `openDevice`, `fallbackOrFail`)<br>`speech/HarmonySpeechWav.ets` | `components/chatInput/useVoiceInput.ts` (`toggle`, `finish`, `cancel`)<br>`services/speech/recorder.ts` + `resample.ts` |
| **厂商适配 / 端侧离线引擎** | `platform/OemSpeechHelper.java` (`detectBrand`, `getRankedAsrCandidates`, `buildRecognizerIntent`) | `Speech.framework` (`SFSpeechRecognizer`, `SFSpeechAudioBufferRecognitionRequest`) | `speech/HarmonyOfflineEnglish.ets`<br>`workers/HarmonyOfflineEnglishWorker.ets`<br>`scripts/prepare-offline-english.mjs` | `android/.../OemSpeechHelper.java`<br>`android/.../DeepSeekMigrationPlugin.java`<br>`ios/.../DeepSeekMigrationPlugin.swift` |
| **云端 ASR / TTS 网络层** | `service/SpeechService.kt` (`uploadAsrWav`, `speakCloud`) | `Services/SpeechService.swift` (`speakCloud`, Cloud WAV Multipart Upload) | `speech/HarmonyCloudSpeech.ets` (`transcribe`, `synthesize`)<br>`speech/HarmonySpeechOptions.ets` (`resolveHarmonySpeechRoute`) | `services/api/speech.ts` (`canUseCloudAsr`, `transcribe`, `synthesize`) |
| **TTS 控制器、PCM 播放与播控歌词** | `service/SpeechService.kt` (`toggleSpeak`, `playPcm24k`, `speakNative`)<br>`service/SpeechPlayback.kt`<br>`service/SpeechSessions.kt` (`NativeSpeechSession`) | `Services/SpeechService.swift` (`toggleSpeak`, `playPCM24kHz`, `speakNative`, `SpeechMeterStore`) | `speech/HarmonyTextToSpeech.ets`<br>`speech/HarmonySpeechPcm.ets`<br>`speech/HarmonySpeechSession.ets`<br>`speech/HarmonySpeechLines.ets` | `services/speech/readAloud.ts` (`toggleReadAloud`, `stopReadAloud`)<br>`services/speech/utterance.ts` (`createUtteranceGate`)<br>`android/.../FlymeLyricsMediaHelper.java` |
| **按住说话 UI 与实时频谱** | `ui/components/ChatComposer.kt`<br>`ui/components/HoldToTalkAuroraOverlay.kt` | `Views/ChatComposerView.swift`<br>`Views/HoldToTalkAuroraView.swift` | `pages/NativeChat.ets` (`handleHoldBarTouch`, `handleVoiceButtonTouch`)<br>`native/NativeHoldVoiceOverlay.ets` | `components/chatInput/VoiceButton.tsx`<br>`components/chatInput/Spectrum.tsx` |
| **抽屉物理、下拉弹窗与长按菜单** | `ui/screens/ChatScreen.kt`<br>`ui/theme/NuwaTheme.kt` (`NuwaGesturePhysics`, `nuwaSheetTopDetent`)<br>`ui/components/NuwaPullDownSheetDialog.kt`<br>`ui/components/SessionDrawer.kt` | `Views/ChatView.swift` (`ChatDrawerLayout`, `ChatDrawerPan`, `LegacyDrawerPanHostProbeView`)<br>`Views/SessionDrawerView.swift` | `pages/NativeChat.ets` (`startDrawerPan`, `finishDrawerPan`, `canPanDrawer`)<br>`native/NativeImmersiveUI.ets` | `app/App.tsx` (Touch Drawer)<br>`components/sider/mobileSiderState.ts`<br>`components/sider/SessionItem.tsx`<br>`components/settings/SettingsDialog.tsx` |

---

## 6. 已发现端到端流程隐患与 Bug 清单（深度走查记录）

> [!WARNING]
> 以下隐患均在逐行源码走查中确认具备明确触发路径与代码级复现机理，涵盖音频截断、累计计时器未归零、跨路由音频会话死锁、Markdown 裸读失步及跨手势状态竞争，供后续迭代按优先级定点修复。

### 6.1 语音识别（ASR）与语音朗读（TTS）链路隐患

1. **【高危 · iOS 累计 120s 录音自动秒断 Bug】`SpeechMeterStore.recordingSeconds` 全生命周期从未清零**
   - **精确位置**：`ios/Nuwa/Services/SpeechService.swift:37`、`ios/Nuwa/Services/SpeechService.swift:602-611`
   - **触发机制**：`SpeechMeterStore` 声明 `@Published var recordingSeconds: Int = 0`，每次录音启动 1Hz `recordTimer` 执行 `self.meter.recordingSeconds += 1; if self.meter.recordingSeconds >= 120 { self.finishRecording() }`。但在 `startRecording`、`finishRecording`、`cancelRecording` 与 `cleanupAudioEngine` 中仅重置了 `meter.audioLevel = 0`，**从未将 `meter.recordingSeconds` 重置为 `0`**。一旦单次 App 进程生命周期内多轮语音输入的累计时长达到 120 秒，此后每一次按住说话都会在第 1 秒首个 Timer Tick 命中 `>= 120` 被强制自动结束，直至杀进程重启。

2. **【高危 · Android 云端 TTS 尾音截断与短回复静音】`AudioTrack` 写完缓冲后立即同步 `stop()` + `release()` 截断末尾 170–340ms**
   - **精确位置**：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/service/SpeechService.kt:226-242`、`SpeechPlayback.kt:26-36`
   - **触发机制**：`playPcm24k` 使用 `AudioTrack.MODE_STREAM`（24kHz 16-bit 单声道即 `48,000 bytes/s`，环形缓冲区 `maxOf(minBuf, 8192)` 约 `170–340ms`）。在流模式下，`track.write()` 仅将最后一块 PCM 拷入共享内存环形缓冲区即刻返回，此时 AudioFlinger 尚未将其排空至扬声器硬件；紧接着循环退出进入 `finally`，同步执行 `playback.finish(track)`（`track.stop()`）与 `track.release()`，直接销毁原生音轨，导致每条云端朗读末尾音节被硬切断，而 `<= 8KB` 的超短回复（如「好的」）几乎全程无声（对比 HarmonyOS `HarmonySpeechPcm.ets:126` 正确调用了 `await renderer.drain()`）。

3. **【高危 · Capacitor iOS 语音输入后 TTS 全局无声 & 连续朗读分块计数器串扰】**
   - **精确位置**：`chat-demo/ios/App/App/DeepSeekMigrationPlugin.swift:315-328, 389-391, 539-561, 785-809`
   - **触发机制**：
     - **`.record` 会话锁死音频输出**：`startSpeechRecognition` 将进程级 `AVAudioSession.sharedInstance()` 设为纯录音类别 `.record`（iOS 下该类别彻底静默一切音频播放），而在录音结束与 `speakText` 朗读前均未切换回 `.playback` 或归还 `setActive(false)`，导致用户点过一次语音输入后，原生 `AVSpeechSynthesizer` 与前端 WebAudio 云端朗读全部无声。
     - **未清队列导致 `pendingChunkCount` 提前归零**：`speakText` 连续调用时未先执行 `synthesizer.stopSpeaking(at: .immediate)` 即直接覆写实例属性 `activeUtteranceId` 与 `pendingChunkCount`，旧队列残留分块的 `didFinish` 回调会扣减新任务的计数器，导致新消息尚未播完即向 Web 误发 `'done'` 状态且新旧语音串音。

4. **【中高危 · Web 云端 TTS 未剥离裸 Markdown 且与 Android 通知栏歌词严重失步】**
   - **精确位置**：`chat-demo/src/services/speech/readAloud.ts:64-65, 356, 427, 434, 461`
   - **触发机制**：
     - 原生分支（第 `356` 行）与 Android 云端通知栏歌词切分（第 `434` 行 `splitLyricSentences(stripMarkdownForTts(text))`）均剥离了 Markdown，唯独第 `461` 行请求云端 `synthesize(secret, text, ...)` 传入了**未清洗的原始 `text`**。尽管请求体附带 `filter_markdown: true`，一旦接入未完整过滤代码块/链接 URL/自定义 `[citation:N]` 角标的网关，云端不仅会朗读裸标记，更会导致实际音频总时长远超基于 `stripMarkdownForTts(text)` 估算的 `totalSpeechUnits`，使 Android 锁屏/Flyme 状态栏歌词在前半段提前滚完卡死在末句。
     - 同文件第 `64-65` 行 `canUseCloudTts` 未联动校验当前 `authMode === 'api-key'` 的有效地址，且原生 TTS 监听器缺少 HarmonyOS 分支具备的 `20s` 启动超时兜底；`AudioContext` 创建后亦未检查 iOS WebKit 中断后的 `'suspended'` 状态调用 `context.resume()`。

5. **【中危 · Web 云端语音网关路径剥离不一致与容器扩展名错配】**
   - **精确位置**：`chat-demo/src/services/api/speech.ts:23, 82, 98`
   - **触发机制**：① `normalizeOrigin` 使用 `/\/(v1|anthropic\/v1)$/i`，遗漏了无 `/v1` 尾缀的 `/anthropic` 兼容地址（对比 `client.ts:175` 使用 `/\/(v1|anthropic(?:\/v1)?)$/i`），会拼出 `https://host/anthropic/v1/tools/asr` 导致 404；② `transcribe` 注释允许传入 WAV 或 Ogg Opus `Blob`，但主请求与 Whisper `/v1/audio/transcriptions` 回退分支均硬编码文件名 `'recording.wav'`，当传入 Ogg/WebM 容器字节流时会被按扩展名路由解复用器的 Whisper 服务端拒绝（`400 Invalid file format`）。

6. **【中危 · 多端 TTS 边界状态不一致（iOS 早退卡死 / iOS 后台导演外放 / Android 导演拒答朗读 & 短按静默）】**
   - **iOS `speakCloud` 早退未复位 `isSpeaking`（`ios/Nuwa/Services/SpeechService.swift:247-258`）**：进入异步 `Task` 前同步置 `isSpeaking = true`，若 `Task` 首行 `guard !Task.isCancelled, settings.speechRoute == route else { return }` 因路由刚切换而早退，未重置 `isSpeaking = false` 与 `speakingMessageId = nil`，导致消息朗读按钮永久卡在停止图标态。
   - **iOS 群像导演后台完成意外外放（`ios/Nuwa/Services/ChatStore.swift:5052-5054, 5236-5238`）**：普通流结束自动 TTS 严格检查了 `UIApplication.shared.applicationState == .active`（第 `2418` 行），而运行在后台保活任务中的导演双阶段回合两处出口均漏掉该前台校验，切后台等待成文完成时会突然外放播报。
   - **Android 导演回合未过滤拒答/空回复 & 云端短按 `<50ms` 静默无反馈**：`ChatViewModel.kt:4967-4969` 在导演回合完成时未检查 `done.stopReason != "refusal"` 与正文非空即调用 `toggleSpeak`；`SpeechService.kt:494-501` 在云端模式录音 `<1600` 字节（`<50ms`）时 `text == null`，直接静默复位而不像原生模式那样提示「未检测到清晰语音」。

### 6.2 移动端跟手手势与触控防误触链路隐患

7. **【高危 · Android `SettingsScreenDialog` 残留入场动画途中轻点即误关弹窗 Bug】**
   - **精确位置**：`android-native/app/src/main/java/com/rankchord/nuwa/nativeapp/ui/screens/SettingsSheet.kt:399-404, 469-479`（对比已修复的 `NuwaPullDownSheetDialog.kt:228-230`）
   - **触发机制**：`SettingsSheet.kt` 维护了一份独立的下拉手势循环副本，在 `awaitFirstDown` 后仍保留了已被 `NuwaPullDownSheetDialog` 明令废弃的逻辑：`if (!closing && sheetDismissProgress.value > 0.01f ...) { sheetAnimJob?.cancel(); dragCaptured = true }`。当设置页刚打开、`sheetDismissProgress` 正从 `1f` 向 `0f` 弹簧滑入且尚处于 `> 0.16f` 区间时，用户只要轻点屏幕上任意设置项（`vy ≈ 0`），手指抬起瞬间便命中 `shouldSheetDismiss(cur > 0.16f, 0f) == true`，导致设置页在点击瞬间直接自我关闭。

8. **【中高危 · HarmonyOS 按住说话与侧边栏水平抽屉手势缺少互斥守卫】**
   - **精确位置**：`harmony/entry/src/main/ets/pages/NativeChat.ets:7439-7462, 7650-7662, 13658-13671`
   - **触发机制**：根容器绑定了全屏水平 `PanGesture({ direction: PanDirection.Horizontal, distance: 12 })`，其准入守卫 `canPanDrawer()`（第 `7650-7655` 行）检查了各类弹窗与编辑态，但**遗漏了 `!this.holdVoiceMode && !this.holdBarPressing && !this.holdTouchTriggered && this.voiceInputPhase === 'idle'`**，而底部按住说话仅使用 `.onTouch` 监听。当用户按住「按住说话」录音期间手指不慎向右平移超过 `12vp`（且水平分量 `> 1.25 *` 垂直分量）时，会同时把侧边栏抽屉拖拽滑出叠在 `NativeHoldVoiceOverlay` 之上，或触发 `TouchType.Cancel` 意外打断正在进行的语音录制。

9. **【中危 · Web 移动端抽屉与底部面板将系统 `touchcancel` 当作 `touchend` 提交导致来电/横幅误关】**
   - **精确位置**：`chat-demo/src/components/settings/SettingsDialog.tsx:327`、`chat-demo/src/components/search/SearchPanel.tsx:180, 204`、`chat-demo/src/app/App.tsx:228`
   - **触发机制**：`SettingsDialog` 与 `SearchPanel` 的移动端下拉手势直接将 `touchcancel` 绑定至 `onTouchEnd`（未像 `ReplyBillingModal.tsx:95-98` 那样单独回弹复位偏移）。当用户下拉位移刚越过阈值（`96px` / `90px`）尚未决定松手，恰逢系统弹出顶部通知横幅、来电、屏幕旋转或多指系统手势抢占触发 `touchcancel` 时，`onTouchEnd` 会将其当作用户主动确认关闭而直接销毁弹窗。

10. **【中危 · Android `Modifier.nuwaTactilePress` 按压途中禁用导致缩放/半透明视觉状态永久锁死 & Web `useVoiceInput.toggle` 双击重入】**
    - **Android 触感修饰符锁死（`NuwaTheme.kt:521, 535, 541`）**：`visualPressed` 状态提升在 `.pointerInput(enabled)` 外部，按下置 `true` 后等待 `waitForUpOrCancellation()` 却无 `try / finally { visualPressed = false }` 或 `LaunchedEffect(enabled)` 复位；当按钮在手指未抬起时因状态流转变为 `enabled = false`，手势协程重启取消，导致按钮即使恢复可用也永久卡在 `scale = 0.91f, alpha = 0.84f` 的缩小暗淡态。
    - **Web 语音按钮极短窗口双击重入（`useVoiceInput.ts:207-220`）**：`toggle` 依赖 React 闭包状态 `status` 分流 `'idle'` 与 `'recording'`；在系统权限框弹出前或 React 重渲染提交前的微秒级窗口内快速双击，第二次点击仍读取旧 `status === 'idle'`，会中断首次采集并重复发起第二次麦克风请求。
