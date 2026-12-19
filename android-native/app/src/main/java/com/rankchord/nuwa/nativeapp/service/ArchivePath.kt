package com.rankchord.nuwa.nativeapp.service

/**
 * 模块职责：归档 ZIP 条目路径规范化、Zip-Slip 路径穿越防御及会话附件导入/导出路径构造。
 * 调用链与依赖：被 [ArchiveFormat]、[ArchiveSessionReader]、[DeepSeekArchiveCodec]、[HistoryFileReader]、[IncompleteHistoryZip] 统一调用。
 * 核心约束与容错边界：
 * 1. 所有路径比较与去重均基于反斜杠转正斜杠、剥离前导 `./` 后的标准相对路径，但底层 `ZipFile.getEntry` 仍使用原始条目名。
 * 2. 严格拒绝空白、超 4096 字符、绝对路径、Windows 盘符、NUL 字节、空路径段以及 `.` / `..` 目录穿越段。
 * 3. 会话附件必须严格位于 `chat_sessions/<sessionId>_files/` 直接子级，禁止跨会话引用或深层嵌套子目录。
 */
internal object ArchivePath {
    private val drive = Regex("^[A-Za-z]:")
    private val unsafeName = Regex("""[\\/:*?"<>|\p{Cntrl}]""")

    /**
     * 将原始 ZIP 条目名规范化为安全相对路径；若检测到路径穿越或非法字符段则立即抛出 [IllegalArgumentException] 中止导入。
     */
    fun normalized(raw: String): String {
        val name = raw.replace('\\', '/').removePrefix("./")
        require(name.isNotBlank() && name.length <= 4096 && !name.startsWith('/') &&
            !drive.containsMatchIn(name) && '\u0000' !in name &&
            name.trimEnd('/').split('/').none { it.isEmpty() || it == "." || it == ".." }
        ) { "压缩包中包含无效路径，已取消导入" }
        return name
    }

    /**
     * 校验并返回绑定到指定原始会话 ID [sessionId] 的附件归档路径（大小写不敏感匹配前缀，且不允许再含下级子目录）。
     */
    fun attachment(path: String, sessionId: String): String {
        val name = normalized(path)
        val prefix = "chat_sessions/${sessionId}_files/"
        require(sessionId.isNotBlank() && name.startsWith(prefix, ignoreCase = true) &&
            name.length > prefix.length && name.indexOf('/', prefix.length) == -1
        ) { "备份中的附件路径与会话不一致，已取消导入" }
        return name
    }

    /**
     * 为待导出附件生成会话专属目录下安全、长度受限（文件名 <= 240 字符）且在 [used] 集合内唯一冲突消解后的归档路径。
     */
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
