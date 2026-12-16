package com.rankchord.nuwa.nativeapp.service

import java.io.InputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * A portrait written on the IO dispatcher has no owner until the editor receives
 * the result. Cancellation on the return hop must also retire that file.
 */
internal suspend fun <T> deliverPortrait(
    save: (ByteArray) -> String,
    discard: (Set<String>) -> Unit,
    prepare: suspend ((ByteArray) -> String) -> T,
    deliver: (T) -> Unit,
) {
    var staged: String? = null
    try {
        val result = prepare { bytes ->
            check(staged == null)
            save(bytes).also { staged = it }
        }
        currentCoroutineContext().ensureActive()
        deliver(result)
        staged = null
    } finally {
        staged?.let { discard(setOf(it)) }
    }
}

internal class CharacterImportTask(
    private val open: () -> InputStream?,
    private val save: (ByteArray) -> String,
    private val discard: (Set<String>) -> Unit,
    private val prepareImage: (ByteArray) -> ByteArray,
    private val visionHost: String?,
    private val recognize: suspend (ByteArray) -> ImportedCharacterDraft?,
    private val current: () -> Boolean,
    private val consentTimeoutMs: Long = 120_000L,
) {
    suspend fun run(progress: (String) -> Unit, result: (CharacterCardImportOutcome) -> Unit) {
        progress("正在本地解析角色卡…")
        deliverPortrait(save, discard, { stage ->
            val reader = CharacterCardReader(stage, prepareImage)
            when (val card = withContext(Dispatchers.IO) {
                checkNotNull(open()).use(reader::read)
            }) {
                is CharacterCardReader.Result.Local -> card.outcome
                is CharacterCardReader.Result.Image -> vision(card.jpeg, stage, progress, result)
            }
        }) { outcome ->
            requireCurrent()
            result(outcome)
        }
    }

    private suspend fun vision(
        jpeg: ByteArray,
        stage: (ByteArray) -> String,
        progress: (String) -> Unit,
        result: (CharacterCardImportOutcome) -> Unit,
    ): CharacterCardImportOutcome {
        val host = visionHost?.takeIf { it.isNotBlank() }
            ?: return CharacterCardImportOutcome.Failure("使用识图前请登录账号或配置当前渠道。")
        requireCurrent()
        val decision = CompletableDeferred<Boolean>()
        result(CharacterCardImportOutcome.AskVision(host) { decision.complete(it) })
        if (withTimeoutOrNull(consentTimeoutMs) { decision.await() } != true) {
            return CharacterCardImportOutcome.Failure("已取消识图，图片未发送。")
        }
        currentCoroutineContext().ensureActive()
        requireCurrent()
        progress("正在使用当前模型提取角色设定…")
        val draft = recognize(jpeg)
            ?: return CharacterCardImportOutcome.Failure("未能从图片识别出角色设定，请检查图片内容。")
        currentCoroutineContext().ensureActive()
        requireCurrent()
        val portrait = withContext(Dispatchers.IO) {
            try {
                stage(jpeg)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                null // An optional portrait must not lose a valid text draft.
            }
        }
        return CharacterCardImportOutcome.Success(draft, null, portrait)
    }

    private fun requireCurrent() {
        if (!current()) throw CancellationException("角色导入或模型渠道已变更")
    }
}
