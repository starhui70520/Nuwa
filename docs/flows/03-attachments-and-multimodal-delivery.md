# 03 — 多模态图片与文档附件全生命周期流程规范

> **适用范围**：Nuwa 四端客户端（Android Native `android-native/`、iOS Native `ios/`、HarmonyOS Native `harmony/`、Web & Capacitor `chat-demo/`）  
> **核心领域**：多源附件摄入与跨进程防伪门禁、魔数嗅探与 EXIF/4096px 归一化、私有沙箱原子落盘与跨分支引用计数 GC、`/files` 限流上传与 `serverIdScope` 跨账号隔离、无上传端点 Base64/文本内联回退、逆向多模态预算分配（含低内存设备 8/12/16 分档）以及 `HistoryImageRejection` 服务端 400 历史坏图坐标定位剥离与 `file_id` 失效自动自愈。

---

## 1. 全生命周期端到端架构流程图

### 1.1 多源摄入、魔数/EXIF 归一化、沙箱落盘与引用计数回收流

```mermaid
flowchart TD
    subgraph Intake["1. 五大附件输入源与安全准入门禁"]
        SrcAlbum["系统相册 / 最近 24 张照片条 (MediaStore / PHPicker / PhotoKit)"]
        SrcCam["内嵌实时相机托盘直拍直发 (CameraX / AVCaptureSession / NativeInlineCamera)"]
        SrcPicker["文档选择器 / 剪贴板粘贴 / 窗口拖拽 (DocumentPicker / DataTransfer)"]
        SrcZip["v3 备份 ZIP 流式解包暂存 (.import-uuid / NuwaImport-UUID / filesStaging)"]
        SrcShare["系统分享扩展与外部打开 (IncomingDocuments / ShareExtension AppGroup / Knock 碰一碰)"]
    end

    SrcAlbum --> Gate["安全门禁: 禁自身 UID/Bundle 防自读攻击 + 禁软链与 Zip-Slip + 清洗 BiDi 控制符"]
    SrcCam --> Gate
    SrcPicker --> Gate
    SrcZip --> Gate
    SrcShare --> Gate

    Gate --> Sniff["前 16B 魔数嗅探 + 分渠道字节上限校验 (+1B 溢出探测与源流并发篡改校验)"]
    Sniff -->|"超限 / 0字节 / 禁用二进制扩展"| RejectIntake["阻断入库并回滚同批次临时文件, 弹出精确错误 Toast"]
    Sniff -->|"校验通过"| IsImg{"是否为图像附件?"}

    IsImg -->|"非图像文档 (PDF/Office/代码/纯文本)"| AtomicWrite["私有沙箱原子写盘: 写 .tmp -> fsync -> rename (或 IDB readwrite 事务)"]
    IsImg -->|"图像附件 (JPEG/PNG/GIF/WebP/HEIC/BMP/TIFF/AVIF)"| NormCheck{"是否非标准格式 或 长边 > 4096px 或 超 RankAI 20MiB?"}

    NormCheck -->|"否 (标准格式且 <=4096px 且合规)"| AtomicWrite
    NormCheck -->|"是"| Transcode["单槽/有界并发解码 (防 32MP 像素炸弹) -> 应用 EXIF/TIFF 1..8 旋转镜像 -> 缩放 <=4096px 编码 q90~92 JPEG (AVIF 按需生成软件预览侧车)"]
    Transcode --> AtomicWrite

    AtomicWrite --> RefTrack["绑定草稿锁 (DraftReads / DraftStore) -> 发送后移交会话消息树 (含隐藏兄弟分支)"]
    RefTrack --> GC["延迟引用计数 GC (HistoryMediaIndex / history_cleanup / fileIds 多值索引): 仅当全库所有分支 + 存活草稿 + 在途写入均零引用时物理 unlink"]
```

### 1.2 发送前协议路由、逆向预算分配与服务端 400 自愈状态机

