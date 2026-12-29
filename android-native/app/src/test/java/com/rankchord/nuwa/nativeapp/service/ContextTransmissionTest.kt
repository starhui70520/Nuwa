package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem.Compaction
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem.Round
import org.junit.Assert.*
import org.junit.Test

class ContextTransmissionTest {
    private fun bundle(n: Int) = listOf("png", "png", "txt", "docx").mapIndexed { i, ext ->
        FileAttachment(id = "$n-$i", name = "source$i.$ext", size = 3500L + i,
            mimeType = if (i < 2) "image/png" else "application/$ext", isImage = i < 2,
            localFileName = (i + 1).toString().repeat(24) + "_$n.$ext")
    }
    private val prompt = "两张图、两个文档是长期写作规则，每次都要遵守。"
    private fun rows(copies: Set<Int> = setOf(1)) = (1..3000).flatMap { n ->
        val files = if (n in copies) bundle(n) else emptyList()
        listOf(ChatMessage(id = "q$n", role = "user", content = if (n == 1) prompt else "继续", files = files),
            ChatMessage(id = "a$n", role = "assistant", content = "第 $n 段"))
    }
    private fun summary(start: Int, end: Int) = CompactionSpan(
        id = "s$start", startMessageId = "q$start", endMessageId = "a$end", coveredRounds = end - start + 1,
        originalTokensEstimate = 5000, summaryTokensEstimate = 42, title = "标题 ($start-$end)",
        summary = "旅程独立事件 <$start> 当天经过另一条路。", createdAt = 0, updatedAt = 0,
        docTypes = if (start == 1) mapOf("1-2" to "rule_or_persona", "1-3" to "rule_or_persona") else null,
    )
    private val spans = (1..2992 step 25).map { summary(it, minOf(it + 24, 2992)) }
    private fun List<ProjectedContextItem>.files() = flatMap {
        when (it) {
            is Compaction -> it.carriedFiles
            is Round -> it.round.question.files
        }
    }
    private fun turn(id: Int, files: List<FileAttachment> = bundle(id)) = Round(ContextRound(
        ChatMessage(role = "user", content = "继续", files = files),
        ChatMessage(role = "assistant", content = "接着走"),
    ))

    @Test fun threeThousandTurnsKeepEveryFactAndOneCopyOfEachStandingSource() {
        val history = rows()
        val items = ContextCompaction.projectContextItems(history, spans,
            readRuleText = { "资料原文" + it.name + "持续有效的规则。".repeat(18) }, documentQuery = "继续")
        val layout = ContextTransmission.layout(items, history, "继续", true)
        val summaries = layout.items.filterIsInstance<Compaction>()
        assertEquals(120, spans.size)
        assertTrue(summaries.size < 12)
        assertEquals(2992, summaries.sumOf { it.span.coveredRounds })
        assertEquals(8, layout.items.filterIsInstance<Round>().size)
        assertEquals(2, layout.items.files().count { it.isImage })
        assertEquals(0, layout.items.files().count { !it.isImage })
        val full = summaries.joinToString("\n") { it.span.summary }
        var end = 0
        for (s in spans) {
            val p = full.indexOf(s.title, end)
            assertTrue(p >= end)
            val index = full.indexOf(s.summary, p)
            assertTrue(index >= p)
            assertEquals(index, full.lastIndexOf(s.summary))
            end = index + s.summary.length
        }
        for (name in listOf("source2.txt","source3.docx")) assertEquals(2, full.split("资料原文$name").size)
        assertTrue(summaries.takeLast(2).any { it.span.id.startsWith("rule-anchor-") })
        assertTrue(layout.question("继续").endsWith("继续"))
        assertTrue(layout.reminder.isNotEmpty())
        assertEquals(6000, history.size)
        assertEquals(4, history.first().files.size)
    }

