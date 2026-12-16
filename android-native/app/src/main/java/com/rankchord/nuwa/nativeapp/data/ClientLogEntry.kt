package com.rankchord.nuwa.nativeapp.data

enum class AppLogLevel(val key: String) {
    ERROR("error"),
    WARN("warn"),
    INFO("info");

    companion object {
        fun fromKey(k: String?): AppLogLevel = entries.firstOrNull { it.key == k } ?: INFO
    }
}

data class AppLogEntry(
    val ts: String,
    val level: AppLogLevel,
    val source: String,
    val message: String,
    val detail: String? = null,
) {
    val id: String get() = "$ts-$source-${message.take(24)}"
}