```mermaid
flowchart TD
    Send["点击发送 / 启动流式请求 (锁定 providerScope / attachmentBinding)"] --> RouteProto{"当前激活协议与端点能力"}

    RouteProto -->|"Gemini 原生协议"| InlineMode["纯内联编码路径: 图片转 inlineData Base64 + <=18MiB PDF/音视频 inlineData + <=200KiB 纯文本内联"]
    RouteProto -->|"Anthropic / DeepSeek 账号"| FilesMode["Files API 引用路径: 3 路并发 POST /files (绑定 serverIdScope)"]
    RouteProto -->|"OpenAI 兼容协议"| ProbeCap{"查询端点 Files API 能力缓存"}

    ProbeCap -->|"支持 / 未探测"| TryFiles["优先复用同作用域 serverId 或上传 /v1/files"]
    TryFiles -->|"返回 404/405/501 不支持上传"| CacheUnsup["写入 unsupported 负向缓存 (TTL 2~10min)"]
    CacheUnsup --> OpenAIInline["OpenAI 内联回退: 图片转 <=20MiB image_url DataURL + <=200KiB 无 NUL 文本转 attached_file XML 块"]
    ProbeCap -->|"已知 unsupported"| OpenAIInline
    TryFiles -->|"上传就绪"| FilesMode

    InlineMode --> Budget["两遍逆向多模态预算分配 (Pass 1 当轮提问 100% 保底 -> Pass 2 投影历史与压缩保活附件从新到旧扣减)"]
    FilesMode --> Budget
    OpenAIInline --> Budget

    Budget -->|"当轮附件缺失 / 超配额 / 二进制文档无法内联"| AbortRestore["发包前熔断 (MissingCurrentAttachments / AttachmentDeliveryError) -> 无损恢复输入框草稿"]
    Budget -->|"组装完成并登记线级图片坐标 (RequestAttachments / NativeWireImages)"| WirePost["发出流式 HTTP POST (未收到任何 SSE 事件前允许协议自愈)"]

    WirePost -->|"OpenAI 400/422 拒绝 file 内容块"| StepFileStyle["第三方网关先切换 deepseek-flat <-> openai-nested 重试一次 -> 仍拒则转 OpenAI 内联回退重跑"]
    StepFileStyle --> Budget

    WirePost -->|"400/422 Too many images: max N"| ShrinkCap["当轮图片 <= N 时将 imageCap 收紧至 N, 裁剪更早历史图片重发"]
    ShrinkCap --> Budget

    WirePost -->|"400/404/410/422 file_id 失效/不存在"| RefreshId["仅在本次实际发包集合 sentFileIds 中解绑失效 ID -> 读本地原件重传 (最多 2 次退避 + fullyRefreshed 校验)"]
    RefreshId --> TryFiles

    WirePost -->|"400/422 messages.i.content.j (或 contents.i.parts.j) 单图损坏/不支持"| LocateBad{"HistoryImageRejection 唯一坐标反查"}
    LocateBad -->|"定位为当轮新图 或 多路径歧义"| AbortRestore
    LocateBad -->|"唯一定位为历史旧图 (< 60 次上限)"| StripHistory["加入本次请求黑名单定点剥离 (绝不回填更早旧图, 空轮次补 '[图片]' 占位) -> 透明重发"]
    StripHistory --> WirePost
```

---

## 2. 核心生命周期阶段深度拆解

### 2.1 五大输入通道与跨进程安全门禁

1. **系统相册与最近照片快捷条**：
   - **流式缩略图防 OOM**：Android 通过 `ThumbnailSampling.thumbnailSampleSize` 采用 `Long` 运算计算 2 的幂次采样率（防止超宽全景图或超长滚动截屏 `width * height` 发生 32 位 `Int` 溢出），配合 `Semaphore(4)` 限流与 16 MiB `RGB_565` LRU 缓存；iOS `PHPicker`（`IOS15Compatibility.swift`）在串行 `autoreleasepool` 中逐张使用 `CGImageSourceCreateThumbnailAtIndex` 流式下采样多选高清照片，严禁并发解码多张 48MP 位图撑爆 4GB 设备内存。
2. **内嵌实时相机托盘与直拍直发守卫（`CameraSendIntent`）**：
   - 底部附件面板内嵌实时取景器（Android CameraX `InlineCameraTray`、iOS `AVCaptureSession` `InlineCameraTrayView`、HarmonyOS `NativeInlineCamera`），支持前后镜切换、双指缩放与点击测光对焦。
   - **直发防串发状态机**：当用户在拍照预览页直接点击“发送”时，异步 EXIF 旋转与落盘期间若检测到用户**切换了当前会话、切换了账号渠道、手动编辑了草稿文字或增删了其他附件**（iOS `CameraSendIntent`、HarmonyOS `autoSendAfterReady` 会话比对），立即自动取消自动发送动作，仅保留照片在原草稿中。
3. **文档选择器、剪贴板粘贴与窗口拖拽**：
   - 单草稿并发读取预约上限（Android `DraftReads` 单草稿最多 10 个在途读取，全局单次消息最多 50 个附件 `NATIVE_ATTACHMENT_MAX_COUNT`）；在异步读取完成前同步置位读取锁，锁住发送按钮防止用户抢点发送漏带附件。
   - Web 端顶层拖拽通过 `isArchiveDrag` 区分 `.zip` 历史备份归档（弹出全局合并导入遮罩）与普通聊天附件（路由至输入框草稿）。
4. **ZIP 归档解包与两阶段事务暂存**：
   - 导入历史备份 ZIP 时，所有内嵌图片与文档先按 SHA-256 / CRC32 校验写入独立隐藏暂存目录（Android `.import-<uuid>` `ImportImages`、iOS `NuwaImport-<UUID>` `ArchiveImportStaging`、HarmonyOS `NativeRestoreJournal` 28 位事务前缀、Web `filesStaging` 对象仓），强制拦截 Zip-Slip（`..`、盘符、前导 `/`、NUL、软链）与单条目解压炸弹（160~180 MiB 硬上限）；仅在 SQLite / IndexedDB 主事务校验通过时原子提升发布，事务失败仅回滚本次新发布文件，绝不覆盖或误删既有同名附件。
