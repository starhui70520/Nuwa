package com.rankchord.nuwa.nativeapp.data

import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal object NuwaSecretVault {
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val KEY_ALIAS = "nuwa_native_master_aes_v1"
    private const val PREFIX = "enc:v1:"
    private const val GCM_TAG_BITS = 128

    @Volatile
    private var cachedKey: SecretKey? = null

    @Synchronized
    private fun getOrCreateSecretKey(): SecretKey? {
        cachedKey?.let { return it }
        val resolved = runCatching {
            val ks = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
            val existing = ks.getEntry(KEY_ALIAS, null) as? KeyStore.SecretKeyEntry
            if (existing != null) return@runCatching existing.secretKey

            val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
            val spec = KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
            keyGen.init(spec)
            keyGen.generateKey()
        }.getOrNull()
        if (resolved != null) cachedKey = resolved
        return resolved
    }

    @JvmStatic
    fun encrypt(plainText: String): String? {
        if (plainText.isEmpty()) return ""
        val key = getOrCreateSecretKey() ?: return null
        return runCatching {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val iv = cipher.iv
            val cipherBytes = cipher.doFinal(plainText.toByteArray(Charsets.UTF_8))
            val ivB64 = Base64.encodeToString(iv, Base64.NO_WRAP)
            val ctB64 = Base64.encodeToString(cipherBytes, Base64.NO_WRAP)
            "$PREFIX$ivB64:$ctB64"
        }.onFailure { cachedKey = null }.getOrNull()
    }

    fun decrypt(stored: String): Pair<String, Boolean> {
        if (stored.isEmpty()) return "" to false
        if (!stored.startsWith(PREFIX)) {
            // Legacy plaintext secret -> return value and flag for transparent upgrade encryption
            return stored to true
        }
        val payload = stored.removePrefix(PREFIX)
        val sep = payload.indexOf(':')
        if (sep <= 0) return "" to false
        val key = getOrCreateSecretKey() ?: return "" to false
        return runCatching {
            val iv = Base64.decode(payload.substring(0, sep), Base64.NO_WRAP)
            val cipherBytes = Base64.decode(payload.substring(sep + 1), Base64.NO_WRAP)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
            String(cipher.doFinal(cipherBytes), Charsets.UTF_8) to false
        }.onFailure { err ->
            cachedKey = null
            android.util.Log.w("NuwaSecretVault", "AES-GCM decrypt failed (keystore mismatch or corrupted ciphertext): ${err.javaClass.simpleName}")
        }.getOrDefault("" to false)
    }
}

