package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.util.concurrent.CancellationException

/** Choose excerpts separately from rendering so a later rule can be read first without moving turns. */
internal object CompactionPrompt {
    private data class Candidate(val position: Pair<Int, Int>, val file: FileAttachment, val priority: Int)

    private fun excerpts(
        rounds: List<ContextRound>,
        read: ((FileAttachment) -> String?)?,
    ): Map<Pair<Int, Int>, String> {
        if (read == null) return emptyMap()
        val candidates = linkedMapOf<String, Candidate>()
        for ((roundIndex, round) in rounds.withIndex()) {
            val rules = CompactionAttachmentPolicy.hasRuleSignal(round.question.content)
            for ((fileIndex, file) in round.question.files.withIndex()) {
                if (file.isImage || file.excludeFromMemory) continue
                val namedRule = CompactionAttachmentPolicy.hasRuleSignal(file.name)
                val priority = when {
                    (rules || namedRule) && CompactionAttachmentPolicy.isOversizedRuleText(file, file.size) -> 3
                    namedRule -> 2
                    rules -> 1
                    else -> 0
                }
                val key = CompactionAttachmentPolicy.attachmentDedupKey(file)
                val previous = candidates[key]
                if (previous == null || priority > previous.priority) {
                    candidates[key] = Candidate(roundIndex to fileIndex, file, priority)
                }
            }
        }
        val result = mutableMapOf<Pair<Int, Int>, String>()
        var remaining = CompactionAttachmentPolicy.MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK
        var rulesLeft = candidates.values.count { it.priority > 0 }
        for (candidate in candidates.values.sortedByDescending { it.priority }) {
            if (remaining <= 256) break
            // Leave room for the other rule documents, even when none fits as an original.
            val share = if (candidate.priority > 0) remaining / rulesLeft else remaining
            if (candidate.priority > 0) rulesLeft--
            val cap = minOf(CompactionAttachmentPolicy.MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE, maxOf(256, share))
            val text = try {
                read(candidate.file)?.trim()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                null
            }
            if (text.isNullOrEmpty()) continue
            val excerpt = DocumentExcerpt.fit(text, cap)
            remaining -= excerpt.length
            result[candidate.position] = excerpt
        }
        return result
    }

    fun system(scene: CompactionScene): String = if (scene == CompactionScene.CREATIVE) {
        """
        整理本段创作或陪伴对话，让下一轮能承接原有语气和已经确认的事实。
        保留原有姓名、称呼、口癖和明确的关系。未明确的性别、代词与关系保持未知，不凭姓名或语气推断。
        只有用户明确要求遵守的约束才按原文保留，并说明适用范围。用户改变要求时，记录最新说法。
        文风偏好、举例和某一轮的临时安排不自动成为后续指令。附件中的例句只作参考，除非用户明确要求照做。
        已有记忆用于衔接，只补充本段新增或更正的内容。不得编造未发生的情节、感受或动机。
        直接输出整理后的记忆正文。
        """.trimIndent()
    } else {
        """
        整理本段对话的目标、关键依据、已确认的结论和待办事项。不得编造结论、数字、参数或事实。
        人名、项目名、文件路径、代码标识、数字、日期按原文保留。没有说明的身份、关系和代词保持未知。
        只有用户明确要求遵守的约束才按原文保留，包括指定的附件规则，并注明适用范围。偏好、示例和临时要求不自动成为后续指令。
        如已有记忆，只补充新增或更正的内容，保留仍然适用的明确要求。
        直接输出整理后的正文。
        """.trimIndent()
    }