5. **系统分享扩展与外部打开（Confused-Deputy 防御）**：
   - **Android (`IncomingDocuments.kt`)**：导出 Activity 接收外部 `ACTION_SEND` / `ACTION_VIEW` `content://` URI 时，强制拦截指向应用自身 UID、自身 `FileProvider` 或含 `@` authority 的伪造 URI（防止恶意应用诱导 Nuwa 读取自身私有数据库或密钥文件并回显至聊天），同时剥离文件名中的 Unicode BiDi 方向覆盖欺骗字符。
   - **iOS (`ShareViewController.swift` -> `NuwaShareGroup.swift`)**：运行在 ~120MB Jetsam 严苛上限内的独立扩展进程优先走磁盘文件流拷贝；对普通照片用 `ImageIO` 流式缩至 `<= 3072px` JPEG，但**刻意跳过 PNG 格式与长宽比 `>= 2.5` 的长截图**（保护酒馆 PNG 角色卡内嵌的 `tEXt`/`zTXt` 元数据块不被重编码抹除，并保留长截图文字清晰度）；`> 64 KB` 分享文本自动溢写为 `.txt` 文件，通过 App Group `ShareInbox/<36位UUID>/handoff.json`（上限 `<= 2 MiB`，禁软链与重名）唤起主应用消费。
   - **HarmonyOS (`NativeHarmonyShare.ets` + `NativeShareInbox.ets`)**：拒绝自身 Bundle URI 与裸路径，在用户点击弹窗确认前执行**零附件字节读取**；仅允许进程内显式登记的活跃 Knock（碰一碰 `nuwa-knock-inbox/<uuid>`）与协同文件绕过外部包校验，`lstat` 跳过软链并自动清扫超过 1 小时的陈旧暂存箱。

### 2.2 分渠道大小限额、前 16B 魔数校验与 EXIF / 4096px 归一化

#### 2.2.1 分渠道与文件用途字节限额表

| 附件类别与 Files API `purpose` | DeepSeek / 常规自定义渠道上限 | RankAI 官方渠道（`https://api.rankai.rankchord.com`）上限 | 特殊内联通道上限 |
| :--- | :--- | :--- | :--- |
| **原始图像**（选取入库上限） | `64 MiB`（OpenAI `purpose: "user_data"`，Anthropic 免 `purpose` 或随端点） | 选取上限 `64 MiB`，**上传/视觉展开前归一化后硬上限 `20 MiB`**（`VISION_IMAGE_BYTES`） | OpenAI `image_url` 内联单图 `<= 20 MiB`（超限自动二次缩至 `1600px` JPEG） |
| **版式富文档**（`pdf/doc/docx/ppt/pptx`，`purpose: "rich_layout_recognition"`） | `64 MiB` | `50 MiB`（`RANKAI_FILE_BYTES`） | Gemini 原生二进制 `inlineData`（PDF/音频/视频 + 图片共享整请求 `<= 18 MiB`） |
| **普通数据/代码/文本**（`purpose: "user_data"`） | `32 MiB` | `50 MiB` | 无 Files API 渠道纯文本内联 `<attached_file>` 单文件 `<= 200 KiB`（且严禁含 `0x00` NUL 字节） |

- **流式有界读取与源并发篡改检测**：拷贝外部流时统一采用 `limit + 1` 字节前瞻有界拷贝（`AttachmentPolicy.copyBounded`）；HarmonyOS `copyOriginal` 在读完 `stat.size` 字节后额外试读 `1` 字节，一旦返回非 EOF 立即报错 `"附件内容在复制期间发生变化"` 并销毁临时文件。

#### 2.2.2 魔数嗅探、像素炸弹防御与 EXIF / 4096px 图像转码
1. **前 16 字节魔数嗅探**：不盲信文件扩展名，直接检验文件头识别 `JPEG` (`FF D8 FF`)、`PNG` (`89 50 4E 47...`)、`GIF87a/89a`、`RIFF....WEBP`、`BM` (BMP)、`II*\0` / `MM\0*` (TIFF) 及 `....ftyp(avif|avis)` (AVIF)。
2. **解码前几何尺寸护栏与 AVIF 软解回退**：
   - HarmonyOS `attachmentRasterMime` 直接从二进制帧头解析宽高：UI 预览限制单边 `<= 8192px` 且总像素 `<= 16 MP`；上传转码限制单边 `<= 65536px` 且目标总像素 `<= 32 MP`，并通过全局单槽队列 `imageConversionQueue` **严格串行解码**（每次只允许一张 RGBA 位图驻留内存，转换完立即 `release()`）。
   - 针对部分鸿蒙设备可读取 AVIF 头部但缺失硬件像素解码器的情况，`fileAttachmentRasterMime` 先试解 `1x1` 像素探针，失败时自动回退至本地 C++ N-API `AvifDecoder.cpp` 生成 `.avif-preview.png` 侧车文件。
3. **EXIF 1..8 方向校正与 `<= 4096px` 归一化**：
   - 若图片已属于标准 Web 四格式（`image/jpeg`、`image/png`、`image/gif`、`image/webp`）、宽高均 `<= 4096px` 且未超出 RankAI `20 MiB` 视觉上限，则**零损保留原始字节**直接入库/上传（保护透明通道与 GIF 动图）。
   - 否则（如 iOS `HEIC/HEIF`、BMP/TIFF/AVIF、长边 `> 4096px` 高清原图、或 RankAI `> 20 MiB` 大图），读取 EXIF / TIFF `Orientation`（完整支持 `1..8` 全部顺时针旋转 `90°/180°/270°` 与水平/垂直镜像翻转矩阵，并检测系统解码器是否已自动交换宽高以防二次旋转），等比缩放至长边 `<= 4096px`，输出 `quality = 0.90 ~ 0.92` 的正向 JPEG。

### 2.3 私有沙箱原子落盘与跨分支引用计数清理（GC）

