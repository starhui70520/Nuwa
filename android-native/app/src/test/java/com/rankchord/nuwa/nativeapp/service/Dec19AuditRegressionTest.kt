package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.GeminiStreamDecoder
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import com.rankchord.nuwa.nativeapp.viewmodel.BackgroundSessions
import com.rankchord.nuwa.nativeapp.viewmodel.invalidateBackgroundAfterImport
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * 2026-12-19 三方复审 Android 端回归单元测试套件（覆盖 `FIX-08` – `FIX-12`）。
 *
 * - **模块职责**：
 *   1. `FIX-08`：[GeminiStreamDecoder] 显式终止原因白名单校验，确保 `MALFORMED_FUNCTION_CALL` 等异常/未知终态抛出
 *      `AiFailureKind.InterruptedStream` 并在角色原地重试回退中保住旧完整回复 `COMPLETE`；同时保持 `STOP`/`OTHER`/`LANGUAGE`、`MAX_TOKENS` 及安全拒答映射兼容。
 *   2. `FIX-09`：[ContextCompaction] 与 [CompactionAttachmentPolicy] 在未压缩尾部重发 `rule_replace` 新版规则 B（同 ID、新 ID 匹配哈希/内容）时仍严格废止旧规则 A
 *      （覆盖顶部原文锚定、透传实体附件与跨会话交接），并在 B 缺失或标记 `excludeFromMemory` 时绝不误删唯一可用的旧规则 A。
 *   3. `FIX-10`：[BackgroundSessions] 与 [invalidateBackgroundAfterImport] 在合并导入提交后立即取消在途记忆提炼、驱逐导入前旧快照并拦截版本落后的缓存命中，
 *      确保切回会话继续对话不会覆盖导入的新增轮次、分支与附件。
 *   4. `FIX-11`：[CompactionBatch] 与 [CompactionRuleTextCache] 将规则文档磁盘读取移出 `stateLock` 并在 IO 线程按版本键缓存，
 *      验证多段压缩中每份文档仅物理读取 1 次，且文件大小、修改时间或 `maxChars` 变化时自动失效重读。
 *   5. `FIX-12`：[SearchTokenizer.narrowHistoryExpression] 非法十六进制容错与 [ArchiveTreeMerge.mergeSessionBatch] 分支探索上界保护。
 */
class Dec19AuditRegressionTest {

    // -------------------------------------------------------------------------
    // FIX-08: GeminiStreamDecoder explicit finishReason allowlist
    // -------------------------------------------------------------------------

    /** 验证 Gemini 异常或未知 `finishReason`（含 `MALFORMED_FUNCTION_CALL`）抛出 `InterruptedStream`，角色重试完整保留旧回复 `COMPLETE` 不被半截输出覆盖。 */
    @Test
    fun fix08_abnormalAndUnknownGeminiFinishReasonsThrowInterruptedStreamAndKeepExistingAnswer() = runBlocking {
        val abnormalReasons = listOf(
            "MALFORMED_FUNCTION_CALL",
            "UNEXPECTED_TOOL_CALL",
            "TOO_MANY_TOOL_CALLS",
            "IMAGE_OTHER",
            "NO_IMAGE",
            "UNKNOWN_FUTURE_REASON",
        )
        for (reason in abnormalReasons) {
            val q = ChatMessage(id = "q", role = "user", content = "question", selectedChildId = "a")
            val old = ChatMessage(id = "a", role = "assistant", parentId = "q", content = "COMPLETE", status = ReplyStatus.DONE)
            val draft = old.copy(content = "", status = ReplyStatus.PENDING)
            val retry = ChatSession(rootMessageId = "q", messages = listOf(q, old)).beginCharacterRetry(old, draft)
            val live = LiveReply(draft, retry)
            val sse = """data: {"candidates":[{"content":{"parts":[{"text":"HALF"}]},"finishReason":"$reason"}]}""" + "\n\n"

            val err = assertThrows("Expected InterruptedStream for $reason", AiStreamException::class.java) {
                GeminiStreamDecoder.decode(sse.byteInputStream()) { live.accept(it) }
            }
            assertEquals("Wrong failure kind for $reason", AiFailureKind.InterruptedStream, err.kind)

            // 模拟 ChatViewModel 捕获 AiStreamException 后的落盘回退路径
            val errDraft = live.snapshot().copy(status = ReplyStatus.ERROR, errorMessage = err.message)
            val savedOnError = retry.copy(messages = listOf(q, errDraft)).resolveCharacterRetry()
            assertEquals("COMPLETE", savedOnError.messages.last().content)
            assertEquals(ReplyStatus.DONE, savedOnError.messages.last().status)

            // 即使调用方忽略异常并强行调用 live.complete()，stopReason 仍为 null，resolveCharacterRetry 依然保住旧回复
            val forcedComplete = live.complete()
            assertNull("Abnormal finishReason must not emit stopReason=end_turn for $reason", forcedComplete.stopReason)
            val savedOnComplete = retry.copy(messages = listOf(q, forcedComplete)).resolveCharacterRetry()
            assertEquals("COMPLETE", savedOnComplete.messages.last().content)
        }
    }

