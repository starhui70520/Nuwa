package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AccountProfileCodecTest {
    @Test fun legacyNumbersAndOptionalFieldsDoNotRequirePreferences() {
        val profile = AccountProfileCodec.decodeUser("""{"id":4294967301,"nickname":"示例","avatar_url":null}""")
        assertEquals(RankChordAccountUser(id = "4294967301", nickname = "示例"), profile)
        assertNull(AccountProfileCodec.encodeUser(null))
    }

    @Test fun invalidIdentitiesDoNotTurnIntoNonblankAccountNames() {
        for (id in listOf("null", "true", "false", "[]", "{}", "\"  \"", "\"null\"")) {
            assertNull(id, AccountProfileCodec.decodeUser("""{"id":$id}"""))
        }
        for (raw in listOf(null, "", "{", "{}")) assertNull(AccountProfileCodec.decodeUser(raw))
    }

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
}
