package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.BRAVE
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.CUSTOM
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.NATIVE
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.UUID

/** Synthetic credentials only, in disposable preferences belonging to the isolated QA application. */
@RunWith(AndroidJUnit4::class)
class WebSearchStoreDeviceTest {
    @Test fun keystoreRoundTripAndDeletionAreIsolatedFromChatCredentials() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        assumeTrue(context.packageName == "com.rankchord.nuwa.replylab")
        val name = "search-vault-test-" + UUID.randomUUID()
        val generalName = "$name-general"
        try {
            val vault = context.getSharedPreferences(name, Context.MODE_PRIVATE)
            val general = context.getSharedPreferences(generalName, Context.MODE_PRIVATE)
            val store = WebSearchStore(vault)
            val endpoint = "https://search.example.test/" + UUID.randomUUID()
            val customKey = UUID.randomUUID().toString()
            val braveKey = UUID.randomUUID().toString()
            val chatKey = UUID.randomUUID().toString()
            store.save(CUSTOM, endpoint, customKey)
            store.save(BRAVE, "", braveKey)
            val mirror = general.edit()
            assertTrue(
                AccountPreferences(general, vault).save(
                    AppSettings(authMode = AuthMode.API_KEY, apiKey = chatKey), mirror, emptySet(),
                ),
            )
            assertTrue(mirror.commit())
            val xml = File(context.dataDir, "shared_prefs/$name.xml").readText()
            for (secret in listOf(endpoint, customKey, braveKey, chatKey)) assertFalse(secret in xml)
            for (field in listOf("search.access.custom", "search.access.brave", "nuwa_api_key")) {
                assertTrue(vault.getString(field, null).orEmpty().startsWith("enc:v1:"))
            }
            assertFalse(general.all.keys.any { it.startsWith("search.") })
            val reopened = WebSearchStore(vault)
            assertEquals(BRAVE, reopened.selected.value)
            assertTrue(reopened.access(BRAVE).key == braveKey)
            assertTrue(reopened.setup(CUSTOM).endpoint == endpoint)
            assertTrue(reopened.access(CUSTOM).key == customKey)
            reopened.save(CUSTOM, "$endpoint/other", "")
            assertTrue(reopened.access(CUSTOM).key.isEmpty())
            assertTrue(reopened.clearAll())
            assertEquals(NATIVE, WebSearchStore(vault).selected.value)
            assertFalse(vault.all.keys.any { it.startsWith("search.") })
            assertTrue(AccountPreferences(general, vault).load()["nuwa_api_key"] == chatKey)
        } finally {
            context.deleteSharedPreferences(name)
            context.deleteSharedPreferences(generalName)
        }
    }
}
