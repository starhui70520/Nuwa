package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.Instant

/**
 * 归档时间戳有状态快路径解析器（`ArchiveTimestamps`）单元测试。
 *
 * - 模块职责：验证 `ArchiveTimestamps.parse` 对多时区偏移 ISO-8601、空格分隔日期时间、秒级/毫秒级数值时间戳的解析准确性，
 *   以及实例内前缀缓存不会将上一条记录的时区偏移污染到下一条记录或缓存错误输入。
 * - 调用链与依赖：在 `DeepSeekArchiveCodec` 与 `HistoryFileReader` 批量导入海量历史消息时复用同一 `ArchiveTimestamps` 实例以消除重复日历解析开销。
 * - 核心约束：
 *   1. 不同时区偏移（`+08:00`、`-07:00`、`Z`、无偏移默认 UTC）交替输入以及夹杂非法字符串（`"broken"`、带尾随垃圾字符、`null`）时，绝不发生状态串扰。
 *   2. 连续递增毫秒序列跨越缓存容量上限时仍保持精确毫秒级还原。
 */
class ArchiveTimestampsTest {
    /**
     * 验证不同时区格式与损坏日期交替解析时不会发生偏移量残留或坏值缓存，并覆盖秒级整数、毫秒字符串及 300 条连续时间序列。
     */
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