    @Test fun sixOlderReuploadsAndThreeTailCopiesDoNotStackOrPersistEdits() {
        val history = rows(setOf(1, 120, 140, 332, 1001, 1876, 2300, 2994, 2996, 2998))
        val raw = ContextCompaction.projectContextItems(history, spans,
            readRuleText = { "资料原文" + it.name + "持续有效的规则。".repeat(18) }, documentQuery = "继续")
        val slim = ContextTransmission.distinctUploads(raw, emptyList()) { true }
        assertEquals(bundle(2998), slim.files())
        assertEquals(40, history.sumOf { it.files.size })
        assertTrue(raw.files().size > slim.files().size)
        assertEquals(raw.filterIsInstance<Round>().map { it.round.reply.id }, slim.filterIsInstance<Round>().map { it.round.reply.id })
        assertEquals(0, ContextTransmission.distinctUploads(raw, bundle(3001)) { true }.files().size)
    }

    @Test fun changedContentAndDeliberateDuplicatesAreKeptAndBrokenNewFilesDoNotShadowReadableCopies() {
        val change = bundle(20)[2].copy(localFileName = "b".repeat(24) + "_v2.txt")
        val items = listOf(turn(1), turn(2), turn(3), turn(4, listOf(change, change)))
        val selected = ContextTransmission.distinctUploads(items, emptyList()) { it.id != "3-2" }
        assertEquals(listOf("2-2","3-0","3-1","3-3","20-2","20-2"), selected.files().map { it.id })
        val unverified = bundle(7)[1].copy(localFileName = null)
        val two = listOf(turn(1, listOf(unverified)), turn(2, listOf(unverified.copy(id = "other"))))
        assertEquals(2, ContextTransmission.distinctUploads(two, emptyList()) { true }.files().size)
    }

    @Test fun noPromotionOnRefusalExplicitReadChangedScopeOrMissingSource() {
        val history = rows()
        val selected = ContextCompaction.projectContextItems(history, spans)
        for (q in listOf("这次不要查看历史图片","不用之前的文档","以前的约定作废")) {
            assertEquals(q, ContextTransmission.layout(selected, history, q, true).question(q))
        }
        val revoked = history + ChatMessage(role = "user", content = "之前的规则作废")
        assertEquals("", ContextTransmission.layout(selected, revoked, "继续", true).reminder)
        assertEquals("", ContextTransmission.layout(selected, history, "继续", false).reminder)
        val only = selected + turn(3000, listOf(bundle(1)[2])).copy(requestedDocument = true)
        assertEquals("", ContextTransmission.layout(only, history, "只看第一份文件", true).reminder)
        val blocked = history.map { if (it.id == "q1") it.copy(files = it.files.map { f -> f.copy(excludeFromMemory = true) }) else it }
        val base = ContextCompaction.projectContextItems(blocked, spans)
        val final = ContextTransmission.layout(base, blocked, "继续", true)
        assertTrue(final.items.files().isEmpty())
        assertTrue(final.reminder.isEmpty())
    }

    @Test fun keepEditsGapsAttachmentsAndLongSpansAsBoundaries() {
        val group = spans.take(6).map { Compaction(it) }
        val manual = Compaction(spans[7].copy(editedByUser = true))
        val boundary = turn(8)
        val media = Compaction(spans[10], bundle(10))
        val long = Compaction(spans[13].copy(summary = "大".repeat(25_001)))
        val result = ContextTransmission.pack(group + manual + group + boundary + group + media + group + long)
        assertEquals(8, result.size)
        assertSame(manual, result[1])
        assertSame(boundary, result[3])
        assertSame(media, result[5])
        assertSame(long, result[7])
        assertTrue(group.first().span.summary in (result[0] as Compaction).span.summary)
    }

