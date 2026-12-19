package com.rankchord.nuwa.nativeapp.service

import java.io.ByteArrayInputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.*
import org.junit.Test

/**
 * 角色卡异步导入与视觉识别隐私授权状态机（`CharacterImportTask`）单元测试。
 *
 * - 模块职责：验证 `CharacterImportTask` 与 `deliverPortrait` 在本地元数据免登录直通、无账号/用户拒绝零上传、
 *   授权弹窗超时失效、授权期间账号切换中止、确认后单次上传与候选头像暂存，以及编辑器关闭或阻塞写入期间取消的临时文件自动清理。
 * - 调用链与依赖：连接 `ChatViewModel` 的角色卡导入入口、`CharacterCardReader` 本地解析、隐私确认弹窗（`AskVision`）与远端视觉模型识别。
 * - 核心约束：
 *   1. 未配置远端视觉主机（未登录）或用户拒绝/超时未点同意前，绝不发起任何图片识别网络请求（`sends == 0`），且同一 `AskVision.decide` 具备单次幂等性。
 *   2. 授权等待或头像落盘期间若编辑器失效或账号发生变更（`current() == false`），必须抛出 `CancellationException` 并回收已写出的未归属头像文件。
 *   3. 即使底层阻塞写入处于 `NonCancellable` 区段中，外部任务取消后新产出的头像文件也必须立即被 `discard` 清理且严禁投递给 UI。
 */
class CharacterImportTaskTest {
    private val received = mutableListOf<CharacterCardImportOutcome>()
    private val released = mutableListOf<String>()
    private val draft = ImportedCharacterDraft(
        "reader", persona = "test", sourceKind = ImportedCharacterSourceKind.AI_VISION,
    )
    private var sends = 0
    private var active = true

    /** 构造可注入主机名、输入字节流、头像保存钩子与模拟视觉识别回调的 `CharacterImportTask` 测试实例。 */
    private fun task(
        host: String? = "fixture.invalid",
        bytes: ByteArray = byteArrayOf(1),
        save: (ByteArray) -> String = { "portrait" },
        recognize: suspend (ByteArray) -> ImportedCharacterDraft? = {
            sends++
            assertArrayEquals(byteArrayOf(3), it)
            draft
        },
    ) = CharacterImportTask(
        open = { ByteArrayInputStream(bytes) }, save = save,
        discard = { released.addAll(it) }, prepareImage = { byteArrayOf(3) },
        visionHost = host, recognize = recognize, current = { active }, consentTimeoutMs = 400,
    )

    /** 生成自动响应 `AskVision` 授权请求并连续调用两次 `decide` 以验证防重入幂等性的事件收集器。 */
    private fun answer(allow: Boolean): (CharacterCardImportOutcome) -> Unit = { event ->
        received += event
        if (event is CharacterCardImportOutcome.AskVision) {
            assertEquals("fixture.invalid", event.host)
            event.decide(allow)
            event.decide(!allow)
        }
    }

    /**
     * 验证包含合法本地 JSON 元数据的角色卡无需登录也无需触发任何远端上传即可直接导入成功。
     */
    @Test fun localMetadataWorksWithoutALoginOrAnUpload() = runBlocking {
        val json = """{"name":"local","description":"demo"}"""
        task(null, json.toByteArray()).run({}, answer(false))
        assertEquals("local", (received.single() as CharacterCardImportOutcome.Success).draft.name)
        assertEquals(0, sends)
    }

    /**
     * 验证缺少视觉服务主机（未登录）或用户拒绝授权时直接产出 `Failure` 结果，绝不发送图片字节。
     */
    @Test fun missingAccountAndDenialNeverSend() = runBlocking {
        task(null).run({}, answer(true))
        assertTrue(received.single() is CharacterCardImportOutcome.Failure)
        received.clear()
        task().run({}, answer(false))
        assertEquals(2, received.size)
        assertTrue(received.last() is CharacterCardImportOutcome.Failure)
        assertEquals(0, sends)
    }

    /**
     * 验证超过 `consentTimeoutMs` 后授权请求自动超时失败，此后迟到的 `dialog.decide(true)` 绝不会补发上传请求。
     */
    @Test fun expiredPromptCannotGrantLatePermission() = runBlocking {
        task().run({}) { received += it }
        val dialog = received.first() as CharacterCardImportOutcome.AskVision
        dialog.decide(true)
        assertTrue(received.last() is CharacterCardImportOutcome.Failure)
        assertEquals(0, sends)
    }

    /**
     * 验证弹出隐私授权提示期间若当前账号/作用域失效（`active = false`），点击同意会立即抛出 `CancellationException` 且零上传。
     */
    @Test fun accountChangedDuringConsentCannotAuthorizeReplacement() = runBlocking {
        try {
            task().run({}) {
                active = false
                answer(true)(it)
            }
            fail()
        } catch (_: CancellationException) {
            assertEquals(0, sends)
            assertEquals(1, received.size)
        }
    }

    /**
     * 验证用户显式同意后经过预处理的图片仅发送一次，且原图仅作为可选 `candidateAvatarPath`（而非强制绑定的 `savedAvatarPath`）返回。
     */
    @Test fun confirmedImageIsOnlyAnOptionalCandidateAndSentOnce() = runBlocking {
        task().run({}, answer(true))
        val result = received.last() as CharacterCardImportOutcome.Success
        assertEquals(1, sends)
        assertNull(result.savedAvatarPath)
        assertEquals("portrait", result.candidateAvatarPath)
        assertTrue(released.isEmpty())
    }

    /**
     * 验证头像文件刚创建完成但编辑器已关闭时，立即回收该无主文件并阻断结果投递。
     */
    @Test fun losingTheEditorAfterFileCreationDiscardsTheFileAndBlocksDelivery() = runBlocking {
        try {
            task(save = { active = false; "unowned" }).run({}, answer(true))
            fail()
        } catch (_: CancellationException) {
            assertEquals(1, received.size)
            assertEquals(listOf("unowned"), released)
        }
    }

    /**
     * 验证 `deliverPortrait` 在不可取消的阻塞 I/O 落盘期间收到协程取消信号时，待写入一结束便立即调用 `discard` 销毁文件且不触发 `deliver`。
     */
    @Test fun cancellationDuringBlockingWriteDoesNotLeaveAnUntrackedFile() = runBlocking {
        val writing = CompletableDeferred<Unit>()
        val done = CompletableDeferred<Unit>()
        val job = launch {
            deliverPortrait(
                save = { "pending" }, discard = { released.addAll(it) },
                prepare = { save ->
                    withContext(NonCancellable) {
                        writing.complete(Unit)
                        done.await()
                        save(byteArrayOf(1))
                    }
                },
                deliver = { fail("late delivery") },
            )
        }
        writing.await()
        job.cancel()
        done.complete(Unit)
        job.cancelAndJoin()
        assertEquals(listOf("pending"), released)
    }
}