- **崩溃安全原子落盘**：原生三端均将附件存入应用私有目录（Android `files/nuwa_attachments`、iOS `Application Support/Nuwa/files`、HarmonyOS `filesDir/nuwa-attachments`），遵循**写同目录 `.tmp` -> `fsync` (`fd.sync()`) -> 原子 `rename`** 协议（启动时自动清扫超过 10 分钟的孤儿 `.tmp` / `.upload`）；Web 端在同一 IndexedDB `readwrite` 事务内写入带 `revision` 的 `files` 对象仓并更新 `sessionSummaries.fileIds` 多值索引（Android WebView 壳同步双写原生 Vault）。
- **多分支与草稿感知的引用计数回收**：
  - 在支持 `< 1/2 >` 消息分支树与整会话克隆（`cloneSessionAsBranch`）的架构下，**同一附件文件可能同时被隐藏兄弟分支、派生会话以及输入框未发送草稿引用**。因此编辑消息、重新生成或删除单个分支节点时从不物理删除磁盘文件。
  - **删除会话时的跨库安全 GC**：
    - **Android**：主库删会话同事务向 `HistoryCleanup` 登记并标记 `HistoryMediaIndex.retire`；后台 `HistoryMediaMaintenance` 仅在 `SessionPersistenceCoordinator` 无待写/失败写任务、全库 `media_refs` 回填完毕、所有存活会话（含全部分支 JSON）均无引用且不在活跃草稿保护集中时才物理删盘（任一会话 JSON 损坏则置 `Step.BLOCKED` 宁留勿删）。
    - **iOS**：主库 `BEGIN IMMEDIATE` 同事务写 `history_cleanup` 表 -> `retryHistoryCleanup` 扫描全库无损坏并合并 `DraftStore` 存活草稿保护集 `preserving` -> `HistoryCleanup.removeFiles`（仅删一级 `.typeRegular` 常规文件，绝不跟随软链）。
    - **Web**：`deleteSession` 在同一 IDB 写事务内反查 `sessionSummaries` 的 `fileIds` 多值索引，仅当剩余引用计数归零时才从 `files` 表移除原件 Blob，并写入 `vaultDeletes` 墓碑直至原生层确认删除。

### 2.4 `/files` 远端上传、`serverIdScope` 跨账号隔离与内联回退

1. **3 路并发预上传与 Multipart 字段顺序契约**：
   - 用户选入附件后（若当前渠道支持 Files API）立即进入最大 **3 并发**（`MAX_ACTIVE_UPLOADS = 3`）的后台预上传队列；同一附件对同一目标渠道的重复 `upload` 调用自动单飞复用在途 Promise。
   - **协议细节**：DeepSeek 与 OpenAI 兼容 `/files` 接口要求 `multipart/form-data` 中 **`purpose` 字段必须排在二进制 `file` 字段之前**；而官方 `https://api.anthropic.com/v1/files` **禁止传 `purpose` 字段**且必须携带 `anthropic-beta: files-api-2025-04-14`。大体积 Multipart 请求在 iOS/Android/HarmonyOS 均直接流式读取磁盘文件路径，绝不在内存中拼接数十 MB 的完整请求体字节数组。
2. **`serverIdScope` / `attachmentBinding` 跨账号与跨网关强隔离**：
   - 远端返回的 `file_id`（`serverId`）绝不能裸用！四端在保存 `serverId` 时强制绑定签发时刻的渠道作用域指纹：
     - Android (`FileReferenceScope.providerScope`)、iOS (`providerScope`)、Web (`getActiveFileProviderScope`)：计算 `<protocol>:<normalizedOrigin>:<fnv1a32(secret)>`（Web 附带检查 `expiresAt` 过期时间戳）；
     - HarmonyOS：绑定每次切换账号、修改 BaseURL 或更换密钥时强制重新生成的随机 UUID `attachmentBinding`（`file.serverBinding === reply.attachmentBinding`）。
   - **安全价值**：一旦用户从 RankAI 免费通道切换到 DeepSeek 账号或第三方中转站，历史消息上的旧 `file-rk-...` 立即被识别为跨作用域失效，自动跳过旧 ID 并从本地私有沙箱读取原件重新上传或转内联——既彻底根除了 `HTTP 422 invalid file_id` 跨渠道报错，也杜绝了将私有文件 ID 泄露给第三方代理。
3. **无 Files API 端点的三级自适应内联回退（Inline Fallback）**：
   - **OpenAI 文件块风格自适应探测**：当第三方 OpenAI 网关支持 `/v1/files` 上传，但在 `/chat/completions` 阶段报 400/422 拒绝文件内容块时，客户端在未吐字前自动从 DeepSeek 扁平格式 `{"type": "file", "file_id": "..."}`（`deepseek-flat`）切换为 OpenAI 标准嵌套格式 `{"type": "file", "file": {"file_id": "..."}}`（`openai-nested`）重试一次并按端点缓存成功风格。
   - **无上传能力回退（`unsupported` 带 2~10 分钟 TTL 负向缓存）**：若 `/v1/files` 返回 `404/405/501` 或两种 `file` 块均被拒：
     - **图片**：本地经 EXIF/缩放处理（`<= 20 MiB`）后编码为 `{ "type": "image_url", "image_url": { "url": "data:image/jpeg;base64,..." } }`；
     - **纯文本与代码文件**：凡扩展名在代码/配置/文本白名单内、体积 `<= 200 KiB` 且全文件不含 `0x00` 二进制 NUL 字节，自动以 UTF-8 解码包裹为 `<attached_file name="safe_name">\n...\n</attached_file>` 拼入当轮用户文本（记忆压缩阶段还支持对 `<= 12 MiB` `.docx` 解压 `word/document.xml` 提取纯文本及大文本前 70% + 后 30% 首尾窗口切片）；
     - **Google Gemini 原生协议**：默认全程走内联通道，除图片与上述纯文本外，对 `<= 18 MiB` 的 `application/pdf`、`audio/*`、`video/*` 原生编码为 `{ "inlineData": { "mimeType": "...", "data": "<base64>" } }`；
     - **无法内联的二进制文档**：若位于**当轮提问**，立即阻断发包、恢复草稿并提示切换支持 Files API 的渠道；若位于**历史轮次**，安全降级跳过并在整轮无文本时填入 `[附件: 文件名]` 占位，保证后续多轮对话不断链。

