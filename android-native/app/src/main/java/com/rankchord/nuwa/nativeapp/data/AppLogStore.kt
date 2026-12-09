package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import android.os.Build
import com.rankchord.nuwa.nativeapp.BuildConfig
import com.rankchord.nuwa.nativeapp.model.AppSettings
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.TimeUnit

enum class AppLogLevel(val key: String) {
    ERROR("error"),
    WARN("warn"),
    INFO("info");

    companion object {
        fun fromKey(k: String?): AppLogLevel = entries.firstOrNull { it.key == k } ?: INFO
    }
}

data class AppLogEntry(
    val ts: String,
    val level: AppLogLevel,
    val source: String,
    val message: String,
    val detail: String? = null,
) {
    val id: String get() = "$ts-$source-${message.take(24)}"
}

data class IssueReportResult(
    val code: String,
    val createdAt: String? = null,
)

class AppLogStore(private val appContext: Context) {
    private val prefs = appContext.getSharedPreferences("nuwa_error_logs", Context.MODE_PRIVATE)
    private val _logs = MutableStateFlow<List<AppLogEntry>>(load())
    val logs: StateFlow<List<AppLogEntry>> = _logs.asStateFlow()

    private val client = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(20, TimeUnit.SECONDS)
        .writeTimeout(20, TimeUnit.SECONDS)
        .build()

    @Synchronized
    fun record(level: AppLogLevel, source: String, message: String, detail: String? = null) {
        val entry = AppLogEntry(
            ts = isoNow(),
            level = level,
            source = sanitize(source, 80),
            message = sanitize(message, 800),
            detail = detail?.let { sanitize(it, 2500) },
        )
        val next = (_logs.value + entry).takeLast(MAX_LOGS)
        _logs.value = next
        save(next)
    }

    @Synchronized
    fun clear() {
        _logs.value = emptyList()
        prefs.edit().remove(STORAGE_KEY).apply()
    }

    suspend fun submitReport(
        issueType: String,
        description: String,
        contact: String,
        includeLogs: Boolean,
        settings: AppSettings,
    ): IssueReportResult = withContext(Dispatchers.IO) {
        val body = JSONObject().apply {
            put("issueType", issueType.trim())
            put("description", description.trim())
            val trimmedContact = contact.trim()
            if (trimmedContact.isNotEmpty()) put("contact", trimmedContact)
            if (includeLogs) {
                put("deviceInfo", collectDeviceInfo(settings))
                val arr = JSONArray()
                for (entry in _logs.value) {
                    arr.put(JSONObject().apply {
                        put("ts", entry.ts)
                        put("level", entry.level.key)
                        put("source", entry.source)
                        put("message", entry.message)
                        if (entry.detail != null) put("detail", entry.detail)
                    })
                }
                put("logs", arr)
            } else {
                put("logs", JSONArray())
            }
        }
        val req = Request.Builder()
            .url(REPORT_API_URL)
            .header("Content-Type", "application/json")
            .post(body.toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
            .build()

        client.newCall(req).execute().use { res ->
            val raw = res.body?.string().orEmpty()
            if (!res.isSuccessful) {
                val err = runCatching { JSONObject(raw).optString("error") }.getOrNull()?.takeIf { it.isNotBlank() }
                throw IllegalStateException(err ?: "上报失败（HTTP ${res.code}）")
            }
            val json = JSONObject(raw)
            val code = json.optString("code", "").trim()
            if (code.isEmpty()) throw IllegalStateException("上报失败：未返回记录码")
            IssueReportResult(
                code = code,
                createdAt = json.optString("createdAt", "").takeIf { it.isNotBlank() },
            )
        }
    }

    private fun collectDeviceInfo(settings: AppSettings): JSONObject {
        val dm = appContext.resources.displayMetrics
        val wDp = (dm.widthPixels / dm.density).toInt()
        val hDp = (dm.heightPixels / dm.density).toInt()
        val ua = "Nuwa-Android/${BuildConfig.VERSION_NAME} (${Build.MANUFACTURER} ${Build.MODEL}; Android ${Build.VERSION.RELEASE})"
        return JSONObject().apply {
            put("appVersion", BuildConfig.VERSION_NAME)
            put("platform", "android")
            put("userAgent", ua)
            put("language", settings.locale.key)
            put("screen", "${wDp}x${hDp}@${String.format(Locale.US, "%.2f", dm.density)}")
            put("viewport", "${wDp}x${hDp}")
            put("online", true)
            put("timezone", TimeZone.getDefault().id)
            put("apiProtocol", settings.effectiveProtocol.key)
            put("authMode", settings.authMode.key)
        }
    }

    private fun load(): List<AppLogEntry> {
        val raw = prefs.getString(STORAGE_KEY, null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            val out = ArrayList<AppLogEntry>(arr.length())
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                out.add(
                    AppLogEntry(
                        ts = o.optString("ts", ""),
                        level = AppLogLevel.fromKey(o.optString("level")),
                        source = o.optString("source", ""),
                        message = o.optString("message", ""),
                        detail = if (o.has("detail") && !o.isNull("detail")) o.optString("detail") else null,
                    )
                )
            }
            out.takeLast(MAX_LOGS)
        }.getOrDefault(emptyList())
    }

    private fun save(list: List<AppLogEntry>) {
        val arr = JSONArray()
        for (entry in list.takeLast(MAX_LOGS)) {
            arr.put(JSONObject().apply {
                put("ts", entry.ts)
                put("level", entry.level.key)
                put("source", entry.source)
                put("message", entry.message)
                if (entry.detail != null) put("detail", entry.detail)
            })
        }
        prefs.edit().putString(STORAGE_KEY, arr.toString()).apply()
    }

    companion object {
        private const val STORAGE_KEY = "nuwa:error-logs-v1"
        private const val MAX_LOGS = 150
        private const val REPORT_API_URL = "https://dl.rankchord.com/api/reports"

        val issueTypeOptions: List<String> = listOf(
            "页面白屏或闪退",
            "对话报错 / 无法回复",
            "语音或朗读异常",
            "一键导入记录失败",
            "文件 / 图片上传失败",
            "界面显示或排版异常",
            "其他问题",
        )

        private val sanitizeRules: List<Pair<Regex, String>> = listOf(
            Regex("""sk-[a-zA-Z0-9_-]{8,}""") to "sk-***",
            Regex("""chd_[a-zA-Z0-9_-]{8,}""") to "chd_***",
            Regex("""(?i)Bearer\s+[a-zA-Z0-9._-]{8,}""") to "Bearer ***",
            Regex("""(?i)(x-api-key|x-dsh-auth-token|apiKey|dshToken)\s*[:=]\s*["']?[^\s"',}]+""") to "$1: ***",
        )

        fun sanitize(input: String, maxLen: Int): String {
            var res = input
            for ((regex, repl) in sanitizeRules) {
                res = regex.replace(res, repl)
            }
            return if (res.length > maxLen) res.take(maxLen) + "…" else res
        }

        private fun isoNow(): String {
            val df = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
            df.timeZone = TimeZone.getTimeZone("UTC")
            return df.format(Date())
        }
    }
}
