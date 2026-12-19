package com.rankchord.nuwa.nativeapp.service

/**
 * 模块职责：角色工作坊表单/编辑抽屉的单线程防重入异步保存状态机与已销毁视图防误导航守卫。
 * 调用链与依赖：由单个角色卡或世界书编辑 Sheet 在 UI 主线程独占持有；配合 [DraftPortraits.holdForCommit] 完成持久化确认与资源所有权移交。
 * 核心约束与容错边界：
 * 1. 防双击重入：`pending != null` 或 `active == false` 时忽略重复点击，每次提交分配唯一令牌 `ticket` 防止过期回调错乱。
 * 2. 资源结算与 UI 导航分离：即使编辑抽屉在数据库异步落盘期间已被用户关闭（[close] 将 `active` 置为 `false`），回调中的 `settle(saved)` 仍必定执行以完成临时立绘所有权移交或回滚清理，但绝不再调用 `busy(false)` 或 `committed()` 干扰后续新打开的替换抽屉。
 */
internal class StudioSubmission(private val busy: (Boolean) -> Unit) {
    private var active = true
    private var pending: Any? = null

    /**
     * 发起一次异步持久化写入 [write]：写入完成回调触发 `settle(saved)` 结算草稿资源，并仅在编辑器仍处于活跃态且保存成功时执行 `committed()`。
     */
    fun submit(
        write: ((Boolean) -> Unit) -> Unit,
        settle: (Boolean) -> Unit = {},
        committed: () -> Unit = {},
    ) {
        if (!active || pending != null) return
        val ticket = Any()
        pending = ticket
        busy(true)
        fun complete(saved: Boolean) {
            if (pending !== ticket) return
            pending = null
            settle(saved)
            if (!active) return
            busy(false)
            if (saved) committed()
        }
        try {
            write(::complete)
        } catch (failure: Exception) {
            complete(false)
            throw failure
        }
    }

    /** 标记所属编辑器视图已销毁，阻断在途异步回调触发过期的 UI 忙状态更新或关闭导航。 */
    fun close() { active = false }
}
