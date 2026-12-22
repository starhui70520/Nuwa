package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.data.AppLogEntry
import com.rankchord.nuwa.nativeapp.data.AppLogLevel
import com.rankchord.nuwa.nativeapp.data.ClientDiagnostics
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * 纯文本上传格式拒收分类、诊断白名单与 `AiStreamClient.uploadFile` 一次性 UTF-8 归一化重试单元测试。
 */
class PlainTextUploadRetryTest {

    @Test
    fun classifyHttpError_recognizesUnsupportedFileTypeAndEndpointUnsupportedSeparately() {
        val unsupportedBody = """{"error":{"code":"unsupported_file_type","message":"Unsupported file format."}}"""
        val unsupported = classifyHttpError(400, unsupportedBody, ApiProtocol.OPENAI)
        assertEquals(AiFailureKind.UnsupportedFileType, unsupported.kind)
        assertEquals(400, unsupported.httpStatus)
        assertEquals("UnsupportedFileType HTTP 400", ClientDiagnostics.failure(unsupported))

        val emptyBody = """{"error":{"code":"empty_file","message":"Uploaded file is empty"}}"""
        assertEquals(AiFailureKind.UnsupportedFileType, classifyHttpError(400, emptyBody, ApiProtocol.OPENAI).kind)
        assertEquals(AiFailureKind.UnsupportedFileType, classifyHttpError(415, "", ApiProtocol.OPENAI).kind)

        val endpointBody = """{"error":{"message":"The /v1/files endpoint is not supported on this gateway"}}"""
        val endpointErr = classifyHttpError(400, endpointBody, ApiProtocol.OPENAI)
        assertEquals(AiFailureKind.OpenAIFilesEndpointUnsupported, endpointErr.kind)
        assertEquals("OpenAIFilesEndpointUnsupported HTTP 400", ClientDiagnostics.failure(endpointErr))

        val autoTitleEntry = ClientDiagnostics.project(
            AppLogEntry("2026-12-22T01:02:03Z", AppLogLevel.WARN, "chatStore.autoTitle", "SocketTimeoutException", "secret"),
        )
        assertEquals("chatStore.autoTitle", autoTitleEntry.source)
        assertEquals("SocketTimeoutException", autoTitleEntry.message)
    }

    @Test
    fun uploadFile_retriesOnceWithCleanUtf8ForBomlessChineseUtf16WithoutMutatingOriginalFile() = runBlocking {
        val novel = "第一章 月球上的花，风吹过荒芜的静海。\n".repeat(40)
        val rawUtf16 = novel.toByteArray(Charsets.UTF_16LE)
        val tempFile = File.createTempFile("utf16le-novel", ".txt")
        tempFile.writeBytes(rawUtf16)

        val capturedPayloads = mutableListOf<String>()
        val mockUploadClient = OkHttpClient.Builder()
            .addInterceptor { chain ->
                val req = chain.request()
                val buf = Buffer()
                req.body?.writeTo(buf)
                capturedPayloads.add(buf.readUtf8())
                if (capturedPayloads.size == 1) {
                    Response.Builder()
                        .request(req)
                        .protocol(Protocol.HTTP_1_1)
                        .code(400)
                        .message("Bad Request")
                        .body("""{"error":{"code":"unsupported_file_type","message":"Unsupported file format."}}""".toResponseBody("application/json".toMediaType()))
                        .build()
                } else {
                    Response.Builder()
                        .request(req)
                        .protocol(Protocol.HTTP_1_1)
                        .code(200)
                        .message("OK")
                        .body("""{"id":"file-rk-normalized-1"}""".toResponseBody("application/json".toMediaType()))
                        .build()
                }
            }
            .build()

        val client = AiStreamClient(
            attachmentStore = null,
            customQuickClient = null,
            customUploadClient = mockUploadClient,
            streamClientFactory = { OkHttpClient() },
        )
        val settings = AppSettings(
            apiProtocol = ApiProtocol.OPENAI,
            apiBaseUrl = "https://api.rankai.rankchord.com/v1",
            apiKey = "sk-test-token",
        )
        val attachment = FileAttachment(
            id = "att-1",
            name = "novel_utf16.txt",
            size = rawUtf16.size.toLong(),
            isImage = false,
            mimeType = "text/plain",
            localFileName = tempFile.name,
        )
        try {
            val fileId = client.uploadFile(tempFile, attachment, settings)
            assertEquals("file-rk-normalized-1", fileId)
            assertEquals(2, capturedPayloads.size)
            assertTrue(capturedPayloads[1].contains("Content-Type: text/plain; charset=utf-8"))
            assertTrue(capturedPayloads[1].contains("第一章 月球上的花"))
            // Original local file on disk must remain bit-for-bit intact.
            assertArrayEquals(rawUtf16, tempFile.readBytes())
        } finally {
            tempFile.delete()
        }
    }

    @Test
    fun uploadFile_doesNotRetryFakeZipRenamedToTxt() = runBlocking {
        val fakeZip = byteArrayOf('P'.code.toByte(), 'K'.code.toByte(), 3, 4, 20, 0, 0, 0, 8, 0)
        val tempFile = File.createTempFile("fake-zip", ".txt")
        tempFile.writeBytes(fakeZip)

        var attempts = 0
        val mockUploadClient = OkHttpClient.Builder()
            .addInterceptor { chain ->
                attempts += 1
                Response.Builder()
                    .request(chain.request())
                    .protocol(Protocol.HTTP_1_1)
                    .code(400)
                    .message("Bad Request")
                    .body("""{"error":{"code":"unsupported_file_type","message":"Unsupported file format."}}""".toResponseBody("application/json".toMediaType()))
                    .build()
            }
            .build()

        val client = AiStreamClient(
            attachmentStore = null,
            customQuickClient = null,
            customUploadClient = mockUploadClient,
            streamClientFactory = { OkHttpClient() },
        )
        val settings = AppSettings(
            apiProtocol = ApiProtocol.OPENAI,
            apiBaseUrl = "https://api.rankai.rankchord.com/v1",
            apiKey = "sk-test-token",
        )
        val attachment = FileAttachment(
            id = "att-2",
            name = "fake_zip.txt",
            size = fakeZip.size.toLong(),
            isImage = false,
            mimeType = "text/plain",
            localFileName = tempFile.name,
        )
        try {
            val result = runCatching { client.uploadFile(tempFile, attachment, settings) }
            assertTrue(result.isFailure)
            val err = result.exceptionOrNull() as AiStreamException
            assertEquals(AiFailureKind.UnsupportedFileType, err.kind)
            assertEquals(1, attempts)
            assertArrayEquals(fakeZip, tempFile.readBytes())
        } finally {
            tempFile.delete()
        }
    }
}
