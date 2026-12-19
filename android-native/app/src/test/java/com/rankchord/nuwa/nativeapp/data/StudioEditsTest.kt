package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.CreationGroup
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

/**
 * 项目开放阵容挂载保护（`CreationGroup.withAttachedCharacter`，FL-44）纯 JVM 回归测试。
 *
 * - 模块职责：验证向 `characterIds == []`（全库开放阵容）的项目挂载新角色时绝不把空数组改成 `[newId]`，
 *   避免全库其余角色瞬间从该项目消失；受限阵容仍正常追加且不重复。
 */
class StudioEditsTest {
    /** 开放阵容项目挂载任意新角色后仍保持空名单（开放全库），不产生受限收紧。 */
    @Test fun attachingCharacterToOpenRosterKeepsWholeLibraryAvailable() {
        val open = CreationGroup(id = "g-open", name = "开放企划", characterIds = emptyList())
        val afterAttach = open.withAttachedCharacter("new-char", now = 9_000L)
        assertSame("开放阵容无需写回，避免无意义更新", open, afterAttach)
        assertEquals(emptyList<String>(), afterAttach.characterIds)
    }

    /** 受限阵容项目挂载新角色时仅在不存在时追加，保留既有成员与更新时间语义。 */
    @Test fun restrictedRosterAppendsNewMemberOnceAndKeepsExistingOrder() {
        val restricted = CreationGroup(id = "g-r", name = "受限企划", characterIds = listOf("a", "b"))
        val added = restricted.withAttachedCharacter("c", now = 12_345L)
        assertEquals(listOf("a", "b", "c"), added.characterIds)
        assertEquals(12_345L, added.updatedAt)
        assertSame(restricted, restricted.withAttachedCharacter("a", now = 99_999L))
    }
}