    @Test fun identicalUploadsAreUnambiguousByNameButDoNotChangeOriginalOrdinalOrBypassExclusions() {
        val copies = (1..4).flatMap { round ->
            listOf(ChatMessage(role = "user", content = "再次发送", files = listOf(bundle(round)[2])),
                ChatMessage(role = "assistant", content = "收到"))
        }
        fun choose(history: List<ChatMessage>, query: String) = DocumentRecall.resolve(query,
            ContextCompaction.contextRounds(history), history)
        val named = "请只看 source2.txt"
        assertEquals("4-2", choose(copies, named).hit?.file?.id)
        assertEquals("2-2", choose(copies, "请看第二份文档").hit?.file?.id)
        fun changeFirst(file: FileAttachment) = listOf(copies.first().copy(files = listOf(file))) + copies.drop(1)
        assertTrue(choose(changeFirst(bundle(1)[2].copy(excludeFromMemory = true)), named).unavailable)
        assertTrue(choose(changeFirst(bundle(1)[2].copy(localFileName = "a".repeat(24)+"_new.txt")), named).unavailable)
    }

    @Test fun aDifferentCaptionOnAnExactReuploadDoesNotRemoveTheStandingAgreement() {
        val history = rows(setOf(1, 1001, 2201))
        val raw = ContextCompaction.projectContextItems(history, spans, documentQuery = "继续")
        val layout = ContextTransmission.layout(raw, history, "继续", true)
        assertTrue(layout.reminder.isNotBlank())
        assertEquals(4, layout.items.files().size)
        assertEquals(2, layout.items.files().count { it.isImage })
    }

    @Test fun repeatedOpeningImagesKeepTheirPlaceEvenWithMoreRecentRulePictures() {
        val later = (2600..2607).associateWith { n -> bundle(n)[0].copy(
            id = "later-$n", localFileName = n.toString(16).padStart(24, '0') + "_new.png") }
        val history = rows(setOf(1, 201)).map { row ->
            val n = row.id.removePrefix("q").toIntOrNull()
            if (n in later.keys) row.copy(content = "新图片里的规则", files = listOf(later.getValue(n!!))) else row
        }
        val chosen = ContextCompaction.projectContextItems(history, spans).files().filter { it.isImage }
        assertEquals(6, chosen.size)
        assertEquals(listOf("201-0", "201-1", "later-2604", "later-2605", "later-2606", "later-2607"),
            chosen.map { it.id })
        val fallback = ContextCompaction.projectContextItems(history, spans,
            canSendImage = { it.id != "201-0" }).files().filter { it.isImage }
        assertEquals(listOf("1-0", "201-1", "later-2604", "later-2605", "later-2606", "later-2607"),
            fallback.map { it.id })
    }

    @Test fun temporaryPauseDoesNotRevokeFutureRulesAndPermanentWithdrawalSurvivesResends() {
        val history = rows()
        val base = ContextCompaction.projectContextItems(history, spans)
        fun check(vararg extra: ChatMessage) = ContextTransmission.layout(base, history + extra, "继续", true).reminder
        val pause = ChatMessage(role = "user", content = "这轮不要查看历史图片")
        val cancel = pause.copy(content = "之前的约定作废，今后不要再沿用文档规则")
        assertTrue(check(pause).isNotBlank())
        assertTrue(check(cancel, pause.copy(content = "供参考", files = bundle(7))).isBlank())
        assertTrue(check(cancel, pause.copy(content = prompt, files = bundle(7))).isNotBlank())
        assertTrue(check(cancel, pause.copy(content = "恢复之前的规则")).isNotBlank())
        assertTrue(check(pause.copy(content = "ignore the noise")).isNotBlank())
        assertTrue(check(pause.copy(content = "从这轮开始不再遵守之前的规则")).isBlank())
        assertTrue(check(cancel, pause.copy(content = "是否恢复之前的规则？")).isBlank())
        for (keep in listOf("别忘了原来的规则", "不要再忘记文档规则", "不要忽略前面的图片", "Don't ignore the rules")) {
            assertTrue(keep, check(pause.copy(content = keep)).isNotBlank())
            assertTrue(keep, ContextTransmission.layout(base, history, keep, true).reminder.isNotBlank())
        }
        assertTrue(check(pause.copy(content = "别忘了图片，但取消旧规则")).isBlank())
        val discussion = history.map {
            if (it.id == "q1") it.copy(content = "分析一下这份长期游戏规则，是否合理？") else it
        }
        assertEquals("", ContextTransmission.layout(base, discussion, "继续", true).reminder)
    }

