package com.rankchord.nuwa.nativeapp.network

import android.os.Build
import com.rankchord.nuwa.nativeapp.data.AccountProfileCodec
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.platform.PlatformAuthActivity
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.TimeUnit

data class RankChordAuthResult(
    val accessToken: String,
    val refreshToken: String,
    val expiresAtSec: Long,
    val sessionId: String,
    val isNewUser: Boolean,
    val user: RankChordAccountUser,
)

data class RankChordMfaChallenge(
    val mfaToken: String,
    val methods: List<String>,
    val maskedEmail: String,
)

sealed class PasswordLoginOutcome {
    data class Authenticated(val auth: RankChordAuthResult) : PasswordLoginOutcome()
    data class MfaRequired(val challenge: RankChordMfaChallenge) : PasswordLoginOutcome()
}

data class EmailSendCodeResult(
    val sent: Boolean,
    val expiresIn: Int,
    val cooldownSeconds: Int,
)

data class ManagedKeyExchangeResult(
    val apiKey: String,
    val keyId: String,
    val dailyQuotaMode: String,
)

data class DailyCheckinResult(
    val granted: Boolean,
    val alreadyClaimed: Boolean,
    val mode: String,
    val grantDate: String,
    val grantedCredits: String,
    val expiresAt: String?,
)

class RankChordApiException(val code: String?, message: String, val httpStatus: Int = 0) : Exception(message)

class RankChordAccountService {
    private val client by lazy {
        OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(25, TimeUnit.SECONDS)
            .writeTimeout(25, TimeUnit.SECONDS)
            .build()
    }

    private val jsonType by lazy { "application/json; charset=utf-8".toMediaType() }
    private val refreshMutex = Mutex()
    private val exchangeMutex = Mutex()
    private var lastExchangeAttempt: Pair<String, Long>? = null
    @Volatile private var lastProfileSync: Pair<String, Long>? = null

    private fun deviceName(): String {
        val m = Build.MANUFACTURER.orEmpty().trim()
        val model = Build.MODEL.orEmpty().trim()
        return when {
            m.isEmpty() -> model.ifEmpty { "Android" }
            model.lowercase().startsWith(m.lowercase()) -> model
            else -> "$m $model"
        }
    }

    suspend fun sendEmailCode(email: String): EmailSendCodeResult = withContext(Dispatchers.IO) {
        val body = JSONObject().put("email", email.trim()).put("purpose", "login")
        val json = postJson("$ACCOUNT_ORIGIN/api/v1/auth/email/send-code", body)
        EmailSendCodeResult(
            sent = json.optBoolean("sent", true),
            expiresIn = json.optInt("expires_in", 300),
            cooldownSeconds = json.optInt("cooldown_seconds", 60),
        )
    }

    suspend fun verifyEmailCode(email: String, code: String): RankChordAuthResult = withContext(Dispatchers.IO) {
        val body = JSONObject()
            .put("email", email.trim())
            .put("code", code.trim())
            .put("client_id", CLIENT_ID)
            .put("device_name", deviceName())
            .put("platform", "android")
        parseAuthPayload(postJson("$ACCOUNT_ORIGIN/api/v1/auth/email/verify", body))
    }

    suspend fun passwordLogin(identifier: String, password: String): PasswordLoginOutcome = withContext(Dispatchers.IO) {
        val body = JSONObject()
            .put("identifier", identifier.trim())
            .put("password", password)
            .put("client_id", CLIENT_ID)
            .put("device_name", deviceName())
            .put("platform", "android")
        val json = postJson("$ACCOUNT_ORIGIN/api/v1/auth/password/login", body)
        if (json.optBoolean("mfa_required", false)) {
            val arr = json.optJSONArray("methods")
            val methods = if (arr != null) List(arr.length()) { arr.optString(it) }.filter { it.isNotBlank() } else listOf("totp")
            PasswordLoginOutcome.MfaRequired(
                RankChordMfaChallenge(
                    mfaToken = json.optString("mfa_token", ""),
                    methods = methods.ifEmpty { listOf("totp") },
                    maskedEmail = json.optString("masked_email", ""),
                )
            )
        } else {
            PasswordLoginOutcome.Authenticated(parseAuthPayload(json))
        }
    }

