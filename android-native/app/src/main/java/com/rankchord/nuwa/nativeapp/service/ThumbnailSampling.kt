package com.rankchord.nuwa.nativeapp.service

/** Power-of-two BitmapFactory sampling, including panoramas and very tall images. */
internal fun thumbnailSampleSize(width: Int, height: Int, targetPx: Int): Int? {
    if (width <= 0 || height <= 0 || targetPx <= 0) return null
    val longest = maxOf(width, height).toLong()
    var sample = 1
    while ((longest + sample - 1) / sample > targetPx * 2L) sample *= 2
    return sample
}
