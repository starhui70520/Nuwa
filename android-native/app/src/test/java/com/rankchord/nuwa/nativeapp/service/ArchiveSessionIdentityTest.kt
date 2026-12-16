package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test
import java.util.UUID

class ArchiveSessionIdentityTest {
    @Test
    fun interoperableLegacyIds() {
        assertEquals("abfdb13f-a4bf-8f17-aedf-4029d2d85177", ArchiveSessionIdentity.fromExternal("scale-10"))
        assertEquals("b163440f-7345-84a9-88fe-febc3bd2ddd7", ArchiveSessionIdentity.fromExternal("scale-108"))
        assertEquals("4b72ca24-93eb-8768-ae7a-ccbf2b0df627", ArchiveSessionIdentity.fromExternal(" hello 中文 "))
    }

    @Test
    fun preserveNativeIdsAndSeparateMissingIdentities() {
        val native = UUID.randomUUID().toString()
        assertEquals(native, ArchiveSessionIdentity.fromExternal("  " + native.uppercase()))
        assertNotEquals(ArchiveSessionIdentity.fromExternal(""), ArchiveSessionIdentity.fromExternal(null))
        assertNotEquals(ArchiveSessionIdentity.fromExternal("1-1-1-1-1"),
            ArchiveSessionIdentity.fromExternal("00000001-0001-0001-0001-000000000001"))
    }
}