    suspend fun sendMfaEmailCode(mfaToken: String): EmailSendCodeResult = withContext(Dispatchers.IO) {
        val body = JSONObject().put("mfa_token", mfaToken)
        val json = postJson("$ACCOUNT_ORIGIN/api/v1/auth/mfa/send-email-code", body)
        EmailSendCodeResult(
            sent = json.optBoolean("sent", true),
            expiresIn = json.optInt("expires_in", 300),
            cooldownSeconds = json.optInt("cooldown_seconds", 60),
        )
    }

    suspend fun verifyMfa(mfaToken: String, method: String, code: String): RankChordAuthResult = withContext(Dispatchers.IO) {
        val body = JSONObject()
            .put("mfa_token", mfaToken)
            .put("method", method)
            .put("code", code.trim())
        parseAuthPayload(postJson("$ACCOUNT_ORIGIN/api/v1/auth/mfa/verify", body))
    }

    suspend fun refreshToken(
        settingsProvider: () -> AppSettings,
        onRefreshed: (RankChordAuthResult) -> Unit,
        onAuthInvalid: () -> Unit,
        force: Boolean = false,
    ): String? = refreshMutex.withLock {
        val s = settingsProvider()
        val nowSec = System.currentTimeMillis() / 1000L
        if (!force && s.rcAccessToken.isNotBlank() && s.rcAccessExpiresAtSec - nowSec > 60L) {
            return@withLock s.rcAccessToken
        }
        val refresh = s.rcRefreshToken.trim()
        if (refresh.isEmpty()) return@withLock s.rcAccessToken.takeIf { !force && it.isNotBlank() && s.rcAccessExpiresAtSec > nowSec }
        withContext(Dispatchers.IO) {
            try {
                val body = JSONObject().put("refresh_token", refresh)
                val auth = parseAuthPayload(postJson("$ACCOUNT_ORIGIN/api/v1/auth/refresh", body))
                onRefreshed(auth)
                auth.accessToken
            } catch (e: RankChordApiException) {
                if (e.httpStatus == 401) {
                    onAuthInvalid()
                    null
                } else {
                    throw e
                }
            }
        }
    }

    suspend fun logout(accessToken: String, refreshToken: String, rankaiApiKey: String, allDevices: Boolean = false) =
        withContext(Dispatchers.IO) {
            if (rankaiApiKey.isNotBlank()) {
                runCatching {
                    val req = Request.Builder()
                        .url("${NuwaDefaults.RANKAI_ORIGIN}/v1/app/auth/revoke")
                        .header("Authorization", "Bearer $rankaiApiKey")
                        .header("Content-Type", "application/json")
                        .post("{}".toRequestBody(jsonType))
                        .build()
                    client.newCall(req).execute().close()
                }
            }
            if (refreshToken.isNotBlank()) {
                runCatching {
                    val body = JSONObject()
                        .put("refresh_token", refreshToken)
                        .put("all_devices", allDevices)
                    val req = Request.Builder()
                        .url("$ACCOUNT_ORIGIN/api/v1/auth/logout")
                        .header("User-Agent", USER_AGENT)
                        .header("Content-Type", "application/json")
                        .apply { if (accessToken.isNotBlank()) header("Authorization", "Bearer $accessToken") }
                        .post(body.toString().toRequestBody(jsonType))
                        .build()
                    client.newCall(req).execute().close()
                }
            }
        }

