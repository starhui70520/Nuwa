package com.rankchord.nuwa.nativeapp.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

/**
 * 工坊导入包项目组去重与保序归并（[StudioPackagePayload.groupsForImport]）JVM 单元测试。
 *
 * - **模块职责**：验证单项目包（`group`）与全量多项目备份包（`groups`）并存时，`groupsForImport()` 始终优先保留主 `group` 并在后续列表中按首次出现顺序按 `id` 严格去重，且在大规模列表及哈希冲突字符串 ID（如 `"Aa"` 与 `"BB"`）下零碰撞丢失。
 * - **调用链与依赖**：由 JUnit4 运行；直接测试模型层 [StudioPackagePayload.groupsForImport]。
 * - **核心约束**：相同 `id` 的重复项目对象仅保留排在最前的首个实例（保持引用等价 `assertSame`），严禁仅按 `hashCode()` 去重导致哈希碰撞 ID 被误合并。
 */
class StudioPackageGroupsTest {
    /** 验证主 `group` 排在首位，其余列表按首次出现顺序按 `id` 去重，且空包返回空集合。 */
    @Test
    fun retainsLeadingGroupAndFirstOccurrenceInInputOrder() {
        val single = CreationGroup(id = "x", name = "primary")
        val other = CreationGroup(id = "y", name = "first")
        val groups = listOf(other, single.copy(name = "secondary"), other.copy(name = "last"))
        val payload = StudioPackagePayload(group = single, groups = groups)
        assertEquals(listOf(single, other), payload.groupsForImport().toList())
        assertEquals(listOf(other, groups[1]), payload.copy(group = null).groupsForImport().toList())
        assertSame(single, payload.copy(groups = listOf(single.copy())).groupsForImport().single())
        assertEquals(0, StudioPackagePayload().groupsForImport().size)
    }

    /** 验证包含 30,000 个项目（含相同 JVM `String.hashCode()` 的 `"Aa"` 与 `"BB"`）及其逆序重复拼接的全量备份在去重后顺序与数量完全无损。 */
    @Test
    fun fullBackupKeepsDistinctGroupsIncludingIDsWithEqualHashCodes() {
        val groups = List(30_000) { i ->
            CreationGroup(id = when (i) {
                0 -> "Aa"
                1 -> "BB"
                else -> "group-$i"
            }, name = "project-$i")
        }
        val payload = StudioPackagePayload(groups.first(), groups + groups.asReversed())
        assertEquals(groups, payload.groupsForImport().toList())
    }
}
