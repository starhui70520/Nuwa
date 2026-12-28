package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.AppSettings
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/**
 * 模块职责：Markdown（`.md`）导出选项的纯 Kotlin 值对象及其时间文本格式化工具，四端共享同一导出契约。
 * 调用链与依赖：由 [AppSettings.markdownExportIncludeThinking] / [AppSettings.markdownExportIncludeTimestamps] 经 [MarkdownExportOptions.fromSettings] 构造，
 * 传入 [DeepSeekArchiveCodec.writeSessionsToMarkdown] 与 [DeepSeekArchiveCodec.exportSelectedRoundsToMarkdown]；仅影响 `.md` 输出，不影响 `.zip` 备份。
 * 核心约束：
 * 1. 默认值（包含深度思考、不包含消息时间）保证既有调用方的输出结构仅在文档头多出一行导出摘要，其余不变。
 * 2. 时间文本恒为本地时区 24 小时制 `yyyy-MM-dd HH:mm`（月日时分补零），使用 `java.time`（minSdk 26 原生可用），可注入 [ZoneId] 供 JVM 单元测试确定性地验证。
 */

/** Markdown 导出选项：是否输出 `<details>` 深度思考折叠块、是否在每轮 `**用户：**` 标签后输出发送时间行。 */
data class MarkdownExportOptions(
    val includeThinking: Boolean = true,
    val includeTimestamps: Boolean = false,
) {
    companion object {
        /** 从全局设置快照构造导出选项；设置持久化层为选项的唯一真源，保证面板显示值与实际导出值一致。 */
        fun fromSettings(settings: AppSettings): MarkdownExportOptions = MarkdownExportOptions(
            includeThinking = settings.markdownExportIncludeThinking,
            includeTimestamps = settings.markdownExportIncludeTimestamps,
        )
    }
}

private val MARKDOWN_EXPORT_TIME_FORMAT: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm", Locale.US)

/**
 * 将毫秒时间戳格式化为 Markdown 导出使用的本地时间文本 `yyyy-MM-dd HH:mm`（24 小时制，月日时分补零）。
 * [zone] 默认取系统时区；单元测试可显式传入固定时区以获得确定性结果。
 */
internal fun formatMarkdownExportTime(epochMs: Long, zone: ZoneId = ZoneId.systemDefault()): String =
    MARKDOWN_EXPORT_TIME_FORMAT.format(Instant.ofEpochMilli(epochMs).atZone(zone))
