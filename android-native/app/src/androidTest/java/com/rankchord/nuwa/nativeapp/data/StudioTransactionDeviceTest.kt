package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.StudioPackageCodec
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class StudioTransactionDeviceTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "test-studio-${UUID.randomUUID()}.db"
    @After fun cleanup() { context.deleteDatabase(name) }

    @Test fun rollbackBeforeLastWorldbookWriteThenReopenAndImportTwice() {
        val local = CharacterCard(id = "short", name = "old", persona = "A", avatarUri = "local-asset")
        val project = CreationGroup(id = "target", name = "original", characterIds = listOf(local.id))
        val raw = """{"group":{"id":"package","name":"outside","characterIds":["short"]},
            "characters":[{"id":"short","name":"different","persona":"B"}],
            "worldbook":[{"title":"sample","content":"pine"}]}"""
        val payload = StudioPackageCodec.importProjectOrWorldbookJson(raw, project.id)!!
        KnowledgeDatabase(context, name).use { studio ->
            studio.upsertCharacter(local)
            studio.upsertCreationGroup(project)
            studio.writableDatabase.execSQL("CREATE TRIGGER stop_last BEFORE INSERT ON worldbook_entries " +
                "BEGIN SELECT RAISE(ABORT, 'injected'); END")
            assertTrue(runCatching { studio.importStudioPackage(payload) }.isFailure)
        }
        KnowledgeDatabase(context, name).use { studio ->
            assertEquals(local, studio.loadAllCharacters().single())
            assertEquals(project, studio.loadAllCreationGroups().single())
            assertTrue(studio.loadAllWorldbookEntriesByGroup().isEmpty())
            studio.writableDatabase.execSQL("DROP TRIGGER stop_last")
            studio.importStudioPackage(payload)
        }
        KnowledgeDatabase(context, name).use { studio ->
            studio.importStudioPackage(StudioPackageCodec.importProjectOrWorldbookJson(raw, project.id)!!)
            val cards = studio.loadAllCharacters()
            assertEquals(2, cards.size)
            assertEquals(local, cards.single { it.id == local.id })
            val merged = studio.loadAllCreationGroups().single()
            assertEquals(project.name, merged.name)
            assertEquals(cards.map { it.id }.toSet(), merged.characterIds.toSet())
            assertEquals(1, studio.loadAllWorldbookEntriesByGroup().getValue(project.id).size)
        }
    }

    @Test fun editingAWorldbookRequiresItsOriginalSnapshotEvenAtTheSameTimestamp() {
        val group = CreationGroup(id = "project", name = "项目")
        val draft = WorldbookEntry(id = "draft", groupId = group.id, title = "first", content = "cedar")
        KnowledgeDatabase(context, name).use { studio ->
            studio.upsertCreationGroup(group)
            studio.saveLoreEdit(draft, null)
            val newer = draft.copy(content = "birch")
            studio.saveLoreEdit(newer, draft)
            assertThrows(StudioEditConflict::class.java) { studio.saveLoreEdit(draft, null) }
            assertThrows(StudioEditConflict::class.java) { studio.saveLoreEdit(draft.copy(title = "other"), draft) }
            assertEquals(listOf(newer), studio.loadAllWorldbookEntriesByGroup()[group.id])
            studio.deleteWorldbookEntry(newer.id, group.id)
            assertThrows(StudioEditConflict::class.java) { studio.saveLoreEdit(draft, newer) }
        }
        KnowledgeDatabase(context, name).use { reopened ->
            assertTrue(reopened.loadAllWorldbookEntriesByGroup().isEmpty())
        }
    }

    @Test fun staleLoreEditCannotReassignAnIdOrProduceOrphans() {
        val one = CreationGroup(id = "one", name = "one")
        val two = CreationGroup(id = "two", name = "two", updatedAt = 12L)
        val entry = WorldbookEntry(groupId = one.id, id = "same", title = "original", content = "pine tree")
        KnowledgeDatabase(context, name).use { studio ->
            studio.upsertCreationGroup(one)
            studio.upsertCreationGroup(two)
            studio.upsertWorldbookEntry(entry)
            assertThrows(IllegalStateException::class.java) {
                studio.deleteWorldbookEntry(entry.id, two.id)
            }
            assertThrows(IllegalStateException::class.java) {
                studio.upsertWorldbookEntry(entry.copy(groupId = two.id, content = "wrong owner"))
            }
            assertThrows(IllegalStateException::class.java) {
                studio.upsertWorldbookEntry(entry.copy(groupId = "missing", id = "unbound"))
            }
        }
        KnowledgeDatabase(context, name).use { reopened ->
            assertEquals(two, reopened.loadAllCreationGroups().single { it.id == two.id })
            assertEquals(mapOf(one.id to listOf(entry)), reopened.loadAllWorldbookEntriesByGroup())
            assertEquals(setOf(entry.id), reopened.queryFtsCandidates("pine", setOf(one.id), null).first)
            assertTrue(reopened.queryFtsCandidates("wrong", setOf(two.id), null).first.isEmpty())
        }
    }

    @Test fun ownerIsCheckedBeforeTheFtsBudget() {
        KnowledgeDatabase(context, name).use { studio ->
            studio.writeTransaction {
                for (id in listOf("one", "two", "unrelated")) upsertCreationGroup(CreationGroup(id = id, name = id))
                val seed = WorldbookEntry(groupId = "one", id = "first", title = "A", content = "pine forest")
                upsertWorldbookEntry(seed)
                upsertWorldbookEntry(seed.copy(groupId = "two", id = "second"))
                repeat(112) { upsertWorldbookEntry(seed.copy(id = "other$it", groupId = "unrelated")) }
            }
            val hits = studio.queryFtsCandidates("pine", setOf("one", "two"), null)
            assertEquals(setOf("first", "second"), hits.first)
            assertTrue(hits.second.isEmpty())
        }
    }

    @Test fun androidJsonNullIsAbsentButLiteralNullIsPreserved() {
        val card = CharacterCardImageCodec.parseCharacterCardJson("""{"spec":"chara_card_v2","data":{
            "name":"角色","nickname":null,"personality":null,"description":"原始文本","character_book":{"name":null}
        }}""")!!
        assertFalse(card.aliases.contains("null"))
        assertFalse(card.persona.contains("null"))
        assertEquals("角色 · 角色世界书", card.worldbookName)
        val raw = JSONObject("""{"messages":[{"id":1,"role":"user","content":"null"},
            {"id":2,"role":"assistant","content":"ok","reasoning_content":null}]}""")
        val session = DeepSeekArchiveCodec.parseDeepSeekSessionJson(raw, emptyMap())
        assertEquals("null", session.messages.first().content)
        assertTrue(session.messages.last().reasoning.isEmpty())
        assertFalse(session.messages.last().thinkingEnabled == true)
    }
}
