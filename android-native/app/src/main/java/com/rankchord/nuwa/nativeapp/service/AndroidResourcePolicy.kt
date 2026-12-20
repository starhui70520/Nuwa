package com.rankchord.nuwa.nativeapp.service

import android.app.ActivityManager
import android.content.Context

/**
 * Android 运行时资源预算与受保护系统能力策略。
 *
 * 低内存设备优先保证会话正文和 SQLite 工作集，缩略图缓存与并发解码必须主动降档。
 * 自更新仍然保留，但安装前必须确认系统已授予未知来源安装能力。
 */
internal object AndroidResourcePolicy {
    private const val BYTES_PER_MIB = 1024 * 1024

    data class MemoryBudget(
        val thumbnailCacheBytes: Int,
        val thumbnailDecodeParallelism: Int,
    )

    fun memoryBudget(isLowRamDevice: Boolean, memoryClassMb: Int): MemoryBudget {
        return when {
            isLowRamDevice || memoryClassMb <= 128 -> MemoryBudget(
                thumbnailCacheBytes = 4 * BYTES_PER_MIB,
                thumbnailDecodeParallelism = 2,
            )
            memoryClassMb <= 192 -> MemoryBudget(
                thumbnailCacheBytes = 8 * BYTES_PER_MIB,
                thumbnailDecodeParallelism = 3,
            )
            else -> MemoryBudget(
                thumbnailCacheBytes = 12 * BYTES_PER_MIB,
                thumbnailDecodeParallelism = 4,
            )
        }
    }

    fun memoryBudget(context: Context): MemoryBudget {
        val manager = runCatching {
            context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        }.getOrNull()
        return memoryBudget(
            isLowRamDevice = manager?.isLowRamDevice == true,
            memoryClassMb = manager?.memoryClass ?: 128,
        )
    }

    fun requiresUnknownSourcesPermission(sdkInt: Int, canRequestPackageInstalls: Boolean): Boolean =
        sdkInt >= 26 && !canRequestPackageInstalls
}
