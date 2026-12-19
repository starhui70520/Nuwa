package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.json.JSONArray
import org.json.JSONObject

/**
 * 模块职责：[RankChordAccountUser] 用户资料在本地偏好持久化与账户中心 HTTP JSON 载荷之间的双向编解码器。
 * 调用链与依赖：被 [AccountPreferences]、[SettingsPrefs] 与 [RankChordAccountService] 共用。
 * 核心约束：严格规避 Android `JSONObject.optString` 将 JSON `null` 转为字面量 `"null"` 的陷阱；
 * 兼容旧版数值型用户 ID，缺失或非法 ID 一律返回 `null` 以拒绝半残用户态。
 */
internal object AccountProfileCodec {
    /** 将 [RankChordAccountUser] 序列化为与远端 API 字段命名一致的 JSON 字符串。 */
    fun encodeUser(u: RankChordAccountUser?): String? {
        if (u == null) return null
        return JSONObject().apply {
            put("id", u.id)
            put("username", u.username)
            put("can_change_username", u.canChangeUsername)
            put("nickname", u.nickname)
            if (u.avatarUrl != null) put("avatar_url", u.avatarUrl)
            put("primary_email", u.primaryEmail)
            if (u.gender != null) put("gender", u.gender)
            if (u.genderCustom != null) put("gender_custom", u.genderCustom)
            if (u.birthday != null) put("birthday", u.birthday)
            put("has_password", u.hasPassword)
            put("mfa_enabled", u.mfaEnabled)
            put("mfa_email_enabled", u.mfaEmailEnabled)
            put("totp_enabled", u.totpEnabled)
            put("status", u.status)
            if (u.createdAt != null) put("created_at", u.createdAt)
        }.toString()
    }

    /** 从 JSON 字符串安全反序列化 [RankChordAccountUser]，解析异常或主键缺失时返回 `null`。 */
    fun decodeUser(raw: String?): RankChordAccountUser? {
        if (raw.isNullOrBlank()) return null
        return runCatching {
            val o = JSONObject(raw)
            // Android optString also stringifies JSON null, objects and arrays.
            val id = when (val value = o.opt("id")) {
                is String -> value.trim()
                is Int, is Long -> value.toString() // Legacy numeric IDs.
                else -> return null
            }
            if (id.isEmpty() || id == "null") return null
            RankChordAccountUser(
                id = id,
                username = o.optNullable("username").orEmpty(),
                canChangeUsername = o.optBoolean("can_change_username", false),
                nickname = o.optNullable("nickname").orEmpty(),
                avatarUrl = o.optNullable("avatar_url"),
                primaryEmail = o.optNullable("primary_email").orEmpty(),
                gender = o.optNullable("gender"),
                genderCustom = o.optNullable("gender_custom"),
                birthday = o.optNullable("birthday"),
                hasPassword = o.optBoolean("has_password", false),
                mfaEnabled = o.optBoolean("mfa_enabled", false),
                mfaEmailEnabled = o.optBoolean("mfa_email_enabled", false),
                totpEnabled = o.optBoolean("totp_enabled", false),
                status = o.optNullable("status") ?: "active",
                createdAt = o.optNullable("created_at"),
            )
        }.getOrNull()
    }
}

/** 安全读取可空 JSON 字符串字段：键不存在、值为 `JSONObject.NULL`、嵌套对象/数组或空串时统一返回 `null`。 */
internal fun JSONObject.optNullable(key: String): String? {
    if (!has(key) || isNull(key)) return null
    val raw = opt(key)
    if (raw is JSONObject || raw is JSONArray) return null
    return raw?.toString()?.takeIf { it.isNotEmpty() }
}

/** 安全读取 JSON 数组指定下标的非空字符串元素：下标为 `null`、对象/数组或空串时返回 `null`。 */
internal fun JSONArray.optNullableString(index: Int): String? {
    if (index < 0 || index >= length() || isNull(index)) return null
    val raw = opt(index)
    if (raw is JSONObject || raw is JSONArray) return null
    return raw?.toString()?.takeIf { it.isNotEmpty() }
}
