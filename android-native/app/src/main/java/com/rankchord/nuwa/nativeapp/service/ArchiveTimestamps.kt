package com.rankchord.nuwa.nativeapp.service

import java.time.DateTimeException
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZoneOffset
import org.json.JSONObject

/**
 * 模块职责：归档导入期多格式时间戳（Epoch 秒/毫秒数值或字符串、ISO-8601 带偏移量及 UTC 空格分隔日期时间）解析与有界缓存。
 * 调用链与依赖：在 [ArchiveSessionReader]、[HistoryFileReader]、[HistoryJsonStream]、[SharedHistoryReader] 单次遍历周期内实例化并复用。
 * 核心约束与容错边界：
 * 1. 非线程安全，限单次导入流顺序复用；内部 [LinkedHashMap] 达到 128 条即整表清空，以极低开销命中同会话内大量重复的 `inserted_at`/`updated_at` 字符串。
 * 2. 数值绝对值 `>= 1e12` 视为毫秒时间戳，否则按秒乘以 `1000.0` 转为毫秒（保留小数秒精度）；非有限浮点数或畸形日期安全返回 `null`。
 */
internal class ArchiveTimestamps {
    private val parsed = LinkedHashMap<String, Long>(128)

    /**
     * 将 JSON 字段原始值 [raw] 解析为 UTC 毫秒时间戳；无法识别或为空时返回 `null`。
     */
    fun parse(raw: Any?): Long? {
        if (raw == null || raw == JSONObject.NULL) return null
        if (raw is Number) return epoch(raw.toDouble())
        val value = raw.toString().trim()
        if (value.isEmpty() || value.length > 128) return null
        parsed[value]?.let { return it }
        value.toDoubleOrNull()?.let { return epoch(it) }
        val time = try {
            val iso = value.replace(' ', 'T')
            if (value.getOrNull(10) == ' ' && iso.length == 19) {
                LocalDateTime.parse(iso).toInstant(ZoneOffset.UTC)
            } else {
                OffsetDateTime.parse(iso).toInstant()
            }.toEpochMilli()
        } catch (_: DateTimeException) {
            return null
        } catch (_: ArithmeticException) {
            return null
        }
        if (parsed.size >= 128) parsed.clear()
        parsed[value] = time
        return time
    }

    /** 根据量级自动区分秒级与毫秒级 Epoch 浮点数并转换为毫秒整数。 */
    private fun epoch(value: Double): Long? = when {
        !value.isFinite() -> null
        kotlin.math.abs(value) >= 1e12 -> value.toLong()
        else -> (value * 1000.0).toLong()
    }
}