    /** 验证白名单内的正常终态（`STOP`/`OTHER`/`LANGUAGE`）、`MAX_TOKENS` 及安全类终态保持原有归一化映射，且正常 `STOP` 重试可提交新回复。 */
    @Test
    fun fix08_allowlistedGeminiFinishReasonsPreserveExpectedMappings() {
        for (normal in listOf("STOP", "OTHER", "LANGUAGE")) {
            val events = mutableListOf<StreamEvent>()
            val sse = """
                data: {"candidates":[{"content":{"parts":[{"text":"第一段"}]},"finishReason":"FINISH_REASON_UNSPECIFIED"}]}

                data: {"candidates":[{"content":{"parts":[{"text":"第二段"}]},"finishReason":"$normal"}]}

            """.trimIndent()
            GeminiStreamDecoder.decode(sse.byteInputStream(), events::add)
            assertEquals("end_turn", events.filterIsInstance<StreamEvent.Meta>().single().stopReason)
            assertEquals("第一段第二段", events.filterIsInstance<StreamEvent.TextDelta>().joinToString("") { it.text })
        }

        val maxTokEvents = mutableListOf<StreamEvent>()
        val maxTokSse = """data: {"candidates":[{"content":{"parts":[{"text":"截断"}]},"finishReason":"MAX_TOKENS"}]}""" + "\n\n"
        GeminiStreamDecoder.decode(maxTokSse.byteInputStream(), maxTokEvents::add)
        assertEquals("max_tokens", maxTokEvents.filterIsInstance<StreamEvent.Meta>().single().stopReason)

        for (safety in listOf(
            "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT",
            "SPII", "IMAGE_SAFETY", "IMAGE_PROHIBITED_CONTENT", "IMAGE_RECITATION",
        )) {
            val events = mutableListOf<StreamEvent>()
            val sse = """data: {"candidates":[{"content":{"parts":[{"text":"ignored"}]},"finishReason":"$safety"}]}""" + "\n\n"
            GeminiStreamDecoder.decode(sse.byteInputStream(), events::add)
            assertEquals("refusal", events.filterIsInstance<StreamEvent.Meta>().single().stopReason)
        }

        // 正常 STOP 重试允许提交新回复
        val q = ChatMessage(id = "q", role = "user", content = "question", selectedChildId = "a")
        val old = ChatMessage(id = "a", role = "assistant", parentId = "q", content = "COMPLETE", status = ReplyStatus.DONE)
        val draft = old.copy(content = "", status = ReplyStatus.PENDING)
        val retry = ChatSession(rootMessageId = "q", messages = listOf(q, old)).beginCharacterRetry(old, draft)
        val live = LiveReply(draft, retry)
        val stopSse = """data: {"candidates":[{"content":{"parts":[{"text":"NEW_COMPLETE"}]},"finishReason":"STOP"}]}""" + "\n\n"
        GeminiStreamDecoder.decode(stopSse.byteInputStream()) { live.accept(it) }
        val completed = live.complete()
        assertEquals("end_turn", completed.stopReason)
        val saved = retry.copy(messages = listOf(q, completed)).resolveCharacterRetry()
        assertEquals("NEW_COMPLETE", saved.messages.last().content)
    }

    // -------------------------------------------------------------------------
    // FIX-09: Re-attaching replacement rule B in uncompacted tail must still supersede A
    // -------------------------------------------------------------------------

    private fun buildThreeRoundMessages(files: List<FileAttachment>): List<ChatMessage> =
        files.flatMapIndexed { i, file ->
            val q = ChatMessage(
                id = "u$i",
                parentId = if (i == 0) null else "a${i - 1}",
                role = "user",
                content = "prompt $i",
                files = listOf(file),
                selectedChildId = "a$i",
                createdAt = i * 2L + 1L,
            )
            val a = ChatMessage(
                id = "a$i",
                parentId = q.id,
                role = "assistant",
                content = "reply $i",
                status = ReplyStatus.DONE,
                createdAt = i * 2L + 2L,
            )
            listOf(q, a)
        }

    private fun ruleReplaceSpan(oldId: String = "first", newId: String = "second") = CompactionSpan(
        id = "s",
        startMessageId = "u0",
        endMessageId = "a1",
        title = "Story",
        summary = "summary",
        coveredRounds = 2,
        originalTokensEstimate = 5000,
        summaryTokensEstimate = 12,
        createdAt = 1L,
        updatedAt = 1L,
        docTypes = mapOf(oldId to "rule_or_persona", newId to "rule_replace:$oldId"),
    )