    suspend fun fetchMe(
        settingsProvider: () -> AppSettings,
        onRefreshed: (RankChordAuthResult) -> Unit,
        onAuthInvalid: () -> Unit,
        force: Boolean = false,
    ): RankChordAccountUser? {
        val now = System.currentTimeMillis()
        val owner = settingsProvider().rcUser?.id ?: return null
        if (!force && lastProfileSync?.let { it.first == owner && now - it.second in 0L until 300_000L } == true) return null
        val json = authedRequest("GET", "$ACCOUNT_ORIGIN/api/v1/account/me", null, settingsProvider, onRefreshed, onAuthInvalid)
        val userObj = json.optJSONObject("user") ?: json
        val user = AccountProfileCodec.decodeUser(userObj.toString()) ?: return null
        if (user.id != owner || settingsProvider().rcUser?.id != owner) return null
        lastProfileSync = owner to now
        return user
    }

    suspend fun updateProfile(
        nickname: String,
        settingsProvider: () -> AppSettings,
        onRefreshed: (RankChordAuthResult) -> Unit,
        onAuthInvalid: () -> Unit,
    ): RankChordAccountUser {
        val body = JSONObject().put("nickname", nickname.trim())
        val json = authedRequest("PATCH", "$ACCOUNT_ORIGIN/api/v1/account/profile", body, settingsProvider, onRefreshed, onAuthInvalid)
        val userObj = json.optJSONObject("user") ?: json
        return AccountProfileCodec.decodeUser(userObj.toString())
            ?: throw RankChordApiException(null, "资料解析失败")
    }

    suspend fun uploadAvatar(
        jpegBytes: ByteArray,
        settingsProvider: () -> AppSettings,
        onRefreshed: (RankChordAuthResult) -> Unit,
        onAuthInvalid: () -> Unit,
    ): RankChordAccountUser = withContext(Dispatchers.IO) {
        if (jpegBytes.size > 2 * 1024 * 1024) throw RankChordApiException(null, "头像图片不能超过 2MB")
        var token = refreshToken(settingsProvider, onRefreshed, onAuthInvalid, force = false)
            ?: throw RankChordApiException("unauthorized", "请先登录 RankChord 账号", 401)
        repeat(2) { attempt ->
            val req = Request.Builder()
                .url("$ACCOUNT_ORIGIN/api/v1/account/avatar")
                .header("User-Agent", USER_AGENT)
                .header("Authorization", "Bearer $token")
                .header("Content-Type", "image/jpeg")
                .post(jpegBytes.toRequestBody("image/jpeg".toMediaType()))
                .build()
            client.newCall(req).execute().use { res ->
                val raw = res.body?.string().orEmpty()
                if (res.code == 401 && attempt == 0) {
                    token = refreshToken(settingsProvider, onRefreshed, onAuthInvalid, force = true)
                        ?: throw RankChordApiException("unauthorized", "登录状态已过期，请重新登录", 401)
                    return@use
                }
                if (!res.isSuccessful) throw parseApiError(raw, res.code)
                val obj = JSONObject(raw)
                val userObj = obj.optJSONObject("user") ?: obj
                return@withContext AccountProfileCodec.decodeUser(userObj.toString())
                    ?: throw RankChordApiException(null, "头像更新结果解析失败")
            }
        }
        throw RankChordApiException("unauthorized", "登录状态已过期，请重新登录", 401)
    }

