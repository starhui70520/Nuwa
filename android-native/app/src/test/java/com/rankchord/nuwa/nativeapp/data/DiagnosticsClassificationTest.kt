package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.service.ArchiveImportUserException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.net.SocketTimeoutException
import java.util.concurrent.CancellationException

/**
 * 异常诊断安全分类器（[ClientDiagnostics.failure] 与已知日志源白名单）JVM 单元测试。
 *
 * - **模块职责**：验证所有 [AiFailureKind] 枚举/密封子类、归档导入用户异常、协程取消、Socket 超时及未知匿名子类异常在诊断上报时均映射为固定、无隐私参数的稳定分类名，且受信任的活跃日志 `source` 在收到未识别消息时丢弃原始私密详情并降级为 `"unclassified"`。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [ClientDiagnostics]、[AiStreamException]、[AiFailureKind] 与 [ArchiveImportUserException]。
 * - **核心约束**：携带内部计数的失败类型（如 `TooManyImages(7)`、`UnsupportedImage(8, 11)`、`InvalidatedFiles(setOf("private-id"))`）绝不在诊断标签中暴露具体数字或文件 ID；未知日志源统一收敛为 `"client"`。
 */
class DiagnosticsClassificationTest {
    /** 将带私密 `detail` 的模拟错误日志送入 [ClientDiagnostics.project] 做脱敏分类投影。 */
    private fun project(source: String, message: String) = ClientDiagnostics.project(
        AppLogEntry("2026-01-01T00:00:00Z", AppLogLevel.ERROR, source, message, "private detail"),
    )

    /** 遍历全部 10 种 [AiFailureKind] 校验非 200 状态码拼接 `"<Category> HTTP 422"`、200 状态码仅保留纯净分类名且不泄露构造参数。 */
    @Test fun everyStreamFailureProducesAStableSafeCategory() {
        val cases = listOf(
            AiFailureKind.Generic to "AiStreamException",
            AiFailureKind.MissingCurrentAttachments to "MissingCurrentAttachments",
            AiFailureKind.InterruptedStream to "InterruptedStream",
            AiFailureKind.Input32kLimit to "Input32kLimit",
            AiFailureKind.OpenAISearchRejected to "OpenAISearchRejected",
            AiFailureKind.OpenAIThinkingRejected to "OpenAIThinkingRejected",
            AiFailureKind.OpenAIFileBlockRejected to "OpenAIFileBlockRejected",
            AiFailureKind.TooManyImages(7) to "TooManyImages",
            AiFailureKind.UnsupportedImage(8, 11) to "UnsupportedImage",
            AiFailureKind.InvalidatedFiles(setOf("private-id")) to "InvalidatedFiles",
        )
        for ((kind, category) in cases) {
            val label = ClientDiagnostics.failure(AiStreamException("private", 422, kind))
            assertEquals("$category HTTP 422", label)
            assertEquals(label, project("chatStore.stream", label).message)
            assertEquals(category, ClientDiagnostics.failure(AiStreamException("private", 200, kind)))
        }
    }

    /** 验证具体已知异常类型优先于父类匹配，而未知自定义 `Exception` 子类一律匿名化为 `"unclassified"`。 */
    @Test fun specificCategoriesPrecedeParentTypesAndUnknownErrorsStayAnonymous() {
        val archive = ArchiveImportUserException("private", "private detail")
        assertEquals("ArchiveImportUserException", ClientDiagnostics.failure(archive))
        assertEquals("CancellationException", ClientDiagnostics.failure(CancellationException("private")))
        assertEquals("SocketTimeoutException", ClientDiagnostics.failure(SocketTimeoutException("private")))
        assertEquals("unclassified", ClientDiagnostics.failure(object : Exception("private") {}))
    }

    /** 验证 12 个活跃业务日志源保留其源名称但擦除未知私密消息与 `detail`，已登记的固定状态词（如 `"deferred"`）正常映射，未知子源归入 `"client"`。 */
    @Test fun activeSourcesKeepTheirNamesButDropDetailsAndUnexpectedMessages() {
        val known = listOf(
            "history.backfill", "history.index", "history.page", "history.refresh", "history.search",
            "history.media", "studio.cardImport",
            "import.detach", "memory.extractManual", "studio.character", "studio.page", "legacyMigration.record",
        )
        for (source in known) {
            val entry = project(source, "unrecognized private text")
            assertEquals(source, entry.source)
            assertEquals("unclassified", entry.message)
            assertNull(entry.detail)
            assertEquals(entry, ClientDiagnostics.project(entry))
        }
        val deferred = project("legacyMigration.record", "Legacy record deferred")
        assertEquals("deferred", deferred.message)
        assertEquals(deferred, ClientDiagnostics.project(deferred))
        assertEquals("client", project("history.unknown", "unrecognized").source)
    }
}
