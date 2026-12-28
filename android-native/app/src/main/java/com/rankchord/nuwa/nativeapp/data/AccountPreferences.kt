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

/**
 * 模块职责：基于 AndroidKeyStore AES-256-GCM 的敏感凭据保险库（[NuwaSecretVault]）与跨进程崩溃一致性账户偏好协调器（[AccountPreferences]）。
 * 调用链与依赖：被 [SettingsPrefs]、[MainActivity]（解密 OAuth 回传令牌）与 [PlatformAuthActivity]（加密单次移交令牌）调用。
 * 核心约束：
 * 1. 所有密钥密文以 `enc:v1:<ivB64>:<ctB64>` 格式落盘；遇到旧版明文凭据时在首次加载后按字段就地透明升级加密，绝不连带改写无关字段。
 * 2. 密文解密失败（如系统 Keystore 重置）在内存中体现为空串，但只要所属 [AuthMode] 未主动退出或替换密钥，保存设置时严禁覆盖原密文。
 * 3. 通过 `nuwa.accountCommit` UUID 代际号协调 `vault` 与普通 `general` SharedPreferences 镜像，崩溃中断时始终以已 `commit()` 的 `vault` 为权威数据源。
 */
internal object NuwaSecretVault {
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val KEY_ALIAS = "nuwa_native_master_aes_v1"
    private const val PREFIX = "enc:v1:"
    private const val GCM_TAG_BITS = 128

    @Volatile
    private var cachedKey: SecretKey? = null

    /** 线程安全地获取或初始化 AndroidKeyStore 硬件/系统级 256 位 AES-GCM 主密钥。 */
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

    /**
     * 使用随机 IV 对明文凭据执行 AES-GCM 加密；空串直接返回空串，Keystore 异常时清空缓存密钥并返回 `null`。
     */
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

    /**
     * 解密持久化凭据字符串，返回 `(明文, 是否为需透明升级的旧版未加密明文)` 二元组；解密失败时安全降级为空串。
     */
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

/**
 * 账号凭据与路由元数据原子协同存储器：保证选中的鉴权通道、API 端点及加密密钥始终指向同一账号代际快照。
 */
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
    /** 选择权威配置源：若 `vault` 已提交的新代际尚未同步到普通 `general` 文件，则直接从 `vault` 恢复路由元数据。 */
    fun source(): SharedPreferences {
        val generation = vault.getString(GENERATION, null)
        return if (generation != null && generation != general.getString(GENERATION, null)) vault else general
    }

    // Include unreadable ciphertext. A transient keystore failure is not permission to
    // infer a different route or overwrite the original account during migration.
    /** 判断指定 [mode] 是否存在非空存储材料（即便当前 Keystore 暂时无法解密也视为存在，防止误判为未登录而覆盖）。 */
    fun hasMaterial(mode: AuthMode): Boolean = owners.any { (key, owner) ->
        owner == mode && !vault.getString(key, null).isNullOrBlank()
    }

    fun hasSavedCredentialsOrSelection(): Boolean =
        source().contains("nuwa.authMode") || owners.keys.any { vault.contains(it) }

    /** 解密加载全部托管密钥字段，并对历史遗留明文字段异步执行就地加密升级。 */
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
        "nuwa.autoUseOtherQuotas" to s.autoUseOtherQuotas,
        "nuwa.dshAccountLabel" to s.dshAccountLabel,
        "nuwa.dshAccountEmail" to s.dshAccountEmail.takeIf { s.dshToken.isNotBlank() && it.isNotBlank() },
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

    /** 将初始化或恢复出的设备唯一标识同步落入 `vault` 与普通镜像偏好表，防止代际恢复时反复重新生成。 */
    fun persistDeviceId(deviceId: String) {
        vault.edit().putString("nuwa.rcDeviceId", deviceId).apply()
        general.edit().putString("nuwa.rcDeviceId", deviceId).apply()
    }

    private fun SharedPreferences.Editor.fields(values: Map<String, Any?>): SharedPreferences.Editor {
        for ((key, value) in values) {
            when (value) {
                is Long -> putLong(key, value)
                is Int -> putInt(key, value)
                is Float -> putFloat(key, value)
                is Boolean -> putBoolean(key, value)
                is String -> putString(key, value)
                is Set<*> -> putStringSet(key, value.filterIsInstance<String>().toSet())
                null -> remove(key)
                else -> error("Unexpected account preference type")
            }
        }
        return this
    }

    /**
     * 原子提交变更后的密钥与账号路由元数据至 `vault`，并将非敏感元数据写入外部 `mirror` Editor；
     * 若加密或 `vault` 磁盘提交失败，立即回滚进程内 `SharedPreferences` 视图且保持原内存快照可用。
     */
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
