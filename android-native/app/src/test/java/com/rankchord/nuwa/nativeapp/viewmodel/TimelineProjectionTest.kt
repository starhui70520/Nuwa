package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.UiStyle
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import org.junit.Assert.*
import org.junit.Test

class TimelineProjectionTest {
    @Test fun onlyTheSelectedBranchWarmsTheCache() {
        val session = ChatSession(id = "s", rootMessageId = "question", messages = listOf(
            ChatMessage(id = "question", role = "user", content = "request", selectedChildId = "second"),
            ChatMessage(id = "first", parentId = "question", role = "assistant", content = "hidden"),
            ChatMessage(id = "second", parentId = "question", role = "assistant", content = "shown"),
        ))
        val values = mutableListOf<String>()
        var icons = 0
        val projection = TimelineProjection({ values += it }, { icons++ })
        val snapshot = projection.build(session, prewarmInitialWindow = true)
        assertEquals(listOf("question", "second"), snapshot.messages.map { it.id })
        assertEquals(setOf("second"), snapshot.prebuiltPresentations.keys)
        assertEquals(listOf("shown"), values)
        projection.prepareStyle(UiStyle.MODERN, null)
        assertEquals(0, icons)
        projection.prepareStyle(UiStyle.CLASSIC, snapshot)
        assertEquals(1, icons)
        assertEquals(listOf("shown", "shown"), values)
        assertEquals(3, session.messages.size)
    }

    @Test fun aNewTimelineOnlyPreparesTheTail() {
        val session = ChatSession(id = "s", messages = (1..40).flatMap { i ->
            listOf(ChatMessage(role = "user", content = "turn"),
                ChatMessage(role = "assistant", content = "reply $i"))
        })
        val values = mutableListOf<String>()
        val projection = TimelineProjection(warmMarkdown = { values += it })
        assertTrue(projection.build(session).prebuiltPresentations.isEmpty())
        assertTrue(values.isEmpty())
        val result = projection.build(session, prewarmInitialWindow = true)
        assertEquals(80, result.messages.size)
        assertEquals((11..40).map { "reply $it" }, values)
    }

    @Test fun concurrentImportAndNavigationUseDistinctCacheRevisions() {
        val projection = TimelineProjection()
        val pool = Executors.newFixedThreadPool(4)
        try {
            val session = ChatSession(id = "s")
            val revisions = pool.invokeAll(List(160) { Callable { projection.build(session).version } })
            assertEquals(160, revisions.map { it.get() }.toSet().size)
        } finally {
            pool.shutdownNow()
        }
    }
}
