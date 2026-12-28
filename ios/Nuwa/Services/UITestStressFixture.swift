import Foundation
import UIKit

/// 模块职责：为自动化 XCUITest / Firebase Test Lab 极限压力测试生成真实的 50,000 会话数据集（含 1,200 轮 + 500 张独立高清 JPEG + 240 份文档的超长主会话）、按需归档会话物化器及离线确定性流式输出分块。
/// 调用链与依赖：仅当进程启动参数包含 `-NUWA_UI_TEST_STRESS` 时由 `ChatStore`、`SettingsStore` 等测试分支调用；依赖 `AttachmentStore`、`ChatSession`、`ChatMessage`、`CompactionSpan` 与 `UIKit` 离屏图像渲染器。
/// 核心约束：
/// 1. 生产环境零激活：普通用户启动无 `-NUWA_UI_TEST_STRESS` 参数，`isStressTestEnabled` 恒为 `false`。
/// 2. 真实内存与缓存淘汰压力：生成的 650 张测试图片在磁盘上各自拥有独立文件名与末尾唯一字节标记，确保 `AttachmentStore.thumbnailCache`、`CGImageSource` 与大图灯箱承受真实的解码与 LRU 淘汰压力，并在同沙盒重启间复用磁盘文件以加速后续用例启动。
enum NuwaUITestMode {
    static let stressLaunchArgument = "-NUWA_UI_TEST_STRESS"
    static let primaryMegaSessionTurns = 1200
    static let secondaryMegaSessionTurns = 600
    static let totalSessionCount = 50_000
    static let primaryDistinctImageCount = 500
    static let primaryDocumentFileCount = 240
    static let secondaryDistinctImageCount = 150
    static let secondaryDocumentFileCount = 80

