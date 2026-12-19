package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 超过 1 MiB 的队列态大会话检索命中分支核验（`HistorySearch.resolveQueuedIndexedHit` + `SearchTokenizer.visibleMessageIdsFromSessionJson`，FL-09）纯 JVM 回归测试。
 *
 * - 模块职责：验证无法整树解码的超大会话仍只返回当前可见分支的 FTS 命中，切换到隐藏旧分支的消息必须被剔除。
 * - 核心约束：`rootMessageId -> selectedChildId` 的可见链与 `ChatSession.visibleMessages()` 完全一致；隐藏分支命中返回 `verified=true, hit=null`，
 *   避免侧边栏出现点击后静默无反应的幽灵结果；可见分支命中仍能零 DOM 提取正文与高亮。
 */
class HistorySearchHugeBranchTest {
    private fun candidate(messageId: String) = SearchHit(
        sessionId = "s-huge-branch",
        messageId = messageId,
        roundNumber = 1,
        role = "assistant",
        updatedAt = 88_000L,
        snippetText = "stale",
        highlightStart = 0,
        highlightEnd = 5,
        matchedTitle = false,
    )

    /** 多兆字节分叉会话：隐藏旧分支的 FTS 命中被拒绝，当前选中分支命中正常返回并提取正文。 */
    @Test
    fun hugeBranchedSessionRejectsHiddenBranchHitAndKeepsVisibleHit() {
        val rootUser = ChatMessage(
            id = "u-root", role = "user", content = "请继续撰写终章",
            selectedChildId = "a-visible",
        )
        val hiddenReply = ChatMessage(
            id = "a-hidden", parentId = "u-root", role = "assistant",
            content = "废弃旧草稿暗号：回响之钥。" + "天地玄黄宇宙洪荒。".repeat(65_000),
        )
        val visibleReply = ChatMessage(
            id = "a-visible", parentId = "u-root", role = "assistant",
            content = "终章黎明破晓时刻：星海舰队跃迁坐标已锁定。" + "星海舰队跃迁坐标已锁定。".repeat(45_000),
        )
        val session = ChatSession(
            id = "s-huge-branch", title = "终章百万字巨著", rootMessageId = "u-root",
            messages = listOf(rootUser, hiddenReply, visibleReply), updatedAt = 99_000L,
        ).normalizedTree()
        val raw = ChatDatabase.encodeSession(session)
        assertTrue("测试夹具必须超过 1MiB 零 DOM 回退阈值", raw.length > HistorySearch.MAX_QUEUED_DECODE_CHARS)

        // 轻量可见链解析与模型层 visibleMessages 语义一致
        assertEquals(setOf("u-root", "a-visible"), SearchTokenizer.visibleMessageIdsFromSessionJson(raw))
        assertEquals(
            session.visibleMessages().map { it.id }.toSet(),
            SearchTokenizer.visibleMessageIdsFromSessionJson(raw),
        )
        // 历史遗留/修补型 rootMessageId 缺失或失效时也按 normalizedTree 规则回退到无父节点根再走 selectedChildId
        val legacyRaw = ChatDatabase.encodeSession(session.copy(rootMessageId = "missing-root"))
        assertEquals(setOf("u-root", "a-visible"), SearchTokenizer.visibleMessageIdsFromSessionJson(legacyRaw))
        // 仅旧线性无链接结构（无 rootMessageId / parentId / selectedChildId）时全部可见
        val flat = """{"id":"s-flat","messages":[{"id":"m1","role":"user","content":"a"},{"id":"m2","role":"assistant","content":"b"}]}"""
        assertEquals(setOf("m1", "m2"), SearchTokenizer.visibleMessageIdsFromSessionJson(flat))
        assertNull(SearchTokenizer.visibleMessageIdsFromSessionJson("""{"id":"s","messages":[]}"""))

        // 1. 隐藏旧分支命中：已切换分支后必须剔除（旧实现会返回 hit，点击目标不在可见链上而静默无反应）
        val hiddenParsed = checkNotNull(SearchTokenizer.parseQuery("废弃旧草稿暗号"))
        val hiddenRes = HistorySearch.resolveQueuedIndexedHit(
            hit = candidate("a-hidden"),
            parsed = hiddenParsed,
            currentSession = null,
            loadRawJson = { if (it == "s-huge-branch") raw else null },
        )
        assertTrue(hiddenRes.verified)
        assertNull("隐藏旧分支命中绝不能返回", hiddenRes.hit)

        // 2. 当前选中分支可见命中：零 DOM 提取正文并生成高亮片段
        val visibleParsed = checkNotNull(SearchTokenizer.parseQuery("黎明破晓"))
        val visibleRes = HistorySearch.resolveQueuedIndexedHit(
            hit = candidate("a-visible"),
            parsed = visibleParsed,
            currentSession = null,
            loadRawJson = { if (it == "s-huge-branch") raw else null },
        )
        assertTrue(visibleRes.verified)
        assertNotNull(visibleRes.hit)
        assertEquals("a-visible", visibleRes.hit!!.messageId)
        assertTrue(visibleRes.hit!!.snippetText.contains("黎明破晓"))
        // 根节点用户消息在当前可见链上，命中同样有效
        val rootParsed = checkNotNull(SearchTokenizer.parseQuery("继续撰写终章"))
        val rootRes = HistorySearch.resolveQueuedIndexedHit(
            hit = candidate("u-root").copy(role = "user"),
            parsed = rootParsed,
            currentSession = null,
            loadRawJson = { if (it == "s-huge-branch") raw else null },
        )
        assertTrue(rootRes.verified)
        assertNotNull(rootRes.hit)
        assertTrue(rootRes.hit!!.snippetText.contains("继续撰写终章"))
    }
}