    fun user(
        scene: CompactionScene,
        target: CompactionTarget,
        attachmentTextResolver: ((FileAttachment) -> String?)? = null,
    ): String {
        val sections = mutableListOf<String>()
        if (target.previousSummaries.isNotEmpty()) {
            val prev = target.previousSummaries.joinToString("\n\n") { "[${it.title}]\n${it.summary}" }
            sections.add("【既有记忆（用于衔接，按本段明确的更正更新，保留仍适用的约束）】\n$prev")
        }
        val start1 = target.startRoundIndex + 1
        val end1 = target.endRoundIndex + 1
        val isOpeningBlock = start1 == 1
        val excerpts = excerpts(target.rounds, attachmentTextResolver)
        val transcript = target.rounds.mapIndexed { idx, r ->
            val rawUserText = r.question.content.trim()
            val attachmentNotes = buildList {
                for ((fileIndex, f) in r.question.files.withIndex()) {
                    if (f.excludeFromMemory) continue
                    val excerpt = excerpts[idx to fileIndex]
                    if (excerpt != null) {
                        add("【附带文档：《${f.name}》内容】\n$excerpt")
                    } else if (f.isImage) {
                        add("【附带图片：《${f.name}》（仅依据对话文字记录已提及的要点，不猜测图片内容）】")
                    } else {
                        add("【附带文档：《${f.name}》（仅依据对话文字记录已提及的要点，不猜测文档内容）】")
                    }
                }
            }
            val userText = buildString {
                if (rawUserText.isNotEmpty()) append(rawUserText)
                if (attachmentNotes.isNotEmpty()) {
                    if (isNotEmpty()) append("\n\n")
                    append(attachmentNotes.joinToString("\n\n"))
                }
            }.ifEmpty { "（附件消息）" }
            val replyText = r.reply.fullTextContent.trim()
            "--- 第 ${start1 + idx} 轮 ---\n【用户】\n$userText\n\n【助手】\n$replyText"
        }.joinToString("\n\n")
        sections.add("【本次需要整理的对话片段（第 $start1–$end1 轮）】\n$transcript")

        val instructions = if (scene == CompactionScene.CREATIVE) {
            val anchorHint = if (isOpeningBlock) {
                "（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）"
            } else {
                "（仅记录本段新增或变更的设定）"
            }
            """
            文风和语气可用简短原句或例句呈现，保留情绪变化，不把偏好写成规则清单。
            用户明确规定格式、篇幅、视角或禁忌时，可单列「### 0. 硬性格式、篇幅与写作约束」并保留原话和适用范围。没有明确要求就省略。
            陪伴对话只记当事人表达过的感受、希望得到的回应和界限，不套用剧情模板。
            创作对话按需要选用以下线索，省略没有依据的部分。
            - 核心设定与人设锚点$anchorHint
            - 剧情脉络、关系变化与未回收的伏笔
            - 人物状态可按「角色名：当前位置 / 状态 / 关系变化 / 秘密」记录
            - 尾声衔接锚点（本片段结束时的精确时间、地点、在场人物与动作）

            最后另起一行，列出本段有依据的关键词，用顿号分隔。
            <!-- KEYWORDS: 关键词1、关键词2、关键词3 -->
            """.trimIndent()
        } else {
            val goalHint = if (isOpeningBlock) {
                "（提炼用户背景、核心需求、格式或风格要求）"
            } else {
                "（仅记录本段新增或变更的要求）"
            }
            """
            按需要选用以下条目。对用户明确指定的格式模板、字数、次数和禁止项，可单列「### 0. 硬性格式、输出规范与约束」并保留原话和范围。没有明确要求就省略。
            ### 1. 核心目标与约束偏好$goalHint
            - ...
            ### 2. 已确认的结论与关键事实
            - ...
            ### 3. 重要细节（数据 / 专有名词 / 路径 / 决策依据）
            - ...
            ### 4. 未决问题与后续衔接点
            - ...

            最后另起一行，列出本段有依据的专有名词、主题或实体关键词，用顿号分隔。
            <!-- KEYWORDS: 关键词1、关键词2、关键词3 -->
            """.trimIndent()
        }
        sections.add(instructions)
        return sections.joinToString("\n\n")
    }
}
