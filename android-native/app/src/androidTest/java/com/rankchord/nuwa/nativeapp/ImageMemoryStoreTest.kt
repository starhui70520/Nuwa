package com.rankchord.nuwa.nativeapp

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class ImageMemoryStoreTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private fun isolated(test: (ChatDatabase) -> Unit) {
        val name = "image-memory-test-${UUID.randomUUID()}.db"
        val db = ChatDatabase(context, name)
        try { test(db) } finally {
            db.close()
            context.deleteDatabase(name)
        }
    }

    private val file = FileAttachment(id = "file", name = "photo.jpg", size = 10,
        isImage = true, mimeType = "image/jpeg", localFileName = "original.jpg")
    private val message = ChatMessage(id = "message", role = "user", files = listOf(file))
    private val session = ChatSession(id = "session", messages = listOf(message))
    private val row = ImageMemoryRow(session.id, message.id, file, 1, "", "", "",
        ImageVisibility.SESSION, true, false, true, false)

    @Test fun scopedNotesAndExplicitSharing() = isolated { db ->
        db.saveSession(session, updateSearchIndex = false)
        val store = db.imageMemories
        assertTrue(store.notes(session.id, "alice", "role").isEmpty())
        assertTrue(store.save(row, "alice", null, "lake", ImageVisibility.SESSION))
        assertTrue(store.save(row, "alice", null, "", ImageVisibility.SESSION, "A lake"))
        assertEquals("A lake", store.notes(session.id, "alice", null).single().description)
        assertTrue(store.notes("other", "alice", "role").isEmpty())
        assertTrue(store.notes(session.id, "bob", "role").isEmpty())
        assertFalse(store.save(row, "alice", null, "", ImageVisibility.USER))
        assertFalse(store.save(row, "alice", null, "lake", ImageVisibility.CHARACTER))
        assertTrue(store.save(row, "alice", "role", "lake", ImageVisibility.CHARACTER))
        assertEquals(1, store.notes("other", "alice", "role").size)
        assertTrue(store.notes("other", "alice", "different").isEmpty())
        assertTrue(store.notes("other", "bob", "role").isEmpty())
        assertTrue(store.save(row, "alice", null, "lake", ImageVisibility.USER))
        assertEquals(1, store.notes("other", "alice", null).size)
        assertTrue(store.save(row, "alice", null, "", ImageVisibility.OFF))
        assertTrue(store.notes("other", "alice", null).isEmpty())
        assertEquals("", store.notes(session.id, "alice", null).single().description)
        assertFalse(store.save(row, "alice", null, "", ImageVisibility.SESSION, "late description"))
    }

    @Test fun staleWritesAfterRemovalReplacementAndOptOut() = isolated { db ->
        val store = db.imageMemories
        db.saveSession(session, updateSearchIndex = false)
        assertTrue(store.save(row, "alice", null, "lake", ImageVisibility.USER))
        val excluded = message.copy(files = listOf(file.copy(excludeFromMemory = true)))
        db.saveSession(session.copy(messages = listOf(excluded)), updateSearchIndex = false)
        assertTrue(store.notes("other", "alice", null).isEmpty())
        assertFalse(store.save(row, "alice", null, "", ImageVisibility.SESSION, "late"))
        val replacement = message.copy(files = listOf(file.copy(localFileName = "replacement.jpg")))
        db.saveSession(session.copy(messages = listOf(replacement)), updateSearchIndex = false)
        assertTrue(store.notes(session.id, "alice", null).isEmpty())
        assertFalse(store.save(row, "alice", null, "", ImageVisibility.SESSION, "late"))
        db.saveSession(session, updateSearchIndex = false)
        assertTrue(store.save(row, "alice", null, "lake", ImageVisibility.USER))
        db.deleteSession(session.id)
        assertTrue(store.notes("other", "alice", null).isEmpty())
        assertFalse(store.save(row, "alice", null, "", ImageVisibility.SESSION, "late"))
    }
}
