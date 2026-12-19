package com.rankchord.nuwa.nativeapp.viewmodel

/**
 * 模块职责：流式回复轮次世代栅栏（Stream Turn Generation Fence），消除后台流式工作线程与主线程停止/新轮次清空之间的竞态覆盖。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel.launchStreamReply]、[ChatViewModel.stopGenerating]、`onCleared` 调用 [advance] 推进世代；
 *   后台 `streamWorkDispatcher` 上的 `LiveReplyDelivery` 与导演模式增量回调通过 [publish] 更新 `_liveReply.value`。
 *
 * 线程安全与锁粒度约束：
 * - 若不加锁仅做 `if (gen == current) _liveReply.value = live` 的“先检查后写入”，后台线程可能恰好跨过检查点后被主线程 `stopGenerating()` 抢占置 `null`，
 *   随后后台线程继续写回旧帧（尤其当初始值与清空值均为 `null` 时 CAS 亦存在 ABA 隐患），导致已停止的回复在界面上幽灵复活。
 * - [advance] 与 [publish] 共享同一对象监视器锁 `@Synchronized`；[publish] 闭包 `assign` 内严禁执行任何 JSON/Markdown 解析或磁盘 I/O，仅允许做纯内存引用赋值。
 */
internal class TurnGeneration {
    @Volatile private var value = 0L

    /** 无锁读取当前最新流式轮次世代号（用于快速短路判断）。 */
    fun get(): Long = value

    /** 原子推进至下一世代号，立即作废所有旧世代在途流式发布。 */
    @Synchronized fun advance(): Long = ++value

    /** 在互斥锁保护下校验世代号未发生推进时，执行轻量级状态赋值 `assign`。 */
    @Synchronized fun publish(expected: Long, assign: () -> Unit) {
        if (value == expected) assign()
    }
}
