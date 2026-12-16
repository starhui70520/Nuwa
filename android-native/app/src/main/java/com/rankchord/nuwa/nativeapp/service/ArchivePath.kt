package com.rankchord.nuwa.nativeapp.service

/** Lookups and duplicate detection use one form. Keep the original entry for ZipFile reads. */
internal object ArchivePath {
    private val drive = Regex("^[A-Za-z]:")
    private val unsafeName = Regex("""[\\/:*?"<>|\p{Cntrl}]""")

    fun normalized(raw: String): String {
        val name = raw.replace('\\', '/').removePrefix("./")
        require(name.isNotBlank() && name.length <= 4096 && !name.startsWith('/') &&
            !drive.containsMatchIn(name) && '\u0000' !in name &&
            name.trimEnd('/').split('/').none { it.isEmpty() || it == "." || it == ".." }
        ) { "压缩包中包含无效路径，已取消导入" }
        return name
    }

    fun attachment(path: String, sessionId: String): String {
        val name = normalized(path)
        val prefix = "chat_sessions/${sessionId}_files/"
        require(sessionId.isNotBlank() && name.startsWith(prefix, ignoreCase = true) &&
            name.length > prefix.length && name.indexOf('/', prefix.length) == -1
        ) { "备份中的附件路径与会话不一致，已取消导入" }
        return name
    }

    fun exportFile(sessionId: String, id: String, name: String, used: Set<String>): String {
        require(!unsafeName.containsMatchIn(sessionId) && sessionId.isNotBlank())
        val prefix = "chat_sessions/${sessionId}_files/"
        val cleaned = unsafeName.replace("${id}_$name", "_")
        val leaf = if (cleaned.length > 240) cleaned.take(160) + "_" + cleaned.takeLast(76) else cleaned
        var candidate = prefix + leaf
        var index = 1
        while (candidate in used) candidate = prefix + "${index++}_" + leaf
        return normalized(candidate)
    }
}