    suspend fun exchangeManagedRankAIKey(
        settingsProvider: () -> AppSettings,
        onRefreshed: (RankChordAuthResult) -> Unit,
        onAuthInvalid: () -> Unit,
        force: Boolean = false,
    ): ManagedKeyExchangeResult? = exchangeMutex.withLock {
        val now = System.currentTimeMillis()
        val s = settingsProvider()
        val owner = s.rcUser?.id ?: return@withLock null
        if (!force && lastExchangeAttempt?.let { it.first == owner && now - it.second in 0L until 60_000L } == true) return@withLock null
        lastExchangeAttempt = owner to now
        if (!s.isRankChordSignedIn) return@withLock null
        withContext(Dispatchers.IO) {
            var token = refreshToken(settingsProvider, onRefreshed, onAuthInvalid, force = false)
                ?: return@withContext null
            repeat(2) { attempt ->
                val body = JSONObject()
                    .put("app_name", "Nuwa")
                    .put("client_id", CLIENT_ID)
                    .put("device_id", s.rcDeviceId)
                    .put("device_model", deviceName())
                    .put("platform", "android")
                val req = Request.Builder()
                    .url("${NuwaDefaults.RANKAI_ORIGIN}/v1/app/auth/exchange")
                    .header("User-Agent", USER_AGENT)
                    .header("Authorization", "Bearer $token")
                    .header("Content-Type", "application/json")
                    .post(body.toString().toRequestBody(jsonType))
                    .build()
                client.newCall(req).execute().use { res ->
                    val raw = res.body?.string().orEmpty()
                    if (res.code == 401 && attempt == 0) {
                        token = refreshToken(settingsProvider, onRefreshed, onAuthInvalid, force = true)
                            ?: return@withContext null
                        return@use
                    }
                    if (res.code in setOf(404, 405, 501)) return@withContext null
                    if (!res.isSuccessful) return@withContext null
                    val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return@withContext null
                    val apiKey = (obj.opt("api_key") as? String)?.trim().orEmpty()
                    if (apiKey.isEmpty()) return@withContext null
                    return@withContext ManagedKeyExchangeResult(
                        apiKey = apiKey,
                        keyId = obj.optString("key_id", ""),
                        dailyQuotaMode = obj.optString("app_daily_quota_mode", "unlimited").ifBlank { "unlimited" },
                    )
                }
            }
            null
        }
    }

    suspend fun performDailyCheckin(rankaiApiKey: String): DailyCheckinResult? = withContext(Dispatchers.IO) {
        if (rankaiApiKey.isBlank()) return@withContext null
        val req = Request.Builder()
            .url("${NuwaDefaults.RANKAI_ORIGIN}/v1/user/checkin")
            .header("User-Agent", USER_AGENT)
            .header("Authorization", "Bearer $rankaiApiKey")
            .header("Content-Type", "application/json")
            .post(JSONObject().put("channel", "app").toString().toRequestBody(jsonType))
            .build()
        runCatching {
            client.newCall(req).execute().use { res ->
                if (!res.isSuccessful) return@use null
                val o = JSONObject(res.body?.string().orEmpty())
                DailyCheckinResult(
                    granted = o.optBoolean("granted", false),
                    alreadyClaimed = o.optBoolean("already_claimed", false) || o.optBoolean("already_checked_in", false),
                    mode = o.optString("mode", "unlimited"),
                    grantDate = o.optString("grant_date", beijingDateString()),
                    grantedCredits = o.opt("granted_credits")?.toString().orEmpty(),
                    expiresAt = if (o.has("expires_at") && !o.isNull("expires_at")) o.optString("expires_at") else null,
                )
            }
        }.getOrNull()
    }

    suspend fun logoutDeepSeekPlatform(dshToken: String) = withContext(Dispatchers.IO) {
        if (dshToken.isBlank()) return@withContext
        runCatching {
            val conn = (URL("https://platform.deepseek.com/auth-api/v0/users/logout").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 10_000
                readTimeout = 10_000
                doOutput = true
                PlatformAuthActivity.applyPlatformClientHeaders(this)
                setRequestProperty("Content-Type", "application/json")
                setRequestProperty("x-dsh-auth-token", dshToken)
            }
            conn.outputStream.use { it.write("{}".toByteArray(Charsets.UTF_8)) }
            conn.responseCode
            conn.disconnect()
        }
    }

    private suspend fun authedRequest(
        method: String,
        url: String,
        body: JSONObject?,
        settingsProvider: () -> AppSettings,
        onRefreshed: (RankChordAuthResult) -> Unit,
        onAuthInvalid: () -> Unit,
    ): JSONObject = withContext(Dispatchers.IO) {
        var token = refreshToken(settingsProvider, onRefreshed, onAuthInvalid, force = false)
            ?: throw RankChordApiException("unauthorized", "请先登录 RankChord 账号", 401)
        repeat(2) { attempt ->
            val builder = Request.Builder()
                .url(url)
                .header("User-Agent", USER_AGENT)
                .header("Authorization", "Bearer $token")
                .header("Accept", "application/json")
            if (body != null) {
                builder.header("Content-Type", "application/json")
                builder.method(method, body.toString().toRequestBody(jsonType))
            } else {
                builder.method(method, null)
            }
            executeHttp(builder.build()).use { res ->
                val raw = res.body?.string().orEmpty()
                if (res.code == 401 && attempt == 0) {
                    token = refreshToken(settingsProvider, onRefreshed, onAuthInvalid, force = true)
                        ?: throw RankChordApiException("unauthorized", "登录状态已过期，请重新登录", 401)
                    return@use
                }
                if (!res.isSuccessful) throw parseApiError(raw, res.code)
                return@withContext JSONObject(raw)
            }
        }
        throw RankChordApiException("unauthorized", "登录状态已过期，请重新登录", 401)
    }