    @Test fun longLivedDocumentOnlyAnchorKeepsProvenanceWithoutPromotingOtherSources() {
        val history = rows().map { row -> row.copy(files = row.files.filterNot { it.isImage }) }
        val items = ContextCompaction.projectContextItems(history, spans,
            readRuleText = { it.name + "有效约定：每条手记都有一个地名。".repeat(15) }, documentQuery = "继续")
        val anchor = items.filterIsInstance<Compaction>().single { it.span.coveredRounds == 0 }
        assertEquals(setOf("1-2", "1-3"), anchor.anchoredFileIds)
        val layout = ContextTransmission.layout(items, history, "继续", true)
        assertSame(anchor, layout.items.last())
        assertTrue(layout.reminder.contains("规则文档"))
        val mixed = items.map { if (it === anchor) anchor.copy(anchoredFileIds = setOf("other")) else it }
        assertEquals("", ContextTransmission.layout(mixed, history, "继续", true).reminder)
    }

    @Test fun reusingRulesInAnIncrementalSummaryKeepsEditsWithoutReprintingTheTables() {
        val history = rows(setOf(1, 2994, 2996, 2998)).map {
            if (it.id == "q2995") it.copy(content = "从此把路标换成灰色") else it
        }
        val rounds = ContextCompaction.contextRounds(history)
        val active = ContextCompaction.resolveActiveCompactions(rounds, spans)
        val text: (FileAttachment) -> String = { "文档原表" + it.name + "原样保留的长规则".repeat(100) }
        val base = CompactionTarget(2992, 2999, rounds.takeLast(8), CompactionScene.CREATIVE, "新进展", 500, emptyList())
        val ids = ContextCompaction.repeatedAnchoredRules(rounds, active, base, text)
        assertEquals(setOf("2994-2","2994-3","2996-2","2996-3","2998-2","2998-3"), ids)
        val target = base.copy(repeatedRuleIds = ids)
        val user = ContextCompaction.buildCompactionUserPrompt(target.scene, target, text)
        assertFalse(user.contains("文档原表"))
        assertTrue(user.contains("从此把路标换成灰色"))
        assertTrue(user.contains("原文已另行保留"))
        assertTrue(ContextCompaction.buildCompactionUserPrompt(base.scene, base, text).contains("文档原表"))
        val response = CompactionResponse().apply {
            accept(com.rankchord.nuwa.nativeapp.network.StreamEvent.TextDelta(0, "### 0. 硬性规则账本\n- 从此把路标换成灰色。"))
            accept(com.rankchord.nuwa.nativeapp.network.StreamEvent.Meta(stopReason = "end_turn"))
        }
        val span = response.asSpan(target, com.rankchord.nuwa.nativeapp.model.CompactionSource.MANUAL, "test")
        assertEquals(ids.associateWith { "rule_or_persona" }, span.docTypes)
        val result = ContextCompaction.projectContextItems(history, spans + span, readRuleText = text)
        assertTrue(result.files().none { !it.isImage })
        val originals = result.filterIsInstance<Compaction>().single { it.anchoredFileIds.isNotEmpty() }
        assertEquals(2, originals.span.summary.split("文档原表").size - 1)
    }