### 2.5 逆向多模态预算分配（含低内存设备 `8 / 12 / 16` 分档）

在动辄数百轮的图文创作或代码排障长会话中，若按时间正序编码附件，不仅早期无关旧图会挤占配额导致用户本轮刚发的新图被裁，还会在低内存手机上因同时编码数十张 Base64 大图直接触发 OOM 闪退。四端统一实施**“当轮保底优先 -> 投影历史从新到旧逆向扣减”**的两遍预算分配策略：

| 预算维度 | Android Native | iOS Native | HarmonyOS Native | Web (`chat-demo`) |
| :--- | :--- | :--- | :--- | :--- |
| **Files API 引用总图片上限** | 默认 `600` 张（`DEFAULT_REQUEST_IMAGE_CAP`），随服务端 `Too many images: max N` 动态收敛 | 默认 `600` 张，随 `tooManyImagesLimit` 动态收敛 | 默认 `600` 张（`MAX_NATIVE_REQUEST_IMAGES`），随 `maxImagesLimit` 动态收敛 | 默认 `600` 张（`MAX_REQUEST_IMAGES`），随 `parseTooManyImagesLimit` 动态收敛 |
| **内联 Base64 图片张数上限** | **`16` 张** | 按 `ChatMemoryBudget` 设备物理内存分档：<br>• `< 5 GiB` RAM 受限设备：**`8` 张**<br>• 中端设备：**`12` 张**<br>• 高配设备：**`16` 张** | **`16` 张**（配合单槽串行图像转码队列防解码峰值叠加） | **`16` 张**（`MAX_OPENAI_INLINE_IMAGES`） |
| **内联字节 / 字符总预算与防 OOM 溢写** | • 内联图片字节预算：JVM `maxMemory / 8`，钳制在 **`20..64 MiB`**<br>• Gemini 二进制总预算：**`18 MiB`**<br>• 内联文本总预算：**`320,000` 字符** | • Gemini `inlineData` 共享预算：**`18 MiB`**<br>• 序列化后 JSON 请求体 **`> 512 KB`** 自动溢写磁盘临时文件以 `httpBodyStream` 流式发送 | • 二进制 DataURL 总预算：**`24 MiB`**（Gemini 单文件 `<= 18 MiB`）<br>• 内联文本总预算：**`1,500,000` 字节（1.5 MB）** | • Gemini `inlineData` 共享预算：**`18 MiB`**（`MAX_GEMINI_INLINE_FILE_BYTES`）<br>• OpenAI 单张内联图：**`<= 20 MiB`** |
| **当轮超限 vs 历史超限行为** | 当轮缺编抛 `MissingCurrentAttachments` 保草稿；历史超限省略（空轮补 `'[图片]'`） | 当轮抛 `AttachmentDeliveryError` 保草稿；历史超限省略并计入 `omittedHistoryFiles` | 当轮 `canSendNativeFileRef` 校验失败报错回填草稿；历史超限省略（空轮补 `'[图片]'`）并重算压缩块脚注 | 当轮抛 `AttachmentDeliveryError` 回填草稿；历史超限省略（空轮补 `'[图片]'` 或 `[附件: 名]`）并记录 `omittedHistoryFiles` |

### 2.6 `HistoryImageRejection` 服务端 400 历史坏图定位剥离与失效 `file_id` 自愈

#### 2.6.1 服务端 400/422 历史坏图零猜测坐标剥离（`HistoryImageRejection` / `RequestAttachments` / `NativeWireImages`）
- **问题根源**：长会话中某张早期历史图片可能因特殊色彩配置、损坏帧或服务端模型升级，在发包时触发 HTTP `400` / `422`，例如：
  `messages.14.content.0: unsupported image` 或 Gemini `contents.9.parts.1: image is too large to process`。
  由于发包前经过了 `system` 提示注入、`latest_reminder` 穿插、压缩跨度折叠、Gemini 相邻同角色合并以及 600 张图片配额裁剪，**线级报文坐标 `(messageIndex, blockIndex)` 与本地会话消息树下标完全不同步**！任何靠加减 `latest_reminder` 条数去“猜下标”的做法都会极易误删正常图片甚至删错当轮图片。