/** Credentials and the routing data that select them must refer to the same account. */
internal class AccountPreferences(
    private val general: SharedPreferences,
    private val vault: SharedPreferences,
    private val encrypt: (String) -> String? = NuwaSecretVault::encrypt,
) {
    private companion object {
        const val GENERATION = "nuwa.accountCommit"
        val owners = mapOf(
            "nuwa_api_key" to AuthMode.API_KEY,
            "nuwa_dsh_token" to AuthMode.DEEPSEEK_ACCOUNT,
            "nuwa_rc_access_token" to AuthMode.RANKAI_FREE,
            "nuwa_rc_refresh_token" to AuthMode.RANKAI_FREE,
            "nuwa_rc_rankai_api_key" to AuthMode.RANKAI_FREE,
        )
    }

    private var last: Map<String, String>? = null
    private var lastProfile: Map<String, Any?>? = null

    // A crash may interrupt the ordinary preferences mirror. In that case recover
    // the endpoint and account alongside the committed secrets. Older files have no generation.
    fun source(): SharedPreferences {
        val generation = vault.getString(GENERATION, null)
        return if (generation != null && generation != general.getString(GENERATION, null)) vault else general
    }

    // Include unreadable ciphertext. A transient keystore failure is not permission to
    // infer a different route or overwrite the original account during migration.
    fun hasMaterial(mode: AuthMode): Boolean = owners.any { (key, owner) ->
        owner == mode && !vault.getString(key, null).isNullOrBlank()
    }

    fun hasSavedCredentialsOrSelection(): Boolean =
        source().contains("nuwa.authMode") || owners.keys.any { vault.contains(it) }

    fun load(): Map<String, String> {
        val upgrades = mutableMapOf<String, String>()
        val decoded = owners.keys.associateWith { key ->
            val raw = vault.getString(key, "").orEmpty()
            val (value, legacy) = NuwaSecretVault.decrypt(raw)
            // Never rewrite a different field just because this one needs an upgrade.
            if (legacy) encrypt(value)?.let { upgrades[key] = it }
            value
        }
        if (upgrades.isNotEmpty()) vault.edit().also { e ->
            upgrades.forEach { (key, value) -> e.putString(key, value) }
        }.apply()
        last = decoded
        return decoded
    }

    private fun profile(s: AppSettings): Map<String, Any?> = mapOf(
        "nuwa.authMode" to s.authMode.key,
        "nuwa.dshAccountLabel" to s.dshAccountLabel,
        "nuwa.rcAccessExpiresAt" to s.rcAccessExpiresAtSec,
        "nuwa.rcSessionId" to s.rcSessionId,
        "nuwa.rcUser" to AccountProfileCodec.encodeUser(s.rcUser),
        "nuwa.rcRankaiKeyId" to s.rcRankaiKeyId,
        "nuwa.rcDailyQuotaMode" to s.rcDailyQuotaMode,
        "nuwa.rcDeviceId" to s.rcDeviceId,
        "nuwa.apiProtocol" to s.apiProtocol.key,
        "nuwa.apiBaseUrl" to s.apiBaseUrl,
        "nuwa.apiModel" to s.apiModel,
        "nuwa.legacyFreeNoticeDismissed" to s.legacyFreeNoticeDismissed,
        "nuwa.sponsoredSummaryScope" to s.sponsoredSummaryScope,
        "nuwa.characterExtractionScope" to s.characterExtractionScope,
    )

    fun loaded(settings: AppSettings) {
        lastProfile = profile(settings)
    }

    private fun SharedPreferences.Editor.fields(values: Map<String, Any?>): SharedPreferences.Editor {
        for ((key, value) in values) {
            when (value) {
                is Long -> putLong(key, value)
                is Boolean -> putBoolean(key, value)
                is String -> putString(key, value)
                null -> remove(key)
                else -> error("Unexpected account preference type")
            }
        }
        return this
    }

    /** A failure must leave the previous in-memory view usable even before process restart. */
    fun save(settings: AppSettings, mirror: SharedPreferences.Editor, clear: Set<AuthMode>): Boolean {
        val previous = last ?: load()
        val next = mapOf(
            "nuwa_api_key" to settings.apiKey,
            "nuwa_dsh_token" to settings.dshToken,
            "nuwa_rc_access_token" to settings.rcAccessToken,
            "nuwa_rc_refresh_token" to settings.rcRefreshToken,
            "nuwa_rc_rankai_api_key" to settings.rcRankaiApiKey,
        )
        val metadata = profile(settings)
        var generation = vault.getString(GENERATION, null)
        if (previous != next || metadata != lastProfile || clear.isNotEmpty()) {
            val encrypted = mutableMapOf<String, String>()
            for ((key, value) in next) {
                // An unreadable ciphertext is represented as blank in the UI. Keep it
                // untouched unless its owner signs out or supplies a replacement.
                if (previous[key] != value || owners.getValue(key) in clear) {
                    encrypted[key] = if (value.isEmpty()) "" else encrypt(value) ?: return false
                }
            }
            generation = UUID.randomUUID().toString()
            val updates = metadata + encrypted + (GENERATION to generation)
            val before = vault.all
            if (!vault.edit().fields(updates).commit()) {
                vault.edit().fields(updates.keys.associateWith { before[it] }).apply()
                return false
            }
            last = next
            lastProfile = metadata
        }
        mirror.fields(metadata).putString(GENERATION, generation)
        return true
    }
}
