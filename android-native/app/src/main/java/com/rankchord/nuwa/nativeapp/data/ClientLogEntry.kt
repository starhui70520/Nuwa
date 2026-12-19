package com.rankchord.nuwa.nativeapp.data

/**
 * 模块职责：客户端诊断日志等级枚举（[AppLogLevel]）与单条日志数据模型（[AppLogEntry]）。
 * 调用链与依赖：由 [AppLogStore] 存储与发布，经 [ClientDiagnostics] 脱敏投影，并由设置页问题反馈界面渲染展示。
 * 核心约束：纯值类型无副作用；`AppLogLevel.fromKey` 对未知等级默认回退至 [AppLogLevel.INFO]。
 */

/** 客户端日志严重级别枚举。 */
enum class AppLogLevel(val key: String) {
    ERROR("error"),
    WARN("warn"),
    INFO("info");

    companion object {
        /** 按持久化字符串恢复日志等级，未知键回退至 [INFO]。 */
        fun fromKey(k: String?): AppLogLevel = entries.firstOrNull { it.key == k } ?: INFO
    }
}

/** 单条诊断日志不可变记录模型。 */
data class AppLogEntry(
    val ts: String,
    val level: AppLogLevel,
    val source: String,
    val message: String,
    val detail: String? = null,
) {
    val id: String get() = "$ts-$source-${message.take(24)}"
}
