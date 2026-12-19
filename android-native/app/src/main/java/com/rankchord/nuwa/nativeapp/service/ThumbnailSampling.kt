package com.rankchord.nuwa.nativeapp.service

/**
 * 模块职责：面向 `BitmapFactory.Options.inSampleSize` 的 2 的幂次降采样倍率计算器。
 * 调用链与依赖：被 [AttachmentStore.loadRecentPhotoThumbnail] 调用，用于在解码像素前将超宽全景图或超长截图限制在安全尺寸内。
 * 核心约束与容错边界：基于最长边 `longest` 以 `ceil(longest / sample) <= targetPx * 2` 计算 2 的整数次幂采样率（采用 `Long` 运算避免极端尺寸加法溢出）；非法宽高或目标尺寸返回 `null`。
 */
internal fun thumbnailSampleSize(width: Int, height: Int, targetPx: Int): Int? {
    if (width <= 0 || height <= 0 || targetPx <= 0) return null
    val longest = maxOf(width, height).toLong()
    var sample = 1
    while ((longest + sample - 1) / sample > targetPx * 2L) sample *= 2
    return sample
}