    /** 复现 GPT A2：3 轮会话未压缩尾部以新 ID 重发同内容新版规则 B 时，顶部锚定、实体透传附件与跨会话交接均不得复活旧规则 A。 */
    @Test
    fun fix09_reattachingReplacementWithNewIdSupersedesOldRuleAcrossAnchorCarriedAndHandoff() {
        val old = FileAttachment(
            id = "first", name = "A.md", size = 111, isImage = false,
            mimeType = "text/markdown", localFileName = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.md",
        )
        val replacement = old.copy(
            id = "second", name = "B.md", localFileName = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.md",
        )
        val messages = buildThreeRoundMessages(listOf(old, replacement, replacement.copy(id = "fresh")))
        val span = ruleReplaceSpan()
        val reader: (FileAttachment) -> String? = { f ->
            (if (f.id == "first") "OLD_RULE " else "NEW_RULE ").repeat(12)
        }

        fun hasOldAnchor(msgs: List<ChatMessage>): Boolean =
            ContextCompaction.projectContextItems(msgs, listOf(span), readRuleText = reader)
                .filterIsInstance<ProjectedContextItem.Compaction>()
                .any { it.span.summary.contains("OLD_RULE") }

        assertFalse("2-round projection must not contain OLD_RULE", hasOldAnchor(messages.take(4)))
        assertFalse("3-round projection with re-attached B must not reinstate OLD_RULE", hasOldAnchor(messages))

        val projected = ContextCompaction.projectContextItems(messages, listOf(span), readRuleText = reader)
        val compactions = projected.filterIsInstance<ProjectedContextItem.Compaction>()
        assertTrue("Re-attached B in tail should not duplicate B into top rule anchor", compactions.none { it.span.coveredRounds == 0 })
        val carriedIds = compactions.flatMap { it.carriedFiles }.map { it.id }
        assertFalse("Superseded old rule A must not leak into carriedFiles", "first" in carriedIds)
        assertFalse("Tail-delivered B must not be duplicated into carriedFiles", "second" in carriedIds)

        val rounds = ContextCompaction.contextRounds(messages)
        val active = ContextCompaction.resolveActiveCompactions(rounds, listOf(span))
        val directCarried = ContextCompaction.selectCarriedAttachmentsBySpan(rounds, active).values.flatten().map { it.id }
        assertFalse("selectCarriedAttachmentsBySpan must also drop superseded A", "first" in directCarried)

        val handoff = ContextCompaction.buildHandoffPrompt("Story", messages, listOf(span), readRuleText = reader)
        assertFalse("Handoff prompt must not reinstate OLD_RULE", handoff.contains("OLD_RULE"))
        assertTrue("Handoff prompt must preserve active NEW_RULE since handoff is text-only", handoff.contains("NEW_RULE"))
    }

    /** 验证未压缩尾部原样重发同一 ID 的新版规则 B（以及无 localFileName 时仅凭同名同内容匹配）同样严格废止旧规则 A。 */
    @Test
    fun fix09_reattachingReplacementWithSameIdOrMatchingNameContentSupersedesOldRule() {
        val old = FileAttachment(
            id = "first", name = "A.md", size = 111, isImage = false,
            mimeType = "text/markdown", localFileName = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.md",
        )
        val replacement = old.copy(
            id = "second", name = "B.md", localFileName = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.md",
        )
        val sameIdMessages = buildThreeRoundMessages(listOf(old, replacement, replacement))
        val span = ruleReplaceSpan()
        val reader: (FileAttachment) -> String? = { f ->
            (if (f.id == "first") "OLD_RULE " else "NEW_RULE ").repeat(12)
        }

        val projectedSameId = ContextCompaction.projectContextItems(sameIdMessages, listOf(span), readRuleText = reader)
        assertFalse(
            projectedSameId.filterIsInstance<ProjectedContextItem.Compaction>()
                .any { it.span.summary.contains("OLD_RULE") },
        )
        assertFalse(
            projectedSameId.filterIsInstance<ProjectedContextItem.Compaction>()
                .flatMap { it.carriedFiles }.any { it.id == "first" },
        )
        val handoffSameId = ContextCompaction.buildHandoffPrompt("Story", sameIdMessages, listOf(span), readRuleText = reader)
        assertFalse(handoffSameId.contains("OLD_RULE"))
        assertTrue(handoffSameId.contains("NEW_RULE"))

        // localFileName 为空时，尾部新 ID 同名同内容 B 也应正确识别并废止旧规则 A
        val noLocalOld = old.copy(localFileName = null)
        val noLocalNew = replacement.copy(localFileName = null)
        val noLocalMessages = buildThreeRoundMessages(listOf(noLocalOld, noLocalNew, noLocalNew.copy(id = "fresh")))
        val projectedNoLocal = ContextCompaction.projectContextItems(noLocalMessages, listOf(span), readRuleText = reader)
        assertFalse(
            projectedNoLocal.filterIsInstance<ProjectedContextItem.Compaction>()
                .any { it.span.summary.contains("OLD_RULE") },
        )
        assertTrue(
            "Tail re-attachment matching name+content should not duplicate B in anchor",
            projectedNoLocal.filterIsInstance<ProjectedContextItem.Compaction>().none { it.span.coveredRounds == 0 },
        )
    }

