package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ThumbnailSamplingTest {
    @Test fun samplingBoundsBothLandscapeAndPanoramicAlbumPreviews() {
        for ((width, height) in listOf(4000 to 3000, 6000 to 8000, 18000 to 80, 90 to 24000, Int.MAX_VALUE to 1)) {
            val sample = requireNotNull(thumbnailSampleSize(width, height, 180))
            assertTrue(sample > 1 && (sample and (sample - 1)) == 0)
            assertTrue((maxOf(width, height).toLong() + sample - 1) / sample <= 360)
        }
        assertEquals(16, thumbnailSampleSize(4000, 3000, 180))
        assertEquals(32, thumbnailSampleSize(8000, 6000, 180))
    }

    @Test fun smallImagesStayNativeAndUnavailableDimensionsDoNotDecode() {
        assertEquals(1, thumbnailSampleSize(120, 90, 180))
        assertEquals(1, thumbnailSampleSize(360, 360, 180))
        assertEquals(2, thumbnailSampleSize(361, 200, 180))
        assertNull(thumbnailSampleSize(-1, 20, 180))
        assertNull(thumbnailSampleSize(20, 0, 180))
        assertNull(thumbnailSampleSize(20, 20, 0))
    }
}