    private fun postJson(url: String, body: JSONObject): JSONObject {
        val req = Request.Builder()
            .url(url)
            .header("User-Agent", USER_AGENT)
            .header("Content-Type", "application/json")
            .header("Accept", "application/json")
            .post(body.toString().toRequestBody(jsonType))
            .build()
        executeHttp(req).use { res ->
            val raw = res.body?.string().orEmpty()
            if (!res.isSuccessful) throw parseApiError(raw, res.code)
            return JSONObject(raw)
        }
    }

    private fun executeHttp(req: Request): okhttp3.Response {
        try {
            return client.newCall(req).execute()
        } catch (e: java.net.UnknownHostException) {
            throw RankChordApiException("network_offline", "网络未连接或域名解析失败，请检查 Wi-Fi 或移动数据", 0)
        } catch (e: java.net.SocketTimeoutException) {
            throw RankChordApiException("network_timeout", "网络连接超时，请稍后重试", 0)
        } catch (e: java.net.ConnectException) {
            throw RankChordApiException("network_connect", "无法连接到服务器，请检查网络状况", 0)
        } catch (e: java.io.IOException) {
            throw RankChordApiException("network_io", "网络请求异常，请检查网络连接后重试", 0)
        }
    }

    private fun parseAuthPayload(o: JSONObject): RankChordAuthResult {
        val access = o.optString("access_token", "").trim()
        val refresh = o.optString("refresh_token", "").trim()
        val expiresIn = o.optLong("expires_in", 900L)
        val userObj = o.optJSONObject("user") ?: throw RankChordApiException(null, "未返回用户信息")
        val user = AccountProfileCodec.decodeUser(userObj.toString())
            ?: throw RankChordApiException(null, "用户信息解析失败")
        return RankChordAuthResult(
            accessToken = access,
            refreshToken = refresh,
            expiresAtSec = (System.currentTimeMillis() / 1000L) + expiresIn,
            sessionId = o.optString("session_id", ""),
            isNewUser = o.optBoolean("is_new_user", false),
            user = user,
        )
    }

    private fun parseApiError(raw: String, status: Int): RankChordApiException {
        val obj = runCatching { JSONObject(raw) }.getOrNull()
        val errObj = obj?.optJSONObject("error")
        val code = errObj?.optString("code", "")?.takeIf { it.isNotBlank() }
        val msg = errObj?.optString("message", "")?.takeIf { it.isNotBlank() }
            ?: obj?.optString("message", "")?.takeIf { it.isNotBlank() }
            ?: "请求失败（HTTP $status）"
        val friendly = when (code) {
            "password_not_set" -> "该账号尚未设置密码，请改用邮箱验证码登录"
            "invalid_mfa_token", "mfa_expired" -> "两步验证已过期，请重新登录"
            else -> msg
        }
        return RankChordApiException(code, friendly, status)
    }

    companion object {
        const val ACCOUNT_ORIGIN = "https://account.rankchord.com"
        const val CLIENT_ID = "nuwa-app"
        const val USER_AGENT = "Nuwa-Android"

        fun beijingDateString(now: Date = Date()): String {
            val df = SimpleDateFormat("yyyy-MM-dd", Locale.US)
            df.timeZone = TimeZone.getTimeZone("GMT+8")
            return df.format(now)
        }
    }
}
