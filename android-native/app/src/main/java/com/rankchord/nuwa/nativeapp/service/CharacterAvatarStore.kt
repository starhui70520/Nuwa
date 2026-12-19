package com.rankchord.nuwa.nativeapp.service

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.LinkOption
import java.util.UUID
import kotlin.math.roundToInt

/**
 * 校验目标文件名为不含路径分隔符的安全单级名称，且父目录与目标路径本身均非符号链接、目标为普通物理文件。
 */
internal fun isPrivateRegularFile(folder: File, name: String): Boolean =
    name.isNotEmpty() && name != "." && name != ".." && File(name).name == name &&
        !Files.isSymbolicLink(folder.toPath()) &&
        Files.isRegularFile(File(folder, name).toPath(), LinkOption.NOFOLLOW_LINKS)

/**
 * 模块职责：角色工作坊（Character Studio）角色立绘/头像的纯像素重编码原子落盘存储、视觉提取压缩及孤儿头像垃圾回收器。
 * 调用链与依赖：由 [CharacterCreationService] 与角色导入流程调用；依赖 [applyExifOrientation] 处理相机照片旋转。
 * 核心约束与容错边界：
 * 1. 隐私与元数据剥离：[save] 始终先解码为位图像素再重新编码（带透明通道存 PNG，不透明存 JPEG，最长边 <= 768px），彻底剥离角色卡 PNG `tEXt`/`zTXt` 块或原始 EXIF GPS 元数据。
 * 2. 并发编辑安全 GC（[collect]）：正在编辑尚未保存的新导入立绘可能尚未写入角色表，因此仅回收「早于当前进程启动时间 `before`」或「由已提交编辑显式退役登记入 `awaitingRelease` 且不再被任何角色/历史群聊引用」的受管头像文件。
 */
internal class CharacterAvatarStore(private val folder: File) {
    /** 解码输入图片字节、纠正方向并重编码原子落盘为私有角色头像文件，返回绝对路径。 */
    fun save(bytes: ByteArray): String = sampled(bytes, 768) { bitmap ->
        val transparent = bitmap.hasAlpha()
        val format = if (transparent) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
        val ext = if (transparent) "png" else "jpg"
        check((folder.isDirectory || folder.mkdirs()) && !Files.isSymbolicLink(folder.toPath()))
        val dest = File(folder, "char_${UUID.randomUUID()}.$ext")
        val temp = File(folder, "${dest.name}.part")
        try {
            FileOutputStream(temp).use { out ->
                check(bitmap.compress(format, 90, out)) { "无法编码角色头像" }
                out.fd.sync()
            }
            check(temp.length() > 0L && temp.renameTo(dest)) { "无法保存角色头像" }
            dest.absolutePath
        } finally {
            temp.delete()
        }
    }

    /** New images may be held by a card editor. Only collect those predating this process,
     * or a previously published image explicitly retired by a successful edit. */
    // An old portrait can still belong to historical group calls. Retain its
    // candidacy until the last such call is deleted. A cold pass covers process loss.
    private val awaitingRelease = mutableSetOf<String>()

    /**
     * 垃圾回收不再被任何角色卡或群聊历史引用的受管头像文件（排除当前进程生命周期内新建且未显式退役的在途草稿文件）。
     */
    @Synchronized
    fun collect(referenced: Set<String>, before: Long, retired: Set<String> = emptySet()) {
        awaitingRelease.addAll(retired.filter(MANAGED::matches))
        if (!folder.isDirectory || Files.isSymbolicLink(folder.toPath())) return
        Files.newDirectoryStream(folder.toPath()).use { entries ->
            for (entry in entries) {
                val name = entry.fileName.toString()
                if (name in referenced || !MANAGED.matches(name) || !isPrivateRegularFile(folder, name)) continue
                val file = entry.toFile()
                if (name in awaitingRelease || file.lastModified() in 1L until before) {
                    check(!file.exists() || file.delete()) { "角色头像清理未完成" }
                    awaitingRelease.remove(name)
                }
            }
        }
    }

    companion object {
        private val MANAGED = Regex(
            "char_[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}[.](?:jpg|png)(?:[.]part)?",
        )

        /**
         * 将角色参考图降采样至最长边 <= 1568px、白底合成透明通道并按 92 -> 55 阶梯质量压缩为不超过 [maxBytes] 的视觉模型输入 JPEG。
         */
        fun visionJpeg(bytes: ByteArray, maxBytes: Int): ByteArray = sampled(bytes, 1568) { bitmap ->
            require(maxBytes > 0)
            val opaque = if (!bitmap.hasAlpha()) bitmap else {
                Bitmap.createBitmap(bitmap.width, bitmap.height, Bitmap.Config.ARGB_8888).also {
                    Canvas(it).apply {
                        drawColor(Color.WHITE)
                        drawBitmap(bitmap, 0f, 0f, null)
                    }
                }
            }
            try {
                val output = ByteArrayOutputStream()
                for (quality in listOf(92, 82, 70, 55)) {
                    output.reset()
                    check(opaque.compress(Bitmap.CompressFormat.JPEG, quality, output))
                    if (output.size() in 1..maxBytes) return@sampled output.toByteArray()
                }
                error("图片处理后仍超过当前渠道限制，请裁剪后重试")
            } finally {
                if (opaque !== bitmap) opaque.recycle()
            }
        }

        private fun <T> sampled(bytes: ByteArray, limit: Int, use: (Bitmap) -> T): T {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
            require(bounds.outWidth > 0 && bounds.outHeight > 0) { "无效的角色卡图片" }
            val edge = maxOf(bounds.outWidth, bounds.outHeight)
            val options = BitmapFactory.Options().apply {
                inSampleSize = 1
                while (edge / inSampleSize >= 2 * limit) inSampleSize *= 2
            }
            val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
                ?: throw IllegalArgumentException("无法解码角色卡图片")
            val oriented = bytes.inputStream().use { applyExifOrientation(bitmap, it) }
            try {
                val ratio = limit.toFloat() / maxOf(oriented.width, oriented.height)
                if (ratio >= 1f) return use(oriented)
                val resized = Bitmap.createScaledBitmap(
                    oriented, (oriented.width * ratio).roundToInt().coerceAtLeast(1),
                    (oriented.height * ratio).roundToInt().coerceAtLeast(1), true,
                )
                return try {
                    use(resized)
                } finally {
                    if (resized !== oriented) resized.recycle()
                }
            } finally {
                oriented.recycle()
            }
        }
    }
}
