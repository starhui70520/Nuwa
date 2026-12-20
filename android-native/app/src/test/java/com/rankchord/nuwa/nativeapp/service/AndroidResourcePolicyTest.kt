package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidResourcePolicyTest {
    @Test
    fun lowRamDevicesUseTheSmallestThumbnailBudget() {
        val budget = AndroidResourcePolicy.memoryBudget(isLowRamDevice = true, memoryClassMb = 256)

        assertEquals(4 * 1024 * 1024, budget.thumbnailCacheBytes)
        assertEquals(2, budget.thumbnailDecodeParallelism)
    }

    @Test
    fun memoryClassSelectsGraduatedBudgets() {
        assertEquals(4 * 1024 * 1024, AndroidResourcePolicy.memoryBudget(false, 128).thumbnailCacheBytes)
        assertEquals(8 * 1024 * 1024, AndroidResourcePolicy.memoryBudget(false, 192).thumbnailCacheBytes)
        assertEquals(12 * 1024 * 1024, AndroidResourcePolicy.memoryBudget(false, 193).thumbnailCacheBytes)
        assertEquals(2, AndroidResourcePolicy.memoryBudget(false, 128).thumbnailDecodeParallelism)
        assertEquals(3, AndroidResourcePolicy.memoryBudget(false, 192).thumbnailDecodeParallelism)
        assertEquals(4, AndroidResourcePolicy.memoryBudget(false, 193).thumbnailDecodeParallelism)
    }

    @Test
    fun unknownSourcesPermissionIsRequiredOnlyWhenCapabilityIsMissing() {
        assertFalse(AndroidResourcePolicy.requiresUnknownSourcesPermission(25, false))
        assertFalse(AndroidResourcePolicy.requiresUnknownSourcesPermission(26, true))
        assertTrue(AndroidResourcePolicy.requiresUnknownSourcesPermission(26, false))
    }
}
