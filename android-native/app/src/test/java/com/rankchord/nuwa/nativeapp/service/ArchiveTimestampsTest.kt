package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.Instant

class ArchiveTimestampsTest {
    @Test
    fun offsetsCannotBleedIntoTheNextRecordAndBadDatesAreNotCached() {
        val t = ArchiveTimestamps()
        val epoch = Instant.parse("2023-10-02T07:01:15Z").toEpochMilli()
        for (s in listOf("2023-10-02T15:01:15+08:00", "2023-10-02 07:01:15",
            "2023-10-02T07:01:15Z", "2023-10-02T07:01:15.000Z", "2023-10-02T00:01:15.000-07:00")) {
            assertEquals(epoch, t.parse(s))
            assertNull(t.parse("broken"))
            assertEquals(epoch, t.parse(s))
        }
        assertEquals(epoch, t.parse(epoch / 1000))
        assertEquals(epoch, t.parse(epoch.toString()))
        assertNull(t.parse(null))
        assertNull(t.parse("2023-10-02T07:01:15Z trailing"))
        for (n in 1..300) {
            val value = epoch + n
            assertEquals(value, t.parse(Instant.ofEpochMilli(value).toString()))
        }
    }
}
