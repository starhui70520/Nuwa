package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import com.rankchord.nuwa.nativeapp.service.ContextDiagnostics
import org.junit.Assert.*
import org.junit.Test

/**
 * 客户端诊断日志脱敏投影（[ClientDiagnostics]）与上下文压缩追踪（[ContextDiagnostics]）JVM 单元测试。
 *
 * - **模块职责**：确保本地持久化或历史遗留的诊断日志在每次读取投影（`ClientDiagnostics.project`）与异常归类（`ClientDiagnostics.failure`）时强制按白名单剥离用户对话正文、API Key、私有域名、文件名及未受信任的 `detail` 字段；同时校验上下文压缩批次匿名关联 `run` ID 的生命周期与真实单轮上下文体积计量。
 * - **调用链与依赖**：由 JUnit4 运行；调用 [ClientDiagnostics]、[AppLogEntry] 与 [ContextDiagnostics]。
 * - **核心约束**：
 *   1. `ClientDiagnostics.project` 必须具备幂等性（`project(project(entry)) == project(entry)`），且输出字符串严禁包含任何私密提示词、密钥参数、URL 主机名或本地附件文件名。
 *   2. `ContextDiagnostics` 计量实际上下文输入必须取 `contextInputTokens` 而非多步累加的 `inputTokens`；一旦 `compactionsUpdatedAt` 版本变化、切换会话或会话被删除（`forget`），必须立即切断匿名 `run=` 关联防止跨会话追踪。
 */
class ClientDiagnosticsTest {
    private val timestamp = "2026-12-12T01:02:03Z"
    private val secret = "私有内容 file-secret apiKey=abcd https://host.invalid/?key=abcdef name=private.pdf"

    /** 构造携带模拟私密文本与 `detail` 载荷的错误日志并执行 [ClientDiagnostics.project] 脱敏投影。 */
    private fun projected(source: String, message: String) = ClientDiagnostics.project(
        AppLogEntry(timestamp, AppLogLevel.ERROR, source, message, secret),
    )

    /** 验证流式网络、文件导入、旧版迁移、分段压缩与请求上下文中的私密字符串和恶意字段在每次投影时均被彻底清洗并映射为安全类别。 */
    @Test fun legacyLogsAndUntrustedSourcesAreSanitizedOnEveryRead() {
        for (old in listOf(
            projected("chatStore.stream", "SocketException: $secret"),
            projected("import.file", "$secret measured=123"),
            projected("legacyMigration.$secret", "$secret"),
            projected("compaction.segment", "run=a001beef $secret status=504 original=30000 range=1-40"),
            projected("request.context", "protocol=$secret prompt=private stage=malicious input=-1"),
        )) {
            assertNull(old.detail)
            assertEquals(old, ClientDiagnostics.project(old))
            for (forbidden in listOf("私有", "secret", "abcd", "host", "private", "malicious", "apiKey")) {
                assertFalse(old.toString(), old.toString().contains(forbidden))
            }
        }
        assertEquals("SocketException", projected("chatStore.stream", "SocketException: $secret").message)
        assertEquals("HTTP 504", projected("chatStore.stream", "服务繁忙（HTTP 504）$secret").message)
        assertEquals("unclassified", projected("import.file", "$secret measured=123").message)
        assertEquals("AiStreamException HTTP 504", ClientDiagnostics.failure(AiStreamException(secret, 504)))
    }

    /** 验证压缩分段与批处理白名单键值保留失败 HTTP 状态码与 `null` 未上报用量，过滤尾部混入的私密文本与无效的 `status=0`。 */
    @Test fun compactionFieldsDistinguishFailedAndUnreportedUsage() {
        val segment = "run=a001beef range=31-60 result=failed status=504 original=29575"
        val batch = "run=a001beef auto=false accepted=5 stored=true total=6 failed=1 skipped=0 " +
            "beforeText=725000 afterText=697000 raw=48 docs=0 images=0 tail=8 gaps=1 " +
            "usageCount=0 outputCount=0 summaryInput=null summaryOutput=null"
        assertEquals(segment, projected("compaction.segment", segment + " " + secret).message)
        assertEquals(batch, projected("compaction.batch", batch).message)
        assertFalse(projected("compaction.segment", "run=a001beef status=0").message.contains("status="))
    }

    /** 验证压缩批次匿名 `run` 标记仅在匹配同一会话与同一 `compactionsUpdatedAt` 版本时生效，删除或版本推进即断开关联，且计量值不误用累加 `inputTokens`。 */
    @Test fun revisionChangeOrDeletionSeversAnonymousLinkAndMeterDoesNotUseAccumulatedUsage() {
        val trace = ContextDiagnostics()
        val session = ChatSession(id = "secret-session", title = secret, compactionsUpdatedAt = 123)
        val usage = MessageTokenUsage(inputTokens = 890000, contextInputTokens = 500000, contextVersion = 123)
        val wire = RequestAttachments(emptyMap(), 1, 1, 2)
        fun describe(s: ChatSession): String {
            val text = trace.describe(s, 697000, usage, wire, ApiProtocol.OPENAI, "synthesis")!!
            return projected("request.context", text).message
        }
        trace.noteBatch(session, "1db98a7b")
        val linked = describe(session)
        assertTrue(linked, linked.contains("run=1db98a7b stage=synthesis historyText=697000 measured=500000"))
        assertTrue(linked.contains("omitted=1 duplicate=2"))
        assertFalse(linked.contains("890000") || linked.contains("secret"))
        assertFalse(describe(session.copy(compactionsUpdatedAt = 124)).contains("run="))
        assertFalse(describe(session.copy(id = "other")).contains("run="))
        trace.forget(setOf(session.id))
        assertFalse(describe(session).contains("run="))
    }

    /** 验证 `HistoryStorage` 的 `chatDb.save` 错误分类标签（`ClientDiagnostics.failure(err).substringBefore(' ')`）在 R8 类名混淆或匿名异常下仍完整保留 `attempt` 与 `error` 字段。 */
    @Test fun chatDbSaveAttemptErrorSurvivesDiagnosticsProjectionUnderObfuscation() {
        val ioErr = java.io.IOException(secret)
        val ioMsg = "attempt=1 error=${ClientDiagnostics.failure(ioErr).substringBefore(' ')}"
        assertEquals("attempt=1 error=IOException", projected("chatDb.save", ioMsg).message)

        val obfuscatedErr = object : Exception(secret) {}
        val obfMsg = "attempt=2 error=${ClientDiagnostics.failure(obfuscatedErr).substringBefore(' ')}"
        assertEquals("attempt=2 error=unclassified", projected("chatDb.save", obfMsg).message)

        val httpStreamErr = AiStreamException(secret, 503)
        val streamMsg = "attempt=3 error=${ClientDiagnostics.failure(httpStreamErr).substringBefore(' ')}"
        assertEquals("attempt=3 error=AiStreamException", projected("chatDb.save", streamMsg).message)
    }
}
