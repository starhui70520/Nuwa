package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.util.concurrent.CancellationException

/**
 * 模块职责：上下文压缩摘要模型的分场景（创作陪伴 `CREATIVE` vs 通用办公 `GENERAL`）系统提示词与带规则附件智能摘录的用户提示词组装器。
 * 调用链与依赖：由 [ContextCompaction.compactionSystemPrompt] 与 [ContextCompaction.buildCompactionUserPrompt]（及 [SponsoredSummarizer]）调用；
 * 下游依赖 [CompactionAttachmentPolicy] 与 [DocumentExcerpt]。
 * 核心约束与容错边界：
 * 1. 摘录预算公平分配（[excerpts]）：先将摘录筛选与对话时间线渲染解耦，跨整块最多分配 16000 字符、单文件最多 6000 字符；无法原件透传的超 80 KiB 规则大文本拥有最高摘录优先级（3），且多个规则文档均分剩余配额，防止排在前面的单个大文档耗尽全部预算。
 * 2. 幻觉与设定污染抑制：严格区分「用户明确要求遵守的硬性约束」与「普通示例/偏好/图片或未读文档」，对未摘录正文的附件显式注入“仅依据对话文字记录已提及要点，不猜测内容”守卫提示，并要求模型在末尾输出 `<!-- KEYWORDS: ... -->` 供后续本地 IDF 召回建索引。
 */
internal object CompactionPrompt {
    private data class Candidate(val position: Pair<Int, Int>, val file: FileAttachment, val priority: Int)
    private data class ExcerptPlan(
        val texts: Map<Pair<Int, Int>, String>,
        val classifiable: List<Pair<String, String>>,
    )
    private val DOC_CLASSIFY_EXCLUDED_EXTS = setOf("xlsx", "xls", "csv", "tsv", "jsonl", "log")