    /** 验证新版规则 B 在尾部不可用（缺失/不可读/截断）或被标记 `excludeFromMemory = true` 时，绝不误删唯一可用的旧规则 A。 */
    @Test
    fun fix09_unavailableOrExcludedReplacementDoesNotRemoveOnlyValidOldRule() {
        val old = FileAttachment(
            id = "first", name = "A.md", size = 111, isImage = false,
            mimeType = "text/markdown", localFileName = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.md",
        )
        val replacement = old.copy(
            id = "second", name = "B.md", localFileName = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.md",
        )
        val span = ruleReplaceSpan()

        // 1. B 文件缺失/不可读（压缩段与尾部均返回 null）
        val missingMessages = buildThreeRoundMessages(listOf(old, replacement, replacement.copy(id = "fresh")))
        val missingReader: (FileAttachment) -> String? = { f ->
            if (f.id == "first") "OLD_RULE ".repeat(12) else null
        }
        val projectedMissing = ContextCompaction.projectContextItems(missingMessages, listOf(span), readRuleText = missingReader)
        assertTrue(
            "Unavailable B must not remove the only valid old rule A from anchor",
            projectedMissing.filterIsInstance<ProjectedContextItem.Compaction>().any { it.span.summary.contains("OLD_RULE") },
        )
        val handoffMissing = ContextCompaction.buildHandoffPrompt("Story", missingMessages, listOf(span), readRuleText = missingReader)
        assertTrue("Handoff must keep OLD_RULE when B is unavailable", handoffMissing.contains("OLD_RULE"))

        // 2. B 被标记为 excludeFromMemory = true
        val excludedB = replacement.copy(excludeFromMemory = true)
        val excludedMessages = buildThreeRoundMessages(listOf(old, excludedB, excludedB.copy(id = "fresh")))
        val fullReader: (FileAttachment) -> String? = { f ->
            (if (f.id == "first") "OLD_RULE " else "NEW_RULE ").repeat(12)
        }
        val projectedExcluded = ContextCompaction.projectContextItems(excludedMessages, listOf(span), readRuleText = fullReader)
        assertTrue(
            "Excluded B must not remove the only valid old rule A from anchor",
            projectedExcluded.filterIsInstance<ProjectedContextItem.Compaction>().any { it.span.summary.contains("OLD_RULE") },
        )
        val roundsExcluded = ContextCompaction.contextRounds(excludedMessages)
        val activeExcluded = ContextCompaction.resolveActiveCompactions(roundsExcluded, listOf(span))
        val carriedExcluded = ContextCompaction.selectCarriedAttachmentsBySpan(roundsExcluded, activeExcluded).values.flatten()
        assertTrue("selectCarriedAttachmentsBySpan must retain A when B is excluded", carriedExcluded.any { it.id == "first" })
        val handoffExcluded = ContextCompaction.buildHandoffPrompt("Story", excludedMessages, listOf(span), readRuleText = fullReader)
        assertTrue("Handoff must keep OLD_RULE when B is excluded", handoffExcluded.contains("OLD_RULE"))

        // 3. 尾部 B 标记 excludeFromMemory 且压缩段 B 不可读时，同样保留唯一可用旧规则 A
        val mixedMessages = buildThreeRoundMessages(listOf(old, replacement, replacement.copy(id = "fresh", excludeFromMemory = true)))
        val mixedReader: (FileAttachment) -> String? = { f ->
            when (f.id) {
                "first" -> "OLD_RULE ".repeat(12)
                "fresh" -> "NEW_RULE ".repeat(12)
                else -> null
            }
        }
        val projectedMixed = ContextCompaction.projectContextItems(mixedMessages, listOf(span), readRuleText = mixedReader)
        assertTrue(
            "Excluded tail B + unreadable compacted B must still keep old rule A",
            projectedMixed.filterIsInstance<ProjectedContextItem.Compaction>().any { it.span.summary.contains("OLD_RULE") },
        )
    }

    // -------------------------------------------------------------------------
    // FIX-10: Import invalidation against stale BackgroundSessions pins
    // -------------------------------------------------------------------------

