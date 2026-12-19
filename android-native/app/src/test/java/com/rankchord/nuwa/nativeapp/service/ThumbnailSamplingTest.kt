package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 缩略图 2 的幂次降采样率计算器（`thumbnailSampleSize`）单元测试。
 *
 * - 模块职责：验证 `thumbnailSampleSize` 针对高像素横竖图、极端全景长条图（如 `18000x80`、`90x24000`、`Int.MAX_VALUE x 1`）、
 *   小尺寸原图及非法尺寸参数计算的 `BitmapFactory.Options.inSampleSize` 安全边界。
 * - 调用链与依赖：被 `AttachmentStore.loadRecentPhotoThumbnail` 与 `FaviconLoader.decodeSampledFavicon` 调用，防止超大图解码引发 Native 堆 OOM。
 * - 核心约束：
 *   1. 对任意超大图（含极端长宽比与 `Int.MAX_VALUE` 边界），返回的采样率必须为 2 的正整数次幂，且采样后最长边严格受控在 `2 * targetPx`（如 `targetPx = 180` 时 `<= 360`）以内，计算过程使用 `Long` 防整数溢出。
 *   2. 最长边不超过 `2 * targetPx` 的小图保持 `inSampleSize = 1` 原生清晰度；遇到非正宽高或非正目标尺寸一律返回 `null` 阻止解码。
 */
class ThumbnailSamplingTest {
    /**
     * 验证高分辨率照片、超宽/超高全景长图及 `Int.MAX_VALUE` 极端尺寸均产出严格为 2 的幂的采样率，且解码后最长边不超过 360px。
     */
    @Test fun samplingBoundsBothLandscapeAndPanoramicAlbumPreviews() {
        for ((width, height) in listOf(4000 to 3000, 6000 to 8000, 18000 to 80, 90 to 24000, Int.MAX_VALUE to 1)) {
            val sample = requireNotNull(thumbnailSampleSize(width, height, 180))
            assertTrue(sample > 1 && (sample and (sample - 1)) == 0)
            assertTrue((maxOf(width, height).toLong() + sample - 1) / sample <= 360)
        }
        assertEquals(16, thumbnailSampleSize(4000, 3000, 180))
        assertEquals(32, thumbnailSampleSize(8000, 6000, 180))
    }

    /**
     * 验证 `<= 360px` 的小图保持 `sampleSize = 1`、`361px` 临界升级为 `2`，且负值或零尺寸安全返回 `null`。
     */
    @Test fun smallImagesStayNativeAndUnavailableDimensionsDoNotDecode() {
        assertEquals(1, thumbnailSampleSize(120, 90, 180))
        assertEquals(1, thumbnailSampleSize(360, 360, 180))
        assertEquals(2, thumbnailSampleSize(361, 200, 180))
        assertNull(thumbnailSampleSize(-1, 20, 180))
        assertNull(thumbnailSampleSize(20, 0, 180))
        assertNull(thumbnailSampleSize(20, 20, 0))
    }
}
