package com.rankchord.nuwa.nativeapp.network

/**
 * 各类网关能力独立限容。读命中刷新淘汰顺序，不延长 TTL。
 * 保留最近使用的 128 个源站或模型组合，容量不足时先逐出过期项。
 * 所有遍历与更新由同一把锁保护，网络操作始终在锁外。
 */
internal class CapabilityCache<V : Any>(
    private val maxEntries: Int = 128,
    private val nowMs: () -> Long = System::currentTimeMillis,
) {
    private data class Entry<V>(val value: V, val expiresAtMs: Long)
    private val entries = LinkedHashMap<String, Entry<V>>(16, 0.75f, true)

    init {
        require(maxEntries > 0)
    }

    @Synchronized
    operator fun get(key: String): V? {
        val entry = entries[key] ?: return null
        if (entry.expiresAtMs > nowMs()) return entry.value
        entries.remove(key)
        return null
    }

    @Synchronized
    fun put(key: String, value: V, ttlMs: Long) {
        val now = nowMs()
        entries[key] = Entry(value, now + ttlMs)
        if (entries.size <= maxEntries) return
        entries.values.removeAll { it.expiresAtMs <= now }
        if (entries.size > maxEntries) entries.remove(entries.keys.first())
    }
}