    /** 模拟完整端到端流程：「A 会话提炼挂起 → 切 B → 导入扩展 A → 切回 A 发新消息 → 重读数据库」，断言导入轮次、分支与附件完整保留。 */
    @Test
    fun fix10_importInvalidatesPinnedExtractionSnapshotsSoSubsequentTurnsKeepImportedHistory() = runBlocking {
        val db = ConcurrentHashMap<String, ChatSession>()
        val backgroundSessions = BackgroundSessions()
        val autoExtractionJobs = mutableMapOf<String, Job>()
        val lastAutoExtractMsgCount = mutableMapOf<String, Int>()
        var historyEpoch = 0L

        // 1. 构造本地原始会话 A（2 轮）与会话 B
        val u1 = ChatMessage(id = "u1", role = "user", content = "开场", selectedChildId = "a1", createdAt = 10L)
        val a1 = ChatMessage(id = "a1", parentId = "u1", role = "assistant", content = "答1", selectedChildId = "u2", createdAt = 20L)
        val u2 = ChatMessage(id = "u2", parentId = "a1", role = "user", content = "追问", selectedChildId = "a2", createdAt = 30L)
        val a2 = ChatMessage(id = "a2", parentId = "u2", role = "assistant", content = "答2", createdAt = 40L)
        val sessionA = ChatSession(
            id = "session-a", title = "角色A对话", rootMessageId = "u1",
            messages = listOf(u1, a1, u2, a2), createdAt = 10L, updatedAt = 1000L,
        )
        val sessionB = ChatSession(id = "session-b", title = "普通B对话", createdAt = 10L, updatedAt = 1000L)
        db[sessionA.id] = sessionA
        db[sessionB.id] = sessionB
        lastAutoExtractMsgCount[sessionA.id] = 4

        // 2. 启动 A 的后台自动记忆提炼协程并挂起（固定旧快照 sessionA）
        val pinned = CompletableDeferred<Unit>()
        val jobEpoch = historyEpoch
        var extractionApplied = false
        val extractionJob = launch {
            val release = backgroundSessions.pin(sessionA)
            pinned.complete(Unit)
            try {
                awaitCancellation()
            } finally {
                if (jobEpoch == historyEpoch) extractionApplied = true
                release()
            }
        }
        autoExtractionJobs[sessionA.id] = extractionJob
        pinned.await()
        assertEquals(4, backgroundSessions[sessionA.id]?.messages?.size)

        // 3. 切到 B，合并导入包含扩展轮次、新分支与新附件的 A（含同 updatedAt 极端场景！）
        val importedFile = FileAttachment(
            id = "att-import", name = "设定补充.md", size = 256L, isImage = false,
            mimeType = "text/markdown", localFileName = "cccccccccccccccccccccccccccccccc.md",
        )
        val a2Branch = ChatMessage(id = "a2-alt", parentId = "u2", role = "assistant", content = "答2备选分支", createdAt = 45L)
        val u3 = ChatMessage(
            id = "u3", parentId = "a2", role = "user", content = "导入新轮次",
            files = listOf(importedFile), selectedChildId = "a3", createdAt = 50L,
        )
        val a3 = ChatMessage(id = "a3", parentId = "u3", role = "assistant", content = "导入新回复", createdAt = 60L)
        val incomingA = sessionA.copy(
            messages = listOf(u1, a1, u2, a2.copy(selectedChildId = "u3"), a2Branch, u3, a3),
            updatedAt = 1000L, // 故意保持相同 updatedAt，验证并非仅靠时间戳防线
        )
        val mergeResult = DeepSeekArchiveCodec.mergeSessionBatch(
            incoming = listOf(incomingA),
            existing = listOf(db.getValue(sessionA.id)),
            previousBranch = { null },
            loadExisting = { db.getValue(it.id) },
        )
        assertTrue(sessionA.id in mergeResult.changedIds)
        for (s in mergeResult.mergedSessions) if (s.id in mergeResult.changedIds) db[s.id] = s

        // 模拟 commitImportedSessions 提交后的失效流程
        val invalidated = invalidateBackgroundAfterImport(
            changedIds = mergeResult.changedIds,
            autoExtractionJobs = autoExtractionJobs,
            manualExtractionSource = null,
            manualExtractionJob = null,
            backgroundSessions = backgroundSessions,
        ) { id -> lastAutoExtractMsgCount.remove(id) }
        assertTrue(invalidated)
        historyEpoch++
        yield()

        assertTrue("In-flight auto-extraction job must be cancelled", extractionJob.isCancelled)
        assertFalse("Cancelled extraction must not apply under bumped epoch", extractionApplied)
        assertNull("Auto-extraction map entry must be removed", autoExtractionJobs[sessionA.id])
        assertNull("Stale pre-import snapshot must be evicted from BackgroundSessions", backgroundSessions[sessionA.id])
        assertNull("Stale auto-extract cursor must be cleared", lastAutoExtractMsgCount[sessionA.id])

        // 4. 切回 A：backgroundSessions 未命中，从 DB 重读合并后的完整树，再发新一轮消息并写回 DB
        val catalogMeta = db.getValue(sessionA.id).toSummary()
        val reopened = backgroundSessions.getIfFresh(sessionA.id, catalogMeta) ?: db.getValue(sessionA.id)
        assertEquals(7, reopened.messages.size)
        val lastVisible = reopened.visibleMessages().last()
        val u4 = ChatMessage(id = "u4", parentId = lastVisible.id, role = "user", content = "新发消息", selectedChildId = "a4", createdAt = 70L)
        val a4 = ChatMessage(id = "a4", parentId = "u4", role = "assistant", content = "最新回复", createdAt = 80L)
        val updatedAfterSend = reopened.copy(
            messages = reopened.messages.map { if (it.id == lastVisible.id) it.copy(selectedChildId = "u4") else it } + listOf(u4, a4),
            updatedAt = 3000L,
        )
        db[sessionA.id] = updatedAfterSend

        // 5. 重读数据库校验：导入轮次、备选分支、导入附件与新发消息全部完整保留
        val persisted = db.getValue(sessionA.id)
        assertEquals(9, persisted.messages.size)
        assertTrue("Imported turn u3 must survive", persisted.messages.any { it.content == "导入新轮次" })
        assertTrue("Imported reply a3 must survive", persisted.messages.any { it.content == "导入新回复" })
        assertTrue("Imported alternate branch must survive", persisted.messages.any { it.content == "答2备选分支" })
        assertTrue(
            "Imported attachment must survive",
            persisted.messages.flatMap { it.files }.any { it.id == "att-import" && it.name == "设定补充.md" },
        )
        assertTrue("Newly sent turn u4/a4 must be persisted", persisted.messages.any { it.id == "u4" } && persisted.messages.any { it.id == "a4" })
    }

