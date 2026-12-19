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

/**
 * 角色工坊事务一致性、世界书乐观锁冲突、FTS 归属前置过滤与 Android JSON `null` 语义真机测试。
 *
 * - **模块职责**：验证 [KnowledgeDatabase.importStudioPackage] 在世界书插入失败时的全量回滚与重复导入合并策略、[KnowledgeDatabase.saveLoreEdit] 基于原始快照的乐观并发控制（[StudioEditConflict]）、世界书条目禁止跨项目篡改归属或绑定不存在项目、FTS 候选检索先按 `groupIds` 过滤再应用返回预算，以及 Android ART 原生 `org.json.JSONObject` 对 JSON `null` 与字面量字符串 `"null"` 的精确区分。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；使用私有 UUID 命名的 [KnowledgeDatabase]，并调用 [StudioPackageCodec]、[CharacterCardImageCodec] 与 [DeepSeekArchiveCodec]。
 * - **核心约束**：
 *   1. Android 系统自带 `JSONObject.optString` 会将 `JSONObject.NULL` 转为字符串 `"null"`，生产解码器必须将 JSON `null` 视为空缺值，同时保留用户真实输入的文本 `"null"`。
 *   2. 其它无关项目即使拥有上百条同关键词世界书，也不得挤占当前目标项目组在 `queryFtsCandidates` 中的召回配额。
 */
@RunWith(AndroidJUnit4::class)
class StudioTransactionDeviceTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "test-studio-${UUID.randomUUID()}.db"
    /** 删除本测试创建的临时工坊数据库。 */
    @After fun cleanup() { context.deleteDatabase(name) }

    /** 验证导入工坊包在最后一步写入世界书触发 `ABORT` 时角色与项目修改全部回滚；移除故障后连续导入两次不会覆盖本地同名异构角色卡且世界书按内容去重。 */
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

    /** 验证编辑或保存世界书条目即使时间戳相同也必须匹配数据库当前最新快照，否则（重复新建、持旧快照编辑、编辑已删条目）一律抛出 [StudioEditConflict]。 */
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

    /** 验证世界书条目严禁被其他项目越权删除、严禁通过相同 ID 篡改 `groupId` 转移归属、严禁写入不存在的项目组，且失败后 FTS 索引与项目元数据零污染。 */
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

    /** 验证当无关项目存在 112 条同词世界书时，`queryFtsCandidates` 在 FTS `LIMIT` 截断前先校验 `groupId` 归属，确保目标项目条目不被挤出召回预算。 */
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

    /** 验证在真实 Android ART `org.json` 运行时下，角色卡 v2 与 DeepSeek 会话 JSON 中的 `null` 字段不会变成 `"null"` 污染别名/人设/思考开关，而用户真实发送的字符串 `"null"` 被原样保留。 */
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