    /**
     * 按规则优先级预先为分块内高价值文本附件抽取有界纯文本片段，返回 `(轮次内偏移, 附件下标) -> 摘录文本` 映射。
     */
    private fun excerpts(
        rounds: List<ContextRound>,
        repeatedRules: Set<String>,
        read: ((FileAttachment) -> String?)?,
    ): ExcerptPlan {
        if (read == null) return ExcerptPlan(emptyMap(), emptyList())
        val candidates = linkedMapOf<String, Candidate>()
        for ((roundIndex, round) in rounds.withIndex()) {
            val rules = CompactionAttachmentPolicy.hasRuleSignal(round.question.content)
            for ((fileIndex, file) in round.question.files.withIndex()) {
                if (file.isImage || file.excludeFromMemory || file.id in repeatedRules) continue
                val namedRule = CompactionAttachmentPolicy.hasRuleSignal(file.name)
                val priority = when {
                    (rules || namedRule) && CompactionAttachmentPolicy.isOversizedRuleText(file, file.size) -> 3
                    namedRule -> 2
                    rules -> 1
                    else -> 0
                }
                val key = CompactionAttachmentPolicy.attachmentDedupKey(file)
                val previous = candidates[key]
                // Keep the latest occurrence when the same source is re-uploaded with a new
                // attachment id.  The classification line uses this candidate's id and the
                // later projection must be able to resolve it back to the file in this span.
                if (previous == null || priority >= previous.priority) {
                    candidates[key] = Candidate(roundIndex to fileIndex, file, priority)
                }
            }
        }
        val result = mutableMapOf<Pair<Int, Int>, String>()
        val classifiable = mutableListOf<Pair<String, String>>()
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
            val ext = candidate.file.name.substringAfterLast('.', "").lowercase(java.util.Locale.ROOT)
            val nonWs = text.count { !it.isWhitespace() }
            // 超过分类读取上限的截断摘录不得参与 doc_types 判定，否则超限新规则会被误当合法替换项并撤掉旧规则。
            val complete = !text.contains("...[已截断")
            if (complete && ext !in DOC_CLASSIFY_EXCLUDED_EXTS && nonWs in 50..15_000) {
                classifiable.add(candidate.file.id to candidate.file.name)
            }
            val excerpt = DocumentExcerpt.fit(text, cap)
            remaining -= excerpt.length
            result[candidate.position] = excerpt
        }
        return ExcerptPlan(result, classifiable)
    }

    /** 返回对应场景 [scene]（创作陪伴或通用任务）的压缩摘要系统级指令提示词。 */
    fun system(scene: CompactionScene): String = if (scene == CompactionScene.CREATIVE) {
        """
        整理本段创作或陪伴对话，让下一轮能承接原有语气和已经确认的事实。
        保留原有姓名、称呼、口癖和明确的关系。未明确的性别、代词与关系保持未知，不凭姓名或语气推断。
        只有用户明确要求遵守的约束才按原文保留，并说明适用范围。对规则、规范、人设和世界观约束还必须记录触发范围、优先级和例外，不能只写“遵循此前规则”或“保持原设定”。用户改变要求时，记录最新说法并保留冲突说明。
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

    /**
     * 组装待整理目标区间 [target] 的完整用户提示词：依次拼接前置衔接摘要、嵌入了附件摘录或防猜测说明的逐轮对话实录，以及分场景（区分首段开场锚点与后续增量段）结构化整理指令。
     */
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
        val plan = excerpts(target.rounds, target.repeatedRuleIds, attachmentTextResolver)
        val excerpts = plan.texts
        val transcript = target.rounds.mapIndexed { idx, r ->
            val rawUserText = r.question.content.trim()
            val attachmentNotes = buildList {
                for ((fileIndex, f) in r.question.files.withIndex()) {
                    if (f.excludeFromMemory) continue
                    val excerpt = excerpts[idx to fileIndex]
                    if (!f.isImage && f.id in target.repeatedRuleIds) {
                        add("【《${f.name}》为相同规则原件的补发，原文已另行保留】")
                    } else if (excerpt != null) {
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
        // Keep prompt requirements identical to CompactionResponse.asSpan. Excluded files and
        // image names alone must not force a ledger that the commit guard will not validate.
        val hasExplicitRuleAttachment = ContextCompaction.requiresRuleLedger(target)
        if (plan.classifiable.isNotEmpty()) {
            val previousRuleKeys = linkedSetOf<String>()
            for (prev in target.previousSummaries) {
                val types = prev.docTypes ?: continue
                for ((key, value) in types) {
                    if (value == "rule_or_persona" || value.startsWith("rule_replace:")) previousRuleKeys.add(key)
                }
            }
            val docList = plan.classifiable.joinToString("\n") { "- \"${it.first}\": 《${it.second}》" }
            val replaceHint = if (previousRuleKeys.isEmpty()) {
                "；若明确取代本段内更早的同职责规则文档，填 \"rule_replace:<oldKey>\""
            } else {
                "；若某新规则文档明确取代此前规则文档（已有键：${previousRuleKeys.joinToString(", ")}），填 \"rule_replace:<oldKey>\""
            }
            sections.add(
                "【附带文本文档角色判定（必须在输出的第 1 行单独输出紧凑单行 JSON，不加代码块围栏，第 2 行起输出记忆正文）】\n" +
                    "待判定文档键列表：\n$docList\n" +
                    "请在第 1 行输出：{\"doc_types\": {\"<key>\": \"rule_or_persona|rule_replace:<oldKey>|reference|one_off\"}}\n" +
                    "判定标准：全程生效的人设卡/世界观/格式与写作规则填 \"rule_or_persona\"$replaceHint；后续仍需查阅的参考资料填 \"reference\"；仅单轮一次性处理的素材填 \"one_off\"。"
            )
        }

        val targetMaxChars = (target.originalTokensEstimate * 0.55).toInt().coerceIn(300, 3_200)
        val lengthBudgetHint =
            "篇幅控制：本段原文约 ${target.originalTokensEstimate} tokens，摘要总篇幅务必精炼且明显短于原文（建议控制在约 $targetMaxChars 字以内），切勿逐段照抄原文或重复复述【既有记忆】中未变更的旧内容。"
        val instructions = if (scene == CompactionScene.CREATIVE) {
            val anchorHint = if (isOpeningBlock) {
                "（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）"
            } else {
                "（仅记录本段新增或变更的设定）"
            }
            """
            文风和语气可用简短原句或例句呈现，保留情绪变化，不把偏好写成规则清单。
            ${if (hasExplicitRuleAttachment) {
                "本段对话或附件涉及规则、规范、人设、格式或世界观要求，必须在摘要最开头单列「### 0. 硬性规则账本」。逐条记录用户明确要求的原文规则、触发范围、优先级和例外，不能只写“遵循此前规则”或“遵循附件”。若本段仅随口提及而无具体约束，也在该标题下简写“- 本段无新增硬性约束”。"
            } else {
                "用户明确规定格式、篇幅、视角或禁忌时，可单列「### 0. 硬性格式、篇幅与写作约束」并保留原话和适用范围。没有明确要求就省略。"
            }}
            $lengthBudgetHint
            若规则之间发生冲突，记录冲突双方并保留用户实时指令优先的裁决顺序。没有依据的内容标记为未确认，不得补全。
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
            ${if (hasExplicitRuleAttachment) {
                "本段对话或附件涉及规则、规范、人设、格式或世界观要求，必须在摘要最开头单列「### 0. 硬性规则账本」，逐条记录用户明确要求的原文规则、触发范围、优先级和例外，不能只写“遵循此前规则”或“遵循附件”。若本段无新增具体约束，也在该标题下简写“- 本段无新增硬性约束”。"
            } else {
                "按需要选用以下条目。对用户明确指定的格式模板、字数、次数和禁止项，可单列「### 0. 硬性格式、输出规范与约束」并保留原话和范围。没有明确要求就省略。"
            }}
            $lengthBudgetHint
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
        if (target.repeatedRuleIds.isNotEmpty()) {
            sections.add("相同规则原件的补发不算新增约定，不重抄旧规则或原表。保留本段实际发生的事、用户新加、修改、暂停或撤销的要求及其适用范围。若无变化，在需要的规则账本下简写本段无新增硬性约束。")
        }
        return sections.joinToString("\n\n")
    }
}
