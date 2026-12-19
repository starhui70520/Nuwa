package com.rankchord.nuwa.nativeapp.service

import android.graphics.Bitmap
import android.graphics.Matrix
import android.media.ExifInterface

/**
 * 模块职责：基于 EXIF `TAG_ORIENTATION` 元数据的位图旋转与镜像翻转纠正工具。
 * 调用链与依赖：被 [AttachmentStore] 与 [CharacterAvatarStore] 在图片归一化、缩略图生成及立绘解码后统一调用。
 * 核心约束与容错边界：
 * 1. 完整覆盖 EXIF 90/180/270 度旋转、水平/垂直翻转及 Transpose/Transverse 复合仿射变换；方向正常或流无 EXIF 头时零拷贝原样返回 [bmp]。
 * 2. 生成新旋转位图成功后立即 `recycle()` 释放原中间位图 [bmp]，若变换中途发生异常则安全降级返回原位图。
 */
internal fun applyExifOrientation(bmp: Bitmap, stream: java.io.InputStream): Bitmap {
    val orient = runCatching {
        ExifInterface(stream).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
    }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
    val matrix = Matrix()
    when (orient) {
        ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
        ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
        ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
        ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
        ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
        ExifInterface.ORIENTATION_TRANSPOSE -> {
            matrix.postRotate(90f)
            matrix.postScale(-1f, 1f)
        }
        ExifInterface.ORIENTATION_TRANSVERSE -> {
            matrix.postRotate(270f)
            matrix.postScale(-1f, 1f)
        }
        else -> return bmp
    }
    return runCatching {
        Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, matrix, true).also {
            if (it !== bmp) bmp.recycle()
        }
    }.getOrDefault(bmp)
}