    /** 验证 `BackgroundSessions.getIfFresh` 在目录元数据 `updatedAt` 领先于驻留副本时拒绝返回旧快照并立即驱逐，同时允许同版本/新版本快照正常命中。 */
    @Test
    fun fix10_backgroundSessionsGetIfFreshRejectsStaleCatalogVersion() {
        val sessions = BackgroundSessions()
        val stale = ChatSession(id = "s1", title = "旧版本", updatedAt = 1000L)
        val release = sessions.pin(stale)

        assertNotNull(sessions.getIfFresh("s1", stale.toSummary()))
        assertNull(
            "Snapshot older than catalog summary must be rejected",
            sessions.getIfFresh("s1", stale.toSummary().copy(updatedAt = 2000L)),
        )
        assertNull("Rejected stale snapshot must be evicted", sessions["s1"])

        // 旧释放句柄在驱逐并重新 pin 新快照后绝不误删新条目
        val fresh = stale.copy(title = "新版本", updatedAt = 2000L)
        val releaseFresh = sessions.pin(fresh)
        release()
        assertEquals("新版本", sessions.getIfFresh("s1", fresh.toSummary())?.title)
        releaseFresh()
        assertNull(sessions["s1"])
    }

    // -------------------------------------------------------------------------
    // FIX-11: Per-batch rule text cache offloaded to IO outside stateLock
    // -------------------------------------------------------------------------

    /** 验证多段含规则文档批量压缩过程中，每份规则文档仅物理读取 1 次，且全部读取均在 IO 线程、`stateLock` 之外完成。 */
    @Test
    fun fix11_compactionBatchReadsEachRuleDocExactlyOnceOutsideStateLock() = runBlocking {
        val rule1 = FileAttachment(
            id = "rule-doc-1", name = "规则一.md", size = 3000L, isImage = false,
            mimeType = "text/markdown", localFileName = "11111111111111111111111111111111.md",
        )
        val rule2 = FileAttachment(
            id = "rule-doc-2", name = "规则二.md", size = 3000L, isImage = false,
            mimeType = "text/markdown", localFileName = "22222222222222222222222222222222.md",
        )
        val messages = (1..200).flatMap { round ->
            val files = when (round) {
                1 -> listOf(rule1)
                45 -> listOf(rule2)
                else -> emptyList()
            }
            listOf(
                ChatMessage(id = "u$round", role = "user", content = "问题 $round", files = files),
                ChatMessage(id = "a$round", role = "assistant", content = "正文剧情描写细节。".repeat(40)),
            )
        }
        val source = ChatSession(id = "batch-cache-test", messages = messages).normalizedTree()
        val visible = source.visibleMessages()
        val targets = ContextCompaction.selectBatchCompactionTargets(visible, null, isAuto = false)
        assertTrue("Need multiple segments to verify non-quadratic reads, got ${targets.size}", targets.size >= 4)

        val pins = BackgroundSessions()
        val unpin = pins.pin(source)
        val physicalReads = ConcurrentHashMap<String, AtomicInteger>()
        val insideStateLock = AtomicBoolean(false)
        val readInsideLock = AtomicBoolean(false)
        val readOnCallerThread = AtomicBoolean(false)
        val callerThread = Thread.currentThread()

        val cache = CompactionRuleTextCache(
            versionOf = { f -> CompactionRuleTextCache.FileVersion(f.size, 123456L) },
            reader = { file, _ ->
                if (insideStateLock.get()) readInsideLock.set(true)
                if (Thread.currentThread() === callerThread) readOnCallerThread.set(true)
                physicalReads.computeIfAbsent(file.id) { AtomicInteger(0) }.incrementAndGet()
                "【${file.name}】铁律约束正文内容。".repeat(12)
            },
        )

        val batch = CompactionBatch(
            initial = source,
            visible = visible,
            targets = targets,
            source = CompactionSource.MANUAL,
            purgeDisabled = false,
            current = { pins[source.id] },
            publish = { next ->
                insideStateLock.set(true)
                try {
                    pins.update(next)
                } finally {
                    insideStateLock.set(false)
                }
            },
            progress = {},
            record = { _, _ -> },
            generate = { target ->
                val docTypesPrefix = when {
                    target.rounds.any { it.question.id == "u1" } -> "{\"doc_types\":{\"rule-doc-1\":\"rule_or_persona\"}}\n"
                    target.rounds.any { it.question.id == "u45" } -> "{\"doc_types\":{\"rule-doc-2\":\"rule_or_persona\"}}\n"
                    else -> ""
                }
                CompactionResponse().apply {
                    val ledger = if (docTypesPrefix.isNotEmpty()) {
                        "### 0. 硬性规则账本\n- 保留规则文档中的明确约束。\n"
                    } else ""
                    accept(StreamEvent.TextDelta(0, "${docTypesPrefix}${ledger}第 ${target.startRoundIndex + 1}-${target.endRoundIndex + 1} 轮简明摘要。"))
                    accept(StreamEvent.Meta(stopReason = "end_turn"))
                }
            },
        )
        batch.ruleTextCache = cache
        batch.run()
        unpin()

        assertEquals(targets.size, batch.accepted)
        assertEquals(0, batch.failed)
        assertFalse("Rule text must never be physically read while stateLock is held", readInsideLock.get())
        assertFalse("Rule text must be read on Dispatchers.IO, not caller thread", readOnCallerThread.get())
        assertEquals("rule-doc-1 must be physically read exactly once across all segments", 1, physicalReads["rule-doc-1"]?.get())
        assertEquals("rule-doc-2 must be physically read exactly once across all segments", 1, physicalReads["rule-doc-2"]?.get())
    }