- **零猜测对象引用/线级坐标登记机制**：
  1. 在全部过滤、同角色合并与配额裁剪完成后的**最终待发消息数组**上，序列化器将每个图片内容块的对象引用与其逻辑来源标识 `occurrence = (section: current|history|compaction, ownerMessageId, slotIndex, fileId)` 绑定登记到带外追踪器（Android `RequestAttachments`、iOS `HistoryImageRejection`、HarmonyOS `NativeWireImages.capture`、Web `resolveBadHistoryImageIds` `message.content.indexOf(block)`），捕获后立即释放临时块对象引用。
  2. **四重安全校验门禁**：
     - **流前门禁**：`receivedEvent / receivedContent == false`（尚未收到任何 SSE 事件帧），且状态码为 `400` / `422`（Web 含 `413`）；
     - **唯一路径门禁**：错误响应体未超长截断（Android `<= 64 KiB`、HarmonyOS `<= 8 KiB`），且报文中**精确只出现 1 处** `messages.<i>.content.<j>`（或 `contents.<i>.parts.<j>`）路径，同时该 `occurrence` 在本次请求中仅出现 1 次（出现多路径或重复引用歧义时一律放弃自动剥离，绝不盲删首图）；
     - **当轮图片保护门禁**：若反查发现该坐标属于**当轮用户提问（`current / isCurrentTurn`）**，立即停止重试、恢复用户草稿并明确提示“当前图片格式不受支持或过大”；
     - **定点剥离不回填门禁**：若确认属于历史轮次或压缩携带图片，将其加入单次请求级集合 `rejectedImages`（上限 `60` 次防死循环），**在 `limitRequestImages` 配额裁剪之后**执行定点剔除——**严禁因剔除了一张近期坏图而把原本已被配额裁掉的更早历史图片重新挤入请求体**（保护 Prefix Cache 稳定并防止引发新一轮未知旧图报错）；若某历史用户轮次剔除该图后既无剩余附件也无文字，自动回填 `'[图片]'` 文本占位保持 `user <-> assistant` 严格交替，随后透明重发请求自愈对话。

#### 2.6.2 远端过期/失效 `file_id` 精准解绑与重传自愈
- 当服务端在吐字前返回 `400/404/410/422` 且匹配文件失效特征（`file_id does not exist` / `file data not found` / `invalid file_id`）时：
  1. 仅从**本次实际发出的线级消息块集合** `sentFileIds` 中提取报错点名的 `file-*` ID（未点名具体 ID 时取本次实际发出的全部 `file_id`，绝不扫描未发送的停用分支）；
  2. 核验本地原件仍可读且当前渠道作用域未变，解绑这些附件的旧 `serverId`，按指数退避（`1s -> 2s`，最多 **2 次**重试）重新上传 `/files` 获取新 `serverId`；
  3. **防空转死循环断言（`TurnTransport.fullyRefreshed` / `onRequest` 核验）**：在实际发出重试 POST 前，校验新组装的请求体确实已将此前报错的目标失效 `file_id` 替换掉；若补传未能替换任何失效引用，立即终止发包并原样抛出初始错误。

---

## 3. 四端核心实现 `文件:函数` 精确对照总表

