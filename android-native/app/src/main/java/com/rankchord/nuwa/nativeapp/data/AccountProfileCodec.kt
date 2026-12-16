package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.json.JSONObject

/** The persisted profile and the account API use the same optional fields. */
internal object AccountProfileCodec {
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
                username = o.optString("username", ""),
                canChangeUsername = o.optBoolean("can_change_username", false),
                nickname = o.optString("nickname", ""),
                avatarUrl = o.optNullable("avatar_url"),
                primaryEmail = o.optString("primary_email", ""),
                gender = o.optNullable("gender"),
                genderCustom = o.optNullable("gender_custom"),
                birthday = o.optNullable("birthday"),
                hasPassword = o.optBoolean("has_password", false),
                mfaEnabled = o.optBoolean("mfa_enabled", false),
                mfaEmailEnabled = o.optBoolean("mfa_email_enabled", false),
                totpEnabled = o.optBoolean("totp_enabled", false),
                status = o.optString("status", "active"),
                createdAt = o.optNullable("created_at"),
            )
        }.getOrNull()
    }
}

internal fun JSONObject.optNullable(key: String): String? =
    if (!has(key) || isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }
