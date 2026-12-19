package com.rankchord.nuwa.nativeapp

import android.webkit.CookieManager
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.platform.DeepSeekWebSession
import com.rankchord.nuwa.nativeapp.service.ArchiveMemoryMetadata
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 模块职责：第二轮深挖缺陷的 Android 真机/模拟器设备回归测试，当前覆盖 DeepSeek 退登后的迁移网页登录态清理。
 * 调用链与依赖：由 AndroidJUnit4 在模拟器真实 WebView Cookie 存储上驱动 [DeepSeekWebSession.signedOut]。
 * 核心约束：测试仅写入合成探针 Cookie，不访问真实网络、不读取或打印任何真实账号凭据；结束后恢复默认 Cookie 存储。
 */
@RunWith(AndroidJUnit4::class)
class Round2RegressionDeviceTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val chatUrl = "https://chat.deepseek.com/"
    private val probeCookie = "nuwa_round2_probe=present; Path=/; Secure"

    /** 在主线程执行 WebView Cookie 操作，避免依赖测试线程 Looper。 */
    private fun onMain(block: () -> Unit) = instrumentation.runOnMainSync(block)

    /** 等待主线程 Cookie 回调完成或超时，返回回调是否全部到达。 */
    private fun awaitCallback(latch: CountDownLatch, timeoutMs: Long = 5_000L): Boolean =
        latch.await(timeoutMs, TimeUnit.MILLISECONDS)

    /** 清空测试用默认 Cookie 并接受 Cookie 写入，保证每个用例从干净状态开始。 */
    @Before
    fun resetCookies() {
        val cleared = CountDownLatch(1)
        onMain {
            val manager = CookieManager.getInstance()
            manager.setAcceptCookie(true)
            manager.removeAllCookies {
                manager.flush()
                cleared.countDown()
            }
        }
        assertTrue("默认 WebView Cookie 未能清理", awaitCallback(cleared))
    }

    /** 清理本用例合成的探针，避免污染同一模拟器上的后续测试。 */
    @After
    fun clearProbe() {
        val done = CountDownLatch(1)
        onMain {
            val manager = CookieManager.getInstance()
            manager.removeAllCookies {
                manager.flush()
                done.countDown()
            }
        }
        awaitCallback(done)
    }

    /** 验证默认 Profile 中迁移页的 chat.deepseek.com 登录 Cookie 在 DeepSeek 退登后必须被清除。 */
    @Test
    fun signedOutClearsChatSessionCookieFromDefaultProfile() {
        val seeded = CountDownLatch(1)
        onMain {
            CookieManager.getInstance().setCookie(chatUrl, probeCookie) { seeded.countDown() }
        }
        assertTrue("探针 Cookie 写入回调超时", awaitCallback(seeded))
        onMain { CookieManager.getInstance().flush() }
        assertTrue(
            "前置条件失败：默认 Profile 应存在 chat.deepseek.com 探针 Cookie",
            CookieManager.getInstance().getCookie(chatUrl)?.contains("nuwa_round2_probe=present") == true,
        )

        onMain { DeepSeekWebSession.signedOut() }
        instrumentation.waitForIdleSync()
        val cleared = awaitUntil(6_000L) {
            CookieManager.getInstance().getCookie(chatUrl)?.contains("nuwa_round2_probe=present") != true
        }
        assertTrue(
            "DeepSeek 退登后默认 Profile 仍保留 chat.deepseek.com 登录 Cookie，可被一键迁移自动复用",
            cleared,
        )
        assertFalse(CookieManager.getInstance().getCookie(chatUrl).orEmpty().contains("nuwa_round2_probe=present"))
    }

    /** 在限定时间内轮询主线程异步清理结果，避免依赖特定回调线程或固定睡眠造成假绿/假红。 */
    private fun awaitUntil(timeoutMs: Long, condition: () -> Boolean): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            instrumentation.waitForIdleSync()
            if (condition()) return true
            Thread.sleep(50L)
        }
        return condition()
    }

    /** 构造连续问答树与压缩片段，覆盖指定轮次并携带显式附件列表。 */
    private fun chain(rounds: Int, filesAt: Map<Int, List<FileAttachment>> = emptyMap()): List<ChatMessage> {
        val messages = mutableListOf<ChatMessage>()
        for (index in 0 until rounds) {
            val user = ChatMessage(
                id = "u$index",
                parentId = if (index == 0) null else "a${index - 1}",
                role = "user",
                content = "第${index + 1}轮问题",
                files = filesAt[index].orEmpty(),
                createdAt = index.toLong() * 2 + 1,
            )
            val reply = ChatMessage(
                id = "a$index",
                parentId = user.id,
                role = "assistant",
                content = "第${index + 1}轮回答",
                createdAt = index.toLong() * 2 + 2,
            )
            messages += user
            messages += reply
        }
        return messages.mapIndexed { index, message ->
            if (index % 2 == 0 && index + 1 < messages.size) message.copy(selectedChildId = messages[index + 1].id) else message
        }
    }

    /** 构造覆盖 0-based 闭区间轮次的压缩摘要，可携带静态规则分类映射。 */
    private fun span(
        id: String,
        startRound: Int,
        endRound: Int,
        summary: String,
        docTypes: Map<String, String>? = null,
    ): CompactionSpan = CompactionSpan(
        id = id,
        startMessageId = "u$startRound",
        endMessageId = "a$endRound",
        title = "第 ${startRound + 1}–${endRound + 1} 轮剧情记忆",
        summary = summary,
        coveredRounds = endRound - startRound + 1,
        originalTokensEstimate = 2000,
        summaryTokensEstimate = 20,
        createdAt = 1000L + startRound,
        updatedAt = 1000L + endRound,
        docTypes = docTypes,
    )

    /** 验证规则替换后旧文档不仅撤下顶部锚定，也不能继续作为透传原件与新版规则同时注入。 */
    @Test
    fun ruleReplaceRemovesSupersededOriginalFromCarriedAttachments() {
        val oldFile = FileAttachment(id = "rule-old", name = "规则A.txt", size = 120L, isImage = false, mimeType = "text/plain")
        val newFile = FileAttachment(id = "rule-new", name = "规则B.txt", size = 120L, isImage = false, mimeType = "text/plain")
        val messages = chain(4, mapOf(0 to listOf(oldFile), 2 to listOf(newFile)))
        val oldRules = "旧版规则：每段必须写满八百字。\n".repeat(4)
        val newRules = "新版规则：只写对话正文，禁止旁白。\n".repeat(4)
        val spans = listOf(
            span("span-old", 0, 1, "旧段摘要。", mapOf(oldFile.id to "rule_or_persona")),
            span("span-new", 2, 3, "新段摘要。", mapOf(newFile.id to "rule_replace:${oldFile.id}")),
        )
        val items = ContextCompaction.projectContextItems(messages, spans, readRuleText = { file ->
            if (file.id == oldFile.id) oldRules else newRules
        })
        val anchor = items.filterIsInstance<ProjectedContextItem.Compaction>()
            .single { it.span.title == "全局规则与设定原文锚定" }
        assertTrue("新规则应进入顶部静态锚定", anchor.span.summary.contains("新版规则"))
        assertFalse("被替换的旧规则不应继续留在静态锚定", anchor.span.summary.contains("旧版规则"))
        val oldSpan = items.filterIsInstance<ProjectedContextItem.Compaction>().single { it.span.id == "span-old" }
        assertFalse("被 rule_replace 废止的旧原件不得继续透传", oldSpan.carriedFiles.any { it.id == oldFile.id })
    }

    /** 验证本地备份归档必须无损往返新增的压缩规则分类 docTypes，恢复后才能重建静态原文锚定。 */
    @Test
    fun localArchiveRoundTripPreservesCompactionDocTypes() {
        val oldFile = FileAttachment(id = "rule-old", name = "规则A.txt", size = 120L, isImage = false, mimeType = "text/plain")
        val newFile = FileAttachment(id = "rule-new", name = "规则B.txt", size = 120L, isImage = false, mimeType = "text/plain")
        val messages = chain(4, mapOf(0 to listOf(oldFile), 2 to listOf(newFile)))
        val rules = mapOf(
            "span-old" to span("span-old", 0, 1, "旧段摘要。", mapOf(oldFile.id to "rule_or_persona")),
            "span-new" to span("span-new", 2, 3, "新段摘要。", mapOf(newFile.id to "rule_replace:${oldFile.id}")),
        )
        val session = ChatSession(id = "archive-probe", title = "归档探针", messages = messages, compactions = rules.values.toList())
        val number = messages.mapIndexed { index, message -> message.id to index }.toMap()
        val externalToLocal = messages.mapIndexed { index, message -> index.toString() to message.id }.toMap()
        val archive = JSONObject()
        ArchiveMemoryMetadata.write(archive, session, number)
        val restored = ArchiveMemoryMetadata.restore(archive, session.copy(compactions = null), externalToLocal)
        val restoredTypes = restored.compactions.orEmpty().associate { it.id to it.docTypes }
        assertEquals(mapOf(oldFile.id to "rule_or_persona"), restoredTypes["span-old"])
        assertEquals(mapOf(newFile.id to "rule_replace:${oldFile.id}"), restoredTypes["span-new"])
    }

    /** 验证真机 AOSP 运行时下 rule_replace 仅淘汰严格早于替换项的同名旧文件，不误杀替换后的同名新版。 */
    @Test
    fun ruleReplaceByNameKeepsLaterSameNameReplacementOnDevice() {
        val oldFile = FileAttachment(id = "rules-old", name = "rules.md", size = 12_000L, isImage = false, mimeType = "text/markdown")
        val newFile = FileAttachment(id = "rules-new", name = "rules.md", size = 12_000L, isImage = false, mimeType = "text/markdown")
        val messages = chain(4, mapOf(0 to listOf(oldFile), 2 to listOf(newFile)))
        val oldRules = "旧版规则必须使用旧格式。".repeat(100)
        val newRules = "新版规则只输出新版正文格式。".repeat(100)
        val spans = listOf(
            span("same-old", 0, 1, "旧段摘要。", mapOf(oldFile.id to "rule_or_persona")),
            span("same-new", 2, 3, "新段摘要。", mapOf(newFile.id to "rule_replace:rules.md")),
        )
        val items = ContextCompaction.projectContextItems(messages, spans, readRuleText = { file ->
            if (file.id == oldFile.id) oldRules else newRules
        })
        val anchor = items.filterIsInstance<ProjectedContextItem.Compaction>()
            .single { it.span.title == "全局规则与设定原文锚定" }
        assertTrue(anchor.span.summary.contains("新版规则"))
        assertFalse(anchor.span.summary.contains("旧版规则"))
        val carried = items.filterIsInstance<ProjectedContextItem.Compaction>().flatMap { it.carriedFiles }.map { it.id }
        assertFalse("旧同名文件不得借 carriedFiles 复活", oldFile.id in carried)
    }

    /** 验证真机运行时锚定预算按最新优先保留、淘汰最旧规则，并保持最终时间顺序。 */
    @Test
    fun ruleAnchorBudgetKeepsNewestDocumentsOnDevice() {
        val files = (1..4).map { index ->
            FileAttachment(
                id = "device-budget-$index", name = "预算规则$index.md", size = 15_000L,
                isImage = false, mimeType = "text/markdown",
            )
        }
        val messages = chain(4, files.indices.associateWith { listOf(files[it]) })
        val texts = files.associate { file ->
            file.id to (if (file.id.endsWith("-1")) "最旧规则铁律。" else "较新规则${file.id.last()}铁律。").repeat(650)
        }
        val span = CompactionSpan(
            id = "device-budget-span", startMessageId = "u0", endMessageId = "a3", title = "预算记忆", summary = "摘要。",
            coveredRounds = 4, originalTokensEstimate = 20_000, summaryTokensEstimate = 8, createdAt = 1L, updatedAt = 1L,
            docTypes = files.associate { it.id to "rule_or_persona" },
        )
        val projected = ContextCompaction.projectContextItems(messages, listOf(span), readRuleText = { file -> texts[file.id] })
        val anchor = projected.filterIsInstance<ProjectedContextItem.Compaction>()
            .single { it.span.title == "全局规则与设定原文锚定" }.span.summary
        assertFalse("超出总预算时应先淘汰最旧文档", anchor.contains("最旧规则铁律"))
        assertTrue(anchor.contains("较新规则2铁律") && anchor.contains("较新规则3铁律") && anchor.contains("较新规则4铁律"))
        assertTrue(anchor.indexOf("较新规则2铁律") < anchor.indexOf("较新规则4铁律"))
    }

    /** 验证去重后变空的旧口头规则块不发送空白压缩项，其覆盖轮次也不会复活为原始对话。 */
    @Test
    fun emptiedOralRuleBlockIsSkippedOnDevice() {
        val messages = chain(2)
        val rule = "### 0. 硬性格式\n- 每次回复只输出正文"
        val spans = listOf(span("oral-old", 0, 0, rule), span("oral-new", 1, 1, rule))
        val items = ContextCompaction.projectContextItems(messages, spans)
        val compactions = items.filterIsInstance<ProjectedContextItem.Compaction>()
        assertEquals(listOf("oral-new"), compactions.map { it.span.id })
        assertTrue(items.none { it is ProjectedContextItem.Round })
    }

    /** 验证归档恢复对 docTypes 值与空值执行白名单过滤，不把旧版/损坏包中的任意字符串带入锚定分类。 */
    @Test
    fun localArchiveRestoreFiltersUnknownDocTypesValues() {
        val oldFile = FileAttachment(id = "rule-filter", name = "规则.txt", size = 120L, isImage = false, mimeType = "text/plain")
        val messages = chain(2, mapOf(0 to listOf(oldFile)))
        val valid = span("filter-span", 0, 1, "摘要。", mapOf(oldFile.id to "rule_or_persona"))
        val session = ChatSession(id = "filter-probe", messages = messages, compactions = listOf(valid))
        val archive = JSONObject()
        ArchiveMemoryMetadata.write(archive, session, messages.mapIndexed { i, m -> m.id to i }.toMap())
        val rawSpan = archive.getJSONArray("nuwa_compactions").getJSONObject(0)
        rawSpan.put(
            "docTypes",
            JSONObject().put("good", "rule_or_persona").put("bad", "evil_value").put("nullish", JSONObject.NULL).put("tooLong", "rule_replace:" + "x".repeat(201)),
        )
        val restored = ArchiveMemoryMetadata.restore(
            archive, session.copy(compactions = null), messages.mapIndexed { i, m -> i.toString() to m.id }.toMap(),
        )
        assertEquals(mapOf("good" to "rule_or_persona"), restored.compactions?.single()?.docTypes)
    }
}
