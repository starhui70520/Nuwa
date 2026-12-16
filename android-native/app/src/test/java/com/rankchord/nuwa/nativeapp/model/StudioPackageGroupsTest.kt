package com.rankchord.nuwa.nativeapp.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

class StudioPackageGroupsTest {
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