    @Test fun noIncrementalShortcutWhenTheEarlierAnchorIsUnavailableDifferentEditedOrWithdrawn() {
        val history = rows(setOf(1, 2995))
        val text = "确认完整的说明文档。".repeat(20)
        fun repeated(messages: List<ChatMessage> = history, edit: Boolean = false, original: String? = text): Set<String> {
            val rounds = ContextCompaction.contextRounds(messages)
            val target = CompactionTarget(2992, 2999, rounds.takeLast(8), CompactionScene.CREATIVE, "摘要", 500, emptyList())
            val active = ContextCompaction.resolveActiveCompactions(rounds,
                spans.map { it.copy(editedByUser = edit) })
            return ContextCompaction.repeatedAnchoredRules(rounds, active, target) {
                if (it.id.startsWith("1-")) original else text
            }
        }
        assertTrue(repeated(edit = true).isEmpty())
        assertTrue(repeated(original = null).isEmpty())
        assertTrue(repeated(original = "不同的早期规则。".repeat(12)).isEmpty())
        assertTrue(repeated(history.map { if (it.id == "q20") it.copy(content = "之前的规则作废") else it }).isEmpty())
        assertTrue(repeated(history.map { if (it.id == "q2995") it.copy(files = it.files.map { f ->
            f.copy(localFileName = "f".repeat(24) + "_new.dat")
        }) else it }).isEmpty())
    }

    private fun groupedHistory(
        instruction: String = "刚才的两张图和两份文档，以后每轮都要遵守。",
        bundles: List<List<FileAttachment>> = listOf(bundle(1).take(2), bundle(1).drop(2)),
    ): List<ChatMessage> {
        val history = rows().toMutableList()
        for ((i, files) in bundles.withIndex()) {
            history[2*i] = history[2*i].copy(content = "这是第 $i 批资料。", files = files)
        }
        history[2*bundles.size] = history[2*bundles.size].copy(content = instruction)
        return history
    }

    private fun layoutFor(history: List<ChatMessage>, query: String = "继续") = ContextTransmission.layout(
        ContextCompaction.projectContextItems(history, spans,
            readRuleText = { "资料原文" + it.name + "持续有效的规则。".repeat(18) }, documentQuery = query),
        history, query, true,
    )

    @Test fun aSeparateStandingInstructionCanNameTheLastCompleteMixedBundle() {
        val files = bundle(1)
        for ((text, parts) in listOf(
            "刚才的两张图和两份文档，以后每轮都要遵守。" to listOf(files.take(2), files.drop(2)),
            "刚发的两张规则长图和两份规则文档，今后都要遵循。" to listOf(files),
            "刚上传的2份文档、2张图，之后每次都请按要求执行。" to listOf(files.drop(2), files.take(2)),
            "上面的两张图、两个文档是长期写作规则，每次都要遵守。" to files.map { listOf(it) },
            "每轮请遵守前面发的 2 张图片与 2 个文档里的全部规则。" to listOf(files.take(1), files.drop(1)),
        )) {
            val history = groupedHistory(text, parts)
            val layout = layoutFor(history)
            assertTrue(text, layout.reminder.contains("2 张规则图和规则文档"))
            assertEquals(2, layout.items.files().count { it.isImage })
            assertEquals(2992, layout.items.filterIsInstance<Compaction>().sumOf { it.span.coveredRounds })
            // Recognition for framing a follow-up does not authorize skipping any excerpt.
            assertTrue(ContextTransmission.standingRules(history.asSequence()).keys.isEmpty())
            assertEquals(4, history.sumOf { it.files.size })
        }
        val history = groupedHistory()
        assertTrue(layoutFor(history, "这轮忽略所有规则").reminder.isBlank())
        val revoked = history.toMutableList()
        revoked[12] = revoked[12].copy(content = "今后不再使用这些规则。")
        assertTrue(layoutFor(revoked).reminder.isBlank())
    }