| 生命周期环节 | Android Native (`com.rankchord.nuwa.nativeapp.*`) | iOS Native (`ios/Nuwa/*` & `NuwaShareExtension/*`) | HarmonyOS Native (`harmony/entry/src/main/ets/*`) | Web (`chat-demo/src/*`) |
| :--- | :--- | :--- | :--- | :--- |
| **系统分享 / 外部 URI 安全门禁** | `service/IncomingDocuments.kt:accepts`, `describe`<br>`MainActivity.kt:handleIncomingIntent` | `NuwaShareExtension/ShareViewController.swift:extractProviders`, `downsampleSharedImageIfNeeded`<br>`Shared/NuwaShareGroup.swift:handoff` | `native/NativeHarmonyShare.ets`<br>`native/NativeShareInbox.ets:newKnockInbox`, `incomingFileUri`, `pruneShareInboxes` | `app/App.tsx` (全局拖拽)<br>`services/chat/fileDrop.ts:isArchiveDrag` |
| **内嵌相机与相册选取** | `ui/components/InlineCameraTray.kt`<br>`service/ThumbnailSampling.kt:thumbnailSampleSize`<br>`viewmodel/DraftReads.kt` | `Views/InlineCameraTrayView.swift`<br>`Services/CameraCapture.swift:CameraSendIntent`<br>`Services/RecentPhotosStore.swift`<br>`Design/IOS15Compatibility.swift:NuwaLegacyPhotoPicker` | `native/NativeInlineCamera.ets`<br>`native/NativeCameraCapture.ets`<br>`native/NativeAttachmentClipboard.ets` | `services/chat/drafts.ts:addDraftFiles`, `readDraftPhoto`<br>`services/nativeBridge.ts` |
| **分渠道大小限额与魔数/EXIF/4096px 归一化** | `service/AttachmentPolicy.kt:selectionLimit`, `validateUpload`, `copyBounded`<br>`service/ImageOrientation.kt:applyExifOrientation`<br>`service/AttachmentStore.kt:normalizeImageBytes` | `Services/AttachmentPolicy.swift`<br>`Services/AttachmentStore.swift:normalizeImageForUpload`<br>`Services/ThumbnailBatch.swift` | `native/NativeChatAttachments.ets:attachmentRasterMime`, `validateNativeAttachmentBytes`, `uploadOrientation`, `orientUploadPixels`, `convertImage`<br>`native/NativeAvifPreview.ets` | `services/uploadExts.ts`<br>`services/attachments.ts:validateFiles`, `normalizeImageForUpload` |
| **沙箱原子落盘与跨分支引用计数 GC** | `service/AttachmentStore.kt:importFromUri`, `saveBytes`<br>`data/HistoryMediaIndex.kt:advance`, `retire`<br>`data/HistoryMediaMaintenance.kt:recover`<br>`viewmodel/MediaCleanupQueue.kt` | `Services/AttachmentStore.swift`<br>`Services/HistoryCleanup.swift:removeFiles`<br>`Services/ArchiveImportStaging.swift:withJournaledFiles` | `native/NativeChatAttachments.ets:copyOriginal`, `storeOriginal`, `pruneStaleTemps`<br>`native/NativeHistoryDeletion.ets`<br>`native/NativeRestoreJournal.ets` | `services/chat/db.ts:saveFiles`, `loadFile`, `deleteSession` (`fileIds` 多值索引)<br>`services/chat/drafts.ts` (`revokeObjectURL`) |
| **`/files` 并发上传与 `serverIdScope` 隔离** | `network/FileReferenceScope.kt:providerScope`, `isServerIdUsable`<br>`network/AiStreamClient.kt:uploadFile`<br>`viewmodel/DraftUploads.kt` | `Services/AIClient+AttachmentDelivery.swift:uploadStoredFile`, `prepareDraft`<br>`Services/DraftStore.swift`<br>`Services/AttachmentPolicy.swift:AttachmentUploadKey` | `native/NativeChatAttachments.ets:upload`, `uploadSelected`, `filesEndpoint`<br>`pages/NativeChat.ets:prepareReplyFile` (`attachmentBinding`) | `services/api/openaiFiles.ts:getActiveFileProviderScope`, `isServerIdUsableForCurrentScope`<br>`services/attachments.ts:uploadAttachment`<br>`services/chat/attachmentDelivery.ts:prepareFiles` |
| **Base64 / 文本 / `.docx` 内联回退** | `service/DraftAttachmentCheck.kt:checkFiles`<br>`service/AttachmentStore.kt:readImageAsDataUrl`, `readInlineTextFile`, `extractDocxPlainText`<br>`service/DocumentExcerpt.kt:fit`, `read` | `Services/AIClient+AttachmentDelivery.swift:validateCurrentTurn`, `buildOpenAIUserTurn`, `buildGeminiUserParts`<br>`Services/AttachmentStore.swift:readTextForCompaction` | `native/NativeChatAttachments.ets:encodeImageDataUrl`, `encodeBinaryDataUrl`, `readInlineText`, `readNativeDocumentText`<br>`pages/NativeChat.ets:prepareOpenAIInlineFallbacks` | `services/api/openaiFiles.ts:canInlineTextFile`, `readInlineTextFile`<br>`services/chat/providerMessages.ts:buildOpenAIRequestMessages`, `buildGeminiRequestMessages`<br>`services/chat/compactionAttachments.ts` |
| **逆向预算分配与 400 历史坏图剥离 / `file_id` 自愈** | `network/AiStreamClient.kt` (reverse budget)<br>`network/RequestAttachments.kt:rejectedSource`<br>`network/RequestFallbacks.kt:advance`<br>`network/TurnTransport.kt:collect`, `fullyRefreshed` | `NuwaApp.swift:ChatMemoryBudget` (8/12/16)<br>`Services/AIClient.swift`<br>`Services/HistoryImageRejection.swift:resolve`<br>`Services/ChatStore.swift:refreshSentFiles` | `native/NativeChatClient.ets:limitNativeRequestImages`<br>`native/NativeWireImages.ets:NativeWireImages.rejection`, `omitRejectedNativeHistoryImages`<br>`pages/NativeChat.ets:requestReply`, `invalidateReplyFiles` | `services/chat/requestPolicy.ts:limitRequestImages`, `parseUnsupportedImageError`, `stripRejectedImages`<br>`services/chat/requestFiles.ts:resolveBadHistoryImageIds`, `assertCurrentFileBlocks`<br>`services/chat/attachmentDelivery.ts:reuploadInvalidatedFiles` |

---

## 4. 边界异常与已发现流程风险清单