    /** 验证 `CompactionRuleTextCache` 按 `(id, localFileName, size, lastModified, maxChars)` 键精确失效，文件修改或删除后重新读取最新内容。 */
    @Test
    fun fix11_ruleTextCacheInvalidatesOnFileVersionAndMaxCharsChange() {
        val temp = File.createTempFile("nuwa-rule-cache-", ".md")
        try {
            temp.writeText("版本一规则正文内容。".repeat(10))
            temp.setLastModified(1_700_000_001_000L)
            val attachment = FileAttachment(
                id = "doc-ver", name = temp.name, size = temp.length(), isImage = false,
                mimeType = "text/markdown", localFileName = temp.name,
            )
            var physicalReads = 0
            val cache = CompactionRuleTextCache(
                versionOf = {
                    if (temp.isFile) CompactionRuleTextCache.FileVersion(temp.length(), temp.lastModified())
                    else CompactionRuleTextCache.FileVersion(-1L, -1L)
                },
                reader = { _, maxChars ->
                    physicalReads++
                    if (temp.isFile) temp.readText().take(maxChars) else null
                },
            )

            // 同版本重复读取命中缓存，仅物理读 1 次
            assertEquals(temp.readText(), cache.readOrLoad(attachment, 16_000))
            assertEquals(temp.readText(), cache.readOrLoad(attachment, 16_000))
            assertEquals(temp.readText(), cache.getPrepared(attachment, 16_000))
            assertEquals(1, physicalReads)

            // maxChars 变化触发独立缓存键
            assertEquals(temp.readText().take(20), cache.readOrLoad(attachment, 20))
            assertEquals(2, physicalReads)

            // 文件内容与修改时间变化 -> 自动失效并重读 V2
            temp.writeText("版本二更新后的更长规则正文内容。".repeat(12))
            temp.setLastModified(1_700_000_009_000L)
            cache.prepare(listOf(attachment), 16_000)
            assertEquals(3, physicalReads)
            assertEquals(temp.readText(), cache.getPrepared(attachment, 16_000))

            // 再次 prepare 同版本 V2 -> 命中缓存，不再物理读
            cache.prepare(listOf(attachment), 16_000)
            assertEquals(3, physicalReads)

            // 文件被删除 -> 失效并返回 null
            assertTrue(temp.delete())
            cache.prepare(listOf(attachment), 16_000)
            assertEquals(4, physicalReads)
            assertNull(cache.getPrepared(attachment, 16_000))
        } finally {
            temp.delete()
        }
    }

    // -------------------------------------------------------------------------
    // FIX-12: Defensive hardening (SearchTokenizer + ArchiveTreeMerge)
    // -------------------------------------------------------------------------

    /** 验证 `SearchTokenizer.narrowHistoryExpression` 遇到非法十六进制边界词时安全跳过，绝不抛出 `NumberFormatException`。 */
    @Test
    fun fix12_searchTokenizerNarrowHistoryExpressionHandlesMalformedBoundaryHex() {
        val malformed = "\uE001nothex \uE001 a* \uE001zzzz"
        assertEquals(malformed, SearchTokenizer.narrowHistoryExpression(malformed))

        // 合法与非法混排时，仍能正确按合法边界词收窄，同时忽略非法词项
        val validBoundary = "\uE001" + ((('第'.code.toLong()) shl 16) or '1'.code.toLong()).toString(16)
        val mixed = "$validBoundary \uE001badhex 1* keep*"
        assertEquals("$validBoundary \uE001badhex keep*", SearchTokenizer.narrowHistoryExpression(mixed))
    }

