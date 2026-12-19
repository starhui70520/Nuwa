package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import android.os.Build
import androidx.core.content.edit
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

/**
 * 模块职责：客户端本地脱敏错误日志环形缓冲区与问题反馈上报服务。
 * 调用链与依赖：由 [HistoryStorage] 持有单例并暴露给 `ChatViewModel` 与设置页问题反馈弹窗；
 * 写入与加载均强制经由 [ClientDiagnostics.project] 执行隐私白名单投影，上报通过 OkHttp 直连 `dl.rankchord.com`。
 * 核心约束：
 * 1. 本地最多保留最近 150 条（`MAX_LOGS`）日志于 `nuwa_error_logs` SharedPreferences，避免无限增长。
 * 2. `record()` 与 `clear()` 均使用 `@Synchronized` 串行化内存 `StateFlow` 与持久化更新；`submitReport()` 固定切换至 `Dispatchers.IO`。
 * 3. 任何进出本仓库的日志均不得包含用户正文、文件名、服务端原始错误报文或密钥。
 */

/** 问题反馈提交成功后服务端返回的受理回执模型。 */
data class IssueReportResult(
    val code: String,
    val createdAt: String? = null,
)

/** 线程安全的客户端诊断日志持久化仓库与工单上报客户端。 */
class AppLogStore(private val appContext: Context) {
    private val prefs = appContext.getSharedPreferences("nuwa_error_logs", Context.MODE_PRIVATE)
    private val _logs = MutableStateFlow<List<AppLogEntry>>(load())
    val logs: StateFlow<List<AppLogEntry>> = _logs.asStateFlow()

    private val client by lazy {
        OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .writeTimeout(20, TimeUnit.SECONDS)
            .build()
    }

    /** 记录一条诊断事件：先通过 [ClientDiagnostics.project] 清洗敏感字段，再截断保留最近 150 条并持久化。 */
    @Synchronized
    fun record(level: AppLogLevel, source: String, message: String, detail: String? = null) {
        val entry = ClientDiagnostics.project(AppLogEntry(isoNow(), level, source, message, detail))
        val next = (_logs.value + entry).takeLast(MAX_LOGS)
        _logs.value = next
        save(next)
    }

    /** 清空内存与本地持久化的全部诊断日志。 */
    @Synchronized
    fun clear() {
        _logs.value = emptyList()
        prefs.edit { remove(STORAGE_KEY) }
    }

    /** 将用户填写的问题分类、描述、联系方式及可选的脱敏日志与设备环境信息提交至反馈接口。 */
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
                val err = runCatching { JSONObject(raw).optNullable("error") }.getOrNull()?.takeIf { it.isNotBlank() }
                throw IllegalStateException(err ?: "上报失败（HTTP ${res.code}）")
            }
            val json = JSONObject(raw)
            val code = json.optNullable("code")?.trim().orEmpty()
            if (code.isEmpty()) throw IllegalStateException("上报失败：未返回记录码")
            IssueReportResult(
                code = code,
                createdAt = json.optNullable("createdAt")?.takeIf { it.isNotBlank() },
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
                        ts = o.optNullable("ts").orEmpty(),
                        level = AppLogLevel.fromKey(o.optNullable("level")),
                        source = o.optNullable("source").orEmpty(),
                        message = o.optNullable("message").orEmpty(),
                        detail = o.optNullable("detail"),
                    )
                )
            }
            out.takeLast(MAX_LOGS).map(ClientDiagnostics::project)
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
        prefs.edit { putString(STORAGE_KEY, arr.toString()) }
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

        private fun isoNow(): String {
            val df = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
            df.timeZone = TimeZone.getTimeZone("UTC")
            return df.format(Date())
        }
    }
}