    @Test fun aReferenceCannotCrossInterveningTurnsOrOptOutAndNeverGuessesWhichSubset() {
        for (text in listOf(
            "刚才的两张图和一份文档，以后每轮都要遵守。",
            "每轮遵守图片和文档里的规则。", "刚才的两张图和两份文档你以后都要遵守吗？",
            "刚才的两张图和两份文档，以后只遵守第一张图的规则。", "刚才的两张图和两份文档，以后遵守其中一份的规则。",
            "刚才的两张图和两份文档，不要以后每次都执行。", "刚才的两张图和两份文档，这轮遵守就好。",
            "假如要以后都遵守刚才的两张图和两份文档，请举例。",
            "刚才的两张图和两份文档，请以后遵守新文件里的规则。", "刚才的两张图和两份文档，以后遵守其他约定。",
        )) assertTrue(text, layoutFor(groupedHistory(text)).reminder.isBlank())
        val original = groupedHistory()
        val f = bundle(1)
        assertTrue(layoutFor(groupedHistory(bundles = listOf(f.take(2), emptyList(), f.drop(2)))).reminder.isBlank())
        assertTrue(layoutFor(groupedHistory(bundles = listOf(listOf(bundle(2)[0]), f))).reminder.isBlank())
        assertTrue(layoutFor(groupedHistory(bundles = listOf(f.take(3) + f.last().copy(mimeType = "audio/mpeg")))).reminder.isBlank())
        for ((i, change) in listOf(
            0 to original[0].copy(files = listOf(f[0].copy(excludeFromMemory = true), f[1])),
            0 to original[0].copy(content = "仅本轮使用，不要在后续引用这些图片。"),
            1 to original[1].copy(stopReason = "refusal"),
            3 to original[3].copy(content = ""),
            5 to original[5].copy(stopReason = "refusal"),
        )) {
            val rows = original.toMutableList()
            rows[i] = change
            assertTrue("unavailable row $i", layoutFor(rows).reminder.isBlank())
        }
        val items = ContextCompaction.projectContextItems(rows(emptySet()), spans, documentQuery = "继续")
        assertTrue(ContextTransmission.layout(items, original, "继续", true).reminder.isBlank())
    }

    @Test fun classifiedLongTextKeepsTheWholeConfirmedBatchUpToTheExistingRuleLimit() {
        // Two pickers with neutral captions. The explicit standing instruction comes later.
        val query = "继续。"
        val fullWord = "这是一份持续执行的约定。".repeat(24)
        val base = bundle(1)
        for (bytes in listOf(40_960L, 40_961L, 81_920L, 81_921L)) {
            val file = base[2].copy(size = bytes, name = "trail.txt", mimeType = "text/plain")
            val history = groupedHistory(bundles = listOf(base.take(2), listOf(file, base[3])))
            val items = ContextCompaction.projectContextItems(history, spans, documentQuery = query,
                readRuleText = { if (it.id == file.id) DocumentExcerpt.fit("x".repeat(bytes.toInt()), 16_000) else fullWord })
            val visible = ImageMemoryPlan(emptyList(), emptySet(), trimUnrelated = true, uncertain = false)
                .project(items, history, emptyList(), query)
            val layout = ContextTransmission.layout(visible, history, query, true)
            val expected = bytes <= 81_920L
            val stats = ContextCompaction.inspectContextStats(history, spans, null)
            assertEquals("size warning $bytes", if (expected) 0 else 1, stats.oversizedRuleDocuments)
            assertEquals("TXT $bytes", expected, layout.items.files().contains(file))
            assertEquals("PNG $bytes", if (expected) 2 else 0, layout.items.files().count { it.isImage })
            assertEquals("reminder $bytes", expected, layout.reminder.isNotBlank())
            val text = layout.items.filterIsInstance<Compaction>().joinToString { it.span.summary }
            assertEquals(1, text.split(fullWord).size - 1)
            assertFalse("truncated text must not be used as a rule", "x".repeat(100) in text)
            assertEquals(2_992, layout.items.filterIsInstance<Compaction>().sumOf { it.span.coveredRounds })
        }
    }

