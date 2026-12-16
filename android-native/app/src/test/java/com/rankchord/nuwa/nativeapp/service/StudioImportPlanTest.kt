package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.StudioPackagePayload
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import org.junit.Assert.*
import org.junit.Test

class StudioImportPlanTest {
    private val card = CharacterCard(id = "c", name = "老角色", persona = "原设定", avatarUri = "local",
        memories = listOf(CharacterMemoryEntry(id = "m", characterId = "c", content = "原文")))
    private val project = CreationGroup(id = "g", name = "本地", description = "不覆盖", characterIds = listOf(card.id))
    private val entry = WorldbookEntry(id = "l", groupId = "other", title = "旧", content = "本地")
    private val foreign = StudioPackagePayload(
        group = project.copy(id = "foreign", name = "新", description = ""),
        characters = listOf(card.copy(name = "外来", avatarUri = "ignored")),
        worldbook = listOf(entry.copy(groupId = "foreign", allowedCharacterIds = listOf(card.id),
            visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS, title = "新")),
    )

    @Test fun targetedImportRewritesAllForeignKeysOnlyOnce() {
        val plan = StudioImportPlan.build(foreign, "g", listOf(card), listOf(project), listOf(entry))
        val second = plan.characters.single()
        assertNotEquals(card.id, second.id)
        assertNull(second.avatarUri)
        assertNotEquals(card.memories.single().id, second.memories.single().id)
        assertEquals(second.id, second.memories.single().characterId)
        val updated = plan.groups.single()
        assertEquals(listOf(card.id, second.id), updated.characterIds)
        assertEquals(project.copy(characterIds = updated.characterIds, updatedAt = updated.updatedAt), updated)
        assertNotEquals(entry.id, plan.entries.single().id)
        assertEquals(listOf(second.id), plan.entries.single().allowedCharacterIds)
        assertEquals("g", plan.entries.single().groupId)
        val retry = StudioImportPlan.build(foreign, "g", listOf(card, second), listOf(updated), listOf(entry) + plan.entries)
        assertTrue(retry.groups.isEmpty() && retry.characters.isEmpty() && retry.entries.isEmpty())
    }

    @Test fun localSelfRestorePreservesAvatarAndEmptyRosterMeansWholeLibrary() {
        val backup = StudioPackageCodec.exportAllStudioDataJson(listOf(project), listOf(card), emptyMap())
        val payload = StudioPackageCodec.importProjectOrWorldbookJson(backup)!!
        val plan = StudioImportPlan.build(payload, null, listOf(card), listOf(project), emptyList())
        assertTrue(plan.characters.isEmpty() && plan.groups.isEmpty())
        val open = project.copy(characterIds = emptyList())
        assertTrue(StudioImportPlan.build(foreign, "g", listOf(card), listOf(open), emptyList()).groups.isEmpty())
    }

    @Test fun wrongTargetAndMultipleProjectsNeverFallThroughToMassRestore() {
        val other = foreign.copy(groups = listOf(project))
        for (test in listOf(other to "g", foreign to "deleted")) {
            assertTrue(runCatching {
                StudioImportPlan.build(test.first, test.second, listOf(card), listOf(project), emptyList())
            }.isFailure)
        }
    }

    @Test fun repeatedCommunityImportHasStableIdentitiesAndNoDanglingWorldbook() {
        val text = """[{"content":"欢迎","title":"开场"}]"""
        val one = StudioPackageCodec.importProjectOrWorldbookJson(text)!!
        val two = StudioPackageCodec.importProjectOrWorldbookJson(text)!!
        assertEquals(one.group?.id, one.worldbook.single().groupId)
        assertEquals(one.worldbook.single().id, two.worldbook.single().id)
        val retry = StudioImportPlan.build(two, null, emptyList(), listOf(one.group!!), one.worldbook)
        assertTrue(retry.groups.isEmpty() && retry.entries.isEmpty())
    }

    @Test fun filtersManualSecretsAndKeepsMatchesOutsideASparseFtsPage() {
        val others = (1..40).map {
            entry.copy(id = "e$it", title = "题名$it", groupId = "first", content = if (it == 1) "pine" else "trees")
        }
        val match = entry.copy(id = "match", groupId = "second", content = "pine forest valley")
        val manual = match.copy(id = "manual", activationMode = LoreActivationMode.MANUAL_ONLY, groupId = "manual")
        val secret = match.copy(id = "secret", visibilityScope = LoreVisibilityScope.DIRECTOR_ONLY, groupId = "hidden")
        val result = KnowledgeRetrieval.retrieveKnowledge("pine forest valley", forCharacter = card,
            groupEntries = others + listOf(match, manual, secret)) { _, projects, _ ->
            assertEquals(setOf("first", "second"), projects)
            setOf("e1", "manual", "secret") to emptySet()
        }
        assertEquals("match", result.ftsRecalledLore.first().id)
        assertTrue(result.ftsRecalledLore.none { it.id in setOf("secret", "manual") })
        val director = KnowledgeRetrieval.retrieveKnowledge("pine forest valley", groupEntries = listOf(manual))
        assertTrue(director.ftsRecalledLore.isEmpty() && director.triggeredLore.isEmpty())
    }
}