    /** 验证 `ArchiveTreeMerge.mergeSessionBatch` 在异常 `previousBranch` 回调持续返回冲突分支时于上界处抛出 `IllegalStateException` 防止死循环。 */
    @Test
    fun fix12_archiveTreeMergeBoundsBranchResolutionAttempts() {
        val local = ChatSession(
            id = "dup-session", title = "本地对话", rootMessageId = "u1",
            messages = listOf(
                ChatMessage(id = "u1", role = "user", content = "相同开场", selectedChildId = "a1"),
                ChatMessage(id = "a1", parentId = "u1", role = "assistant", content = "本地回复"),
            ),
        )
        val incoming = ChatSession(
            id = "dup-session", title = "导入对话", rootMessageId = "u1",
            messages = listOf(
                ChatMessage(id = "u1", role = "user", content = "相同开场", selectedChildId = "a2"),
                ChatMessage(id = "a2", parentId = "u1", role = "assistant", content = "完全不同的导入回复"),
            ),
        )
        var attempts = 0
        val error = assertThrows(IllegalStateException::class.java) {
            ArchiveTreeMerge.mergeSessionBatch(
                incoming = listOf(incoming),
                existing = listOf(local),
                previousBranch = { requestedId ->
                    attempts++
                    local.copy(
                        id = requestedId,
                        messages = listOf(
                            ChatMessage(id = "u-$attempts", role = "user", content = "冲突分支 $attempts", selectedChildId = "a-$attempts"),
                            ChatMessage(id = "a-$attempts", parentId = "u-$attempts", role = "assistant", content = "其他内容 $attempts"),
                        ),
                        rootMessageId = "u-$attempts",
                    )
                },
                loadExisting = { it },
            )
        }
        assertEquals(1024, attempts)
        assertTrue(error.message.orEmpty().contains("上限"))
    }

    /**
     * 验证最终协议投递预算耗尽导致尾部重发规则文件被跳过或截断时，
     * `ContextCompaction.buildAnchoredRuleSpan` 自动将该规则恢复至顶部静态锚定块，确保规则不会在最终请求里消失。
     */
    @Test
    fun postBudgetAnchorFallbackRestoresTailRuleWhenWireDeliveryDropsOrTruncatesIt() {
        val ruleText = "写作硬性规则：禁止出现现代词汇，保持古风第一人称叙事。".repeat(8)
        val ruleCompacted = FileAttachment(
            id = "rule-r1", name = "writing-rules.txt", size = ruleText.length.toLong(),
            isImage = false, mimeType = "text/plain", localFileName = "rule_v1.txt",
        )
        val ruleTail = ruleCompacted.copy(id = "rule-r3")
        val messages = listOf(
            ChatMessage(id = "u1", role = "user", content = "先发规则", files = listOf(ruleCompacted), selectedChildId = "a1"),
            ChatMessage(id = "a1", parentId = "u1", role = "assistant", content = "已记住规则", status = ReplyStatus.DONE, selectedChildId = "u2"),
            ChatMessage(id = "u2", parentId = "a1", role = "user", content = "继续写", selectedChildId = "a2"),
            ChatMessage(id = "a2", parentId = "u2", role = "assistant", content = "第二段正文", status = ReplyStatus.DONE, selectedChildId = "u3"),
            ChatMessage(id = "u3", parentId = "a2", role = "user", content = "重申规则", files = listOf(ruleTail), selectedChildId = "a3"),
            ChatMessage(id = "a3", parentId = "u3", role = "assistant", content = "收到", status = ReplyStatus.DONE),
        )
        val span = CompactionSpan(
            id = "sp-1", startMessageId = "u1", endMessageId = "a2", coveredRounds = 2,
            originalTokensEstimate = 1000, summaryTokensEstimate = 80,
            title = "前两轮记忆", summary = "摘要正文",
            docTypes = mapOf("rule-r1" to "rule_or_persona"),
            createdAt = 1L, updatedAt = 2L, source = CompactionSource.MANUAL,
        )
        val reader: (FileAttachment) -> String? = { ruleText }

        // 当尾部副本确认完整送达时，顶部不重复锚定。
        val deliveredAnchor = ContextCompaction.buildAnchoredRuleSpan(
            visibleMessages = messages,
            compactions = listOf(span),
            readRuleText = reader,
            isTailFileDelivered = { it.id == "rule-r3" },
        )
        assertNull("Delivered tail rule must not be duplicated into top anchor", deliveredAnchor)

        // 当尾部副本因 OpenAI 内联预算耗尽/截断而未能完整送达时，顶部必须恢复完整规则锚定。
        val fallbackAnchor = ContextCompaction.buildAnchoredRuleSpan(
            visibleMessages = messages,
            compactions = listOf(span),
            readRuleText = reader,
            isTailFileDelivered = { false },
        )
        assertNotNull("Dropped tail rule must be re-anchored at top of request", fallbackAnchor)
        assertTrue(fallbackAnchor!!.summary.contains("禁止出现现代词汇"))
        assertEquals("全局规则与设定原文锚定", fallbackAnchor.title)
    }
}
