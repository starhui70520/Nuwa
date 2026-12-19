package com.rankchord.nuwa.nativeapp.service

/**
 * 模块职责：角色编辑抽屉生命周期内新建临时立绘文件的所有权追踪、提交移交与取消清理状态机。
 * 调用链与依赖：由角色创建/编辑 UI 状态容器持有；释放动作回调至 [CharacterAvatarStore] 清理未采用的草稿立绘。
 * 核心约束与容错边界：
 * 1. 仅追踪本次编辑会话中新导入的立绘路径，既有已保存角色卡的立绘路径绝不进入此集合，防止取消编辑误删现网头像。
 * 2. 支持异步持久化回滚（[holdForCommit]）：提交瞬间先从待清理表摘除候选立绘；若数据库写入失败，即使抽屉已关闭（`open == false`），回滚闭包调用 [track] 时也会立即触发物理释放。
 */
internal class DraftPortraits(private val release: (Set<String>) -> Unit) {
    private val paths = mutableSetOf<String>()
    private var open = true

    /** 登记新生成的草稿立绘路径 [path]；若会话已关闭则立即触发释放回调。 */
    fun track(path: String?) {
        if (path.isNullOrBlank()) return
        if (open) paths.add(path) else release(setOf(path))
    }

    /** 将最终选定采用的立绘路径 [selected] 从待清理集合中正式移交出去。 */
    fun handOff(selected: String?) {
        if (selected != null) paths.remove(selected)
    }

    /**
     * 暂挂待提交的新立绘 [selected] 并返回结果确认回调：传入 `saved = false` 时重新交回追踪（若抽屉已关则立即删除）。
     */
    fun holdForCommit(selected: String?): (Boolean) -> Unit {
        if (selected == null || !paths.remove(selected)) return {}
        return { saved -> if (!saved) track(selected) }
    }

    /** 关闭草稿会话，立即批量释放所有未被移交的新建临时立绘文件。 */
    fun close() {
        if (!open) return
        open = false
        if (paths.isNotEmpty()) release(paths.toSet())
        paths.clear()
    }
}
