package com.rankchord.nuwa.nativeapp.service

import android.util.JsonReader
import android.util.JsonToken
import android.util.MalformedJsonException
import com.rankchord.nuwa.nativeapp.model.ChatSession
import java.io.EOFException
import java.io.File
import java.io.InputStream
import java.util.zip.CRC32
import java.util.zip.CheckedInputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import org.json.JSONArray
import org.json.JSONObject

/**
 * Read a legacy array, a Nuwa sessions wrapper or an individual conversation. First
 * count complete objects without building a JSON tree. Replay only those records in
 * the caller's transaction and verify that both passes saw the same bytes.
 */
internal class HistoryJsonStream private constructor(
    private val size: Long,
    private val crc: Long,
    private val open: () -> InputStream,
) {
    constructor(file: File) : this(file.length(), -1, { file.inputStream() })
    constructor(zip: ZipFile, entry: ZipEntry) : this(entry.size, entry.crc, { zip.getInputStream(entry) })

    private data class Plan(
        var count: Int = 0,
        var skipped: Int = 0,
        var single: Boolean = false,
        var truncated: Boolean = false,
        var oversized: Boolean = false,
        var checksum: Long = 0,
    )

    fun count(progress: (Int) -> Unit = {}) = scan(progress).count

    fun prepare(
        images: ImportImages,
        image: (String) -> String? = { null },
        progress: (Int) -> Unit,
    ): HistoryImportSource {
        val plan = scan(progress)
        check(plan.count > 0) { "未发现可导入的对话" }
        val note = buildList {
            if (plan.oversized) add("遇到超出本机内存限制的记录，仅恢复此前完整对话")
            else if (plan.truncated) add("文件尾部不完整，仅恢复完整对话")
            if (plan.skipped > 0) add("跳过 ${plan.skipped} 条无法识别的记录")
        }.joinToString("，").ifEmpty { null }
        return HistoryImportSource(plan.count, note, images) { accept ->
            val timestamps = ArchiveTimestamps()
            val replay = scan(expected = plan) { raw ->
                accept(DeepSeekArchiveCodec.parseDeepSeekSessionJson(raw, emptyMap(), image, timestamps))
            }
            check(replay.count == plan.count && replay.checksum == plan.checksum) {
                "导入期间文件发生变化，已取消导入"
            }
        }
    }

    /** One JSON body from a version 3 ZIP needs no preflight count. */
    fun singleObject(): JSONObject = read { input, json ->
        val body = BodyReader().read(json) as? JSONObject ?: error("备份会话格式异常")
        check(json.peek() == JsonToken.END_DOCUMENT) { "备份会话尾部有多余内容" }
        input.verify()
        body
    }

    private fun scan(
        progress: (Int) -> Unit = {},
        expected: Plan? = null,
        accept: ((JSONObject) -> Unit)? = null,
    ): Plan = read { input, json ->
        val plan = Plan()
        fun array() {
            json.beginArray()
            while (json.hasNext()) {
                input.beginRecord()
                if (json.peek() != JsonToken.BEGIN_OBJECT) {
                    json.skipValue()
                    plan.skipped++
                    continue
                }
                if (accept == null) json.skipValue() else accept(BodyReader().read(json) as JSONObject)
                plan.count++
                if (plan.count % 256 == 0) progress(plan.count)
                if (expected?.truncated == true && plan.count == expected.count) {
                    plan.truncated = true
                    return
                }
            }
            json.endArray()
        }
        try {
            when {
                expected?.single == true -> {
                    checkNotNull(accept)(BodyReader().read(json) as JSONObject)
                    plan.count = 1
                }
                json.peek() == JsonToken.BEGIN_ARRAY -> array()
                else -> {
                    json.beginObject()
                    var wrapped = false
                    var body = false
                    while (json.hasNext()) {
                        input.beginRecord()
                        when (json.nextName()) {
                            "sessions" -> {
                                check(!wrapped) { "备份包含重复的会话列表" }
                                wrapped = true
                                array()
                                if (expected?.truncated == true) break
                            }
                            "messages", "mapping" -> {
                                body = true
                                json.skipValue()
                            }
                            else -> json.skipValue()
                        }
                    }
                    if (expected?.truncated != true) json.endObject()
                    if (!wrapped && body) {
                        plan.single = true
                        plan.count = 1
                    }
                }
            }
            if (expected?.truncated != true) {
                check(json.peek() == JsonToken.END_DOCUMENT) { "备份尾部有多余内容" }
            }
        } catch (failure: RecordTooLarge) {
            if (expected != null || plan.count == 0) throw failure
            plan.truncated = true
            plan.oversized = true
        } catch (failure: java.io.IOException) {
            // Recovery is allowed only during the read-only pass and only at EOF.
            // A database, cancellation, decoder or stream error must abort the transaction.
            if (expected != null || plan.count == 0 || !input.ended ||
                (failure !is EOFException && failure !is MalformedJsonException)
            ) throw failure
            plan.truncated = true
        }
        plan.checksum = input.verify()
        plan
    }

    private inline fun <T> read(block: (BudgetInput, JsonReader) -> T): T {
        check(size <= DeepSeekArchiveCodec.MAX_SINGLE_ENTRY_BYTES) { "备份 JSON 文件体积超过安全上限（180 MiB）" }
        return BudgetInput(open()).use { input ->
            val decoder = ArchiveUtf8Reader(input)
            val reader = decoder.buffered()
            reader.mark(1)
            if (reader.read() != 0xfeff) reader.reset()
            JsonReader(reader).use { json ->
                val result = block(input, json)
                check(!decoder.incomplete || result is Plan && result.truncated) { "备份中包含不完整字符" }
                result
            }
        }
    }

    private class RecordTooLarge : IllegalStateException("单条对话过大，请在内存更充足的设备上导入")

    /** Bound a single unbroken JSON string even on a small heap. */
    private inner class BudgetInput(input: InputStream) : CheckedInputStream(input, CRC32()) {
        private var total = 0L
        private var start = 0L
        var ended = false
            private set

        fun beginRecord() { start = total }

        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            val n = super.read(buffer, offset, length)
            if (n < 0) ended = true else total += n
            check(total <= DeepSeekArchiveCodec.MAX_SINGLE_ENTRY_BYTES) { "备份解压体积超过安全上限" }
            if (total - start > recordBudget) throw RecordTooLarge()
            return n
        }

        fun verify(): Long {
            val rest = ByteArray(8192)
            while (!ended) {
                // The remaining bytes are only checksummed, never materialized as a record.
                beginRecord()
                read(rest, 0, rest.size)
            }
            check((size < 0 || size == total) && (crc < 0 || crc == checksum.value)) {
                "备份 JSON 文件校验失败，已取消导入"
            }
            return checksum.value
        }
    }

    /** Retain the same JSONObject types used by the small-file decoder. */
    private class BodyReader {
        private var nodes = 0
        fun read(json: JsonReader, depth: Int = 0): Any {
            check(depth <= 64 && ++nodes <= nodeBudget) { "单条对话结构过大或嵌套过深，已取消导入" }
            return when (json.peek()) {
                JsonToken.BEGIN_OBJECT -> JSONObject().apply {
                    json.beginObject()
                    while (json.hasNext()) put(json.nextName(), read(json, depth + 1))
                    json.endObject()
                }
                JsonToken.BEGIN_ARRAY -> JSONArray().apply {
                    json.beginArray()
                    while (json.hasNext()) put(read(json, depth + 1))
                    json.endArray()
                }
                JsonToken.NUMBER -> json.nextString().let { it.toLongOrNull() ?: it.toDouble() }
                JsonToken.STRING -> json.nextString()
                JsonToken.BOOLEAN -> json.nextBoolean()
                JsonToken.NULL -> { json.nextNull(); JSONObject.NULL }
                else -> error("备份 JSON 结构无效")
            }
        }
    }

    companion object {
        /** Inspect the type at the root without allocating the entire chat archive as a String. */
        fun isStudioPackage(file: File): Boolean {
            if (file.length() !in 16L..(24L * 1024 * 1024) ||
                DeepSeekArchiveCodec.probeArchiveFile(file).format != DetectedArchiveFormat.JSON
            ) return false
            return try {
                HistoryJsonStream(file).read { input, json ->
                    if (json.peek() != JsonToken.BEGIN_OBJECT) return@read false
                    json.beginObject()
                    while (json.hasNext()) {
                        input.beginRecord()
                        when (json.nextName()) {
                            "format" -> {
                                if (json.peek() != JsonToken.STRING) return@read false
                                return@read when (json.nextString()) {
                                    StudioPackageCodec.FORMAT_NUWA_V1, StudioPackageCodec.FORMAT_NUWA_FULL_BACKUP_V1 -> true
                                    else -> false
                                }
                            }
                            "sessions", "messages", "mapping" -> return@read false
                            else -> json.skipValue()
                        }
                    }
                    false
                }
            } catch (_: java.io.IOException) {
                false // Allow the existing JSON corruption / recovery path to report it.
            }
        }

        const val STREAM_THRESHOLD = 1_048_576L
        private val recordBudget = Runtime.getRuntime().maxMemory() / 8
        private val nodeBudget = Runtime.getRuntime().maxMemory() / 768
    }
}
