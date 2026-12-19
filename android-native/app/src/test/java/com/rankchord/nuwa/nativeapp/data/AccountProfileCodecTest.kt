package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * RankChord 账号用户资料 JSON 编解码器（[AccountProfileCodec]）JVM 单元测试。
 *
 * - **模块职责**：验证用户资料持久化与接口响应解码对超 32 位整型（`Long`）遗留数字 ID、可空可选字段（如 `avatar_url: null`）、非法身份标识（`null`/布尔/空串/字面量 `"null"`/对象/数组）的防御性过滤，以及完整字段往返序列化绝不混入或保留敏感授权字段（如 `access_token`）。
 * - **调用链与依赖**：由 JUnit4 在主机 JVM（依赖 `org.json:json`）运行；直接测试 [AccountProfileCodec.encodeUser] 与 [AccountProfileCodec.decodeUser]。
 * - **核心约束**：缺少合法非空白 `id` 的 JSON 必须返回 `null`（绝不伪造名为 `"null"` 或 `"true"` 的幽灵账号）；任何外来注入的 `access_token` 字段经解码重编码后必须被彻底剥离。
 */
class AccountProfileCodecTest {
    /** 验证超过 `Int.MAX_VALUE` 的 64 位数字 ID 与显式 `null` 可选头像字段无需依赖 Android SharedPreferences 即可正确解码，且空对象编码返回 `null`。 */
    @Test fun legacyNumbersAndOptionalFieldsDoNotRequirePreferences() {
        val profile = AccountProfileCodec.decodeUser("""{"id":4294967301,"nickname":"示例","avatar_url":null}""")
        assertEquals(RankChordAccountUser(id = "4294967301", nickname = "示例"), profile)
        assertNull(AccountProfileCodec.encodeUser(null))
    }

    /** 验证 `null`、布尔值、数组、对象、纯空白或字面量 `"null"` 作为 `id` 以及残缺 JSON 输入时一律返回 `null`。 */
    @Test fun invalidIdentitiesDoNotTurnIntoNonblankAccountNames() {
        for (id in listOf("null", "true", "false", "[]", "{}", "\"  \"", "\"null\"")) {
            assertNull(id, AccountProfileCodec.decodeUser("""{"id":$id}"""))
        }
        for (raw in listOf(null, "", "{", "{}")) assertNull(AccountProfileCodec.decodeUser(raw))
    }

    /** 验证包含 MFA、TOTP、性别、生日等全量字段的账号资料无损往返序列化，且混入 JSON 的 `access_token` 凭证绝不会被序列化保留。 */
    @Test fun roundTripPreservesAccountFieldsAndNeverSerializesAuthorization() {
        val user = RankChordAccountUser(
            id = "0028", username = "profile", nickname = "测试", canChangeUsername = true,
            avatarUrl = "https://example.invalid/avatar", primaryEmail = "user@example.invalid",
            gender = "other", genderCustom = "example", birthday = "1990-01-02", hasPassword = true,
            mfaEnabled = true, mfaEmailEnabled = true, totpEnabled = true, createdAt = "2021-02-03",
        )
        val serialized = checkNotNull(AccountProfileCodec.encodeUser(user))
        assertEquals(user, AccountProfileCodec.decodeUser(serialized))
        val withExtra = org.json.JSONObject(serialized).put("access_token", "discard").toString()
        val filtered = checkNotNull(AccountProfileCodec.encodeUser(AccountProfileCodec.decodeUser(withExtra)))
        assertNull(org.json.JSONObject(filtered).opt("access_token"))
    }

    /** 验证 Android ART `org.json` 下显式 JSON `null` 字段（`username`、`nickname`、`primary_email`、`status`、`gender` 等）绝不会字符串化为 `"null"`。 */
    @Test fun explicitJsonNullFieldsNeverStringifyIntoLiteralNull() {
        val raw = """
            {
                "id": "u-null-guard",
                "username": null,
                "nickname": null,
                "primary_email": null,
                "avatar_url": null,
                "gender": null,
                "gender_custom": null,
                "birthday": null,
                "created_at": null,
                "status": null
            }
        """.trimIndent()
        val decoded = checkNotNull(AccountProfileCodec.decodeUser(raw))
        assertEquals("u-null-guard", decoded.id)
        assertEquals("", decoded.username)
        assertEquals("", decoded.nickname)
        assertEquals("", decoded.primaryEmail)
        assertEquals("active", decoded.status)
        assertNull(decoded.avatarUrl)
        assertNull(decoded.gender)
        assertNull(decoded.genderCustom)
        assertNull(decoded.birthday)
        assertNull(decoded.createdAt)
    }
}