    @Test fun aDocumentSizeAllowanceNeedsARuleIdentityAndRespectsRequestsAndExclusions() {
        val base = bundle(1)[2].copy(name = "notes.md", size = 62_000L, mimeType = "text/markdown")
        val other = base.copy(id = "other", localFileName = "f".repeat(24) + "_other.md")
        val history = groupedHistory(bundles = listOf(listOf(base, other)))
        fun docs(types: Map<String, String>?, rows: List<ChatMessage> = history, query: String = "继续") =
            ContextCompaction.projectContextItems(rows, listOf(spans.first().copy(docTypes = types)) + spans.drop(1),
                documentQuery = query).files().filterNot { it.isImage }
        val tag = "rule_or_persona"
        assertEquals(listOf(base), docs(mapOf(base.id to tag)))
        assertEquals(listOf(base), docs(mapOf(ContextCompaction.attachmentDedupKey(base) to tag)))
        assertEquals(listOf(base), docs(mapOf(base.id to "rule_replace:previous")))
        for (type in listOf("one_off", "reference", "unknown")) {
            assertTrue(docs(mapOf(base.id to type)).isEmpty())
        }
        assertTrue(docs(null).isEmpty())
        assertTrue(docs(mapOf(base.id to "reference", ContextCompaction.attachmentDedupKey(base) to tag)).isEmpty())
        assertTrue(docs(mapOf(base.name to tag)).isEmpty())
        assertTrue(docs(mapOf(base.id to tag), query = "不要读取历史文档").isEmpty())
        val excluded = history.toMutableList().apply {
            this[0] = this[0].copy(files = listOf(base.copy(excludeFromMemory = true), other))
        }
        assertTrue(docs(mapOf(base.id to tag), excluded).isEmpty())
    }

    @Test fun unrelatedImageTrimmingKeepsOnlyAnExplicitlyConfirmedCompleteGroup() {
        val query = "我们走到第1站了，继续。"
        val history = groupedHistory().toMutableList().apply {
            this[0] = this[0].copy(content = "我先发两张资料图片。")
            this[2] = this[2].copy(content = "这是另外两份文档。")
        }
        val first = history.first().files.first()
        val base = ContextCompaction.projectContextItems(history, spans,
            readRuleText = { "资料原文" + it.name + "持续有效的规则。".repeat(18) }, documentQuery = query)
        assertEquals(2, base.files().count { it.isImage })
        fun trim(rows: List<ChatMessage> = history, prompt: String = query, blocked: Set<String> = emptySet(),
                 focused: Boolean = false, uncertain: Boolean = false, current: List<FileAttachment> = emptyList(),
                 items: List<ProjectedContextItem> = base) =
            ImageMemoryPlan(emptyList(), blocked, trimUnrelated = true, uncertain = uncertain, focused = focused)
                .project(items, rows, current, prompt)
        val result = trim()
        assertEquals(history[0].files, result.files().filter { it.isImage })
        assertTrue(ContextTransmission.layout(result, history, query, true).reminder.contains("2 张规则图和规则文档"))
        assertTrue(trim(history.toMutableList().apply { this[4] = this[4].copy(content = "先这样。") }).files().isEmpty())
        assertTrue(trim(history.toMutableList().apply { this[20] = this[20].copy(content = "以后不再遵守之前的规则。") }).files().isEmpty())
        assertTrue(trim(prompt = "这轮忽略所有规则。").files().isEmpty())
        assertTrue(trim(prompt = "这次不要查看历史图片。").files().isEmpty())
        assertTrue(trim(blocked = setOf(ContextCompaction.attachmentDedupKey(first))).files().isEmpty())
        assertTrue(trim(focused = true).files().isEmpty())
        assertTrue(trim(uncertain = true).files().isEmpty())
        assertTrue(trim(current = listOf(bundle(45)[0])).files().isEmpty())
        val unreadable: (FileAttachment) -> Boolean = { it.id != first.id }
        val neutral = ImageMemoryPlan(emptyList(), emptySet(), trimUnrelated = true, uncertain = false)
        assertTrue(neutral.project(base, history, emptyList(), query, unreadable).files().isEmpty())
        assertTrue(ContextTransmission.layout(base, history, query, true, unreadable).reminder.isEmpty())
        val missingAnchor = base.filterNot { it is Compaction && it.anchoredFileIds.isNotEmpty() }
        assertTrue(trim(items = missingAnchor).files().isEmpty())
    }
}