| 风险等级 | 涉及平台与精确位置 | 边界条件与底层缺陷机制 | 实际影响与收敛建议 |
| :---: | :--- | :--- | :--- |
| **Medium-High** | **Android**<br>`ui/components/ChatComposer.kt:195, 227-232, 244-255` | 用户在内嵌相机托盘拍照并直接点击发送时，`commitCapturedPhoto(..., autoSend = true)` 将 `autoSendExpectedCount` 置为 `attachments.size + 1`（未绑定 `activeSessionId`）。若此时草稿已满 10 个在途上限被 `DraftReads.reserve` 拒绝返回 `null`（未生成 `FAILED` 附件芯片），`autoSendExpectedCount` 将一直保持武装状态。 | 用户随后切换到另一条原本已挂有 `>= expected` 个附件的草稿会话，或稍后再从相册选入一张普通图片时，会未经确认立即误触发 `onSend()` 自动发出消息。需绑定会话 ID 并在预约失败时立即清零 `autoSendExpectedCount`。 |
| **Medium** | **Web & iOS vs Android & HarmonyOS 协议覆盖不对称**<br>Web `streamReply.ts:683-687`<br>iOS `Services/HistoryImageRejection.swift` (仅接 `streamAnthropic`)<br>对比 HarmonyOS `NativeWireImages.ets:106-107` & Android `RequestAttachments.kt` | Android 与 HarmonyOS 的线级图片坐标追踪器完整覆盖了 **Anthropic、OpenAI（`messages.i.content.j`）与 Gemini（`contents.i.parts.j`）** 三大协议；而 Web 与 iOS 目前仅在 `protocol === 'anthropic'` 分支启用了历史坏图坐标反查与自动剥离。 | 在 Web 或 iOS 端使用 OpenAI 兼容网关（含 `rankai-free`）或 Gemini 协议时，若长历史中混入单张被上游拒收的损坏旧图，无法自动剥离自愈，只能手动新建会话或压缩屏蔽。 |
| **Medium** | **四端无 Files API 渠道 `.docx` 内联缺口 & Android 误导提示**<br>Android `DraftAttachmentCheck.kt:42-55`, `AttachmentStore.kt:316-329`<br>HarmonyOS `NativeChatAttachments.ets:1004`<br>Web `openaiFiles.ts:readInlineTextFile` | 四端均已为记忆压缩实现了本地 `.docx` `word/document.xml` 纯文本提取器，但在无 `/v1/files` 的 OpenAI 兼容端点发送聊天附件时，`readInlineTextFile` 均未接入 `.docx` 提取；且 Android `DraftAttachmentCheck.kt:51` 对 `> 200 KiB` 的二进制 PDF/DOCX 优先命中体积分支抛出 `"当前渠道无法完整内联该文档，请拆分后发送"`。 | 用户按提示把 PDF/DOCX 拆分到 `< 200 KiB` 后再次发送，仍会在下一行因二进制 NUL 校验立即失败。应将 `.docx` XML 文本提取复用到聊天内联回退路径，并对不支持内联的二进制格式直接提示切换协议而非“拆分发送”。 |
| **Medium** | **Android**<br>`service/AttachmentStore.kt:633-666` (`extractDocxPlainText`) | 解压 `.docx` 读取 `word/document.xml` 时，先按 `MAX_DOCX_XML_BYTES`（`512 KiB`）截断原始 XML 字节流再剥离 XML 标签，且未记录底层 `ZipInputStream` 是否仍有剩余未读字节。由于富格式 Word XML 约 85%~90% 为样式标签，1.5 MB 的 `word/document.xml` 在 512 KiB 处截断后剥出的纯文本往往不足 `6,000` 字上限。 | 下游 `DocumentExcerpt.fit(text, 6000)` 误以为全文已读完，既丢失了文档后半部分正文，又未附加 `...[已截断]` 警示标记。应流式边读边剥标签，或在达到 512 KiB XML 上限且流未结束时强制追加截断标记。 |
| **Medium** | **iOS**<br>`Services/AttachmentStore.swift:466-488` (`readTextForCompaction`) | 对 `> byteCap`（`24~64 KB`）的大文本附件提取首尾窗口时，直接按原始字节偏移硬切 `headData` / `tailData` 并使用宽松解码 `String(decoding:as: UTF8.self)`（对比 `<= byteCap` 小文件使用了严格 `String(data:encoding: .utf8)`，且 Android `DocumentExcerpt.kt` 支持 UTF-8/UTF-16/GBK 严格解码与代理对边界修正）。 | 1. 字节切分点劈开 3 字节中文字符时在窗口衔接处必产生 `\uFFFD` 替换符；<br>2. 若用户上传了 `> 64 KB` 的 GBK 编码日志或 `.csv`，宽松 UTF-8 解码不会返回 `nil` 跳过，而是产出数千个乱码字符拼入记忆压缩 Prompt。 |
| **Medium** | **Android**<br>`ui/components/InlineCameraTray.kt:521-552` | 快门拍照先向 `cacheDir/inline_camera/raw_<timestamp>.jpg` 写出全尺寸传感器原图，在 CameraX `onImageSaved` 回调内通过 Composable 的 `rememberCoroutineScope().launch` 执行降采样与 `finally { tempFile.delete() }`。 | 若用户在按下快门后的 150~400ms 硬件成像窗口期内按返回或收起相机托盘，Composable 作用域已被取消，`scope.launch` 块不执行且应用启动无 `inline_camera` 清扫器，导致数 MB 的原始传感器 JPEG 永久残留在 `cacheDir`。 |
| **Medium** | **iOS**<br>`Services/ChatStore.swift:3542-3600`<br>`NuwaShareExtension/ShareViewController.swift:194-201, 354-365` | 1. `consumeAppGroupShare` 进入导入前无条件 `consumedShareTokens.insert(token)`；若导入抛错虽保留了磁盘 `ShareInbox/<token>` 目录，但从未将该 `token` 移出内存集合，进程存活期间切前后台永远跳过重试，1 小时后被 TTL 清扫直接物理删除。<br>2. 分享扩展遇到 `> 64 MiB` 超限文件时未区分“体积超限”与“UTI 不匹配”，在回退 UTI 链上重复跨进程拷贝最多 4 次；且 `> 64 KB` 大文本溢写文件名未走 `makeUniqueFileName` 去重。 | 分享导入偶发失败时需杀进程重开才能恢复，否则 1 小时后静默丢失；分享超大文件在 120MB 内存限制的扩展进程中产生最高 4 倍冗余磁盘 I/O。 |
| **Low-Medium** | **iOS**<br>`Services/CharacterStudioStore.swift:684-700`<br>**Android**<br>`service/AttachmentStore.kt:152, 188` | 1. iOS 导入高清 PNG 角色卡提取立绘头像时，`saveAvatarImageData` 使用 `UIImage(data:)` 全分辨率 RGBA 解码而非 `ImageIO` 流式缩略图下采样（4000x6000 原图瞬时产生 ~96MB 位图峰值）。<br>2. Android `stageArchiveImage` 默认回退 MIME 传了 `"image/jpeg"`，导致本地完整备份 ZIP 中无扩展名的非图片文件（如 `Dockerfile`、`Makefile`）恢复落盘时被加上 `.jpg` 后缀。 | iOS 4GB RAM 设备导入超清酒馆 PNG 原图时存在瞬时内存尖峰；Android 无扩展名文本附件归档恢复后本地后缀名失真（不影响原始显示名 `file.name`）。 |