    static var isStressTestEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains(stressLaunchArgument)
    }

    /// Creates `count` genuinely DISTINCT on-disk high-res (`1600×1200`) JPEG attachments with unique
    /// `localFileName`s so `AttachmentStore.thumbnailCache`, `CGImageSource`, and `ImageLightboxOverlay`
    /// face authentic 400–650+ image cache eviction & decode pressure (never cheating via shared keys).
    /// Reuses existing files across test restarts inside the same app sandbox so subsequent tests boot fast.
    private static func ensureStressImageAttachments(count: Int) -> [FileAttachment] {
        let dir = AttachmentStore.filesDirectory
        var attachments: [FileAttachment] = []
        attachments.reserveCapacity(count)

        let firstName = "stress_img_0001.jpg"
        let lastName = String(format: "stress_img_%04d.jpg", count)
        let alreadySeeded = FileManager.default.fileExists(atPath: dir.appendingPathComponent(firstName).path)
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent(lastName).path)

        if alreadySeeded {
            for idx in 1...count {
                let fileName = String(format: "stress_img_%04d.jpg", idx)
                let url = dir.appendingPathComponent(fileName)
                let size = ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 65_536
                attachments.append(
                    FileAttachment(
                        id: "stress-img-\(idx)",
                        name: "scene_photo_\(idx).jpg",
                        size: size,
                        isImage: true,
                        mimeType: "image/jpeg",
                        localFileName: fileName
                    )
                )
            }
            return attachments
        }

        // Render 16 distinct 1600x1200 JPEG visual templates once (~150ms), then materialize `count`
        // unique files on disk (with unique JPEG trailing comment bytes so every file & cache entry is distinct).
        let palettes: [(UIColor, UIColor, UIColor)] = [
            (UIColor(red: 0.11, green: 0.24, blue: 0.58, alpha: 1), UIColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1), .white),
            (UIColor(red: 0.16, green: 0.19, blue: 0.26, alpha: 1), UIColor(red: 0.95, green: 0.62, blue: 0.24, alpha: 1), .yellow),
            (UIColor(red: 0.08, green: 0.42, blue: 0.36, alpha: 1), UIColor(red: 0.48, green: 0.88, blue: 0.72, alpha: 1), .white),
            (UIColor(red: 0.36, green: 0.15, blue: 0.50, alpha: 1), UIColor(red: 0.92, green: 0.44, blue: 0.68, alpha: 1), .white),
            (UIColor(red: 0.52, green: 0.18, blue: 0.16, alpha: 1), UIColor(red: 0.96, green: 0.76, blue: 0.40, alpha: 1), .white),
            (UIColor(red: 0.14, green: 0.34, blue: 0.22, alpha: 1), UIColor(red: 0.66, green: 0.86, blue: 0.34, alpha: 1), .white),
            (UIColor(red: 0.18, green: 0.22, blue: 0.42, alpha: 1), UIColor(red: 0.54, green: 0.62, blue: 0.98, alpha: 1), .cyan),
            (UIColor(red: 0.28, green: 0.20, blue: 0.14, alpha: 1), UIColor(red: 0.86, green: 0.68, blue: 0.48, alpha: 1), .white),
        ]

        var masterJPEGs: [Data] = []
        masterJPEGs.reserveCapacity(16)
        for t in 0..<16 {
            let jpeg: Data? = autoreleasepool {
                let size = CGSize(width: 1600, height: 1200)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1.0
                format.opaque = true
                let renderer = UIGraphicsImageRenderer(size: size, format: format)
                let img = renderer.image { ctx in
                    let (c1, c2, c3) = palettes[t % palettes.count]
                    c1.setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                    c2.setFill()
                    let step = 160 + (t % 4) * 20
                    for row in 0..<(1200 / step + 1) {
                        for col in 0..<(1600 / step + 1) where (row + col + t) % 2 == 0 {
                            ctx.fill(CGRect(x: col * step, y: row * step, width: step - 14, height: step - 14))
                        }
                    }
                    c3.withAlphaComponent(0.88).setFill()
                    ctx.fill(CGRect(x: 120, y: 460 + (t % 3) * 40, width: 1360, height: 180))
                }
                return img.jpegData(compressionQuality: 0.72)
            }
            if let jpeg, !jpeg.isEmpty {
                masterJPEGs.append(jpeg)
            }
        }
        guard !masterJPEGs.isEmpty else { return [] }

        for idx in 1...count {
            let fileName = String(format: "stress_img_%04d.jpg", idx)
            let targetURL = dir.appendingPathComponent(fileName)
            var bytes = masterJPEGs[(idx - 1) % masterJPEGs.count]
            // Append unique marker comment after EOI so each on-disk JPEG is distinct in size & content.
            bytes.append(contentsOf: "NUWA_STRESS_\(idx)".utf8)
            try? bytes.write(to: targetURL, options: [.atomic])
            attachments.append(
                FileAttachment(
                    id: "stress-img-\(idx)",
                    name: "scene_photo_\(idx).jpg",
                    size: bytes.count,
                    isImage: true,
                    mimeType: "image/jpeg",
                    localFileName: fileName
                )
            )
        }
        return attachments
    }

    /// Generates `count` realistic multi-type non-image document/code file attachments (PDF/DOCX/MD/JSON/Swift/Python).
    private static func makeStressDocumentAttachments(count: Int, prefix: String) -> [FileAttachment] {
        let exts: [(ext: String, mime: String, baseSize: Int)] = [
            ("pdf", "application/pdf", 2_450_000),
            ("docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", 680_000),
            ("md", "text/markdown", 145_000),
            ("txt", "text/plain", 420_000),
            ("json", "application/json", 310_000),
            ("swift", "text/x-swift", 64_000),
            ("py", "text/x-python", 52_000),
            ("csv", "text/csv", 890_000),
        ]
        var docs: [FileAttachment] = []
        docs.reserveCapacity(count)
        for idx in 1...count {
            let spec = exts[(idx - 1) % exts.count]
            docs.append(
                FileAttachment(
                    id: "\(prefix)-doc-\(idx)",
                    name: "\(prefix)_archive_\(idx).\(spec.ext)",
                    size: spec.baseSize + (idx * 1_731) % 900_000,
                    isImage: false,
                    mimeType: spec.mime,
                    localFileName: nil
                )
            )
        }
        return docs
    }

    /// Builds an extreme real-world dataset off the main thread:
    /// - Session #0: 1,200 turns (2,400 messages, ~2M+ chars) + 500 distinct local 1600x1200 JPEG images
    ///   + 240 document/code files + thinking blocks + block & inline LaTeX + tables + code blocks + 12 compaction spans.
    /// - Session #1: 600 turns (1,200 messages, ~1M chars) + 150 distinct local JPEG images + 80 document files.
    /// - Sessions #2..#49,999: 49,998 `metadataOnly` historical sessions (50,000 sessions total, representing
    ///   hundreds of thousands of messages) across Pinned / Today / Yesterday / 7d / 30d / Monthly date buckets.
    static func buildStressSessions() -> [ChatSession] {
        let now = Date()
        let totalImagesNeeded = primaryDistinctImageCount + secondaryDistinctImageCount
        let allImages = ensureStressImageAttachments(count: totalImagesNeeded)
        let primaryImages = Array(allImages.prefix(primaryDistinctImageCount))
        let secondaryImages = Array(allImages.dropFirst(primaryDistinctImageCount).prefix(secondaryDistinctImageCount))
        let primaryDocs = makeStressDocumentAttachments(count: primaryDocumentFileCount, prefix: "novel")
        let secondaryDocs = makeStressDocumentAttachments(count: secondaryDocumentFileCount, prefix: "lore")

        var sessions: [ChatSession] = []
        sessions.reserveCapacity(totalSessionCount)

        sessions.append(
            buildMegaNovelSession(
                title: "长篇连载《潮汐钟楼》1200轮·500图极限卷",
                turnCount: primaryMegaSessionTurns,
                now: now,
                pinned: true,
                distinctImages: primaryImages,
                documents: primaryDocs,
                compactionCount: 12
            )
        )
        sessions.append(
            buildMegaNovelSession(
                title: "第二卷·深海档案馆600轮·150图设定集",
                turnCount: secondaryMegaSessionTurns,
                now: now.addingTimeInterval(-900),
                pinned: true,
                distinctImages: secondaryImages,
                documents: secondaryDocs,
                compactionCount: 6
            )
        )

        let topicSeeds = [
            "SwiftUI UICollectionView 120Hz 性能排查",
            "长篇科幻世界观设定与时间线校验",
            "Rust 异步调度器内存模型笔记",
            "深度学习注意力机制公式推导",
            "宋代市井生活考据与建筑术语",
            "低内存设备 OOM 压测复盘报告",
            "多模态长文本上下文压缩策略",
            "SQLite WAL 并发写入锁优化",
            "金属材质着色器与边缘渐隐参数",
            "古典音乐交响乐配器分析",
            "iOS 15-26 兼容性边界清单",
            "分布式共识算法 Raft 日志复制",
            "悬疑反转线索校验清单",
            "跨端状态同步与增量合并协议",
            "短篇小说《霜降夜行》修订稿",
            "古籍版本校勘与标点规范",
        ]
        let remaining = max(0, totalSessionCount - sessions.count)

        for idx in 0..<remaining {
            let topic = "\(topicSeeds[idx % topicSeeds.count]) #\(idx + 1)"
            let offsetSeconds: TimeInterval
            switch idx {
            case 0..<40:
                offsetSeconds = -Double((idx + 1) * 180)
            case 40..<160:
                offsetSeconds = -86400 - Double((idx - 39) * 300)
            case 160..<600:
                offsetSeconds = -86400 * Double(2 + (idx % 5)) - Double(idx % 3600)
            case 600..<2400:
                offsetSeconds = -86400 * Double(8 + (idx % 22)) - Double(idx % 3600)
            default:
                let dayBack = 31 + ((idx - 2400) % 1400)
                offsetSeconds = -86400 * Double(dayBack) - Double((idx * 17) % 86400)
            }
            let timestamp = now.addingTimeInterval(offsetSeconds)
            let isPinned = idx < 3

            let meta = ChatSession(
                title: topic,
                messages: [],
                createdAt: timestamp.addingTimeInterval(-120),
                updatedAt: timestamp,
                isPinned: isPinned,
                pinnedAt: isPinned ? timestamp : nil
            ).metadataOnly
            sessions.append(meta)
        }

        return sessions
    }

    /// On-demand async session materializer for `metadataOnly` stress archive entries (mirrors SQLite `loadSession`).
    static func materializeSession(from record: ChatSession) -> ChatSession {
        var messages: [ChatMessage] = []
        messages.reserveCapacity(20)
        let base = record.updatedAt.addingTimeInterval(-600)
        for turn in 1...10 {
            let t = base.addingTimeInterval(Double(turn) * 45)
            let q = ChatMessage(
                role: .user,
                content: "请围绕「\(record.title)」补充第 \(turn) 轮细节梳理、架构边界与风险排查清单。",
                createdAt: t
            )
            let reasoning = "正在检索「\(record.title)」第 \(turn) 轮历史设定，校验上下文一致性与表格数据完整性。"
            let answer = """
            ### \(record.title) · 第 \(turn) 轮归档

            | 维度 | 指标 | 当前状态 |
            | --- | --- | --- |
            | 加载延迟 | 异步按需解码 | 正常 |
            | 内存驻留 | 非活跃自动淘汰 | 正常 |
            | 排版校验 | Markdown / 公式 | 通过 |

            > 归档记录校验：第 \(turn) 轮内容加载自海量历史库（50,000 会话压力集），满足 \\(T_{load} < 50\\text{ms}\\)。

            ```swift
            struct ArchiveCheck { let round = \(turn); let ok = true }
            ```
            """
            let a = ChatMessage(
                role: .assistant,
                content: answer,
                reasoning: reasoning,
                thinkingSeconds: Double(2 + (turn % 4)),
                blocks: [
                    .thinking(id: UUID(), text: reasoning, signature: nil, startedAt: t.addingTimeInterval(1), endedAt: t.addingTimeInterval(4), elapsedSeconds: Double(2 + (turn % 4))),
                    .text(id: UUID(), text: answer, citations: [], isTemplate: false),
                ],
                status: .done,
                thinkingEnabled: true,
                createdAt: t.addingTimeInterval(10)
            )
            messages.append(q)
            messages.append(a)
        }
        var session = ChatSession(
            id: record.id,
            title: record.title,
            messages: messages,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            isPinned: record.isPinned,
            pinnedAt: record.pinnedAt
        )
        session.ensureTreeNormalized()
        return session
    }

    private static func buildMegaNovelSession(
        title: String,
        turnCount: Int,
        now: Date,
        pinned: Bool,
        distinctImages: [FileAttachment],
        documents: [FileAttachment],
        compactionCount: Int
    ) -> ChatSession {
        var messages: [ChatMessage] = []
        messages.reserveCapacity(turnCount * 2)

        // Pre-distribute ALL `distinctImages` (500 images in Session #0!) and `documents` (240 files!)
        // across user messages, concentrating dense 6-8 image strips in the tail turns (visible immediately
        // on scroll) as well as throughout the entire 1,200-turn timeline so every scroll fling decodes fresh JPEGs.
        var turnFiles: [[FileAttachment]] = Array(repeating: [], count: turnCount)
        if !distinctImages.isEmpty {
            let tailStart = max(0, turnCount - 28)
            var imgCursor = 0
            // Place 6 distinct images per turn on the last 28 turns (~168 distinct images right near bottom!)
            for t in (tailStart..<turnCount).reversed() {
                var batch = 0
                while batch < 6 && imgCursor < distinctImages.count {
                    turnFiles[t].append(distinctImages[imgCursor])
                    imgCursor += 1
                    batch += 1
                }
            }
            // Spread remaining ~332 distinct images evenly across earlier turns (3-4 images per user bubble).
            var turnCursor = 0
            while imgCursor < distinctImages.count && turnCount > 0 {
                let targetTurn = (turnCursor * 7) % max(1, tailStart)
                let sliceEnd = min(distinctImages.count, imgCursor + 4)
                turnFiles[targetTurn].append(contentsOf: distinctImages[imgCursor..<sliceEnd])
                imgCursor = sliceEnd
                turnCursor += 1
            }
        }
        if !documents.isEmpty && turnCount > 0 {
            let tailStart = max(0, turnCount - 24)
            var docCursor = 0
            for t in (tailStart..<turnCount).reversed() {
                if docCursor < documents.count {
                    turnFiles[t].append(documents[docCursor])
                    docCursor += 1
                }
                if docCursor < documents.count && t % 2 == 0 {
                    turnFiles[t].append(documents[docCursor])
                    docCursor += 1
                }
            }
            var turnCursor = 0
            while docCursor < documents.count {
                let targetTurn = (turnCursor * 5) % turnCount
                turnFiles[targetTurn].append(documents[docCursor])
                docCursor += 1
                turnCursor += 1
            }
        }

        let prosePool: [String] = [
            "夜雨顺着青灰色的屋檐滑落，在石板路上敲出细碎而急促的节拍。林砚将风衣领口又往上提了一寸，指尖隔着湿冷的帆布袋，摩挲着那枚边缘已经磨平的黄铜钥匙。港务局旧档案室的煤气灯忽明忽暗，墙壁上挂着十年前的手绘航道图，几条用红墨水反复描画的等深线在潮湿的空气里微微洇开，像一张尚未收网的暗流脉络。\n\n「别只看航标编号，」周明川压低声音，将手电光束收束到账簿夹层的骑缝印上，「每一次大潮来临前的三小时，钟楼底层的配重摆锤都会比标准时快出半拍。你以为那是年久失修，其实有人刻意借着钟声，在给外港的船只传递进港窗口。」窗外忽然掠过一阵低沉的汽笛声，湿热的咸风卷着细雨扑进半开的百叶窗，将桌面上摊开的航海日志吹得哗哗作响。",
            "钟楼第三层齿轮室常年弥漫着机油与海盐混合的冷涩气味。沈霁抬起手腕对准怀表刻度，指针正停在十一点四十七分，比港务塔楼的报时慢了整整九十秒。她顺着主轴向下望去，巨大的铸铁配重块悬挂在漆黑的竖井中央，随着海风穿过通风百叶微微晃动，铁链与滑轮摩擦出几乎难以察觉的金属低鸣。\n\n老船长陆衡倚在铁门边点亮了防风马灯，昏黄的光晕勾勒出墙面上密密麻麻的潮汛刻痕。「三十年前那艘沉船根本没偏离航道，」他把泛黄的电报抄件递过来，「有人在风暴夜改写了灯塔的遮光周期，把暗礁区伪装成了深水锚地。如今这把黄铜钥匙重新现身，说明当年的账还没算清。」",
            "清晨的第一班渡轮划开东岸薄雾，码头石阶上积着隔夜的雨水。林砚翻开刚从档案馆拓印出来的残页，纸背隐约透出铅笔留下的三角测绘草图——三个交点恰好落在旧钟楼、灯塔遗址与海底电缆登陆站之间。周明川在旁快速核对历年潮位表，发现每逢朔望大潮，海底暗流的流速峰值都会比预报提前十二分钟。\n\n「如果他们打算今晚借潮水转移货箱，唯一能同时遮蔽雷达与巡逻艇视线的窗口只有四十分钟，」林砚合上笔记本，目光投向雾气深处若隐若现的钟楼剪影，「必须在十点整的钟声敲响之前，拿到齿轮室里的最后半份密码本。」",
        ]

        let baseTime = now.addingTimeInterval(-Double(turnCount) * 180)
        for idx in 0..<turnCount {
            let chapterNumber = idx + 1
            let turnTime = baseTime.addingTimeInterval(Double(idx) * 120)

            let userMsg = ChatMessage(
                role: .user,
                content: "请结合本轮附带的场景图与参考资料，续写长篇连载《潮汐钟楼》第 \(chapterNumber) 章（共 \(turnCount) 轮），推进港务局档案与钟楼暗流双线剧情，并附伏笔校验表与关键设定推导。",
                files: turnFiles[idx],
                createdAt: turnTime
            )

            let reasoning = """
            【第 \(chapterNumber)/\(turnCount) 轮长篇图文一致性推演】
            1. 承接第 \(max(1, chapterNumber - 1)) 章末尾的怀表误差线索，核对附带参考图与文档资料中的潮汐窗口。
            2. 保持林砚、周明川、沈霁、陆衡四位核心角色动机连贯，避免千轮长对话与数百张素材图下的设定漂移。
            3. 输出结构涵盖叙事段落、引用摘要、行内/块级公式、Markdown 表格与校验代码块。
            """

            let p1 = prosePool[idx % prosePool.count]
            let p2 = prosePool[(idx + 1) % prosePool.count]
            let includeHeavyExtras = (idx % 4 == 0) || (idx >= turnCount - 10)

            let answer: String
            if includeHeavyExtras {
                answer = """
                ## 第 \(chapterNumber) 章 · 潮汐钟楼卷 \(chapterNumber)

                \(p1)

                \(p2)

                > **第 \(chapterNumber) 轮伏笔校验**：黄铜钥匙刻痕与第 \(chapterNumber + 2) 号齿轮编号吻合；潮汐偏移满足 \\(\\Delta t = \\frac{L}{v_0} + 0.12 \\cdot \(chapterNumber)\\)。

                $$
                \\Delta T_{\(chapterNumber)} = \\sum_{k=1}^{4} \\frac{L_k}{v_0 + 0.15k} + \\sqrt{\\alpha^2 + \\beta^2}
                $$

                | 场景节点 | 在场角色 | 核心线索 | 进度 |
                | --- | --- | --- | --- |
                | 港务局档案室 | 林砚、周明川 | 缺页航海日志 #\(chapterNumber) | \(min(100, max(1, chapterNumber * 100 / max(1, turnCount))))% |
                | 钟楼齿轮室 | 沈霁、陆衡 | 摆锤配重与黄铜旧钥 | 已校准 |
                | 东岸石桥闸口 | 林砚 | 潮汛时间窗 | 待收束 |

                ```python
                def tide_window_ch\(chapterNumber)(base_min: int = 180) -> dict:
                    drift = round(0.12 * \(chapterNumber), 2)
                    return {"chapter": \(chapterNumber), "window_min": max(15, base_min - \(chapterNumber % 90)), "drift": drift}
                ```
                """
            } else {
                answer = """
                ## 第 \(chapterNumber) 章 · 潮汐钟楼卷 \(chapterNumber)

                \(p1)

                > **伏笔备忘**：本轮线索编号 `#\(chapterNumber)`，对应潮汛误差 \\(\\Delta t_{\(chapterNumber)} = 0.12 \\cdot \(chapterNumber)\\)。
                """
            }

            let assistantMsg = ChatMessage(
                role: .assistant,
                content: answer,
                reasoning: reasoning,
                thinkingSeconds: Double(3 + (idx % 7)),
                blocks: [
                    .thinking(
                        id: UUID(),
                        text: reasoning,
                        signature: nil,
                        startedAt: turnTime.addingTimeInterval(2),
                        endedAt: turnTime.addingTimeInterval(7),
                        elapsedSeconds: Double(3 + (idx % 7))
                    ),
                    .text(id: UUID(), text: answer, citations: [], isTemplate: false),
                ],
                status: .done,
                thinkingEnabled: true,
                createdAt: turnTime.addingTimeInterval(14)
            )
            messages.append(userMsg)
            messages.append(assistantMsg)
        }

        var compactions: [CompactionSpan] = []
        let roundsPerSpan = max(10, (turnCount - 20) / max(1, compactionCount))
        for cIdx in 0..<compactionCount {
            let startRound = cIdx * roundsPerSpan
            let endRound = min(turnCount - 10, (cIdx + 1) * roundsPerSpan - 1)
            let startMsgIdx = startRound * 2
            let endMsgIdx = endRound * 2 + 1
            guard startMsgIdx < endMsgIdx, endMsgIdx < messages.count else { break }
            compactions.append(
                CompactionSpan(
                    id: UUID(),
                    startMessageId: messages[startMsgIdx].id,
                    endMessageId: messages[endMsgIdx].id,
                    title: "第 \(startRound + 1)–\(endRound + 1) 章剧情与伏笔归档",
                    summary: "林砚、周明川与沈霁逐步拼合港务局旧档案与钟楼齿轮刻痕，确认外港潮汐信号规律并锁定幕后操纵者的时间窗。",
                    keywords: ["黄铜旧钥", "潮汐钟楼", "林砚", "卷\(cIdx + 1)"],
                    editedByUser: false,
                    disabled: false,
                    source: .manual,
                    coveredRounds: endRound - startRound + 1,
                    originalTokensEstimate: (endRound - startRound + 1) * 1800,
                    summaryTokensEstimate: 480,
                    model: SettingsStore.rankAIModel,
                    createdAt: now.addingTimeInterval(-Double(compactionCount - cIdx) * 300),
                    updatedAt: now.addingTimeInterval(-Double(compactionCount - cIdx) * 300)
                )
            )
        }

        var session = ChatSession(
            title: title,
            messages: messages,
            compactions: compactions.isEmpty ? nil : compactions,
            compactionsUpdatedAt: compactions.isEmpty ? nil : now.addingTimeInterval(-200),
            autoCompact: false,
            createdAt: baseTime,
            updatedAt: now,
            isPinned: pinned,
            pinnedAt: pinned ? now : nil
        )
        session.ensureTreeNormalized()
        return session
    }

    /// Deterministic offline heavy thinking chunks for concurrent streaming + scrolling torture tests.
    static func simulatedThinkingChunks(for prompt: String) -> [String] {
        let topic = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = topic.isEmpty ? "极限流式压测" : String(topic.prefix(32))
        var chunks: [String] = [
            "【极限流式推演开始】正在解析「\(summary)」在千轮 500 图会话与五万会话库下的上下文约束。\n"
        ]
        for step in 1...14 {
            chunks.append(
                "步骤 \(step)：校验长篇流式输出下三星呼吸动画相位连续性、固定高度 `144pt` 渐隐思考预览窗防抖效果，以及数百张本地图片并发缩略图解码时的内存水位。\n"
            )
        }
        chunks.append("思考推演结束，即将输出包含表格、公式与代码块的长篇结构化正文。\n")
        return chunks
    }

    static let simulatedCharacterChunks = [
        "先别急，我刚把咖啡端过来。\n\n", "你刚才说的那件事我记下了，今晚一起核对。"
    ]

    /// The offline simulator must finish like a successful provider response. In
    /// particular, character retries require an explicit terminal reason.
    static func finishedReply(_ draft: ChatMessage) -> ChatMessage {
        var reply = draft
        reply.status = .done
        reply.stopReason = "end_turn"
        return reply
    }

    /// Deterministic offline heavy rich-Markdown answer chunks for concurrent streaming + scrolling tests.
    static func simulatedAnswerChunks(for prompt: String) -> [String] {
        let topic = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = topic.isEmpty ? "极限流式压测回复" : String(topic.prefix(24))
        var chunks: [String] = ["### \(title)\n\n"]
        for para in 1...8 {
            chunks.append(
                "第 \(para) 段：在单会话 1,200 轮 + 500 张高清图片 + 240 个文档 + 50,000 会话记录的高压并发流式输出场景下，前端时间线需要同时处理高频文本增量更新、图片缩略图异步解码与 LRU 淘汰、用户主动上滑回看以及多段 Markdown 块的增量冻结缓存。\n\n"
            )
        }
        chunks.append(
            """
            > **流式压测验证公式**：\\(E_{peak} = \\sum_{i=1}^{N} c_i \\cdot \\log(1 + t_i)\\)

            | 检查项 | 预期表现 | 压测状态 |
            | --- | --- | --- |
            | 思考预览窗 | 144pt 锁高无上下抖动 | 已验证 |
            | 500 图并发解码 | 内存峰值受控无 OOM | 已验证 |
            | 并发滚动 | 边流式边上下滑不卡死 | 已验证 |

            ```swift
            struct ExtremeStreamReport {
                let turns: Int = 1200
                let distinctImages: Int = 500
                let documentFiles: Int = 240
                let archiveSessions: Int = 50_000
                let stable: Bool = true
            }
            ```

            本轮极限图文流式输出压测已完成全部区块校验。
            """
        )
        return chunks
    }
}
