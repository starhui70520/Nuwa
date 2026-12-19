package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive

/**
 * 模块职责：云端 TTS 音频轨道（如 `AudioTrack`）启停互斥同步守卫。
 * 调用链与依赖：由 [SpeechService] 持有，协调主线程即时 `stopSpeaking()` 与后台 IO 播放协程 `playPcm24k` 之间的竞态。
 * 核心约束与容错边界：仅对极轻量的轨道注册启动（[start]）与停止摘除（[stop] / [finish]）加 `@Synchronized` 锁；若在后台构建 `AudioTrack` 期间用户已点击停止，[start] 内的 `owner.ensureActive()` 立即抛取消异常阻断发声，而阻塞式 PCM 写入与最终 `release()` 始终归属后台写线程独占执行，避免跨线程释放引发原生崩溃。
 */
internal class SpeechPlayback<T : Any>(private val stopTrack: (T) -> Unit) {
    private var active: T? = null

    /** 在协程仍活跃的前提下登记当前轨道 [track] 并触发 [play] 开始播放。 */
    @Synchronized
    fun start(owner: Job, track: T, play: (T) -> Unit) {
        // Stop may have won while the worker was constructing this track.
        owner.ensureActive()
        active = track
        play(track)
    }

    /** 幂等摘除并停止当前正在播放的活跃音频轨道。 */
    @Synchronized
    fun stop() {
        val track = active ?: return
        active = null
        runCatching { stopTrack(track) }
    }

    /** 判断指定轨道 [track] 是否仍为当前未被停止摘除的活跃播放轨道。 */
    @Synchronized
    fun isActive(track: T): Boolean = active === track

    /** 当指定轨道 [track] 自然播放结束或退出时，若其仍为当前活跃轨道则执行停止清理。 */
    @Synchronized
    fun finish(track: T) {
        if (active === track) stop()
    }
}
