package com.rankchord.nuwa.nativeapp.service

/**
 * 模块职责：轻量级零网络开销的对话场景分类器（识别角色扮演/小说创作/情感陪伴 [CompactionScene.CREATIVE] 与通用问答 [CompactionScene.GENERAL]）。
 * 调用链与依赖：由 [ContextCompaction.detectScene] 在构建压缩分块与标题时调用。
 * 核心约束与容错边界：
 * 1. 仅采样首部最多 6 轮与尾部最多 4 轮，确保超长会话中维持 O(1) 常数级正则扫描耗时。
 * 2. 区分「用户在句首直接发出的陪伴/写作/扮演请求」（命中一次即确认）与「对话/引用中散落的文学与设定线索词」（需跨句累计满 3 处才触发），避免技术文档偶然讨论某个词汇就误切入剧情记忆模板；同时若会话已有标题含“剧情记忆”的生效摘要则保持场景一致。
 */
internal object CompactionScenes {
    private val cues = Regex(
        """角色扮演|扮演|人设|世界观|小说|剧情|伏笔|口癖|第一章|第一卷|章节|主控|(?:人物|角色|背景|故事)设定|修仙|穿越|重生|旁白|内心独白|叙事视角|第一人称|第三人称|续写|文学创作|散文|独白|对手戏|心理描写|人物弧光|现代都市|笔触|以.{1,12}的口吻|情感陪伴|「[^」]{2,}」|『[^』]{2,}』|(?:他|她)[^。\n]{0,12}(?:说道|低声|轻笑|皱眉|冷声|问道)"""
    )

    // A direct request need not be repeated three times. Keep quoted examples and technical
    // discussion of a feature out of this fast path, and never infer a relationship or gender.
    private val request = Regex(
        """(?:^|[\n，。！？；,!?;])\s*(?:请|可以|能不能|能否|能|想请你|我想让你|我想|希望你|帮我|给我|为我|你|现在|先|只要|再){0,4}""" +
            """(?:陪我(?:聊(?:聊|会儿|一会儿?)?|说说话|一会儿?)|陪陪我|安慰我|抱抱我|陪在我身边|别离开我|(?:写|续写|改写|创作)[^。\n，！？]{0,20}(?:散文|短篇小说|小说|诗歌|短诗|故事|剧本)|和我角色扮演)"""
    )

    /** 综合当前目标切片 [rounds]、完整会话轮次 [sessionRounds] 及既有生效摘要 [active] 判定应采用的压缩摘要场景。 */
    fun detect(
        rounds: List<ContextRound>,
        sessionRounds: List<ContextRound>?,
        active: List<ResolvedCompactionSpan>?,
    ): CompactionScene {
        if (matches(rounds) || active?.any { it.span.title.contains("剧情记忆") } == true ||
            (sessionRounds != null && sessionRounds !== rounds && matches(sessionRounds))
        ) return CompactionScene.CREATIVE
        return CompactionScene.GENERAL
    }

    private fun matches(rounds: List<ContextRound>): Boolean {
        var score = 0
        val sample = rounds.indices.take(6) + (maxOf(6, rounds.size - 4) until rounds.size)
        for (index in sample) {
            val round = rounds[index]
            if (request.containsMatchIn(round.question.content)) return true
            for (text in listOf(round.question.content, round.reply.fullTextContent)) {
                score += cues.findAll(text).take(3 - score).count()
                if (score >= 3) return true
            }
        }
        return false
    }
}
