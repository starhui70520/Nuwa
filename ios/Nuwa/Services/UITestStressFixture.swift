import Foundation

/// Isolated launch-argument fixture strictly for automated XCUITest / Firebase Test Lab runs.
/// Never activates for regular users (`-NUWA_UI_TEST_STRESS` is only passed by `NuwaUITests`).
enum NuwaUITestMode {
    static let stressLaunchArgument = "-NUWA_UI_TEST_STRESS"

    static var isStressTestEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains(stressLaunchArgument)
    }

    /// Builds 24 deterministic local sessions spanning Pinned / Today / Yesterday / 7d / 30d buckets,
    /// with the primary active session containing a 12-turn (~70k-char) long-novel & rich Markdown
    /// stress workload (thinking traces, tables, code blocks, LaTeX, and compacted memory blocks).
    static func buildStressSessions() -> [ChatSession] {
        let now = Date()
        var sessions: [ChatSession] = []
        sessions.reserveCapacity(24)

        let novelSession = buildLongNovelStressSession(now: now)
        sessions.append(novelSession)

        let templates: [(String, TimeInterval, Bool)] = [
            ("长篇科幻世界观设定与时间线校验", -1800, true),
            ("SwiftUI UICollectionView 120Hz 性能排查", -5400, true),
            ("第二卷人物关系图与伏笔清单", -7200, false),
            ("Rust 异步调度器内存模型笔记", -86400 * 1 - 1200, false),
            ("深度学习注意力机制公式推导", -86400 * 1 - 9600, false),
            ("宋代市井生活考据与建筑术语", -86400 * 3, false),
            ("低内存设备 OOM 压测复盘报告", -86400 * 4, false),
            ("多模态长文本上下文压缩策略", -86400 * 5, false),
            ("第三章对话润色与节奏调整", -86400 * 6, false),
            ("东京与京都秋季七日行程规划", -86400 * 10, false),
            ("SQLite WAL 并发写入锁优化", -86400 * 12, false),
            ("金属材质着色器与边缘渐隐参数", -86400 * 15, false),
            ("古典音乐交响乐配器分析", -86400 * 18, false),
            ("iOS 15-26 兼容性边界清单", -86400 * 21, false),
            ("分布式共识算法 Raft 日志复制", -86400 * 24, false),
            ("第五章悬疑反转线索校验", -86400 * 27, false),
            ("咖啡烘焙曲线与萃取参数记录", -86400 * 35, false),
            ("摄影暗光人像布光方案对比", -86400 * 42, false),
            ("跨端状态同步与增量合并协议", -86400 * 55, false),
            ("短篇小说《霜降夜行》初稿", -86400 * 68, false),
            ("前端虚拟列表与原生重用池对比", -86400 * 75, false),
            ("古籍版本校勘与标点规范", -86400 * 92, false),
            ("自动化真机压测指标基线说明", -86400 * 110, false),
        ]

        for (index, item) in templates.enumerated() {
            let timestamp = now.addingTimeInterval(item.1)
            let userMsg = ChatMessage(
                role: .user,
                content: "请帮我围绕「\(item.0)」整理核心结构、关键风险点以及可执行清单（第 \(index + 2) 组测试会话）。",
                createdAt: timestamp.addingTimeInterval(-45)
            )
            let thoughtBlockId = UUID()
            let textBlockId = UUID()
            let reasoning = """
            正在梳理「\(item.0)」的上下文要求：
            1. 先列出核心目标与边界约束，确保结构清晰且可直接落地。
            2. 补充量化对比表格与示例代码块，验证列表切换与 Markdown 渲染池稳定性。
            3. 检查排版层级、公式块与引用块在不同字号下是否溢出。
            """
            let answer = """
            ### \(item.0) · 结构化梳理

            以下是围绕该主题整理的核心框架与关键执行要点：

            | 模块 | 核心指标 | 目标状态 | 备注 |
            | --- | --- | --- | --- |
            | 渲染稳定度 | 帧率 / 掉帧率 | ≥ 60 FPS | 滚动与切换零卡顿 |
            | 内存控制 | 峰值常驻内存 | 受控回收 | 收到内存警告自动释放缓存 |
            | 交互响应 | 首帧响应延迟 | < 16 ms | 支持连续手势打断 |

            > 关键提示：在高频切换会话、展开思考过程与快速滑动场景中，应避免主线程同步解析大段富文本或重复构建布局树。

            ```swift
            struct StressCheckpoint: Equatable {
                let chapter: Int
                let memoryBudgetMB: Int
                let isStable: Bool
            }
            ```
            """
            let assistantMsg = ChatMessage(
                role: .assistant,
                content: answer,
                reasoning: reasoning,
                thinkingSeconds: Double(3 + (index % 5)),
                blocks: [
                    .thinking(
                        id: thoughtBlockId,
                        text: reasoning,
                        signature: nil,
                        startedAt: timestamp.addingTimeInterval(-10),
                        endedAt: timestamp.addingTimeInterval(-4),
                        elapsedSeconds: Double(3 + (index % 5))
                    ),
                    .text(id: textBlockId, text: answer, citations: [], isTemplate: false),
                ],
                status: .done,
                thinkingEnabled: true,
                createdAt: timestamp
            )
            var session = ChatSession(
                title: item.0,
                messages: [userMsg, assistantMsg],
                createdAt: timestamp.addingTimeInterval(-120),
                updatedAt: timestamp,
                isPinned: item.2,
                pinnedAt: item.2 ? timestamp : nil
            )
            session.ensureTreeNormalized()
            sessions.append(session)
        }

        return sessions
    }

    private static func buildLongNovelStressSession(now: Date) -> ChatSession {
        var messages: [ChatMessage] = []
        messages.reserveCapacity(24)

        let chapterTitles = [
            "第一章 · 霜桥听潮",
            "第二章 · 雾港旧钥",
            "第三章 · 星图暗纹",
            "第四章 · 钟楼回响",
            "第五章 · 沉船密档",
            "第六章 · 长街灯影",
            "第七章 · 潮汐方程",
            "第八章 · 孤塔守夜",
            "第九章 · 归帆破晓",
            "第十章 · 终章余烬",
            "番外一 · 港务局档案补遗",
            "番外二 · 创作复盘与结构总表",
        ]

        let baseTime = now.addingTimeInterval(-3600)
        for idx in 0..<chapterTitles.count {
            let chapterTitle = chapterTitles[idx]
            let turnTime = baseTime.addingTimeInterval(Double(idx) * 240)
            let userMsg = ChatMessage(
                role: .user,
                content: "请续写长篇连载《潮汐钟楼》\(chapterTitle)，要求保持细腻的场景描写、悬疑节奏与人物心理推进，并附带本章节奏校验表与关键设定笔记。",
                createdAt: turnTime
            )

            let reasoning = """
            【第 \(idx + 1) 轮推演与伏笔校验】
            1. 承接上一章末尾留下的怀表指针停摆线索，确保时间线与潮汐时刻表完全吻合。
            2. 本章冲突集中在港口档案馆与钟楼齿轮室两条并行线索：主角林砚必须在涨潮封闸前完成两份手稿的比对。
            3. 控制段落节奏：前半段以冷雨、铁锈味与煤油灯影铺垫压迫感；中段通过对话揭开旧账本的缺页；尾段用一声提前响起的钟鸣制造悬念转折。
            4. 核对前文已出场人物（林砚、周明川、沈霁、老船长陆衡）的称谓与动机，避免长文连载常见的人物状态漂移。
            5. 为长列表渲染测试补充代码块、表格与行内公式，覆盖全部 Markdown 组件路径。
            """

            let paragraphs = (1...6).map { p in
                """
                夜雨顺着青灰色的屋檐滑落，在石板路上敲出细碎而急促的节拍。林砚将风衣领口又往上提了一寸，指尖隔着湿冷的帆布袋，摩挲着那枚边缘已经磨平的黄铜钥匙。第 \(idx + 1) 章第 \(p) 节的调查比预想中更加棘手：港务局旧档案室的煤气灯忽明忽暗，墙壁上挂着十年前的手绘航道图，几条用红墨水反复描画的等深线在潮湿的空气里微微洇开，像一张尚未收网的暗流脉络。

                「别只看航标编号，」周明川压低声音，将手电光束收束到账簿夹层的骑缝印上，「每一次大潮来临前的三小时，钟楼底层的配重摆锤都会比标准时快出半拍。你以为那是年久失修，其实有人刻意借着钟声，在给外港的船只传递进港窗口。」窗外忽然掠过一阵低沉的汽笛声，湿热的咸风卷着细雨扑进半开的百叶窗，将桌面上摊开的航海日志吹得哗哗作响。
                """
            }.joined(separator: "\n\n")

            let answer = """
            ## \(chapterTitle)

            \(paragraphs)

            > **本章伏笔摘要**：黄铜钥匙背面的刻痕与钟楼第 \(idx + 3) 号齿轮编号一致；潮汐误差公式满足 \\(\\Delta t = \\frac{L}{v_0} + 0.12 \\cdot (k + 1)\\)。

            | 场景节点 | 出现人物 | 关键道具 | 推进进度 |
            | --- | --- | --- | --- |
            | 港务局档案室 | 林砚、周明川 | 缺页航海日志 | \(min(100, (idx + 1) * 8))% |
            | 钟楼齿轮层 | 沈霁、陆衡 | 黄铜旧钥、怀表 | 已触发伏笔 |
            | 东岸石桥闸口 | 林砚 | 潮汐时刻表 | 悬念收束 |

            ```python
            def tide_window(chapter: int, base_minutes: int = 180) -> dict:
                drift = round(0.12 * (chapter + 1), 2)
                return {"chapter": chapter, "window_min": base_minutes - chapter * 4, "drift": drift}
            ```
            """

            let assistantMsg = ChatMessage(
                role: .assistant,
                content: answer,
                reasoning: reasoning,
                thinkingSeconds: Double(4 + (idx % 6)),
                blocks: [
                    .thinking(
                        id: UUID(),
                        text: reasoning,
                        signature: nil,
                        startedAt: turnTime.addingTimeInterval(2),
                        endedAt: turnTime.addingTimeInterval(8),
                        elapsedSeconds: Double(4 + (idx % 6))
                    ),
                    .text(id: UUID(), text: answer, citations: [], isTemplate: false),
                ],
                status: .done,
                thinkingEnabled: true,
                createdAt: turnTime.addingTimeInterval(15)
            )
            messages.append(userMsg)
            messages.append(assistantMsg)
        }

        let compactionSpan: CompactionSpan?
        if messages.count >= 8 {
            compactionSpan = CompactionSpan(
                id: UUID(),
                startMessageId: messages[0].id,
                endMessageId: messages[7].id,
                title: "前四章核心剧情与人物伏笔摘要",
                summary: "林砚与周明川在霜桥与雾港先后取得黄铜旧钥与星图残片，确认钟楼配重摆锤的时间偏差与外港暗流航道存在直接关联。",
                keywords: ["黄铜旧钥", "潮汐钟楼", "林砚", "航道暗流"],
                editedByUser: false,
                disabled: false,
                source: .manual,
                coveredRounds: 4,
                originalTokensEstimate: 18_400,
                summaryTokensEstimate: 420,
                model: SettingsStore.rankAIModel,
                createdAt: now.addingTimeInterval(-600),
                updatedAt: now.addingTimeInterval(-600)
            )
        } else {
            compactionSpan = nil
        }

        var session = ChatSession(
            title: "长篇连载《潮汐钟楼》全卷压测",
            messages: messages,
            compactions: compactionSpan.map { [$0] },
            compactionsUpdatedAt: compactionSpan != nil ? now.addingTimeInterval(-600) : nil,
            autoCompact: false,
            createdAt: baseTime,
            updatedAt: now,
            isPinned: true,
            pinnedAt: now
        )
        session.ensureTreeNormalized()
        return session
    }

    /// Deterministic offline thinking + answer chunks for live streaming UI stress tests.
    static func simulatedThinkingChunks(for prompt: String) -> [String] {
        let topic = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = topic.isEmpty ? "压力测试流式输出" : String(topic.prefix(32))
        return [
            "正在分析请求「\(summary)」的上下文依赖与排版要求。\n",
            "1. 检查三星呼吸思考动画的相位连续性与固定高度预览窗防抖表现。\n",
            "2. 验证长段流式 Markdown 在增量前缀缓存下的主线程帧时间与内存峰值。\n",
            "3. 确认思考完成后自动折叠为单行摘要，且用户点击可随时展开完整过程。\n",
            "推演完成，开始逐段输出结构化回复内容。\n",
        ]
    }

    static func simulatedAnswerChunks(for prompt: String) -> [String] {
        let topic = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = topic.isEmpty ? "实时压测回复" : String(topic.prefix(24))
        return [
            "### \(title)\n\n",
            "这是一段由本地压测引擎生成的连续流式回复，用于验证真机环境下的平滑输出节奏、滚动吸底与多区块 Markdown 增量渲染。\n\n",
            "- **思考动画**：三星错峰呼吸 + 轻微摆动，思考结束自动平滑静止。\n",
            "- **思考预览窗**：流式思考阶段锁定固定高度渐隐视窗，彻底消除外层列表上下抖动。\n",
            "- **触底新建会话**：处于底部继续上拉时提供粘滞进度反馈，松手后自下而上顶出新会话。\n\n",
            "```swift\nlet status = \"ok\"\nprint(\"Nuwa stress stream verified: \\(status)\")\n```\n\n",
            "所有核心交互链路已完成本轮流式输出校验。"
        ]
    }
}
