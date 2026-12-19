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
 * 模块职责：角色卡导入（本地解析 + 二级隐私确认 AI 视觉识图）的异步任务编排器与无主立绘文件防泄漏投递守卫。
 * 调用链与依赖：由角色工作坊导入入口启动；下游驱动 [CharacterCardReader]，并通过注入闭包对接 [CharacterAvatarStore] 与 [CharacterCreationService.extractCharacterCardFromImage]。
 * 核心约束与容错边界：
 * 1. 跨调度器返回跳防文件泄漏（[deliverPortrait]）：IO 线程落盘的新立绘在移交 UI 编辑器接管前处于无主状态；利用 `staged` 局部引用配合 `finally` 块，一旦在切换回主线程途中或 `deliver` 前遭遇协程取消/异常，立即调用 `discard` 物理销毁该孤儿立绘。
 * 2. 视觉外发显式授权与超时保护：普通图片必须先向 UI 发出 [CharacterCardImportOutcome.AskVision] 并在 120 秒超时内获用户确认（且期间渠道未切换 `requireCurrent()`）才发起多模态请求；若用户拒绝或超时，零网络外发安全退出。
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

/**
 * 封装单次角色卡文件读取、可选多模态识图授权等待及最终草稿交付的有界生命周期导入任务。
 */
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
    /** 执行角色卡导入主流程：优先在 IO 线程做纯本地解析，若为普通图片则转入带用户授权门控的 [vision] 识图分支。 */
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

    /** 请求用户确认将压缩后的 [jpeg] 发送至当前视觉渠道主机，获批后调用模型提炼角色草稿并尝试保存候选立绘。 */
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
